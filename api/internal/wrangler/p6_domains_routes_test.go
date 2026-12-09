package wrangler_test

import (
	"bytes"
	"encoding/json"
	"mime/multipart"
	"net/http"
	"net/http/httptest"
	"net/textproto"
	"testing"

	"github.com/ifharry/workerd-operator/api/internal/auth"
	"github.com/ifharry/workerd-operator/api/internal/config"
	"github.com/ifharry/workerd-operator/api/internal/store"
	"github.com/ifharry/workerd-operator/api/internal/wrangler"
)

func TestWranglerCustomDomainsAndRoutesEndpoints(t *testing.T) {
	cfg := config.Config{
		APIToken:         "dev-token",
		AccountID:        "acct-1",
		AccountName:      "Test",
		UserEmail:        "dev@workerd.local",
		Subdomain:        "test-sub",
		WorkersNamespace: "default",
		AuthMode:         "optional",
	}
	mem := store.NewMemoryStore(cfg, nil)
	authMgr := auth.NewManager(cfg)
	h := wrangler.NewHandler(cfg, mem, nil, authMgr)

	// 1. Deploy worker with metadata containing routes, custom_domain, placement & scaling!
	var buf bytes.Buffer
	mw := multipart.NewWriter(&buf)
	metaHdr := make(textproto.MIMEHeader)
	metaHdr.Set("Content-Disposition", `form-data; name="metadata"`)
	metaHdr.Set("Content-Type", "application/json")
	part, _ := mw.CreatePart(metaHdr)
	_, _ = part.Write([]byte(`{
		"main_module": "index.js",
		"compatibility_date": "2026-10-01",
		"placement": {"mode": "smart"},
		"scaling": {"min_isolates": 2, "max_isolates": 8, "max_requests_per_isolate": 10},
		"routes": [
			{"pattern": "edge.acme.example.com", "custom_domain": true, "zone_name": "acme.example.com"},
			{"pattern": "*.acme.example.com/v1/*", "zone_name": "acme.example.com", "priority": 25}
		]
	}`))
	jsHdr := make(textproto.MIMEHeader)
	jsHdr.Set("Content-Disposition", `form-data; name="index.js"; filename="index.js"`)
	jsHdr.Set("Content-Type", "application/javascript+module")
	jsPart, _ := mw.CreatePart(jsHdr)
	_, _ = jsPart.Write([]byte(`export default { fetch() { return new Response("ok"); } }`))
	_ = mw.Close()

	req := httptest.NewRequest(http.MethodPut, "/client/v4/accounts/acct-1/workers/scripts/edge-app", &buf)
	req.Header.Set("Authorization", "Bearer dev-token")
	req.Header.Set("Content-Type", mw.FormDataContentType())
	rec := httptest.NewRecorder()
	h.ServeHTTP(rec, req)
	if rec.Code != http.StatusOK {
		t.Fatalf("deploy failed: code=%d body=%s", rec.Code, rec.Body.String())
	}

	wk, err := mem.GetWorker(req.Context(), "edge-app")
	if err != nil {
		t.Fatalf("GetWorker: %v", err)
	}
	if wk.Placement != "smart" || wk.Scaling.MaxRequestsPerIsolate != 10 || len(wk.CustomDomains) != 1 || len(wk.Routes) != 1 {
		t.Fatalf("expected parsed placement/scaling/domains/routes, got: placement=%q scaling=%+v domains=%+v routes=%+v",
			wk.Placement, wk.Scaling, wk.CustomDomains, wk.Routes)
	}

	// 2. PUT /accounts/:a/workers/domains -> add another custom domain
	req = httptest.NewRequest(http.MethodPut, "/client/v4/accounts/acct-1/workers/domains", bytes.NewBufferString(`{
		"hostname": "api2.acme.example.com",
		"service": "edge-app",
		"zone_name": "acme.example.com"
	}`))
	req.Header.Set("Authorization", "Bearer dev-token")
	rec = httptest.NewRecorder()
	h.ServeHTTP(rec, req)
	if rec.Code != http.StatusOK {
		t.Fatalf("PUT domains failed: code=%d body=%s", rec.Code, rec.Body.String())
	}
	var domResp struct {
		Success bool           `json:"success"`
		Result  map[string]any `json:"result"`
	}
	_ = json.Unmarshal(rec.Body.Bytes(), &domResp)
	domID, _ := domResp.Result["id"].(string)
	if !domResp.Success || domID == "" {
		t.Fatalf("unexpected domain response: %s", rec.Body.String())
	}

	// GET /accounts/:a/workers/domains -> verify 2 domains
	req = httptest.NewRequest(http.MethodGet, "/client/v4/accounts/acct-1/workers/domains", nil)
	req.Header.Set("Authorization", "Bearer dev-token")
	rec = httptest.NewRecorder()
	h.ServeHTTP(rec, req)
	if rec.Code != http.StatusOK || !bytes.Contains(rec.Body.Bytes(), []byte("api2.acme.example.com")) {
		t.Fatalf("GET domains failed: %s", rec.Body.String())
	}

	// DELETE /accounts/:a/workers/domains/:id
	req = httptest.NewRequest(http.MethodDelete, "/client/v4/accounts/acct-1/workers/domains/"+domID, nil)
	req.Header.Set("Authorization", "Bearer dev-token")
	rec = httptest.NewRecorder()
	h.ServeHTTP(rec, req)
	if rec.Code != http.StatusOK {
		t.Fatalf("DELETE domain failed: code=%d body=%s", rec.Code, rec.Body.String())
	}

	// 3. POST /zones/:z/workers/routes -> add custom route
	req = httptest.NewRequest(http.MethodPost, "/client/v4/zones/acme.example.com/workers/routes", bytes.NewBufferString(`{
		"pattern": "acme.example.com/v2/*",
		"script": "edge-app",
		"priority": 15
	}`))
	req.Header.Set("Authorization", "Bearer dev-token")
	rec = httptest.NewRecorder()
	h.ServeHTTP(rec, req)
	if rec.Code != http.StatusOK {
		t.Fatalf("POST zone route failed: code=%d body=%s", rec.Code, rec.Body.String())
	}
	var rtResp struct {
		Success bool           `json:"success"`
		Result  map[string]any `json:"result"`
	}
	_ = json.Unmarshal(rec.Body.Bytes(), &rtResp)
	rtID, _ := rtResp.Result["id"].(string)
	if !rtResp.Success || rtID == "" {
		t.Fatalf("unexpected route response: %s", rec.Body.String())
	}

	// GET /zones/:z/workers/routes
	req = httptest.NewRequest(http.MethodGet, "/client/v4/zones/acme.example.com/workers/routes", nil)
	req.Header.Set("Authorization", "Bearer dev-token")
	rec = httptest.NewRecorder()
	h.ServeHTTP(rec, req)
	if rec.Code != http.StatusOK || !bytes.Contains(rec.Body.Bytes(), []byte("acme.example.com/v2/*")) {
		t.Fatalf("GET zone routes failed: %s", rec.Body.String())
	}

	// DELETE /zones/:z/workers/routes/:id
	req = httptest.NewRequest(http.MethodDelete, "/client/v4/zones/acme.example.com/workers/routes/"+rtID, nil)
	req.Header.Set("Authorization", "Bearer dev-token")
	rec = httptest.NewRecorder()
	h.ServeHTTP(rec, req)
	if rec.Code != http.StatusOK {
		t.Fatalf("DELETE zone route failed: code=%d body=%s", rec.Code, rec.Body.String())
	}
}
