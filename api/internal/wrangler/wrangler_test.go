package wrangler_test

import (
	"bufio"
	"bytes"
	"crypto/rand"
	"encoding/base64"
	"encoding/binary"
	"encoding/json"
	"io"
	"mime/multipart"
	"net"
	"net/http"
	"net/http/httptest"
	"net/textproto"
	"strings"
	"testing"
	"time"

	"github.com/ifharry/workerd-operator/api/internal/config"
	"github.com/ifharry/workerd-operator/api/internal/server"
	"github.com/ifharry/workerd-operator/api/internal/store"
)

func newTestServer(t *testing.T) (*httptest.Server, *store.MemoryStore) {
	t.Helper()
	cfg := config.Config{
		Port:              8787,
		APIToken:          "test-tok",
		AccountID:         "local-dev",
		AccountName:       "Local Cluster",
		UserEmail:         "dev@workerd.local",
		Subdomain:         "my-cluster",
		PublicBaseURL:     "http://localhost:8787",
		PublicDomain:      "workers.k8s.example.com",
		BackendMode:       "memory",
		WorkersNamespace:  "default",
		OperatorNamespace: "workerd-system",
	}
	st := store.NewMemoryStore(cfg, nil)
	srv := server.New(cfg, st, nil)
	ts := httptest.NewServer(srv)
	t.Cleanup(ts.Close)
	return ts, st
}

func doJSON(t *testing.T, method, url, token string, body any) (*http.Response, map[string]any) {
	t.Helper()
	var r io.Reader
	if body != nil {
		b, _ := json.Marshal(body)
		r = bytes.NewReader(b)
	}
	req, err := http.NewRequest(method, url, r)
	if err != nil {
		t.Fatalf("new request: %v", err)
	}
	if token != "" {
		req.Header.Set("Authorization", "Bearer "+token)
	}
	if body != nil {
		req.Header.Set("Content-Type", "application/json")
	}
	resp, err := http.DefaultClient.Do(req)
	if err != nil {
		t.Fatalf("do request: %v", err)
	}
	defer resp.Body.Close()
	var out map[string]any
	_ = json.NewDecoder(resp.Body).Decode(&out)
	return resp, out
}

func buildMultipartUpload(t *testing.T, meta map[string]any, scriptName, scriptContent string) (*bytes.Buffer, string) {
	t.Helper()
	var buf bytes.Buffer
	mw := multipart.NewWriter(&buf)

	metaBytes, _ := json.Marshal(meta)
	_ = mw.WriteField("metadata", string(metaBytes))

	h := make(textproto.MIMEHeader)
	h.Set("Content-Disposition", `form-data; name="`+scriptName+`"; filename="`+scriptName+`"`)
	h.Set("Content-Type", "application/javascript+module")
	pw, err := mw.CreatePart(h)
	if err != nil {
		t.Fatalf("create part: %v", err)
	}
	_, _ = pw.Write([]byte(scriptContent))
	_ = mw.Close()
	return &buf, mw.FormDataContentType()
}

