package gateway_test

import (
	"context"
	"encoding/binary"
	"encoding/json"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/ifharry/workerd-operator/api/internal/config"
	"github.com/ifharry/workerd-operator/api/internal/gateway"
	"github.com/ifharry/workerd-operator/api/internal/model"
	"github.com/ifharry/workerd-operator/api/internal/rpcclient"
	"github.com/ifharry/workerd-operator/api/internal/server"
	"github.com/ifharry/workerd-operator/api/internal/store"
)

func TestGatewayCustomDomainAndWildcardRoutePrecedence(t *testing.T) {
	cfg := config.Config{
		PublicDomain:     "edge.workerd.local",
		WorkersNamespace: "default",
		AccountID:        "default",
		AuthMode:         "optional",
	}
	mem := store.NewMemoryStore(cfg, nil)
	srv := server.New(cfg, mem, nil)

	mkUpstream := func(tag string) *httptest.Server {
		return httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			w.Header().Set("X-Backend", tag)
			w.Header().Set("X-Received-Path", r.URL.Path)
			w.Header().Set("X-Received-Match", r.Header.Get("X-Workerd-Route-Match"))
			_, _ = io.WriteString(w, tag+":"+r.URL.Path)
		}))
	}
	upDomain := mkUpstream("domain-worker")
	defer upDomain.Close()
	upPriority := mkUpstream("priority-worker")
	defer upPriority.Close()
	upWildcard := mkUpstream("wildcard-worker")
	defer upWildcard.Close()
	upSub := mkUpstream("sub-worker")
	defer upSub.Close()

	for name, url := range map[string]string{
		"domain-worker":   upDomain.URL,
		"priority-worker": upPriority.URL,
		"wildcard-worker": upWildcard.URL,
		"sub-worker":      upSub.URL,
	} {
		_, _, _, err := mem.PutWorkerScript(context.Background(), store.UploadRequest{
			Name:       name,
			MainModule: "index.js",
			Modules:    []model.Module{{Name: "index.js", Type: "esm", Content: []byte("export default {}")}},
		})
		if err != nil {
			t.Fatalf("put %s: %v", name, err)
		}
		mem.SetWorkerServiceURL(name, url)
	}

	// Register Custom Domain on api.acme.example.com
	if _, err := mem.AddCustomDomain(context.Background(), model.CustomDomain{
		WorkerName: "domain-worker",
		Hostname:   "api.acme.example.com",
	}); err != nil {
		t.Fatalf("AddCustomDomain: %v", err)
	}
	// Register overlapping wildcard routes:
	// - "*.acme.example.com/api/*" (priority 100) -> wildcard-worker
	// - "*.acme.example.com/api/v2/*" (priority 10) -> priority-worker
	// - "api.acme.example.com/*" (priority 1) -> wildcard-worker (MUST still lose to exact Custom Domain!)
	for _, rt := range []model.CustomRoute{
		{WorkerName: "wildcard-worker", Pattern: "*.acme.example.com/api/*", Priority: 100},
		{WorkerName: "priority-worker", Pattern: "*.acme.example.com/api/v2/*", Priority: 10},
		{WorkerName: "wildcard-worker", Pattern: "api.acme.example.com/*", Priority: 1},
	} {
		if _, err := mem.AddCustomRoute(context.Background(), rt); err != nil {
			t.Fatalf("AddCustomRoute %s: %v", rt.Pattern, err)
		}
	}

	// 1. Exact Custom Domain wins over even priority=1 route!
	req := httptest.NewRequest(http.MethodGet, "http://api.acme.example.com/v1/items", nil)
	rec := httptest.NewRecorder()
	srv.ServeHTTP(rec, req)
	if rec.Code != http.StatusOK || rec.Body.String() != "domain-worker:/v1/items" {
		t.Fatalf("expected custom domain match, got code=%d body=%q", rec.Code, rec.Body.String())
	}
	if got := rec.Header().Get("X-Workerd-Route-Match"); got != "custom-domain:api.acme.example.com" {
		t.Fatalf("unexpected X-Workerd-Route-Match: %q", got)
	}

	// 2. Higher-priority (lower number) wildcard route wins on shop.acme.example.com/api/v2/orders
	req = httptest.NewRequest(http.MethodGet, "http://shop.acme.example.com/api/v2/orders", nil)
	rec = httptest.NewRecorder()
	srv.ServeHTTP(rec, req)
	if rec.Code != http.StatusOK || rec.Body.String() != "priority-worker:/api/v2/orders" {
		t.Fatalf("expected priority route match, got code=%d body=%q", rec.Code, rec.Body.String())
	}
	if got := rec.Header().Get("X-Workerd-Route-Match"); got != "route:*.acme.example.com/api/v2/*" {
		t.Fatalf("unexpected X-Workerd-Route-Match: %q", got)
	}

	// 3. General wildcard route matches shop.acme.example.com/api/health
	req = httptest.NewRequest(http.MethodGet, "http://shop.acme.example.com/api/health", nil)
	rec = httptest.NewRecorder()
	srv.ServeHTTP(rec, req)
	if rec.Code != http.StatusOK || rec.Body.String() != "wildcard-worker:/api/health" {
		t.Fatalf("expected wildcard route match, got code=%d body=%q", rec.Code, rec.Body.String())
	}

	// 4. Subdomain match: sub-worker.edge.workerd.local
	req = httptest.NewRequest(http.MethodGet, "http://sub-worker.edge.workerd.local/hi", nil)
	rec = httptest.NewRecorder()
	srv.ServeHTTP(rec, req)
	if rec.Code != http.StatusOK || rec.Body.String() != "sub-worker:/hi" {
		t.Fatalf("expected subdomain match, got code=%d body=%q", rec.Code, rec.Body.String())
	}

	// 5. Path prefix match: /w/sub-worker/direct
	req = httptest.NewRequest(http.MethodGet, "http://localhost:8787/w/sub-worker/direct", nil)
	rec = httptest.NewRecorder()
	srv.ServeHTTP(rec, req)
	if rec.Code != http.StatusOK || rec.Body.String() != "sub-worker:/direct" {
		t.Fatalf("expected /w/ path match, got code=%d body=%q", rec.Code, rec.Body.String())
	}
}

