package anycast_test

import (
	"context"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"testing"
	"time"

	"github.com/ifharry/workerd-operator/api/internal/anycast"
)

func TestParsePOPsSpec(t *testing.T) {
	compact := "pop-us-east|us-east-1|east|primary_ingress|http://api-east:8787|http://workerd-east:8080|10.10.0.0/16,pop-us-west|us-west-2|west|edge|http://api-west:8787|http://workerd-west:8080|10.20.0.0/16"
	pops, err := anycast.ParsePOPsSpec(compact)
	if err != nil {
		t.Fatalf("ParsePOPsSpec compact: %v", err)
	}
	if len(pops) != 2 {
		t.Fatalf("expected 2 POPs, got %d", len(pops))
	}
	if pops[0].POPID != "pop-us-east" || pops[0].Role != "primary_ingress" || pops[0].WorkerdURL != "http://workerd-east:8080" || len(pops[0].CIDRs) != 1 {
		t.Fatalf("unexpected east POP: %+v", pops[0])
	}
	if pops[1].POPID != "pop-us-west" || pops[1].Coast != "west" || pops[1].Name != "US West (Oregon)" {
		t.Fatalf("unexpected west POP: %+v", pops[1])
	}

	jsonSpec := `[{"pop_id":"pop-eu","region":"eu-west-1","role":"edge","api_url":"http://api-eu:8787"}]`
	pops2, err := anycast.ParsePOPsSpec(jsonSpec)
	if err != nil || len(pops2) != 1 || pops2[0].POPID != "pop-eu" || pops2[0].Name != "EU West (London)" {
		t.Fatalf("ParsePOPsSpec JSON failed: %v, %+v", err, pops2)
	}

	if _, err := anycast.ParsePOPsSpec("bad-entry-too-short"); err == nil {
		t.Fatal("expected error for malformed compact spec")
	}
}

func makeMockPOPBackends(t *testing.T, popID string) (apiSrv, workerdSrv *httptest.Server) {
	t.Helper()
	apiSrv = httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		if r.URL.Path == "/api/v1/health" {
			_ = json.NewEncoder(w).Encode(map[string]any{"status": "ok", "pop_id": popID})
			return
		}
		_ = json.NewEncoder(w).Encode(map[string]any{
			"plane":  "control",
			"pop_id": popID,
			"path":   r.URL.Path,
		})
	}))

	workerdSrv = httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		_ = json.NewEncoder(w).Encode(map[string]any{
			"plane":  "data",
			"pop_id": popID,
			"worker": r.Header.Get("X-Workerd-Worker"),
			"path":   r.URL.Path,
		})
	}))

	t.Cleanup(func() {
		apiSrv.Close()
		workerdSrv.Close()
	})
	return apiSrv, workerdSrv
}

