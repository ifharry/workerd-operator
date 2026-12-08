package uiapi_test

import (
	"bufio"
	"bytes"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/ifharry/workerd-operator/api/internal/config"
	"github.com/ifharry/workerd-operator/api/internal/server"
	"github.com/ifharry/workerd-operator/api/internal/store"
)

func TestUIAPIEndpointsAndStaticSPA(t *testing.T) {
	// Create temp static UI dist dir
	distDir := t.TempDir()
	_ = os.WriteFile(filepath.Join(distDir, "index.html"), []byte("<html>SPA ROOT</html>"), 0o644)
	_ = os.WriteFile(filepath.Join(distDir, "app.js"), []byte("console.log('ok');"), 0o644)

	// Mock upstream workerd server for /invoke
	workerUpstream := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("X-Worker-Test", "yes")
		w.WriteHeader(http.StatusCreated)
		_, _ = w.Write([]byte("echo:" + r.Method + ":" + r.URL.Path))
	}))
	defer workerUpstream.Close()

	cfg := config.Config{
		Port:              8787,
		APIToken:          "dev-token",
		AccountID:         "default",
		AccountName:       "workerd-operator",
		UserEmail:         "dev@workerd.local",
		Subdomain:         "workerd-local",
		PublicBaseURL:     "http://localhost:8787",
		BackendMode:       "memory",
		WorkersNamespace:  "default",
		OperatorNamespace: "workerd-system",
		UIDistDir:         distDir,
	}
	st := store.NewMemoryStore(cfg, nil)
	ts := httptest.NewServer(server.New(cfg, st, nil))
	defer ts.Close()

	// 1. Health & Cluster & CORS
	resp, err := http.Get(ts.URL + "/api/v1/health")
	if err != nil || resp.StatusCode != 200 {
		t.Fatalf("GET /api/v1/health failed: %v", err)
	}
	if resp.Header.Get("Access-Control-Allow-Origin") != "*" {
		t.Fatalf("missing CORS header")
	}
	resp.Body.Close()

	resp, err = http.Get(ts.URL + "/api/v1/cluster")
	if err != nil || resp.StatusCode != 200 {
		t.Fatalf("GET /api/v1/cluster failed: %v", err)
	}
	resp.Body.Close()

	// 2. Create Worker via POST /api/v1/workers
	bodyBytes, _ := json.Marshal(map[string]any{
		"name": "hello-ui",
		"code": `export default { fetch() { return new Response("hi"); } }`,
	})
	resp, err = http.Post(ts.URL+"/api/v1/workers", "application/json", bytes.NewReader(bodyBytes))
	if err != nil || resp.StatusCode != 200 {
		t.Fatalf("POST /api/v1/workers failed: %v", err)
	}
	resp.Body.Close()

	// Point worker to mock upstream and test POST /api/v1/workers/hello-ui/invoke
	st.SetWorkerServiceURL("hello-ui", workerUpstream.URL)
	invReq, _ := json.Marshal(map[string]any{
		"method": "POST",
		"path":   "/test-path",
		"body":   "abc",
	})
	resp, err = http.Post(ts.URL+"/api/v1/workers/hello-ui/invoke", "application/json", bytes.NewReader(invReq))
	if err != nil || resp.StatusCode != 200 {
		t.Fatalf("invoke failed: %v", err)
	}
	var invOut map[string]any
	_ = json.NewDecoder(resp.Body).Decode(&invOut)
	resp.Body.Close()
	if int(invOut["status"].(float64)) != 201 || invOut["body"] != "echo:POST:/test-path" {
		t.Fatalf("unexpected invoke output: %+v", invOut)
	}

	// 3. Secrets PUT / GET / DELETE
	req, _ := http.NewRequest("PUT", ts.URL+"/api/v1/workers/hello-ui/secrets/MY_KEY", bytes.NewBufferString(`{"value":"val123"}`))
	resp, err = http.DefaultClient.Do(req)
	if err != nil || resp.StatusCode != 200 {
		t.Fatalf("PUT secret failed: %v", err)
	}
	resp.Body.Close()

	resp, _ = http.Get(ts.URL + "/api/v1/workers/hello-ui/secrets")
	var secOut map[string][]string
	_ = json.NewDecoder(resp.Body).Decode(&secOut)
	resp.Body.Close()
	if len(secOut["secrets"]) != 1 || secOut["secrets"][0] != "MY_KEY" {
		t.Fatalf("unexpected secrets: %+v", secOut)
	}

	// 4. Logs SSE stream via /api/v1/workers/hello-ui/logs/stream
	sseReq, _ := http.NewRequest("GET", ts.URL+"/api/v1/workers/hello-ui/logs/stream", nil)
	sseResp, err := http.DefaultClient.Do(sseReq)
	if err != nil || sseResp.StatusCode != 200 {
		t.Fatalf("SSE logs failed: %v", err)
	}
	defer sseResp.Body.Close()

	go func() {
		time.Sleep(50 * time.Millisecond)
		st.PublishLocalTail("hello-ui", json.RawMessage(`{"outcome":"ok","scriptName":"hello-ui"}`))
	}()

	sc := bufio.NewScanner(sseResp.Body)
	gotData := false
	for sc.Scan() {
		if strings.HasPrefix(sc.Text(), "data:") && strings.Contains(sc.Text(), `"hello-ui"`) {
			gotData = true
			break
		}
	}
	if !gotData {
		t.Fatalf("did not receive SSE tail event")
	}

	// 5. Custom Bindings CRUD
	cbBody, _ := json.Marshal(map[string]any{
		"name":          "my-webhook",
		"binding_type":  "custom_webhook",
		"description":   "Webhook",
		"provider_kind": "http_service",
		"endpoint":      "http://example.svc:8080",
		"methods":       []string{"post"},
	})
	resp, err = http.Post(ts.URL+"/api/v1/bindings", "application/json", bytes.NewReader(cbBody))
	if err != nil || resp.StatusCode != 201 {
		t.Fatalf("POST /api/v1/bindings failed: %v", err)
	}
	resp.Body.Close()

	// 6. Static UI file serving & SPA fallback
	resp, _ = http.Get(ts.URL + "/app.js")
	if resp.StatusCode != 200 {
		t.Fatalf("GET /app.js expected 200, got %d", resp.StatusCode)
	}
	resp.Body.Close()

	resp, _ = http.Get(ts.URL + "/workers/hello-ui")
	buf := new(bytes.Buffer)
	_, _ = buf.ReadFrom(resp.Body)
	resp.Body.Close()
	if resp.StatusCode != 200 || !strings.Contains(buf.String(), "SPA ROOT") {
		t.Fatalf("SPA fallback failed: status=%d body=%q", resp.StatusCode, buf.String())
	}
}
