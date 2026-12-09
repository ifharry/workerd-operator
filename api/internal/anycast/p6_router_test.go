package anycast_test

import (
	"bytes"
	"context"
	"encoding/json"
	"io"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/ifharry/workerd-operator/api/internal/anycast"
	"github.com/ifharry/workerd-operator/api/internal/config"
	"github.com/ifharry/workerd-operator/api/internal/grpcweb"
	"github.com/ifharry/workerd-operator/api/internal/model"
	"github.com/ifharry/workerd-operator/api/internal/server"
	"github.com/ifharry/workerd-operator/api/internal/store"
)

func TestAnycastCustomDomainsRoutesAndGRPCControlPlane(t *testing.T) {
	eastAPI := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/api/v1/health":
			_, _ = io.WriteString(w, `{"status":"ok"}`)
		case "/api/v1/routes/table":
			_ = json.NewEncoder(w).Encode(map[string]any{
				"domains": []model.CustomDomain{
					{ID: "dom-1", WorkerName: "shop-worker", Hostname: "shop.acme.example.com", Status: "active"},
				},
				"routes": []model.CustomRoute{
					{ID: "rt-1", WorkerName: "api-worker", Pattern: "*.acme.example.com/api/*", Priority: 50},
				},
			})
		default:
			w.Header().Set("X-Origin-POP", "east-api")
			_, _ = io.WriteString(w, "east-api:"+r.URL.Path)
		}
	}))
	defer eastAPI.Close()

	eastWorkerd := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("X-Origin-Worker", r.Header.Get("X-Workerd-Worker"))
		_, _ = io.WriteString(w, "east-workerd:"+r.Header.Get("X-Workerd-Worker")+":"+r.URL.Path)
	}))
	defer eastWorkerd.Close()

	westAPI := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path == "/api/v1/health" {
			_, _ = io.WriteString(w, `{"status":"ok"}`)
			return
		}
		w.Header().Set("X-Origin-POP", "west-api")
		_, _ = io.WriteString(w, "west-api:"+r.URL.Path)
	}))
	defer westAPI.Close()

	westWorkerd := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("X-Origin-Worker", r.Header.Get("X-Workerd-Worker"))
		_, _ = io.WriteString(w, "west-workerd:"+r.Header.Get("X-Workerd-Worker")+":"+r.URL.Path)
	}))
	defer westWorkerd.Close()

	rt, err := anycast.NewRouter(anycast.Config{
		VIPs:   []string{"198.51.100.10"},
		Domain: "edge.workerd.local",
		POPs: []anycast.POPConfig{
			{POPID: "pop-us-east", Region: "us-east-1", Coast: "east", Role: "primary_ingress", APIURL: eastAPI.URL, WorkerdURL: eastWorkerd.URL},
			{POPID: "pop-us-west", Region: "us-west-2", Coast: "west", Role: "edge", APIURL: westAPI.URL, WorkerdURL: westWorkerd.URL},
		},
	})
	if err != nil {
		t.Fatalf("NewRouter: %v", err)
	}

	// CheckAll pulls health + live custom domain/route table from Primary Ingress (/api/v1/routes/table)!
	rt.CheckAll(context.Background())

	// 1. Custom Domain from West Coast -> routes to pop-us-west workerd!
	req := httptest.NewRequest(http.MethodGet, "http://shop.acme.example.com/checkout", nil)
	req.Header.Set("X-Client-Region", "us-west-2")
	rec := httptest.NewRecorder()
	rt.ServeHTTP(rec, req)
	if rec.Code != http.StatusOK || rec.Body.String() != "west-workerd:shop-worker:/checkout" {
		t.Fatalf("expected west-workerd for custom domain, got code=%d body=%q", rec.Code, rec.Body.String())
	}
	if rec.Header().Get("X-Served-By-POP") != "pop-us-west" {
		t.Fatalf("expected pop-us-west, got %q", rec.Header().Get("X-Served-By-POP"))
	}
	if rec.Header().Get("X-Workerd-Route-Match") != "custom-domain:shop.acme.example.com" {
		t.Fatalf("unexpected X-Workerd-Route-Match: %q", rec.Header().Get("X-Workerd-Route-Match"))
	}

	// 2. Wildcard Custom Route from East Coast -> routes to pop-us-east workerd!
	req = httptest.NewRequest(http.MethodGet, "http://portal.acme.example.com/api/v1/users", nil)
	req.Header.Set("X-Client-Region", "us-east-1")
	rec = httptest.NewRecorder()
	rt.ServeHTTP(rec, req)
	if rec.Code != http.StatusOK || rec.Body.String() != "east-workerd:api-worker:/api/v1/users" {
		t.Fatalf("expected east-workerd for wildcard route, got code=%d body=%q", rec.Code, rec.Body.String())
	}
	if rec.Header().Get("X-Workerd-Route-Match") != "route:*.acme.example.com/api/*" {
		t.Fatalf("unexpected route match header: %q", rec.Header().Get("X-Workerd-Route-Match"))
	}

	// 3. gRPC-Web /grpc/* ALWAYS routes to East Coast Primary Ingress (even with X-Client-Region: us-west-2)!
	req = httptest.NewRequest(http.MethodPost, "http://edge.workerd.local/grpc/workerd.v1.WorkerService/ListWorkers", strings.NewReader("{}"))
	req.Header.Set("Content-Type", "application/json")
	req.Header.Set("X-Client-Region", "us-west-2")
	rec = httptest.NewRecorder()
	rt.ServeHTTP(rec, req)
	if rec.Code != http.StatusOK || rec.Header().Get("X-Served-By-POP") != "pop-us-east" {
		t.Fatalf("expected /grpc/* on East Main Ingress, got code=%d pop=%q body=%q", rec.Code, rec.Header().Get("X-Served-By-POP"), rec.Body.String())
	}

	// 4. Primary Ingress goes down -> /grpc/* automatically fails over to West Coast!
	eastAPI.Close()
	rt.CheckAll(context.Background())

	req = httptest.NewRequest(http.MethodPost, "http://edge.workerd.local/grpc/workerd.v1.WorkerService/ListWorkers", strings.NewReader("{}"))
	req.Header.Set("Content-Type", "application/json")
	rec = httptest.NewRecorder()
	rt.ServeHTTP(rec, req)
	if rec.Code != http.StatusOK || rec.Header().Get("X-Served-By-POP") != "pop-us-west" || rec.Header().Get("X-Anycast-Failover") != "true" {
		t.Fatalf("expected /grpc/* failover to pop-us-west, got code=%d pop=%q failover=%q",
			rec.Code, rec.Header().Get("X-Served-By-POP"), rec.Header().Get("X-Anycast-Failover"))
	}
}

