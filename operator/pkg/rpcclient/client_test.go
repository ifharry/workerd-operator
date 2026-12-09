package rpcclient

import (
	"context"
	"encoding/json"
	"errors"
	"net"
	"sync"
	"sync/atomic"
	"testing"
	"time"
)

type fakeRPCServer struct {
	ln        net.Listener
	authToken string
	dropFirst atomic.Bool
	wg        sync.WaitGroup
}

func startFakeRPCServer(t *testing.T, authToken string) *fakeRPCServer {
	t.Helper()
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatalf("listen failed: %v", err)
	}
	s := &fakeRPCServer{ln: ln, authToken: authToken}
	s.wg.Add(1)
	go s.acceptLoop()
	t.Cleanup(func() {
		_ = ln.Close()
		s.wg.Wait()
	})
	return s
}

func (s *fakeRPCServer) acceptLoop() {
	defer s.wg.Done()
	for {
		conn, err := s.ln.Accept()
		if err != nil {
			return
		}
		s.wg.Add(1)
		go s.handleConn(conn)
	}
}

func (s *fakeRPCServer) handleConn(conn net.Conn) {
	defer s.wg.Done()
	defer conn.Close()

	for {
		raw, err := ReadFrame(conn)
		if err != nil {
			return
		}
		if s.dropFirst.Swap(false) {
			// Simulate peer dropping persistent connection before responding.
			return
		}
		var req struct {
			ID        string          `json:"id"`
			Method    string          `json:"method"`
			AuthToken string          `json:"auth_token"`
			Params    json.RawMessage `json:"params"`
		}
		if err := json.Unmarshal(raw, &req); err != nil {
			return
		}

		resp := map[string]any{"id": req.ID}
		if s.authToken != "" && req.AuthToken != s.authToken {
			resp["ok"] = false
			resp["error"] = map[string]string{"code": "unauthorized", "message": "bad token"}
		} else {
			switch req.Method {
			case "system.ping":
				resp["ok"] = true
				resp["result"] = map[string]any{"pong": true, "node": "workerd_rpc@test", "otp_release": "29", "uptime_ms": 42}
			case "system.status":
				resp["ok"] = true
				resp["result"] = map[string]any{"node": "workerd_rpc@test", "otp_release": "29", "uptime_ms": 42, "processes": 50, "registered_bindings": 2, "active_routes": 1, "tail_subscribers": 0}
			case "binding.register":
				var p RegisterBindingParams
				_ = json.Unmarshal(req.Params, &p)
				resp["ok"] = true
				resp["result"] = map[string]any{"registered": true, "binding_type": p.BindingType, "namespace": p.Namespace}
			case "binding.unregister":
				resp["ok"] = true
				resp["result"] = map[string]any{"unregistered": true}
			case "binding.invoke":
				var p InvokeBindingParams
				_ = json.Unmarshal(req.Params, &p)
				if p.BindingType == "missing" {
					resp["ok"] = false
					resp["error"] = map[string]string{"code": "binding_not_found", "message": "Unknown custom binding type: missing"}
				} else {
					resp["ok"] = true
					resp["result"] = map[string]any{"echo": p.Args, "method": p.Method}
				}
			case "route.upsert":
				resp["ok"] = true
				resp["result"] = map[string]any{"upserted": true}
			case "route.delete":
				resp["ok"] = true
				resp["result"] = map[string]any{"deleted": true}
			case "pop.status":
				resp["ok"] = true
				resp["result"] = map[string]any{
					"pop_id": "pop-east", "region": "us-east", "priority": 100,
					"local_leader": "workerd_rpc@rpc-0", "is_local_leader": true, "local_term": 2,
					"global_leader_pop": "pop-east", "is_global_leader": true, "global_term": 4,
					"peers": []map[string]any{{"id": "pop-west", "status": "healthy", "latency_ms": 12}},
					"version_count": 1,
				}
			case "pop.configure":
				var p ConfigurePOPParams
				_ = json.Unmarshal(req.Params, &p)
				resp["ok"] = true
				resp["result"] = map[string]any{"configured": true, "pop_id": p.POPID}
			case "leader.status":
				resp["ok"] = true
				resp["result"] = map[string]any{"local_leader": "workerd_rpc@rpc-0", "is_local_leader": true, "global_leader_pop": "pop-east", "is_global_leader": true, "global_term": 4}
			case "leader.step_down":
				resp["ok"] = true
				resp["result"] = map[string]any{"stepped_down": true, "term": 5}
			case "version.publish":
				var p ReplicatedWorkerVersion
				_ = json.Unmarshal(req.Params, &p)
				resp["ok"] = true
				resp["result"] = map[string]any{"published": true, "version_id": p.VersionID}
			case "version.list_replicated":
				resp["ok"] = true
				resp["result"] = map[string]any{
					"versions": []map[string]any{
						{"script_name": "hello", "namespace": "default", "version_id": "v-rep-1", "origin_pop": "pop-west"},
					},
				}
			case "cron.upsert":
				resp["ok"] = true
				resp["result"] = map[string]any{"upserted": true}
			case "cron.delete":
				resp["ok"] = true
				resp["result"] = map[string]any{"deleted": true}
			case "r2.configure_bucket":
				var p ConfigureR2BucketParams
				_ = json.Unmarshal(req.Params, &p)
				resp["ok"] = true
				resp["result"] = map[string]any{"configured": true, "bucket": p.Bucket, "provider": p.Provider}
			case "domain.upsert":
				var p DomainUpsertParams
				_ = json.Unmarshal(req.Params, &p)
				resp["ok"] = true
				resp["result"] = map[string]any{"upserted": true, "hostname": p.Hostname, "worker": p.Worker, "status": "active"}
			case "domain.delete":
				resp["ok"] = true
				resp["result"] = map[string]any{"deleted": true}
			case "domain.list":
				resp["ok"] = true
				resp["result"] = map[string]any{
					"domains": []map[string]any{
						{"hostname": "api.example.com", "worker": "hello", "zone_name": "example.com", "tls_secret_ref": "api-tls", "status": "active"},
					},
				}
			case "route.pattern_upsert":
				var p RoutePatternUpsertParams
				_ = json.Unmarshal(req.Params, &p)
				resp["ok"] = true
				resp["result"] = map[string]any{"upserted": true, "id": p.ID, "pattern": p.Pattern}
			case "route.pattern_delete":
				resp["ok"] = true
				resp["result"] = map[string]any{"deleted": true}
			case "route.pattern_list":
				resp["ok"] = true
				resp["result"] = map[string]any{
					"routes": []map[string]any{
						{"id": "rt-1", "pattern": "example.com/api/*", "worker": "hello", "priority": 50},
					},
				}
			case "scaling.set_policy":
				var p ScalingPolicyParams
				_ = json.Unmarshal(req.Params, &p)
				resp["ok"] = true
				resp["result"] = map[string]any{"updated": true, "worker": p.Worker}
			case "scaling.status":
				resp["ok"] = true
				resp["result"] = map[string]any{
					"worker":           "hello",
					"active_isolates":  2,
					"desired_isolates": 4,
					"in_flight":        180,
					"total_requests":   1200,
					"utilization_pct":  90.0,
					"scale_events": []map[string]any{
						{"timestamp": "2026-12-09T22:00:00Z", "from_isolates": 1, "to_isolates": 2, "reason": "scale-up"},
					},
				}
			case "binding.catalog":
				resp["ok"] = true
				resp["result"] = map[string]any{
					"total_count":   26,
					"enabled_count": 25,
					"bindings": []map[string]any{
						{"key": "vectorize", "name": "Vectorize", "category": "AI & Data", "enabled": true, "implemented": true},
					},
				}
			default:
				resp["ok"] = false
				resp["error"] = map[string]string{"code": "method_not_found", "message": req.Method}
			}
		}

		out, _ := json.Marshal(resp)
		if err := WriteFrame(conn, out); err != nil {
			return
		}
	}
}