func TestWranglerFullLifecycleAndBindings(t *testing.T) {
	ts, st := newTestServer(t)
	base := ts.URL + "/client/v4"

	// 1. Auth + Accounts + Memberships intersection
	resp, body := doJSON(t, "GET", base+"/user/tokens/verify", "wrong", nil)
	if resp.StatusCode != 401 {
		t.Fatalf("expected 401 for bad token, got %d", resp.StatusCode)
	}
	errs := body["errors"].([]any)
	if int(errs[0].(map[string]any)["code"].(float64)) != 1000 {
		t.Fatalf("expected error code 1000 on /user/tokens/verify, got %+v", body)
	}

	resp, body = doJSON(t, "GET", base+"/accounts", "test-tok", nil)
	if resp.StatusCode != 200 || !body["success"].(bool) {
		t.Fatalf("GET /accounts failed: %d %+v", resp.StatusCode, body)
	}
	resp, body = doJSON(t, "GET", base+"/memberships", "test-tok", nil)
	mems := body["result"].([]any)
	if mems[0].(map[string]any)["account"].(map[string]any)["id"] != "local-dev" {
		t.Fatalf("memberships account id must match /accounts: %+v", body)
	}

	// 2. Service not found returns 404 + code 10007
	resp, body = doJSON(t, "GET", base+"/accounts/local-dev/workers/services/demo", "test-tok", nil)
	if resp.StatusCode != 404 {
		t.Fatalf("expected 404, got %d", resp.StatusCode)
	}
	if int(body["errors"].([]any)[0].(map[string]any)["code"].(float64)) != 10007 {
		t.Fatalf("expected error code 10007, got %+v", body)
	}

	// 3. First deploy (Path A: PUT /scripts/demo) with [[unsafe.bindings]], [[services]] props, [unsafe.metadata]
	meta := map[string]any{
		"main_module":        "index.js",
		"compatibility_date": "2025-08-01",
		"keep_bindings":      []string{"secret_text", "secret_key"},
		"bindings": []map[string]any{
			{"name": "GREETING", "type": "plain_text", "text": "hello"},
			{"name": "AUTH", "type": "service", "service": "auth-worker", "entrypoint": "AuthRPC", "props": map[string]any{"role": "admin"}},
			{"name": "REDIS", "type": "custom_redis", "endpoint": "redis://redis:6379", "db": 0, "options": map[string]any{"prefix": "demo:"}},
		},
		"x_workerd_operator": map[string]any{"replicas": 2},
	}
	mpBody, mpCT := buildMultipartUpload(t, meta, "index.js", `export default { fetch() { return new Response("v1"); } }`)
	req, _ := http.NewRequest("PUT", base+"/accounts/local-dev/workers/scripts/demo?excludeScript=true", mpBody)
	req.Header.Set("Authorization", "Bearer test-tok")
	req.Header.Set("Content-Type", mpCT)
	putResp, err := http.DefaultClient.Do(req)
	if err != nil || putResp.StatusCode != 200 {
		t.Fatalf("PUT script failed: resp=%v err=%v", putResp, err)
	}
	putResp.Body.Close()

	// Verify stored worker preserved custom binding, service props, and unsafe metadata
	wk, err := st.GetWorker(t.Context(), "demo")
	if err != nil {
		t.Fatalf("GetWorker: %v", err)
	}
	if wk.Replicas != 2 {
		t.Fatalf("expected replicas=2 from [unsafe.metadata], got %d", wk.Replicas)
	}
	foundRedis := false
	foundSvcProps := false
	for _, b := range wk.Bindings {
		if b.Name == "REDIS" && b.Type == "custom_redis" && b.Config["endpoint"] == "redis://redis:6379" {
			foundRedis = true
		}
		if b.Name == "AUTH" && b.Type == "service" && b.Entrypoint == "AuthRPC" && b.Props["role"] == "admin" {
			foundSvcProps = true
		}
	}
	if !foundRedis || !foundSvcProps {
		t.Fatalf("bindings not preserved: %+v", wk.Bindings)
	}

	// Verify GET /workers/workers/demo returns real cluster URL
	resp, body = doJSON(t, "GET", base+"/accounts/local-dev/workers/workers/demo", "test-tok", nil)
	subURL := body["result"].(map[string]any)["subdomain"].(map[string]any)["url"].(string)
	if subURL != "http://demo.workers.k8s.example.com" {
		t.Fatalf("expected real cluster URL, got %q", subURL)
	}

	// 4. Put secret, then 2nd deploy via Path B (POST versions -> POST deployments -> PATCH script-settings)
	resp, _ = doJSON(t, "PUT", base+"/accounts/local-dev/workers/scripts/demo/secrets", "test-tok", map[string]any{
		"name": "API_KEY",
		"text": "s3cr3t",
		"type": "secret_text",
	})
	if resp.StatusCode != 200 {
		t.Fatalf("PUT secret failed: %d", resp.StatusCode)
	}

	mpBody2, mpCT2 := buildMultipartUpload(t, meta, "index.js", `export default { fetch() { return new Response("v2"); } }`)
	req2, _ := http.NewRequest("POST", base+"/accounts/local-dev/workers/scripts/demo/versions", mpBody2)
	req2.Header.Set("Authorization", "Bearer test-tok")
	req2.Header.Set("Content-Type", mpCT2)
	verResp, err := http.DefaultClient.Do(req2)
	if err != nil || verResp.StatusCode != 200 {
		t.Fatalf("POST versions failed: resp=%v err=%v", verResp, err)
	}
	var verEnv map[string]any
	_ = json.NewDecoder(verResp.Body).Decode(&verEnv)
	verResp.Body.Close()
	verID := verEnv["result"].(map[string]any)["id"].(string)

	resp, _ = doJSON(t, "POST", base+"/accounts/local-dev/workers/scripts/demo/deployments", "test-tok", map[string]any{
		"strategy": "percentage",
		"versions": []map[string]any{{"version_id": verID, "percentage": 100}},
	})
	if resp.StatusCode != 200 {
		t.Fatalf("POST deployments failed: %d", resp.StatusCode)
	}

	// Confirm secret survived Path B deploy via keep_bindings
	resp, body = doJSON(t, "GET", base+"/accounts/local-dev/workers/scripts/demo/secrets", "test-tok", nil)
	secList := body["result"].([]any)
	if len(secList) != 1 || secList[0].(map[string]any)["name"] != "API_KEY" {
		t.Fatalf("secret not preserved across Path B deploy: %+v", body)
	}

	// 5. Delete prerequisites & DELETE worker
	for _, p := range []string{
		"/accounts/local-dev/workers/scripts/demo/references",
		"/accounts/local-dev/workers/tails/by-consumer/demo",
		"/accounts/local-dev/workers/durable_objects/namespaces",
		"/accounts/local-dev/storage/kv/namespaces",
	} {
		resp, _ = doJSON(t, "GET", base+p, "test-tok", nil)
		if resp.StatusCode != 200 {
			t.Fatalf("GET %s expected 200, got %d", p, resp.StatusCode)
		}
	}
	resp, _ = doJSON(t, "DELETE", base+"/accounts/local-dev/workers/services/demo?force=true", "test-tok", nil)
	if resp.StatusCode != 200 {
		t.Fatalf("DELETE service failed: %d", resp.StatusCode)
	}
}