// startMockScalingRPCServer launches a real Erlang-compatible {packet,4} TCP JSON-RPC server
// counting incoming `scaling.record_request` calls.
func startMockScalingRPCServer(t *testing.T) (string, *atomic.Int64, func()) {
	t.Helper()
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatalf("listen tcp: %v", err)
	}
	var count atomic.Int64
	go func() {
		for {
			conn, err := ln.Accept()
			if err != nil {
				return
			}
			go func(c net.Conn) {
				defer c.Close()
				for {
					var lenBuf [4]byte
					if _, err := io.ReadFull(c, lenBuf[:]); err != nil {
						return
					}
					n := binary.BigEndian.Uint32(lenBuf[:])
					payload := make([]byte, n)
					if _, err := io.ReadFull(c, payload); err != nil {
						return
					}
					var req struct {
						ID     string `json:"id"`
						Method string `json:"method"`
					}
					_ = json.Unmarshal(payload, &req)
					if req.Method == "scaling.record_request" {
						count.Add(1)
					}
					resp, _ := json.Marshal(map[string]any{
						"id":     req.ID,
						"ok":     true,
						"result": map[string]any{"recorded": true},
					})
					var outLen [4]byte
					binary.BigEndian.PutUint32(outLen[:], uint32(len(resp)))
					_, _ = c.Write(outLen[:])
					_, _ = c.Write(resp)
				}
			}(conn)
		}
	}()
	return ln.Addr().String(), &count, func() { _ = ln.Close() }
}