func TestAnycastRoutesThroughGatewayIsolateLimiterAndRecordsMetrics(t *testing.T) {
	// Mock workerd backend holding 6 concurrent requests behind a barrier so IsolateLimiter scales 1 -> 3!
	releaseCh := make(chan struct{})
	var arrived atomic.Int32
	allSix := make(chan struct{})
	workerdEast := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path == "/bindings/burst" {
			if arrived.Add(1) == 6 {
				close(allSix)
			}
			<-releaseCh
		}
		_, _ = io.WriteString(w, "workerd-east:"+r.URL.Path)
	}))
	defer workerdEast.Close()

	// Real workerd-api server configured with DefaultWorkerdURL (like Docker Compose api-east!)
	apiCfg := config.Config{
		Port:              8787,
		APIToken:          "dev-token",
		AccountID:         "default",
		PublicDomain:      "edge.workerd.local",
		BackendMode:       "memory",
		WorkersNamespace:  "default",
		POPID:             "pop-us-east",
		POPRegion:         "us-east-1",
		POPCoast:          "east",
		POPRole:           "primary_ingress",
		AuthMode:          "optional",
		DefaultWorkerdURL: workerdEast.URL,
	}
	mem := store.NewMemoryStore(apiCfg, nil)
	_, _, _, err := mem.PutWorkerScript(context.Background(), store.UploadRequest{
		Name:       "all-bindings-showcase",
		MainModule: "index.js",
		Modules:    []model.Module{{Name: "index.js", Type: "esm", Content: []byte("export default {}")}},
	})
	if err != nil {
		t.Fatalf("seed worker: %v", err)
	}
	apiSrv := httptest.NewServer(server.New(apiCfg, mem, nil))
	defer apiSrv.Close()

	rt, err := anycast.NewRouter(anycast.Config{
		VIPs:   []string{"198.51.100.10"},
		Domain: "edge.workerd.local",
		POPs: []anycast.POPConfig{
			{
				POPID:      "pop-us-east",
				Region:     "us-east-1",
				Coast:      "east",
				Role:       "primary_ingress",
				APIURL:     apiSrv.URL,
				WorkerdURL: workerdEast.URL,
			},
		},
	})
	if err != nil {
		t.Fatalf("NewRouter: %v", err)
	}
	// CheckAll discovers `"gateway": true` on apiSrv's /api/v1/health!
	rt.CheckAll(context.Background())

	anycastSrv := httptest.NewServer(rt)
	defer anycastSrv.Close()

	grpcCall := func(method string, body map[string]any) map[string]any {
		raw, _ := json.Marshal(body)
		req, _ := http.NewRequest(http.MethodPost, anycastSrv.URL+"/grpc/workerd.v1."+method, bytes.NewReader(grpcweb.EncodeDataFrame(raw)))
		req.Header.Set("Content-Type", "application/grpc-web+json")
		resp, err := http.DefaultClient.Do(req)
		if err != nil {
			t.Fatalf("grpc %s: %v", method, err)
		}
		defer resp.Body.Close()
		respBytes, _ := io.ReadAll(resp.Body)
		frames, err := grpcweb.DecodeFrames(respBytes)
		if err != nil || len(frames) < 2 {
			t.Fatalf("decode %s frames: err=%v len=%d", method, err, len(frames))
		}
		if tr := grpcweb.ParseTrailers(frames[1].Payload); tr["grpc-status"] != "0" {
			t.Fatalf("grpc %s non-zero status: %v", method, tr)
		}
		var out map[string]any
		_ = json.Unmarshal(frames[0].Payload, &out)
		return out
	}

	// 1. Add Custom Domain + set maxRequestsPerIsolate=2 via gRPC-Web (WITHOUT waiting for CheckAll!)
	grpcCall("TriggerService/AddCustomDomain", map[string]any{
		"workerName": "all-bindings-showcase",
		"hostname":   "app.acme.edge.local",
	})
	grpcCall("WorkerService/UpdateWorkerScaling", map[string]any{
		"name": "all-bindings-showcase",
		"scaling": map[string]any{
			"minIsolates":              1,
			"maxIsolates":              6,
			"maxRequestsPerIsolate":    2,
			"scaleUpThresholdPct":      75,
			"scaleDownCooldownSeconds": 30,
		},
	})

	// 2. Immediately fire 6 concurrent HTTP requests through Anycast with Host: app.acme.edge.local!
	var wg sync.WaitGroup
	var gotSlotHeader atomic.Bool
	for i := 0; i < 6; i++ {
		wg.Add(1)
		go func() {
			defer wg.Done()
			req, _ := http.NewRequest(http.MethodGet, anycastSrv.URL+"/bindings/burst", nil)
			req.Host = "app.acme.edge.local"
			resp, err := http.DefaultClient.Do(req)
			if err != nil {
				t.Errorf("burst req: %v", err)
				return
			}
			body, _ := io.ReadAll(resp.Body)
			resp.Body.Close()
			if resp.StatusCode != http.StatusOK || string(body) != "workerd-east:/bindings/burst" {
				t.Errorf("unexpected response: status=%d body=%q", resp.StatusCode, string(body))
			}
			if resp.Header.Get("X-Workerd-Isolate-Slot") != "" &&
				resp.Header.Get("X-Workerd-Active-Isolates") != "" &&
				resp.Header.Get("X-Workerd-Route-Match") == "custom-domain:app.acme.edge.local" {
				gotSlotHeader.Store(true)
			}
		}()
	}

	select {
	case <-allSix:
	case <-time.After(3 * time.Second):
		t.Fatalf("timed out waiting for 6 concurrent requests (arrived=%d)", arrived.Load())
	}
	time.Sleep(5 * time.Millisecond)
	close(releaseCh)
	wg.Wait()

	if !gotSlotHeader.Load() {
		t.Fatalf("expected X-Workerd-Isolate-Slot, X-Workerd-Active-Isolates, and X-Workerd-Route-Match headers on Anycast response")
	}

	// 3. Verify live WorkerService/GetWorkerMetrics shows 6 requests, activeIsolates=3, scaleEvents, and latency > 0!
	metrics := grpcCall("WorkerService/GetWorkerMetrics", map[string]any{"name": "all-bindings-showcase"})
	if metrics["requests"].(float64) != 6 {
		t.Fatalf("expected requests=6 in GetWorkerMetrics, got %+v", metrics)
	}
	if metrics["activeIsolates"].(float64) != 3 {
		t.Fatalf("expected activeIsolates=3 (scaled 1->3 under 6 reqs @ maxReq=2), got %+v", metrics)
	}
	if metrics["p50Ms"].(float64) <= 0 {
		t.Fatalf("expected positive p50Ms latency, got %+v", metrics)
	}
	if events, _ := metrics["scaleEvents"].([]any); len(events) == 0 {
		t.Fatalf("expected recorded scaleEvents, got %+v", metrics)
	}

	// 4. Verify alias host `showcase.edge.workerd.local` also works via DEFAULT_WORKERD_URL fallback!
	req, _ := http.NewRequest(http.MethodGet, anycastSrv.URL+"/bindings/all", nil)
	req.Host = "showcase.edge.workerd.local"
	resp, err := http.DefaultClient.Do(req)
	if err != nil {
		t.Fatalf("showcase alias req: %v", err)
	}
	b, _ := io.ReadAll(resp.Body)
	resp.Body.Close()
	if resp.StatusCode != http.StatusOK || string(b) != "workerd-east:/bindings/all" {
		t.Fatalf("expected showcase.edge.workerd.local HTTP 200 via DefaultWorkerdURL, got %d %q", resp.StatusCode, string(b))
	}
}
