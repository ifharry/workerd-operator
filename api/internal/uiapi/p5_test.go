package uiapi_test

import (
	"bytes"
	"context"
	"encoding/binary"
	"encoding/json"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"

	"github.com/ifharry/workerd-operator/api/internal/anycast"
	"github.com/ifharry/workerd-operator/api/internal/auth"
	"github.com/ifharry/workerd-operator/api/internal/config"
	"github.com/ifharry/workerd-operator/api/internal/rpcclient"
	"github.com/ifharry/workerd-operator/api/internal/server"
	"github.com/ifharry/workerd-operator/api/internal/store"
)

func TestBrandingAPIAuthAndValidation(t *testing.T) {
	cfg := config.Config{
		Port:              8787,
		APIToken:          "admin-static-token",
		AccountID:         "default",
		PublicBaseURL:     "http://localhost:8787",
		BackendMode:       "memory",
		POPID:             "pop-us-east",
		POPRegion:         "us-east-1",
		AuthMode:          "required",
		AuthAdminUser:     "admin",
		AuthAdminEmail:    "admin@acme.dev",
		AuthAdminPassword: "secret-password",
		AuthSessionSecret: "0123456789abcdef0123456789abcdef",
		BrandName:         "Acme Edge Cloud",
		BrandTagline:      "Global Workers Infrastructure",
		BrandLogoURL:      "https://acme.dev/logo.svg",
		BrandLogoDarkURL:  "https://acme.dev/logo-dark.svg",
		BrandFaviconURL:   "https://acme.dev/favicon.ico",
		BrandDomain:       "edge.acme.dev",
		BrandAccentColor:  "#0066FF",
		BrandSupportURL:   "https://support.acme.dev",
	}

	authMgr := auth.NewManager(cfg)
	devUser, err := authMgr.CreateLocalUser("dev1", "dev1@acme.dev", "Dev One", "devpass", auth.RoleDeveloper)
	if err != nil {
		t.Fatalf("create dev user: %v", err)
	}
	_, devPAT, err := authMgr.CreatePersonalToken(*devUser, "dev-pat", 1)
	if err != nil {
		t.Fatalf("create dev pat: %v", err)
	}
	viewerUser, err := authMgr.CreateLocalUser("view1", "view1@acme.dev", "Viewer One", "viewpass", auth.RoleViewer)
	if err != nil {
		t.Fatalf("create viewer user: %v", err)
	}
	_, viewerPAT, err := authMgr.CreatePersonalToken(*viewerUser, "viewer-pat", 1)
	if err != nil {
		t.Fatalf("create viewer pat: %v", err)
	}

	st := store.NewMemoryStore(cfg, nil)
	ts := httptest.NewServer(server.NewWithAuth(cfg, st, nil, authMgr))
	defer ts.Close()

	// 1. Public GET /api/v1/branding succeeds WITHOUT auth even when AUTH_MODE=required.
	resp, err := http.Get(ts.URL + "/api/v1/branding")
	if err != nil {
		t.Fatalf("GET /api/v1/branding: %v", err)
	}
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("expected 200 for public GET /api/v1/branding, got %d", resp.StatusCode)
	}
	var b map[string]any
	_ = json.NewDecoder(resp.Body).Decode(&b)
	resp.Body.Close()
	if b["company_name"] != "Acme Edge Cloud" || b["accent_color"] != "#0066FF" || b["primary_domain"] != "edge.acme.dev" {
		t.Fatalf("unexpected seeded branding: %+v", b)
	}

	doPut := func(token, payload string) *http.Response {
		req, _ := http.NewRequest(http.MethodPut, ts.URL+"/api/v1/branding", bytes.NewBufferString(payload))
		req.Header.Set("Content-Type", "application/json")
		if token != "" {
			req.Header.Set("Authorization", "Bearer "+token)
		}
		r, err := http.DefaultClient.Do(req)
		if err != nil {
			t.Fatalf("PUT /api/v1/branding: %v", err)
		}
		return r
	}

	// 2. Unauthenticated PUT rejected with 401 when AUTH_MODE=required.
	resp = doPut("", `{"company_name":"Nope"}`)
	resp.Body.Close()
	if resp.StatusCode != http.StatusUnauthorized {
		t.Fatalf("expected 401 for unauthenticated PUT, got %d", resp.StatusCode)
	}

	// 3. Developer & Viewer roles rejected with 403 Forbidden (admin required).
	resp = doPut(devPAT, `{"company_name":"Dev Rename"}`)
	resp.Body.Close()
	if resp.StatusCode != http.StatusForbidden {
		t.Fatalf("expected 403 for developer PUT, got %d", resp.StatusCode)
	}
	resp = doPut(viewerPAT, `{"company_name":"Viewer Rename"}`)
	resp.Body.Close()
	if resp.StatusCode != http.StatusForbidden {
		t.Fatalf("expected 403 for viewer PUT, got %d", resp.StatusCode)
	}

	// 4. Validation checks (admin token):
	// 4a. Oversized data URI logo (> 512 KiB) rejected with 400.
	hugeLogo := "data:image/png;base64," + strings.Repeat("A", 512*1024)
	hugeBody, _ := json.Marshal(map[string]string{"logo_url": hugeLogo})
	resp = doPut("admin-static-token", string(hugeBody))
	resp.Body.Close()
	if resp.StatusCode != http.StatusBadRequest {
		t.Fatalf("expected 400 for >512 KiB data URI logo, got %d", resp.StatusCode)
	}

	// 4b. Non-image data URI / javascript URL rejected.
	resp = doPut("admin-static-token", `{"logo_url":"javascript:alert(1)"}`)
	resp.Body.Close()
	if resp.StatusCode != http.StatusBadRequest {
		t.Fatalf("expected 400 for javascript: logo_url, got %d", resp.StatusCode)
	}
	resp = doPut("admin-static-token", `{"logo_dark_url":"data:text/html;base64,PHNjcmlwdD4="}`)
	resp.Body.Close()
	if resp.StatusCode != http.StatusBadRequest {
		t.Fatalf("expected 400 for non-image data URI, got %d", resp.StatusCode)
	}

	// 4c. Invalid accent_color rejected.
	resp = doPut("admin-static-token", `{"accent_color":"red; background:url(x)"}`)
	resp.Body.Close()
	if resp.StatusCode != http.StatusBadRequest {
		t.Fatalf("expected 400 for invalid accent_color, got %d", resp.StatusCode)
	}

	// 4d. Empty company_name rejected.
	resp = doPut("admin-static-token", `{"company_name":"   "}`)
	resp.Body.Close()
	if resp.StatusCode != http.StatusBadRequest {
		t.Fatalf("expected 400 for empty company_name, got %d", resp.StatusCode)
	}

	// 5. Valid admin PUT with data URI SVG logo updates branding cleanly.
	svgDataURI := "data:image/svg+xml;base64,PHN2ZyB4bWxucz0iaHR0cDovL3d3dy53My5vcmcvMjAwMC9zdmciLz4="
	updatePayload, _ := json.Marshal(map[string]string{
		"company_name":   "NovaEdge Corp",
		"tagline":        "Instant Multi-Region Workers",
		"logo_url":       svgDataURI,
		"logo_dark_url":  svgDataURI,
		"favicon_url":    "https://novaedge.io/fav.png",
		"primary_domain": "edge.novaedge.io",
		"accent_color":   "#F6821F",
		"support_url":    "https://help.novaedge.io",
	})
	resp = doPut("admin-static-token", string(updatePayload))
	if resp.StatusCode != http.StatusOK {
		bodyBytes, _ := io.ReadAll(resp.Body)
		resp.Body.Close()
		t.Fatalf("expected 200 for valid admin PUT, got %d: %s", resp.StatusCode, string(bodyBytes))
	}
	var updated map[string]any
	_ = json.NewDecoder(resp.Body).Decode(&updated)
	resp.Body.Close()
	if updated["company_name"] != "NovaEdge Corp" || updated["logo_url"] != svgDataURI {
		t.Fatalf("unexpected updated branding: %+v", updated)
	}

	// 6. Verify subsequent unauthenticated GET reflects update.
	resp, _ = http.Get(ts.URL + "/api/v1/branding")
	var after map[string]any
	_ = json.NewDecoder(resp.Body).Decode(&after)
	resp.Body.Close()
	if after["company_name"] != "NovaEdge Corp" || after["primary_domain"] != "edge.novaedge.io" {
		t.Fatalf("GET after PUT mismatch: %+v", after)
	}
}

