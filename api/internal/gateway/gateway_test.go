package gateway_test

import (
	"io"
	"net/http"
	"net/http/httptest"
	"testing"

	"github.com/ifharry/workerd-operator/api/internal/config"
	"github.com/ifharry/workerd-operator/api/internal/model"
	"github.com/ifharry/workerd-operator/api/internal/server"
	"github.com/ifharry/workerd-operator/api/internal/store"
)

func TestGatewayPathAndHostRouting(t *testing.T) {
	upstream := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("X-Seen-Path", r.URL.Path)
		w.Header().Set("X-Seen-Query", r.URL.RawQuery)
		w.Header().Set("X-Seen-Custom", r.Header.Get("X-Client-Header"))
		w.Header().Set("X-Seen-Worker", r.Header.Get("X-Workerd-Worker"))
		w.WriteHeader(http.StatusAccepted)
		_, _ = w.Write([]byte("hello-from-workerd"))
	}))
	defer upstream.Close()

	cfg := config.Config{
		Port:              8787,
		APIToken:          "dev-token",
		AccountID:         "default",
		PublicBaseURL:     "http://localhost:8787",
		PublicDomain:      "workers.test.local",
		BackendMode:       "memory",
		WorkersNamespace:  "default",
		OperatorNamespace: "workerd-system",
	}
	st := store.NewMemoryStore(cfg, nil)
	_, _, _, err := st.PutWorkerScript(t.Context(), store.UploadRequest{
		Name:       "edge-app",
		MainModule: "index.js",
		Modules:    []model.Module{{Name: "index.js", Type: "esm", Content: []byte("export default {}")}},
	})
	if err != nil {
		t.Fatalf("PutWorkerScript: %v", err)
	}
	st.SetWorkerServiceURL("edge-app", upstream.URL)

	ts := httptest.NewServer(server.New(cfg, st, nil))
	defer ts.Close()

	// 1. Path-based routing: /w/edge-app/items/42?sort=asc
	req, _ := http.NewRequest("GET", ts.URL+"/w/edge-app/items/42?sort=asc", nil)
	req.Header.Set("X-Client-Header", "val-1")
	resp, err := http.DefaultClient.Do(req)
	if err != nil {
		t.Fatalf("path route failed: %v", err)
	}
	bodyBytes, _ := io.ReadAll(resp.Body)
	resp.Body.Close()

	if resp.StatusCode != http.StatusAccepted ||
		string(bodyBytes) != "hello-from-workerd" ||
		resp.Header.Get("X-Seen-Path") != "/items/42" ||
		resp.Header.Get("X-Seen-Query") != "sort=asc" ||
		resp.Header.Get("X-Seen-Custom") != "val-1" ||
		resp.Header.Get("X-Seen-Worker") != "edge-app" {
		t.Fatalf("unexpected path proxy response: status=%d headers=%v body=%q", resp.StatusCode, resp.Header, string(bodyBytes))
	}

	// 2. Host-based routing: Host: edge-app.workers.test.local
	req2, _ := http.NewRequest("GET", ts.URL+"/api/hello?x=1", nil)
	req2.Host = "edge-app.workers.test.local"
	req2.Header.Set("X-Client-Header", "val-2")
	resp2, err := http.DefaultClient.Do(req2)
	if err != nil {
		t.Fatalf("host route failed: %v", err)
	}
	bodyBytes2, _ := io.ReadAll(resp2.Body)
	resp2.Body.Close()

	if resp2.StatusCode != http.StatusAccepted ||
		string(bodyBytes2) != "hello-from-workerd" ||
		resp2.Header.Get("X-Seen-Path") != "/api/hello" ||
		resp2.Header.Get("X-Seen-Query") != "x=1" ||
		resp2.Header.Get("X-Seen-Custom") != "val-2" {
		t.Fatalf("unexpected host proxy response: status=%d headers=%v body=%q", resp2.StatusCode, resp2.Header, string(bodyBytes2))
	}

	// 3. Unknown worker returns 404
	resp3, _ := http.Get(ts.URL + "/w/does-not-exist/")
	if resp3.StatusCode != http.StatusNotFound {
		t.Fatalf("expected 404 for unknown worker, got %d", resp3.StatusCode)
	}
	resp3.Body.Close()
}
