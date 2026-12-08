package rpcclient

import (
	"context"
	"encoding/json"
	"fmt"
	"net"
	"net/http"
	"net/http/httptest"
	"testing"
	"time"
)

func TestTCPPacket4Client(t *testing.T) {
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatalf("listen tcp: %v", err)
	}
	defer ln.Close()

	go func() {
		for {
			conn, err := ln.Accept()
			if err != nil {
				return
			}
			go func(c net.Conn) {
				defer c.Close()
				for {
					raw, err := readPacket4(c)
					if err != nil {
						return
					}
					var req struct {
						ID        string         `json:"id"`
						Method    string         `json:"method"`
						AuthToken string         `json:"auth_token"`
						Params    map[string]any `json:"params"`
					}
					if err := json.Unmarshal(raw, &req); err != nil {
						return
					}
					if req.AuthToken != "secret-tok" {
						resp, _ := json.Marshal(map[string]any{
							"id":    req.ID,
							"ok":    false,
							"error": map[string]any{"code": "unauthorized", "message": "bad token"},
						})
						_ = writePacket4(c, resp)
						continue
					}

					var result any
					switch req.Method {
					case "system.ping":
						result = map[string]any{"pong": true, "node": "workerd_rpc@test", "otp_release": "29", "uptime_ms": 42}
					case "binding.invoke":
						result = map[string]any{"echoed": req.Params["args"], "method": req.Params["method"]}
					case "route.resolve":
						result = map[string]any{
							"found": true,
							"route": map[string]any{
								"worker":      req.Params["worker"],
								"namespace":   "default",
								"service_url": "http://127.0.0.1:9999",
								"ready":       true,
							},
						}
					default:
						resp, _ := json.Marshal(map[string]any{
							"id":    req.ID,
							"ok":    false,
							"error": map[string]any{"code": "unknown_method", "message": req.Method},
						})
						_ = writePacket4(c, resp)
						continue
					}
					resp, _ := json.Marshal(map[string]any{
						"id":     req.ID,
						"ok":     true,
						"result": result,
					})
					_ = writePacket4(c, resp)
				}
			}(conn)
		}
	}()

	client := New(ln.Addr().String(), "", "secret-tok")
	defer client.Close()

	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()

	ping, err := client.Ping(ctx)
	if err != nil {
		t.Fatalf("Ping failed: %v", err)
	}
	if !ping.Pong || ping.Node != "workerd_rpc@test" || ping.OTPRelease != "29" {
		t.Fatalf("unexpected ping result: %+v", ping)
	}

	route, found, err := client.RouteResolve(ctx, "hello")
	if err != nil || !found || route.ServiceURL != "http://127.0.0.1:9999" {
		t.Fatalf("unexpected route resolve: found=%v route=%+v err=%v", found, route, err)
	}

	inv, err := client.BindingInvoke(ctx, BindingInvokeRequest{
		Worker:      "hello",
		Namespace:   "default",
		BindingType: "custom_echo",
		BindingName: "ECHO",
		Method:      "echo",
		Args:        []any{"hi", 123},
	})
	if err != nil {
		t.Fatalf("BindingInvoke failed: %v", err)
	}
	m, ok := inv.(map[string]any)
	if !ok || m["method"] != "echo" {
		t.Fatalf("unexpected invoke result: %#v", inv)
	}

	// Verify RPCError is returned on bad auth token
	badClient := New(ln.Addr().String(), "", "wrong")
	defer badClient.Close()
	if _, err := badClient.Ping(ctx); err == nil {
		t.Fatalf("expected error with wrong token")
	}
}

func TestStreamTailSSE(t *testing.T) {
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Header.Get("X-Workerd-Operator-Token") != "tok-1" {
			http.Error(w, "unauthorized", http.StatusUnauthorized)
			return
		}
		if r.URL.Path != "/rpc/v1/tail/stream/demo-worker" {
			http.NotFound(w, r)
			return
		}
		w.Header().Set("Content-Type", "text/event-stream")
		flusher := w.(http.Flusher)
		_, _ = fmt.Fprint(w, ": keepalive\n\n")
		_, _ = fmt.Fprint(w, "event: tail\ndata: {\"outcome\":\"ok\",\"scriptName\":\"demo-worker\"}\n\n")
		flusher.Flush()
		<-r.Context().Done()
	}))
	defer srv.Close()

	client := New("", srv.URL, "tok-1")
	ctx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
	defer cancel()

	ch, err := client.StreamTail(ctx, "demo-worker")
	if err != nil {
		t.Fatalf("StreamTail failed: %v", err)
	}
	select {
	case ev := <-ch:
		var parsed map[string]any
		if err := json.Unmarshal(ev, &parsed); err != nil {
			t.Fatalf("unmarshal tail event: %v", err)
		}
		if parsed["outcome"] != "ok" || parsed["scriptName"] != "demo-worker" {
			t.Fatalf("unexpected event: %+v", parsed)
		}
	case <-ctx.Done():
		t.Fatalf("timed out waiting for tail event")
	}
}