func startMockPOPRPC(t *testing.T, lagResp, statusResp, backendsResp map[string]any, nodeName string) string {
	t.Helper()
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatalf("listen mock rpc: %v", err)
	}
	t.Cleanup(func() { _ = ln.Close() })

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
						ID     string `json:"id"`
						Method string `json:"method"`
					}
					_ = json.Unmarshal(buf, &req)
					var result any
					switch req.Method {
					case "pop.lag_matrix":
						result = lagResp
					case "pop.status":
						result = statusResp
					case "storage.backends":
						result = map[string]any{"backends": backendsResp}
					case "system.status":
						result = map[string]any{"node": nodeName, "otp_release": "29", "uptime_ms": 12345}
					case "system.ping":
						result = map[string]any{"pong": true, "node": nodeName, "otp_release": "29", "uptime_ms": 12345}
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
	return ln.Addr().String()
}

func TestMultiRegionClustersLagAggregationAndInvokeForwarding(t *testing.T) {
	eastBackends := map[string]any{
		"kv":              map[string]any{"backend": "redis"},
		"r2":              map[string]any{"backend": "filesystem"},
		"d1":              map[string]any{"backend": "sqlite"},
		"durable_objects": map[string]any{"backend": "ets"},
		"queues":          map[string]any{"backend": "redis"},
	}
	westBackends := map[string]any{
		"kv":              map[string]any{"backend": "redis"},
		"r2":              map[string]any{"backend": "filesystem"},
		"d1":              map[string]any{"backend": "sqlite"},
		"durable_objects": map[string]any{"backend": "ets"},
		"queues":          map[string]any{"backend": "redis"},
	}

	eastRPCAddr := startMockPOPRPC(t,
		map[string]any{
			"pop_id":              "pop-us-east",
			"pop_name":            "US East (Virginia)",
			"region":              "us-east-1",
			"coast":               "east",
			"role":                "primary_ingress",
			"anycast_ips":         []string{"198.51.100.10", "203.0.113.10"},
			"single_domain":       "edge.workerd.local",
			"is_global_leader":    true,
			"global_leader_pop":   "pop-us-east",
			"global_term":         5,
			"kv_keys":             128,
			"replicated_versions": 4,
			"active_workers":      4,
			"storage_backends":    eastBackends,
			"peers": []map[string]any{
				{
					"pop_id":           "pop-us-west",
					"region":           "us-west-2",
					"status":           "healthy",
					"rtt_ms":           39,
					"kv_lag_ms":        12,
					"kv_pending_keys":  0,
					"hlc_drift_ms":     1,
					"version_lag_ms":   18,
					"version_parity":   true,
					"missing_versions": 0,
				},
			},
		},
		map[string]any{
			"pop_id":            "pop-us-east",
			"region":            "us-east-1",
			"local_leader":      "rpc_east@east-1",
			"global_leader_pop": "pop-us-east",
			"is_global_leader":  true,
			"global_term":       5,
			"storage":           eastBackends,
		},
		eastBackends,
		"rpc_east@east-1",
	)

	westRPCAddr := startMockPOPRPC(t,
		map[string]any{
			"pop_id":              "pop-us-west",
			"pop_name":            "US West (Oregon)",
			"region":              "us-west-2",
			"coast":               "west",
			"role":                "edge",
			"anycast_ips":         []string{"198.51.100.10", "203.0.113.10"},
			"single_domain":       "edge.workerd.local",
			"is_global_leader":    false,
			"global_leader_pop":   "pop-us-east",
			"global_term":         5,
			"kv_keys":             128,
			"replicated_versions": 4,
			"active_workers":      4,
			"storage_backends":    westBackends,
			"peers": []map[string]any{
				{
					"pop_id":           "pop-us-east",
					"region":           "us-east-1",
					"status":           "healthy",
					"rtt_ms":           41,
					"kv_lag_ms":        14,
					"kv_pending_keys":  0,
					"hlc_drift_ms":     -1,
					"version_lag_ms":   16,
					"version_parity":   true,
					"missing_versions": 0,
				},
			},
		},
		map[string]any{
			"pop_id":            "pop-us-west",
			"region":            "us-west-2",
			"local_leader":      "rpc_west@west-1",
			"global_leader_pop": "pop-us-east",
			"is_global_leader":  false,
			"global_term":       5,
			"storage":           westBackends,
		},
		westBackends,
		"rpc_west@west-1",
	)

	// Mock workerd data-plane runtimes on East and West coasts.
	workerdEast := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		_ = json.NewEncoder(w).Encode(map[string]any{
			"pop":           "pop-us-east",
			"path":          r.URL.Path,
			"client_region": r.Header.Get("X-Client-Region"),
		})
	}))
	defer workerdEast.Close()

	workerdWest := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		_ = json.NewEncoder(w).Encode(map[string]any{
			"pop":           "pop-us-west",
			"path":          r.URL.Path,
			"client_region": r.Header.Get("X-Client-Region"),
		})
	}))
	defer workerdWest.Close()

	// Start West API server.
	westRPC := rpcclient.New(westRPCAddr, "", "")
	defer westRPC.Close()
	westCfg := config.Config{
		Port:          8789,
		AccountID:     "default",
		PublicBaseURL: "http://api-west:8787",
		BackendMode:   "memory",
		POPID:         "pop-us-west",
		POPName:       "US West (Oregon)",
		POPRegion:     "us-west-2",
		POPCoast:      "west",
		POPRole:       "edge",
		AnycastIPs:    []string{"198.51.100.10", "203.0.113.10"},
		AnycastDomain: "edge.workerd.local",
		RPCTCPAddr:    westRPCAddr,
	}
	westAPI := httptest.NewServer(server.New(westCfg, store.NewMemoryStore(westCfg, westRPC), westRPC))
	defer westAPI.Close()

	// Placeholder for Anycast router URL (wired after East API is created).
	var eastAPIServer *httptest.Server
	var anycastRouterServer *httptest.Server

	// Start a tiny proxy handler for anycastRouterServer after we wire both POPs.
	var activeRouter http.Handler
	anycastRouterServer = httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		activeRouter.ServeHTTP(w, r)
	}))
	defer anycastRouterServer.Close()

	// Start East API server wired to West peer API and Anycast router.
	eastRPC := rpcclient.New(eastRPCAddr, "", "")
	defer eastRPC.Close()
	eastCfg := config.Config{
		Port:             8788,
		AccountID:        "default",
		PublicBaseURL:    "http://api-east:8787",
		BackendMode:      "memory",
		POPID:            "pop-us-east",
		POPName:          "US East (Virginia)",
		POPRegion:        "us-east-1",
		POPCoast:         "east",
		POPRole:          "primary_ingress",
		AnycastIPs:       []string{"198.51.100.10", "203.0.113.10"},
		AnycastDomain:    "edge.workerd.local",
		ClusterPeerAPIs:  map[string]string{"pop-us-west": westAPI.URL},
		AnycastRouterURL: anycastRouterServer.URL,
		RPCTCPAddr:       eastRPCAddr,
	}
	eastAPIServer = httptest.NewServer(server.New(eastCfg, store.NewMemoryStore(eastCfg, eastRPC), eastRPC))
	defer eastAPIServer.Close()

	rt, err := anycast.NewRouter(anycast.Config{
		VIPs:   []string{"198.51.100.10", "203.0.113.10"},
		Domain: "edge.workerd.local",
		POPs: []anycast.POPConfig{
			{
				POPID:      "pop-us-east",
				Name:       "US East (Virginia)",
				Region:     "us-east-1",
				Coast:      "east",
				Role:       "primary_ingress",
				APIURL:     eastAPIServer.URL,
				WorkerdURL: workerdEast.URL,
			},
			{
				POPID:      "pop-us-west",
				Name:       "US West (Oregon)",
				Region:     "us-west-2",
				Coast:      "west",
				Role:       "edge",
				APIURL:     westAPI.URL,
				WorkerdURL: workerdWest.URL,
			},
		},
	})
	if err != nil {
		t.Fatalf("NewRouter: %v", err)
	}
	rt.CheckAll(context.Background())
	activeRouter = rt

	// 1. GET /api/v1/pop/lag returns local East POP lag matrix.
	resp, err := http.Get(eastAPIServer.URL + "/api/v1/pop/lag")
	if err != nil || resp.StatusCode != http.StatusOK {
		t.Fatalf("GET /api/v1/pop/lag failed: %v", err)
	}
	var localLag map[string]any
	_ = json.NewDecoder(resp.Body).Decode(&localLag)
	resp.Body.Close()
	if localLag["pop_id"] != "pop-us-east" || localLag["role"] != "primary_ingress" {
		t.Fatalf("unexpected /api/v1/pop/lag: %+v", localLag)
	}

	// 2. POST /api/v1/workers/showcase/invoke with X-Client-Region: us-west-2 routes via Anycast Router to West POP!
	invokeReq, _ := http.NewRequest(
		http.MethodPost,
		eastAPIServer.URL+"/api/v1/workers/showcase/invoke",
		bytes.NewBufferString(`{"method":"GET","path":"/bindings/all","headers":{"X-Client-Region":"us-west-2"}}`),
	)
	invokeReq.Header.Set("Content-Type", "application/json")
	resp, err = http.DefaultClient.Do(invokeReq)
	if err != nil || resp.StatusCode != http.StatusOK {
		t.Fatalf("POST invoke failed: %v", err)
	}
	var invokeOut map[string]any
	_ = json.NewDecoder(resp.Body).Decode(&invokeOut)
	resp.Body.Close()
	if invokeOut["served_by_pop"] != "pop-us-west" {
		t.Fatalf("expected invoke with X-Client-Region=us-west-2 to be served by pop-us-west, got %+v", invokeOut)
	}
	var innerBody map[string]any
	_ = json.Unmarshal([]byte(invokeOut["body"].(string)), &innerBody)
	if innerBody["pop"] != "pop-us-west" || innerBody["client_region"] != "us-west-2" {
		t.Fatalf("expected X-Client-Region forwarded to workerd-west, got %+v", innerBody)
	}

	// 3. GET /api/v1/clusters aggregates both East & West POPs, directional lag matrix, and Anycast router stats.
	resp, err = http.Get(eastAPIServer.URL + "/api/v1/clusters")
	if err != nil || resp.StatusCode != http.StatusOK {
		t.Fatalf("GET /api/v1/clusters failed: %v", err)
	}
	var agg struct {
		PrimaryIngressPOP string `json:"primary_ingress_pop"`
		SingleDomain      string `json:"single_domain"`
		Anycast           struct {
			Enabled           bool             `json:"enabled"`
			VIPs              []string         `json:"vips"`
			HealthyPOPs       int              `json:"healthy_pops"`
			TotalPOPs         int              `json:"total_pops"`
			PrimaryIngressPOP string           `json:"primary_ingress_pop"`
			RequestsByPOP     map[string]int64 `json:"requests_by_pop"`
		} `json:"anycast"`
		Clusters []struct {
			POPID             string         `json:"pop_id"`
			Role              string         `json:"role"`
			Status            string         `json:"status"`
			IsGlobalLeader    bool           `json:"is_global_leader"`
			LagBehindLeaderMs int64          `json:"lag_behind_leader_ms"`
			KVLagMs           int64          `json:"kv_lag_ms"`
			VersionLagMs      int64          `json:"version_lag_ms"`
			ErlangNodes       []string       `json:"erlang_nodes"`
			StorageBackends   map[string]any `json:"storage_backends"`
		} `json:"clusters"`
		LagMatrix []struct {
			FromPOP       string `json:"from_pop"`
			FromRegion    string `json:"from_region"`
			ToPOP         string `json:"to_pop"`
			ToRegion      string `json:"to_region"`
			RTTMs         int64  `json:"rtt_ms"`
			KVLagMs       int64  `json:"kv_lag_ms"`
			VersionLagMs  int64  `json:"version_lag_ms"`
			VersionParity bool   `json:"version_parity"`
			Status        string `json:"status"`
		} `json:"lag_matrix"`
	}
	if err := json.NewDecoder(resp.Body).Decode(&agg); err != nil {
		resp.Body.Close()
		t.Fatalf("decode clusters: %v", err)
	}
	resp.Body.Close()

	if agg.PrimaryIngressPOP != "pop-us-east" || agg.SingleDomain != "edge.workerd.local" {
		t.Fatalf("unexpected top-level cluster fields: %+v", agg)
	}
	if !agg.Anycast.Enabled || agg.Anycast.HealthyPOPs != 2 || agg.Anycast.TotalPOPs != 2 {
		t.Fatalf("unexpected anycast summary: %+v", agg.Anycast)
	}
	if agg.Anycast.RequestsByPOP["pop-us-west"] < 1 {
		t.Fatalf("expected Anycast requests_by_pop[pop-us-west] >= 1, got %+v", agg.Anycast.RequestsByPOP)
	}
	if len(agg.Clusters) != 2 {
		t.Fatalf("expected 2 clusters, got %d", len(agg.Clusters))
	}
	if agg.Clusters[0].POPID != "pop-us-east" || !agg.Clusters[0].IsGlobalLeader || agg.Clusters[0].LagBehindLeaderMs != 0 {
		t.Fatalf("unexpected East cluster: %+v", agg.Clusters[0])
	}
	if agg.Clusters[1].POPID != "pop-us-west" || agg.Clusters[1].IsGlobalLeader || agg.Clusters[1].LagBehindLeaderMs != 18 || agg.Clusters[1].KVLagMs != 14 {
		t.Fatalf("unexpected West cluster: %+v", agg.Clusters[1])
	}
	if len(agg.LagMatrix) != 2 {
		t.Fatalf("expected 2 directional lag_matrix entries (East->West and West->East), got %+v", agg.LagMatrix)
	}

	// 4. GET /api/v1/clusters/:popId returns single POP detail and 404 for unknown POP.
	resp, err = http.Get(eastAPIServer.URL + "/api/v1/clusters/pop-us-west")
	if err != nil || resp.StatusCode != http.StatusOK {
		t.Fatalf("GET /api/v1/clusters/pop-us-west failed: %v", err)
	}
	var detail map[string]any
	_ = json.NewDecoder(resp.Body).Decode(&detail)
	resp.Body.Close()
	if detail["cluster"].(map[string]any)["pop_id"] != "pop-us-west" {
		t.Fatalf("unexpected cluster detail: %+v", detail)
	}

	resp, _ = http.Get(eastAPIServer.URL + "/api/v1/clusters/pop-does-not-exist")
	resp.Body.Close()
	if resp.StatusCode != http.StatusNotFound {
		t.Fatalf("expected 404 for unknown cluster, got %d", resp.StatusCode)
	}
}

