package wrangler_test

import (
	"bytes"
	"io"
	"net/http"
	"testing"
)

func TestPhase4NativeBindingsWranglerEndpoints(t *testing.T) {
	ts, st := newTestServer(t)
	base := ts.URL + "/client/v4"
	acct := base + "/accounts/local-dev"

	// 1. KV Namespaces CRUD + values/keys/bulk
	resp, body := doJSON(t, "POST", acct+"/storage/kv/namespaces", "test-tok", map[string]any{"title": "SESSION_KV"})
	if resp.StatusCode != 200 {
		t.Fatalf("create KV namespace failed: %d %+v", resp.StatusCode, body)
	}
	nsID := body["result"].(map[string]any)["id"].(string)

	putReq, _ := http.NewRequest("PUT", acct+"/storage/kv/namespaces/"+nsID+"/values/hello", bytes.NewBufferString("world-value"))
	putReq.Header.Set("Authorization", "Bearer test-tok")
	resp, err := http.DefaultClient.Do(putReq)
	if err != nil || resp.StatusCode != 200 {
		t.Fatalf("KV put value failed: %v", err)
	}
	resp.Body.Close()

	getReq, _ := http.NewRequest("GET", acct+"/storage/kv/namespaces/"+nsID+"/values/hello", nil)
	getReq.Header.Set("Authorization", "Bearer test-tok")
	resp, err = http.DefaultClient.Do(getReq)
	if err != nil || resp.StatusCode != 200 {
		t.Fatalf("KV get value failed: %v", err)
	}
	valBytes, _ := io.ReadAll(resp.Body)
	resp.Body.Close()
	if string(valBytes) != "world-value" {
		t.Fatalf("expected world-value, got %q", string(valBytes))
	}

	resp, body = doJSON(t, "GET", acct+"/storage/kv/namespaces/"+nsID+"/keys", "test-tok", nil)
	keys := body["result"].([]any)
	if len(keys) != 1 || keys[0].(map[string]any)["name"] != "hello" {
		t.Fatalf("unexpected KV keys: %+v", body)
	}

	// 2. R2 Buckets CRUD
	resp, body = doJSON(t, "POST", acct+"/r2/buckets", "test-tok", map[string]any{"name": "media-assets"})
	if resp.StatusCode != 200 || body["result"].(map[string]any)["name"] != "media-assets" {
		t.Fatalf("create R2 bucket failed: %+v", body)
	}
	resp, body = doJSON(t, "GET", acct+"/r2/buckets", "test-tok", nil)
	if len(body["result"].(map[string]any)["buckets"].([]any)) != 1 {
		t.Fatalf("list R2 buckets failed: %+v", body)
	}

	// 3. D1 Database CRUD + /query
	resp, body = doJSON(t, "POST", acct+"/d1/database", "test-tok", map[string]any{"name": "app-db"})
	if resp.StatusCode != 200 {
		t.Fatalf("create D1 failed: %+v", body)
	}
	dbID := body["result"].(map[string]any)["uuid"].(string)
	resp, body = doJSON(t, "POST", acct+"/d1/database/"+dbID+"/query", "test-tok", map[string]any{"sql": "SELECT 1"})
	if resp.StatusCode != 200 || len(body["result"].([]any)) != 1 {
		t.Fatalf("D1 query failed: %+v", body)
	}

	// 4. Queues CRUD + consumers
	resp, body = doJSON(t, "POST", acct+"/queues", "test-tok", map[string]any{"queue_name": "jobs"})
	if resp.StatusCode != 200 {
		t.Fatalf("create queue failed: %+v", body)
	}
	qID := body["result"].(map[string]any)["queue_id"].(string)
	resp, body = doJSON(t, "POST", acct+"/queues/"+qID+"/consumers", "test-tok", map[string]any{
		"script_name": "job-worker",
		"type":        "worker",
	})
	if resp.StatusCode != 200 {
		t.Fatalf("attach queue consumer failed: %+v", body)
	}

	// 5. Deploy worker with Durable Objects + migrations + Analytics Engine + RateLimit + Hyperdrive + Assets
	meta := map[string]any{
		"main_module":        "index.js",
		"compatibility_date": "2026-01-01",
		"bindings": []map[string]any{
			{"name": "COUNTER", "type": "durable_object_namespace", "class_name": "Counter"},
			{"name": "METRICS", "type": "analytics_engine", "dataset": "app_metrics"},
			{"name": "LIMITER", "type": "ratelimit", "namespace_id": "rl-1", "simple": map[string]any{"limit": 100, "period": 60}},
			{"name": "PG", "type": "hyperdrive", "id": "hd-1"},
			{"name": "ASSETS", "type": "assets", "directory": "./public"},
		},
		"migrations": map[string]any{
			"tag":                "v1",
			"new_sqlite_classes": []string{"Counter"},
		},
	}
	mpBody, mpCT := buildMultipartUpload(t, meta, "index.js", `export class Counter {} export default { fetch() { return new Response("ok"); } }`)
	req, _ := http.NewRequest("PUT", acct+"/workers/scripts/native-all", mpBody)
	req.Header.Set("Authorization", "Bearer test-tok")
	req.Header.Set("Content-Type", mpCT)
	resp, err = http.DefaultClient.Do(req)
	if err != nil || resp.StatusCode != 200 {
		t.Fatalf("deploy native-all failed: %v", err)
	}
	resp.Body.Close()

	// Verify DO namespace auto-discovered with UseSQLite=true from migrations!
	resp, body = doJSON(t, "GET", acct+"/workers/durable_objects/namespaces", "test-tok", nil)
	doList := body["result"].([]any)
	if len(doList) != 1 || doList[0].(map[string]any)["class"] != "Counter" || doList[0].(map[string]any)["use_sqlite"] != true {
		t.Fatalf("expected discovered Counter DO namespace with use_sqlite=true, got %+v", body)
	}

	// Verify worker stored migrations
	wk, err := st.GetWorker(t.Context(), "native-all")
	if err != nil || wk.Migrations == nil || len(wk.Migrations.NewSQLiteClasses) != 1 {
		t.Fatalf("migrations not persisted on worker: %+v", wk)
	}

	// 6. Assets upload session
	resp, body = doJSON(t, "POST", acct+"/workers/scripts/native-all/assets-upload-session", "test-tok", map[string]any{
		"manifest": map[string]any{"/index.html": map[string]any{"hash": "abc123", "size": 12}},
	})
	if resp.StatusCode != 200 || body["result"].(map[string]any)["jwt"] == "" {
		t.Fatalf("assets-upload-session failed: %+v", body)
	}
}