func TestAnycastEastMainIngressGeoRoutingAndFailover(t *testing.T) {
	eastAPI, eastWorkerd := makeMockPOPBackends(t, "pop-us-east")
	westAPI, westWorkerd := makeMockPOPBackends(t, "pop-us-west")

	rt, err := anycast.NewRouter(anycast.Config{
		VIPs:           []string{"198.51.100.10", "203.0.113.10"},
		Domain:         "edge.workerd.local",
		HealthInterval: 10 * time.Second,
		HealthTimeout:  500 * time.Millisecond,
		POPs: []anycast.POPConfig{
			{
				POPID:      "pop-us-east",
				Name:       "US East (Virginia)",
				Region:     "us-east-1",
				Coast:      "east",
				Role:       "primary_ingress",
				APIURL:     eastAPI.URL,
				WorkerdURL: eastWorkerd.URL,
				CIDRs:      []string{"10.10.0.0/16"},
			},
			{
				POPID:      "pop-us-west",
				Name:       "US West (Oregon)",
				Region:     "us-west-2",
				Coast:      "west",
				Role:       "edge",
				APIURL:     westAPI.URL,
				WorkerdURL: westWorkerd.URL,
				CIDRs:      []string{"10.20.0.0/16"},
			},
		},
	})
	if err != nil {
		t.Fatalf("NewRouter: %v", err)
	}
	rt.CheckAll(context.Background())

	routerSrv := httptest.NewServer(rt)
	defer routerSrv.Close()

	doReq := func(host, path string, headers map[string]string) (*http.Response, map[string]any) {
		req, err := http.NewRequest(http.MethodGet, routerSrv.URL+path, nil)
		if err != nil {
			t.Fatalf("new req: %v", err)
		}
		if host != "" {
			req.Host = host
		}
		for k, v := range headers {
			req.Header.Set(k, v)
		}
		resp, err := http.DefaultClient.Do(req)
		if err != nil {
			t.Fatalf("do req %s%s: %v", host, path, err)
		}
		var body map[string]any
		_ = json.NewDecoder(resp.Body).Decode(&body)
		resp.Body.Close()
		return resp, body
	}

	// 1. Control Plane & Web UI ALWAYS route to East Coast Main Ingress (primary_ingress).
	for _, cpPath := range []string{"/api/v1/cluster", "/client/v4/user", "/oauth2/auth", "/auth/oidc/login", "/"} {
		resp, body := doReq("edge.workerd.local", cpPath, map[string]string{"X-Client-Region": "us-west-2"})
		if resp.StatusCode != http.StatusOK {
			t.Fatalf("control plane %s status %d", cpPath, resp.StatusCode)
		}
		if body["pop_id"] != "pop-us-east" || body["plane"] != "control" {
			t.Fatalf("control plane %s should hit pop-us-east, got %+v", cpPath, body)
		}
		if resp.Header.Get("X-Anycast-IP") != "198.51.100.10" ||
			resp.Header.Get("X-Served-By-POP") != "pop-us-east" ||
			resp.Header.Get("X-POP-Region") != "us-east-1" ||
			resp.Header.Get("X-Ingress-Role") != "primary_ingress" ||
			resp.Header.Get("X-Anycast-Failover") != "false" ||
			resp.Header.Get("X-Edge-RTT-Ms") == "" {
			t.Fatalf("missing/invalid Anycast headers on %s: %+v", cpPath, resp.Header)
		}
	}

	// 2. Single-domain Worker Data Plane: demo.edge.workerd.local geo-routes East vs West!
	resp, body := doReq("demo.edge.workerd.local", "/hello", map[string]string{"X-Client-Region": "us-east-1"})
	if resp.StatusCode != 200 || body["pop_id"] != "pop-us-east" || body["worker"] != "demo" || body["path"] != "/hello" {
		t.Fatalf("East geo-route mismatch: status=%d body=%+v", resp.StatusCode, body)
	}
	if resp.Header.Get("X-Served-By-POP") != "pop-us-east" || resp.Header.Get("X-Anycast-Failover") != "false" {
		t.Fatalf("unexpected East headers: %+v", resp.Header)
	}

	resp, body = doReq("demo.edge.workerd.local", "/hello", map[string]string{"X-Client-Region": "us-west-2"})
	if resp.StatusCode != 200 || body["pop_id"] != "pop-us-west" || body["worker"] != "demo" || body["path"] != "/hello" {
		t.Fatalf("West geo-route mismatch: status=%d body=%+v", resp.StatusCode, body)
	}
	if resp.Header.Get("X-Served-By-POP") != "pop-us-west" || resp.Header.Get("X-POP-Region") != "us-west-2" || resp.Header.Get("X-Ingress-Role") != "edge" || resp.Header.Get("X-Anycast-Failover") != "false" {
		t.Fatalf("unexpected West headers: %+v", resp.Header)
	}

	// 3. Explicit overrides (X-Anycast-POP and ?pop=) and Client IP CIDR affinity.
	resp, body = doReq("demo.edge.workerd.local", "/check", map[string]string{"X-Anycast-POP": "pop-us-west"})
	if body["pop_id"] != "pop-us-west" {
		t.Fatalf("X-Anycast-POP override failed: %+v", body)
	}
	resp, body = doReq("demo.edge.workerd.local", "/check?pop=pop-us-east", map[string]string{"X-Client-Region": "us-west-2"})
	if body["pop_id"] != "pop-us-east" {
		t.Fatalf("?pop= override failed: %+v", body)
	}
	resp, body = doReq("demo.edge.workerd.local", "/cidr", map[string]string{"X-Forwarded-For": "10.20.42.9"})
	if body["pop_id"] != "pop-us-west" {
		t.Fatalf("CIDR affinity failed: %+v", body)
	}

	// 4. Path-based Worker Data Plane (/w/showcase/bindings/all) strips /w/showcase when hitting workerd.
	resp, body = doReq("edge.workerd.local", "/w/showcase/bindings/all", map[string]string{"X-Client-Coast": "west"})
	if resp.StatusCode != 200 || body["pop_id"] != "pop-us-west" || body["worker"] != "showcase" || body["path"] != "/bindings/all" {
		t.Fatalf("path-based /w/ routing failed: %+v", body)
	}

	// 5. /anycast/status & /anycast/healthz report live counts & healthy POPs.
	resp, stBody := doReq("", "/anycast/status", nil)
	if resp.StatusCode != 200 || stBody["healthy_pops"].(float64) != 2 || stBody["total_pops"].(float64) != 2 {
		t.Fatalf("unexpected /anycast/status: %+v", stBody)
	}
	resp, hzBody := doReq("", "/anycast/healthz", nil)
	if resp.StatusCode != 200 || hzBody["ok"] != true {
		t.Fatalf("unexpected /anycast/healthz: %+v", hzBody)
	}

	// 6. Automatic East -> West Failover when East Coast goes down!
	eastAPI.Close()
	eastWorkerd.Close()
	rt.CheckAll(context.Background())

	// Control plane fails over from East Main Ingress to West Coast POP!
	resp, body = doReq("edge.workerd.local", "/api/v1/cluster", nil)
	if resp.StatusCode != 200 || body["pop_id"] != "pop-us-west" {
		t.Fatalf("expected East->West control-plane failover, got status=%d body=%+v", resp.StatusCode, body)
	}
	if resp.Header.Get("X-Served-By-POP") != "pop-us-west" || resp.Header.Get("X-Anycast-Failover") != "true" {
		t.Fatalf("expected X-Anycast-Failover=true on East->West failover, got %+v", resp.Header)
	}

	// Worker data plane requesting East Coast also fails over automatically to West Coast!
	resp, body = doReq("demo.edge.workerd.local", "/failover-test", map[string]string{"X-Client-Region": "us-east-1"})
	if resp.StatusCode != 200 || body["pop_id"] != "pop-us-west" || resp.Header.Get("X-Anycast-Failover") != "true" {
		t.Fatalf("expected East->West data-plane failover, got status=%d headers=%+v body=%+v", resp.StatusCode, resp.Header, body)
	}

	// 7. All POPs down returns 503 Service Unavailable with Anycast headers.
	westAPI.Close()
	westWorkerd.Close()
	rt.CheckAll(context.Background())

	resp, _ = doReq("demo.edge.workerd.local", "/down", nil)
	if resp.StatusCode != http.StatusServiceUnavailable || resp.Header.Get("X-Anycast-Failover") != "true" {
		t.Fatalf("expected 503 when all POPs are down, got %d (%+v)", resp.StatusCode, resp.Header)
	}
}

