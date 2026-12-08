package uiapi_test

import (
	"bytes"
	"encoding/binary"
	"encoding/json"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"testing"

	"github.com/ifharry/workerd-operator/api/internal/config"
	"github.com/ifharry/workerd-operator/api/internal/rpcclient"
	"github.com/ifharry/workerd-operator/api/internal/server"
	"github.com/ifharry/workerd-operator/api/internal/store"
)

func TestPhase4ResourcesStorageBackendsAndPOPAPI(t *testing.T) {
	// Mock Erlang TCP RPC server for pop.*, r2.configure_bucket, and leader.step_down
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatalf("listen tcp: %v", err)
	}
	defer ln.Close()

	var configuredBacking map[string]any
	go func() {
		for {
			c, err := ln.Accept()
			if err != nil {
				return
			}
			go func(conn net.Conn) {
				defer conn.Close()
				for {
					var hdr [4]byte
					if _, err := io.ReadFull(conn, hdr[:]); err != nil {
						return
					}
					buf := make([]byte, binary.BigEndian.Uint32(hdr[:]))
					if _, err := io.ReadFull(conn, buf); err != nil {
						return
					}
					var req struct {
						ID     string         `json:"id"`
						Method string         `json:"method"`
						Params map[string]any `json:"params"`
					}
					_ = json.Unmarshal(buf, &req)
					var result any
					switch req.Method {
					case "pop.status":
						result = map[string]any{
							"pop_id":            "pop-iad",
							"region":            "us-east",
							"priority":          100,
							"global_leader_pop": "pop-iad",
							"is_global_leader":  true,
							"global_term":       3,
							"peers":             []map[string]any{{"id": "pop-lhr", "region": "eu-west", "status": "healthy"}},
							"kv_stats":          map[string]any{"entries": 42, "tombstones": 2, "sync_count": 10},
							"storage": map[string]any{
								"kv": map[string]any{"backend": "redis"},
								"r2": map[string]any{"backend": "s3", "require_backing_bucket": true},
							},
						}
					case "r2.configure_bucket":
						configuredBacking = req.Params
						result = map[string]any{"configured": true, "bucket": req.Params["bucket"]}
					case "pop.sync":
						result = map[string]any{"synced_peers": 1}
					case "leader.step_down":
						result = map[string]any{"stepped_down": true, "new_term": 4}
					case "version.list_replicated":
						result = map[string]any{"versions": []map[string]any{{"script_name": "demo", "origin_pop": "pop-iad"}}}
					default:
						result = map[string]any{"ok": true}
					}
					respBytes, _ := json.Marshal(map[string]any{"id": req.ID, "ok": true, "result": result})
					var outHdr [4]byte
					binary.BigEndian.PutUint32(outHdr[:], uint32(len(respBytes)))
					_, _ = conn.Write(outHdr[:])
					_, _ = conn.Write(respBytes)
				}
			}(c)
		}
	}()

	cfg := config.Config{
		Port:          8787,
		AccountID:     "default",
		PublicBaseURL: "http://localhost:8787",
		BackendMode:   "memory",
		POPID:         "pop-iad",
		POPRegion:     "us-east",
		RPCTCPAddr:    ln.Addr().String(),
	}
	rpc := rpcclient.New(ln.Addr().String(), "", "")
	defer rpc.Close()
	st := store.NewMemoryStore(cfg, rpc)
	ts := httptest.NewServer(server.New(cfg, st, rpc))
	defer ts.Close()

	// 1. GET /api/v1/storage/backends reflects Erlang RPC storage config
	resp, err := http.Get(ts.URL + "/api/v1/storage/backends")
	if err != nil || resp.StatusCode != 200 {
		t.Fatalf("GET /api/v1/storage/backends failed: %v", err)
	}
	var sb map[string]any
	_ = json.NewDecoder(resp.Body).Decode(&sb)
	resp.Body.Close()
	if sb["backends"].(map[string]any)["kv"].(map[string]any)["backend"] != "redis" {
		t.Fatalf("expected kv backend=redis from RPC, got %+v", sb)
	}

	// 2. Attach S3 backing bucket to R2 bucket via POST /api/v1/resources/r2/uploads/backing
	backingPayload := `{"provider":"s3","endpoint":"https://s3.us-east-1.amazonaws.com","region":"us-east-1","backing_bucket":"corp-r2-prod","prefix":"uploads/","access_key_id":"AKIA123","secret_access_key":"SUPERSECRET"}`
	resp, err = http.Post(ts.URL+"/api/v1/resources/r2/uploads/backing", "application/json", bytes.NewBufferString(backingPayload))
	if err != nil || resp.StatusCode != 200 {
		t.Fatalf("POST r2 backing failed: %v", err)
	}
	var bkResp map[string]any
	_ = json.NewDecoder(resp.Body).Decode(&bkResp)
	resp.Body.Close()
	backing := bkResp["backing"].(map[string]any)
	if backing["provider"] != "s3" || backing["has_credentials"] != true {
		t.Fatalf("unexpected backing response: %+v", bkResp)
	}
	if _, leaked := backing["secret_access_key"]; leaked {
		t.Fatalf("secret_access_key must NEVER be returned in read/write response!")
	}
	if configuredBacking == nil || configuredBacking["backing_bucket"] != "corp-r2-prod" {
		t.Fatalf("r2.configure_bucket was not forwarded to Erlang RPC: %+v", configuredBacking)
	}

	// 3. Multi-POP endpoints: status, peers, versions, kv/status, sync, failover
	resp, _ = http.Get(ts.URL + "/api/v1/pop/status")
	var popSt map[string]any
	_ = json.NewDecoder(resp.Body).Decode(&popSt)
	resp.Body.Close()
	if popSt["pop_id"] != "pop-iad" || popSt["is_global_leader"] != true {
		t.Fatalf("unexpected /api/v1/pop/status: %+v", popSt)
	}

	resp, _ = http.Get(ts.URL + "/api/v1/pop/peers")
	var peersOut map[string]any
	_ = json.NewDecoder(resp.Body).Decode(&peersOut)
	resp.Body.Close()
	if len(peersOut["peers"].([]any)) != 1 {
		t.Fatalf("unexpected /api/v1/pop/peers: %+v", peersOut)
	}

	resp, _ = http.Get(ts.URL + "/api/v1/pop/versions")
	var versOut map[string]any
	_ = json.NewDecoder(resp.Body).Decode(&versOut)
	resp.Body.Close()
	if len(versOut["versions"].([]any)) != 1 {
		t.Fatalf("unexpected /api/v1/pop/versions: %+v", versOut)
	}

	resp, _ = http.Post(ts.URL+"/api/v1/pop/sync", "application/json", nil)
	if resp.StatusCode != 200 {
		t.Fatalf("POST /api/v1/pop/sync failed: %d", resp.StatusCode)
	}
	resp.Body.Close()

	resp, _ = http.Post(ts.URL+"/api/v1/pop/failover", "application/json", nil)
	if resp.StatusCode != 200 {
		t.Fatalf("POST /api/v1/pop/failover failed: %d", resp.StatusCode)
	}
	resp.Body.Close()
}