func TestTailWebSocketToleratesUnmaskedClientFrameAndStreamsEvents(t *testing.T) {
	ts, st := newTestServer(t)
	base := ts.URL + "/client/v4"

	// Create worker first
	mpBody, mpCT := buildMultipartUpload(t, map[string]any{"main_module": "index.js"}, "index.js", `export default { fetch() { return new Response("ok"); } }`)
	req, _ := http.NewRequest("PUT", base+"/accounts/local-dev/workers/scripts/tail-demo", mpBody)
	req.Header.Set("Authorization", "Bearer test-tok")
	req.Header.Set("Content-Type", mpCT)
	resp, err := http.DefaultClient.Do(req)
	if err != nil || resp.StatusCode != 200 {
		t.Fatalf("upload failed: %v", err)
	}
	resp.Body.Close()

	// Create tail session
	resp, body := doJSON(t, "POST", base+"/accounts/local-dev/workers/scripts/tail-demo/tails", "test-tok", map[string]any{
		"filters": []any{},
	})
	if resp.StatusCode != 200 {
		t.Fatalf("POST tails failed: %d %+v", resp.StatusCode, body)
	}
	resMap := body["result"].(map[string]any)
	wsURL := resMap["url"].(string)
	if !strings.HasPrefix(wsURL, "ws://") {
		t.Fatalf("expected ws:// URL, got %q", wsURL)
	}

	// Open raw TCP connection and perform RFC 6455 handshake with trace-v1 subprotocol
	addr := strings.TrimPrefix(ts.URL, "http://")
	wsPath := strings.TrimPrefix(wsURL, "ws://"+addr)
	conn, err := net.DialTimeout("tcp", addr, 3*time.Second)
	if err != nil {
		t.Fatalf("dial tcp: %v", err)
	}
	defer conn.Close()
	_ = conn.SetDeadline(time.Now().Add(5 * time.Second))

	var keyBytes [16]byte
	_, _ = rand.Read(keyBytes[:])
	wsKey := base64.StdEncoding.EncodeToString(keyBytes[:])

	upgradeReq := "GET " + wsPath + " HTTP/1.1\r\n" +
		"Host: " + addr + "\r\n" +
		"Upgrade: websocket\r\n" +
		"Connection: Upgrade\r\n" +
		"Sec-WebSocket-Key: " + wsKey + "\r\n" +
		"Sec-WebSocket-Version: 13\r\n" +
		"Sec-WebSocket-Protocol: trace-v1\r\n\r\n"
	if _, err := conn.Write([]byte(upgradeReq)); err != nil {
		t.Fatalf("write upgrade: %v", err)
	}

	br := bufio.NewReader(conn)
	statusLine, err := br.ReadString('\n')
	if err != nil || !strings.Contains(statusLine, "101 Switching Protocols") {
		t.Fatalf("expected 101 Switching Protocols, got %q (err=%v)", statusLine, err)
	}
	gotProto := ""
	for {
		line, err := br.ReadString('\n')
		if err != nil {
			t.Fatalf("read headers: %v", err)
		}
		if line == "\r\n" {
			break
		}
		if strings.HasPrefix(strings.ToLower(line), "sec-websocket-protocol:") {
			gotProto = strings.TrimSpace(strings.SplitN(line, ":", 2)[1])
		}
	}
	if gotProto != "trace-v1" {
		t.Fatalf("expected Sec-WebSocket-Protocol: trace-v1, got %q", gotProto)
	}

	// CRITICAL TEST: Send the EXACT unmasked (MASK=0) frame Wrangler sends on open:
	// 81 0f {"debug":false}
	debugPayload := []byte(`{"debug":false}`)
	unmaskedFrame := append([]byte{0x81, byte(len(debugPayload))}, debugPayload...)
	if _, err := conn.Write(unmaskedFrame); err != nil {
		t.Fatalf("write unmasked frame: %v", err)
	}

	// Send an unmasked Ping frame and verify Pong response
	pingPayload := []byte("ping1")
	pingFrame := append([]byte{0x89, byte(len(pingPayload))}, pingPayload...)
	if _, err := conn.Write(pingFrame); err != nil {
		t.Fatalf("write ping frame: %v", err)
	}
	op, payload := readRawServerWSFrame(t, br)
	if op != 0xA || string(payload) != "ping1" {
		t.Fatalf("expected Pong 'ping1', got op=0x%x payload=%q", op, string(payload))
	}

	// Publish a TailEventMessage and verify it streams down the WebSocket as a Text frame
	tailEvent := json.RawMessage(`{"outcome":"ok","scriptName":"tail-demo","logs":[{"message":["hello"],"level":"log","timestamp":1733680000000}],"exceptions":[],"eventTimestamp":1733680000000}`)
	st.PublishLocalTail("tail-demo", tailEvent)

	op, payload = readRawServerWSFrame(t, br)
	if op != 0x1 || !strings.Contains(string(payload), `"scriptName":"tail-demo"`) {
		t.Fatalf("expected text frame with tail event, got op=0x%x payload=%q", op, string(payload))
	}
}

func readRawServerWSFrame(t *testing.T, br *bufio.Reader) (byte, []byte) {
	t.Helper()
	var hdr [2]byte
	if _, err := io.ReadFull(br, hdr[:]); err != nil {
		t.Fatalf("read ws hdr: %v", err)
	}
	op := hdr[0] & 0x0F
	n := uint64(hdr[1] & 0x7F)
	switch n {
	case 126:
		var ext [2]byte
		_, _ = io.ReadFull(br, ext[:])
		n = uint64(binary.BigEndian.Uint16(ext[:]))
	case 127:
		var ext [8]byte
		_, _ = io.ReadFull(br, ext[:])
		n = binary.BigEndian.Uint64(ext[:])
	}
	buf := make([]byte, n)
	if _, err := io.ReadFull(br, buf); err != nil {
		t.Fatalf("read ws payload: %v", err)
	}
	return op, buf
}