func TestAnycastWestToEastFailover(t *testing.T) {
	eastAPI, eastWorkerd := makeMockPOPBackends(t, "pop-us-east")
	westAPI, westWorkerd := makeMockPOPBackends(t, "pop-us-west")

	rt, err := anycast.NewRouter(anycast.Config{
		VIPs:          []string{"198.51.100.10"},
		Domain:        "edge.workerd.local",
		HealthTimeout: 500 * time.Millisecond,
		POPs: []anycast.POPConfig{
			{POPID: "pop-us-east", Region: "us-east-1", Coast: "east", Role: "primary_ingress", APIURL: eastAPI.URL, WorkerdURL: eastWorkerd.URL},
			{POPID: "pop-us-west", Region: "us-west-2", Coast: "west", Role: "edge", APIURL: westAPI.URL, WorkerdURL: westWorkerd.URL},
		},
	})
	if err != nil {
		t.Fatalf("NewRouter: %v", err)
	}
	rt.CheckAll(context.Background())

	routerSrv := httptest.NewServer(rt)
	defer routerSrv.Close()

	// Shut down West workerd WITHOUT running CheckAll first -> verifies instant on-the-fly transport failover!
	westWorkerd.Close()

	req, _ := http.NewRequest(http.MethodGet, routerSrv.URL+"/instant-failover", nil)
	req.Host = "demo.edge.workerd.local"
	req.Header.Set("X-Client-Region", "us-west-2")
	resp, err := http.DefaultClient.Do(req)
	if err != nil {
		t.Fatalf("request failed: %v", err)
	}
	var body map[string]any
	_ = json.NewDecoder(resp.Body).Decode(&body)
	resp.Body.Close()

	if resp.StatusCode != http.StatusOK || body["pop_id"] != "pop-us-east" {
		t.Fatalf("expected instant West->East failover, got status=%d body=%+v", resp.StatusCode, body)
	}
	if resp.Header.Get("X-Served-By-POP") != "pop-us-east" || resp.Header.Get("X-Anycast-Failover") != "true" {
		t.Fatalf("expected X-Served-By-POP=pop-us-east & X-Anycast-Failover=true, got %+v", resp.Header)
	}
}