func TestIsolateConcurrencyScalingUnderLoad(t *testing.T) {
	rpcAddr, rpcRecordCount, stopRPC := startMockScalingRPCServer(t)
	defer stopRPC()

	rpc := rpcclient.New(rpcAddr, "", "")
	cfg := config.Config{
		WorkersNamespace: "default",
		AccountID:        "default",
		AuthMode:         "optional",
	}
	mem := store.NewMemoryStore(cfg, nil)
	gw := gateway.New(cfg, mem, rpc)

	// Virtual clock so we can test cooldown-gated scale-down deterministically!
	var clockMu sync.Mutex
	curTime := time.Date(2026, 12, 9, 22, 0, 0, 0, time.UTC)
	gw.Concurrency().SetClock(func() time.Time {
		clockMu.Lock()
		defer clockMu.Unlock()
		return curTime
	})

	// Barrier-controlled upstream holding 6 concurrent requests simultaneously!
	releaseCh := make(chan struct{})
	var arrived atomic.Int32
	allSixArrived := make(chan struct{})

	upstream := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if arrived.Add(1) == 6 {
			close(allSixArrived)
		}
		<-releaseCh
		w.WriteHeader(http.StatusOK)
		_, _ = io.WriteString(w, "ok")
	}))
	defer upstream.Close()

	scaling := model.IsolateScalingConfig{
		MinIsolates:              1,
		MaxIsolates:              5,
		MaxRequestsPerIsolate:    2,
		ScaleUpThresholdPct:      75,
		ScaleDownCooldownSeconds: 30,
	}
	_, _, _, err := mem.PutWorkerScript(context.Background(), store.UploadRequest{
		Name:       "scale-worker",
		MainModule: "index.js",
		Scaling:    &scaling,
		Modules:    []model.Module{{Name: "index.js", Type: "esm", Content: []byte("export default {}")}},
	})
	if err != nil {
		t.Fatalf("put worker: %v", err)
	}
	mem.SetWorkerServiceURL("scale-worker", upstream.URL)

	// Fire 6 concurrent HTTP requests through the Edge Gateway!
	// With maxRequestsPerIsolate=2, isolates MUST scale 1 -> 3!
	var wg sync.WaitGroup
	slotsSeen := make(map[string]int)
	var slotsMu sync.Mutex

	for i := 0; i < 6; i++ {
		wg.Add(1)
		go func() {
			defer wg.Done()
			req := httptest.NewRequest(http.MethodGet, "http://localhost:8787/w/scale-worker/work", nil)
			rec := httptest.NewRecorder()
			gw.ServePathRoute(rec, req)
			if rec.Code != http.StatusOK {
				t.Errorf("expected 200, got %d (%s)", rec.Code, rec.Body.String())
			}
			slotsMu.Lock()
			slotsSeen[rec.Header().Get("X-Workerd-Isolate-Slot")]++
			slotsMu.Unlock()
		}()
	}

	select {
	case <-allSixArrived:
	case <-time.After(3 * time.Second):
		t.Fatalf("timed out waiting for 6 concurrent requests (arrived=%d)", arrived.Load())
	}

	// Inspect live peak concurrency metrics while all 6 requests are in flight!
	peak := gw.Concurrency().Metrics("scale-worker", scaling)
	if peak.InFlightRequests != 6 {
		t.Fatalf("expected peak inFlight=6, got %d", peak.InFlightRequests)
	}
	if peak.ActiveIsolates != 3 || peak.DesiredIsolates != 3 {
		t.Fatalf("expected scaling 1 -> 3 isolates under 6 concurrent requests (maxReqPerIsolate=2), got active=%d desired=%d events=%+v",
			peak.ActiveIsolates, peak.DesiredIsolates, peak.ScaleEvents)
	}
	if len(peak.ScaleEvents) == 0 {
		t.Fatalf("expected scale events to be logged")
	}

	// Advance virtual clock 10ms so latency ring records positive ms, then release all 6!
	clockMu.Lock()
	curTime = curTime.Add(12 * time.Millisecond)
	clockMu.Unlock()
	close(releaseCh)
	wg.Wait()

	// Verify all 3 isolate slots received exactly 2 requests each (least-loaded distribution!)
	if len(slotsSeen) != 3 {
		t.Fatalf("expected 3 isolate slots used, got %v", slotsSeen)
	}
	for slot, cnt := range slotsSeen {
		if cnt != 2 {
			t.Fatalf("expected slot %s to receive 2 requests, got %d (all=%v)", slot, cnt, slotsSeen)
		}
	}

	// Verify metrics after completion: 6 requests, 0 errors, latency percentiles populated,
	// still at 3 isolates because cooldown (30s) has not elapsed!
	after := gw.Concurrency().Metrics("scale-worker", scaling)
	if after.Requests != 6 || after.Errors != 0 || after.InFlightRequests != 0 {
		t.Fatalf("unexpected post-load metrics: %+v", after)
	}
	if after.P50Ms <= 0 || after.P95Ms <= 0 || after.P99Ms <= 0 {
		t.Fatalf("expected positive p50/p95/p99 latencies, got p50=%v p95=%v p99=%v", after.P50Ms, after.P95Ms, after.P99Ms)
	}
	if after.ActiveIsolates != 3 {
		t.Fatalf("expected cooldown to keep 3 isolates, got %d", after.ActiveIsolates)
	}

	// Advance clock past 30s cooldown -> scale down 3 -> 1!
	clockMu.Lock()
	curTime = curTime.Add(35 * time.Second)
	clockMu.Unlock()
	gw.Concurrency().EvaluateScaleDown("scale-worker")
	cooled := gw.Concurrency().Metrics("scale-worker", scaling)
	if cooled.ActiveIsolates != 1 {
		t.Fatalf("expected scale-down to 1 after cooldown, got %d", cooled.ActiveIsolates)
	}

	// Wait briefly for async Erlang RPC scaling.record_request notifications
	deadline := time.Now().Add(2 * time.Second)
	for rpcRecordCount.Load() < 6 && time.Now().Before(deadline) {
		time.Sleep(10 * time.Millisecond)
	}
	if rpcRecordCount.Load() < 6 {
		t.Fatalf("expected >= 6 Erlang RPC scaling.record_request calls, got %d", rpcRecordCount.Load())
	}
}