func TestLiveRPCStorageBackendsResourceDiscoveryAndForwardedWranglerURL(t *testing.T) {
	// Mock Erlang RPC HTTP server exposing storage_backends, r2/buckets, r2/:bucket/backing,
	// d1/databases, and federation/kv/digest exactly like workerd_rpc_http.erl.
	rpcHTTP := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		switch r.URL.Path {
		case "/rpc/v1/storage/backends":
			_ = json.NewEncoder(w).Encode(map[string]any{
				"ok": true,
				"storage_backends": map[string]any{
					"kv":              map[string]any{"backend": "redis", "redis_configured": true},
					"r2":              map[string]any{"backend": "filesystem", "require_backing_bucket": false},
					"d1":              map[string]any{"backend": "sqlite", "sqlite3_available": true},
					"durable_objects": map[string]any{"backend": "ets"},
					"queues":          map[string]any{"backend": "redis"},
				},
			})
		case "/rpc/v1/r2/buckets":
			_ = json.NewEncoder(w).Encode(map[string]any{
				"ok": true,
				"buckets": []map[string]any{
					{
						"name":          "assets-bucket",
						"created_at_ms": 1733779200000,
						"backing": map[string]any{
							"provider": "filesystem",
							"path":     "/data/r2/assets-bucket",
							"summary":  "fs:///data/r2/assets-bucket",
						},
					},
				},
			})
		case "/rpc/v1/r2/assets-bucket/backing":
			_ = json.NewEncoder(w).Encode(map[string]any{
				"ok": true,
				"backing": map[string]any{
					"bucket":   "assets-bucket",
					"provider": "filesystem",
					"path":     "/data/r2/assets-bucket",
				},
			})
		case "/rpc/v1/d1/databases":
			_ = json.NewEncoder(w).Encode(map[string]any{
				"ok": true,
				"databases": []map[string]any{
					{
						"uuid":          "edge-showcase-db",
						"name":          "edge-showcase-db",
						"version":       "production",
						"created_at_ms": 1733779200000,
					},
				},
			})
		case "/rpc/v1/federation/kv/digest":
			_ = json.NewEncoder(w).Encode(map[string]any{
				"ok": true,
				"digest": map[string]any{
					"edge-showcase-kv\x00hello": "1733779200000:0:pop-us-east",
					"edge-showcase-kv\x00world": "1733779200001:0:pop-us-west",
				},
			})
		case "/rpc/v1/call":
			_ = json.NewEncoder(w).Encode(map[string]any{
				"id": "1",
				"ok": false,
				"error": map[string]any{
					"code":    "not_found",
					"message": "not implemented in mock",
				},
			})
		default:
			w.WriteHeader(http.StatusNotFound)
		}
	}))
	defer rpcHTTP.Close()

	cfg := config.Config{
		Port:          8787,
		AccountID:     "default",
		PublicBaseURL: "http://localhost:8787",
		BackendMode:   "memory",
		POPID:         "pop-us-east",
		POPRegion:     "us-east-1",
		RPCHTTPURL:    rpcHTTP.URL,
	}
	rpc := rpcclient.New("", rpcHTTP.URL, "")
	defer rpc.Close()
	ts := httptest.NewServer(server.New(cfg, store.NewMemoryStore(cfg, rpc), rpc))
	defer ts.Close()

	// 1. GET /api/v1/storage/backends reflects live Erlang storage_backends (redis/filesystem/sqlite)
	resp, err := http.Get(ts.URL + "/api/v1/storage/backends")
	if err != nil || resp.StatusCode != 200 {
		t.Fatalf("GET /api/v1/storage/backends: %v", err)
	}
	var sb map[string]any
	_ = json.NewDecoder(resp.Body).Decode(&sb)
	resp.Body.Close()
	backends := sb["backends"].(map[string]any)
	if backends["kv"].(map[string]any)["backend"] != "redis" ||
		backends["r2"].(map[string]any)["backend"] != "filesystem" ||
		backends["d1"].(map[string]any)["backend"] != "sqlite" ||
		backends["queues"].(map[string]any)["backend"] != "redis" {
		t.Fatalf("expected live storage backends from RPC, got %+v", sb)
	}

	// 2. Native Resources Explorer discovers live KV namespaces, R2 buckets + backing, and D1 databases
	resp, _ = http.Get(ts.URL + "/api/v1/resources/kv")
	var kvList map[string]any
	_ = json.NewDecoder(resp.Body).Decode(&kvList)
	resp.Body.Close()
	if nss := kvList["namespaces"].([]any); len(nss) != 1 || nss[0].(map[string]any)["id"] != "edge-showcase-kv" {
		t.Fatalf("expected discovered KV namespace edge-showcase-kv, got %+v", kvList)
	}

	resp, _ = http.Get(ts.URL + "/api/v1/resources/r2")
	var r2List map[string]any
	_ = json.NewDecoder(resp.Body).Decode(&r2List)
	resp.Body.Close()
	if buckets := r2List["buckets"].([]any); len(buckets) != 1 ||
		buckets[0].(map[string]any)["name"] != "assets-bucket" ||
		buckets[0].(map[string]any)["backing"].(map[string]any)["provider"] != "filesystem" {
		t.Fatalf("expected discovered R2 bucket assets-bucket with filesystem backing, got %+v", r2List)
	}

	resp, _ = http.Get(ts.URL + "/api/v1/resources/r2/assets-bucket/backing")
	var r2Back map[string]any
	_ = json.NewDecoder(resp.Body).Decode(&r2Back)
	resp.Body.Close()
	if r2Back["backing"].(map[string]any)["path"] != "/data/r2/assets-bucket" {
		t.Fatalf("expected live R2 backing from RPC, got %+v", r2Back)
	}

	resp, _ = http.Get(ts.URL + "/api/v1/resources/d1")
	var d1List map[string]any
	_ = json.NewDecoder(resp.Body).Decode(&d1List)
	resp.Body.Close()
	if dbs := d1List["databases"].([]any); len(dbs) != 1 || dbs[0].(map[string]any)["name"] != "edge-showcase-db" {
		t.Fatalf("expected discovered D1 database edge-showcase-db, got %+v", d1List)
	}

	// 3. GET /api/v1/health & /api/v1/auth/providers prefer X-Forwarded-Host / PUBLIC_BASE_URL over internal Host (api-east:8787)
	req, _ := http.NewRequest(http.MethodGet, ts.URL+"/api/v1/health", nil)
	req.Host = "api-east:8787"
	req.Header.Set("X-Forwarded-Host", "localhost:8787")
	resp, err = http.DefaultClient.Do(req)
	if err != nil || resp.StatusCode != 200 {
		t.Fatalf("GET /api/v1/health: %v", err)
	}
	var health map[string]any
	_ = json.NewDecoder(resp.Body).Decode(&health)
	resp.Body.Close()
	if got := health["wrangler"].(map[string]any)["api_base_url"]; got != "http://localhost:8787/client/v4" {
		t.Fatalf("expected api_base_url=http://localhost:8787/client/v4, got %v", got)
	}

	// Without X-Forwarded-Host, still prefers PUBLIC_BASE_URL instead of Docker-internal Host!
	req2, _ := http.NewRequest(http.MethodGet, ts.URL+"/api/v1/health", nil)
	req2.Host = "api-east:8787"
	resp2, _ := http.DefaultClient.Do(req2)
	var health2 map[string]any
	_ = json.NewDecoder(resp2.Body).Decode(&health2)
	resp2.Body.Close()
	if got := health2["wrangler"].(map[string]any)["api_base_url"]; got != "http://localhost:8787/client/v4" {
		t.Fatalf("expected PUBLIC_BASE_URL fallback http://localhost:8787/client/v4, got %v", got)
	}
}
