package anycast_test

import (
	"context"
	"encoding/json"
	"io"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"

	"github.com/ifharry/workerd-operator/api/internal/anycast"
	"github.com/ifharry/workerd-operator/api/internal/model"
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