func TestIsolateConcurrencyBackpressureQueueing(t *testing.T) {
	limiter := gateway.NewIsolateLimiter(nil)
	policy := model.IsolateScalingConfig{
		MinIsolates:              1,
		MaxIsolates:              2,
		MaxRequestsPerIsolate:    1, // Max total capacity = 2 concurrent requests!
		ScaleUpThresholdPct:      100,
		ScaleDownCooldownSeconds: 60,
	}

	// Acquire 2 slots -> saturates maxIsolates=2!
	l1, err := limiter.Acquire(context.Background(), "cap-worker", policy)
	if err != nil {
		t.Fatalf("l1: %v", err)
	}
	l2, err := limiter.Acquire(context.Background(), "cap-worker", policy)
	if err != nil {
		t.Fatalf("l2: %v", err)
	}

	// 3rd request with short timeout hits backpressure saturation!
	shortCtx, cancel := context.WithTimeout(context.Background(), 40*time.Millisecond)
	defer cancel()
	if _, err := limiter.Acquire(shortCtx, "cap-worker", policy); err == nil {
		t.Fatalf("expected saturation error when 3rd request times out")
	}

	// 4th request queues until l1 releases, then acquires cleanly!
	done := make(chan *gateway.SlotLease, 1)
	go func() {
		lease, err := limiter.Acquire(context.Background(), "cap-worker", policy)
		if err == nil {
			done <- lease
		}
	}()
	time.Sleep(20 * time.Millisecond)
	l1.Release(200)

	select {
	case l4 := <-done:
		l4.Release(200)
	case <-time.After(1 * time.Second):
		t.Fatalf("queued request did not acquire freed slot after release")
	}
	l2.Release(200)
}
