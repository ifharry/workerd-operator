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
