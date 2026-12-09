package rpcclient_test

import (
	"context"
	"encoding/binary"
	"encoding/json"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"testing"

	"github.com/ifharry/workerd-operator/api/internal/rpcclient"
)

func TestPOPLagMatrixTCPAndHTTPFallback(t *testing.T) {
	// 1. TCP JSON-RPC pop.lag_matrix
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatalf("listen tcp: %v", err)
	}
	defer ln.Close()

	go func() {
		c, err := ln.Accept()
		if err != nil {
			return
		}
		defer c.Close()
		var hdr [4]byte
		if _, err := io.ReadFull(c, hdr[:]); err != nil {
			return
		}
		buf := make([]byte, binary.BigEndian.Uint32(hdr[:]))
		_, _ = io.ReadFull(c, buf)
		var req struct {
			ID     string `json:"id"`
			Method string `json:"method"`
		}
		_ = json.Unmarshal(buf, &req)
		respBytes, _ := json.Marshal(map[string]any{
			"id": req.ID,
			"ok": true,
			"result": map[string]any{
				"pop_id":  "pop-us-east",
				"region":  "us-east-1",
				"method":  req.Method,
				"kv_keys": 10,
			},
		})
		var outHdr [4]byte
		binary.BigEndian.PutUint32(outHdr[:], uint32(len(respBytes)))
		_, _ = c.Write(outHdr[:])
		_, _ = c.Write(respBytes)
	}()

	tcpClient := rpcclient.New(ln.Addr().String(), "", "")
	defer tcpClient.Close()
	res, err := tcpClient.POPLagMatrix(context.Background())
	if err != nil {
		t.Fatalf("POPLagMatrix TCP: %v", err)
	}
	if res["pop_id"] != "pop-us-east" || res["method"] != "pop.lag_matrix" {
		t.Fatalf("unexpected TCP result: %+v", res)
	}

	// 2. HTTP GET /rpc/v1/pop/lag fallback when TCP is unset/unavailable
	httpSrv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path == "/rpc/v1/pop/lag" {
			w.Header().Set("Content-Type", "application/json")
			_ = json.NewEncoder(w).Encode(map[string]any{
				"pop_id": "pop-us-west",
				"region": "us-west-2",
				"source": "http-fallback",
			})
			return
		}
		w.WriteHeader(http.StatusNotFound)
	}))
	defer httpSrv.Close()

	httpOnly := rpcclient.New("", httpSrv.URL, "rpc-secret")
	defer httpOnly.Close()
	res2, err := httpOnly.POPLagMatrix(context.Background())
	if err != nil {
		t.Fatalf("POPLagMatrix HTTP fallback: %v", err)
	}
	if res2["pop_id"] != "pop-us-west" || res2["source"] != "http-fallback" {
		t.Fatalf("unexpected HTTP fallback result: %+v", res2)
	}
}