func TestTCPClientFullProtocolAndReconnect(t *testing.T) {
	srv := startFakeRPCServer(t, "secret-token")
	client := NewTCPClient(Options{
		Address:        srv.ln.Addr().String(),
		AuthToken:      "secret-token",
		RequestTimeout: 3 * time.Second,
	})
	defer client.Close()

	ctx := context.Background()

	ping, err := client.Ping(ctx)
	if err != nil {
		t.Fatalf("Ping failed: %v", err)
	}
	if !ping.Pong || ping.Node != "workerd_rpc@test" {
		t.Fatalf("unexpected ping: %+v", ping)
	}

	info, err := client.ClusterInfo(ctx)
	if err != nil {
		t.Fatalf("ClusterInfo failed: %v", err)
	}
	if info.RegisteredBindings != 2 || info.ActiveRoutes != 1 {
		t.Fatalf("unexpected cluster info: %+v", info)
	}

	// Simulate dropped TCP connection mid-session and ensure automatic transparent reconnect.
	srv.dropFirst.Store(true)
	reg, err := client.UpsertBinding(ctx, RegisterBindingParams{
		BindingType: "custom_redis",
		Namespace:   "default",
		Provider: BindingProviderParams{
			Kind:      "redis",
			Endpoint:  "redis://localhost:6379",
			TimeoutMs: 5000,
		},
		Methods: []string{"get", "set"},
	})
	if err != nil {
		t.Fatalf("UpsertBinding after reconnect failed: %v", err)
	}
	if !reg.Registered || reg.BindingType != "custom_redis" {
		t.Fatalf("unexpected register result: %+v", reg)
	}

	if _, err := client.UpsertWorker(ctx, UpsertRouteParams{
		Worker:     "hello",
		Namespace:  "default",
		AccountID:  "default",
		ServiceURL: "http://worker-hello.default.svc.cluster.local:8080",
		PublicURL:  "http://localhost:8787/w/hello",
		VersionID:  "v1",
		Ready:      true,
	}); err != nil {
		t.Fatalf("UpsertWorker failed: %v", err)
	}

	raw, err := client.InvokeBinding(ctx, InvokeBindingParams{
		Worker:      "hello",
		Namespace:   "default",
		BindingType: "custom_echo",
		BindingName: "ECHO",
		Method:      "echo",
		Args:        []any{"hi", 42},
	})
	if err != nil {
		t.Fatalf("InvokeBinding failed: %v", err)
	}
	var invoked map[string]any
	if err := json.Unmarshal(raw, &invoked); err != nil {
		t.Fatalf("unmarshal invoke result: %v", err)
	}
	if invoked["method"] != "echo" {
		t.Fatalf("unexpected invoke result: %v", invoked)
	}

	// Structured RPC error handling.
	_, err = client.InvokeBinding(ctx, InvokeBindingParams{
		Worker:      "hello",
		Namespace:   "default",
		BindingType: "missing",
		BindingName: "M",
		Method:      "call",
	})
	var rpcErr *RPCError
	if !errors.As(err, &rpcErr) || rpcErr.Code != "binding_not_found" {
		t.Fatalf("expected RPCError(binding_not_found), got %v", err)
	}

	if _, err := client.DeleteBinding(ctx, UnregisterBindingParams{BindingType: "custom_redis", Namespace: "default"}); err != nil {
		t.Fatalf("DeleteBinding failed: %v", err)
	}
	if _, err := client.DeleteWorker(ctx, DeleteRouteParams{Worker: "hello", Namespace: "default"}); err != nil {
		t.Fatalf("DeleteWorker failed: %v", err)
	}

	// Phase 4 POP / Leader / Version / Cron RPC methods.
	pop, err := client.POPStatus(ctx)
	if err != nil || pop.POPID != "pop-east" || !pop.IsGlobalLeader || len(pop.Peers) != 1 {
		t.Fatalf("POPStatus failed: %v, %+v", err, pop)
	}
	if cfgRes, err := client.ConfigurePOP(ctx, ConfigurePOPParams{POPID: "pop-east", FederationEnabled: true}); err != nil || !cfgRes.Configured {
		t.Fatalf("ConfigurePOP failed: %v, %+v", err, cfgRes)
	}
	if ldr, err := client.LeaderStatus(ctx); err != nil || !ldr.IsGlobalLeader || ldr.GlobalTerm != 4 {
		t.Fatalf("LeaderStatus failed: %v, %+v", err, ldr)
	}
	if sd, err := client.LeaderStepDown(ctx); err != nil || !sd.SteppedDown {
		t.Fatalf("LeaderStepDown failed: %v, %+v", err, sd)
	}
	if pub, err := client.PublishVersion(ctx, ReplicatedWorkerVersion{ScriptName: "hello", VersionID: "v-rep-1"}); err != nil || !pub.Published {
		t.Fatalf("PublishVersion failed: %v, %+v", err, pub)
	}
	if vers, err := client.ListReplicatedVersions(ctx); err != nil || len(vers.Versions) != 1 || vers.Versions[0].VersionID != "v-rep-1" {
		t.Fatalf("ListReplicatedVersions failed: %v, %+v", err, vers)
	}
	if cr, err := client.UpsertCrons(ctx, UpsertCronsParams{Worker: "hello", Namespace: "default", Crons: []string{"*/5 * * * *"}}); err != nil || !cr.Upserted {
		t.Fatalf("UpsertCrons failed: %v, %+v", err, cr)
	}
	if dc, err := client.DeleteCrons(ctx, DeleteCronsParams{Worker: "hello", Namespace: "default"}); err != nil || !dc.Deleted {
		t.Fatalf("DeleteCrons failed: %v, %+v", err, dc)
	}
	if r2Cfg, err := client.ConfigureR2Bucket(ctx, ConfigureR2BucketParams{Bucket: "media", Provider: "s3", BackingBucket: "corp-media", Region: "us-east-1"}); err != nil || !r2Cfg.Configured {
		t.Fatalf("ConfigureR2Bucket failed: %v, %+v", err, r2Cfg)
	}

	// Phase 6: Custom Domains, Custom Routes, Isolate Scaling, and Binding Catalog.
	if du, err := client.DomainUpsert(ctx, DomainUpsertParams{Worker: "hello", Hostname: "api.example.com", TLSSecretRef: "api-tls"}); err != nil || !du.Upserted {
		t.Fatalf("DomainUpsert failed: %v, %+v", err, du)
	}
	if dl, err := client.DomainList(ctx, "hello"); err != nil || len(dl.Domains) != 1 || dl.Domains[0].Hostname != "api.example.com" {
		t.Fatalf("DomainList failed: %v, %+v", err, dl)
	}
	if dd, err := client.DomainDelete(ctx, DomainDeleteParams{Worker: "hello", Hostname: "api.example.com"}); err != nil || !dd.Deleted {
		t.Fatalf("DomainDelete failed: %v, %+v", err, dd)
	}
	if ru, err := client.RoutePatternUpsert(ctx, RoutePatternUpsertParams{ID: "rt-1", Worker: "hello", Pattern: "example.com/api/*", Priority: 50}); err != nil || !ru.Upserted {
		t.Fatalf("RoutePatternUpsert failed: %v, %+v", err, ru)
	}
	if rl, err := client.RoutePatternList(ctx, "hello"); err != nil || len(rl.Routes) != 1 || rl.Routes[0].Pattern != "example.com/api/*" {
		t.Fatalf("RoutePatternList failed: %v, %+v", err, rl)
	}
	if rd, err := client.RoutePatternDelete(ctx, RoutePatternDeleteParams{Worker: "hello", ID: "rt-1"}); err != nil || !rd.Deleted {
		t.Fatalf("RoutePatternDelete failed: %v, %+v", err, rd)
	}
	if sp, err := client.ScalingSetPolicy(ctx, ScalingPolicyParams{Worker: "hello", MinIsolates: 1, MaxIsolates: 10, MaxRequestsPerIsolate: 100, ScaleUpThresholdPct: 75, ScaleDownCooldownSeconds: 60}); err != nil || !sp.Updated {
		t.Fatalf("ScalingSetPolicy failed: %v, %+v", err, sp)
	}
	if ss, err := client.ScalingGetStatus(ctx, "hello"); err != nil || ss.DesiredIsolates != 4 || ss.EffectiveInFlight() != 180 || len(ss.ScaleEvents) != 1 {
		t.Fatalf("ScalingGetStatus failed: %v, %+v", err, ss)
	}
	if cat, err := client.BindingCatalog(ctx); err != nil || cat.TotalCount != 26 || len(cat.Bindings) != 1 {
		t.Fatalf("BindingCatalog failed: %v, %+v", err, cat)
	}
}

func TestTCPClientAuthFailure(t *testing.T) {
	srv := startFakeRPCServer(t, "correct-token")
	client := NewTCPClient(Options{
		Address:   srv.ln.Addr().String(),
		AuthToken: "wrong-token",
	})
	defer client.Close()

	_, err := client.Ping(context.Background())
	var rpcErr *RPCError
	if !errors.As(err, &rpcErr) || rpcErr.Code != "unauthorized" {
		t.Fatalf("expected unauthorized RPCError, got %v", err)
	}
}
