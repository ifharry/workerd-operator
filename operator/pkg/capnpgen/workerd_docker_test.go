package capnpgen

import (
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"

	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"

	"github.com/ifharry/workerd-operator/operator/api/v1alpha1"
)

const workerdTestImage = "docker.io/cloudflare/workerd:1.20261207.1"

// TestRealWorkerdDockerSmoke validates generated config.capnp, health socket (:8081),
// standard bindings (plain_text, secret_text, json, kv_namespace), custom wrapped Proxy
// binding ("workerd-operator:rpc-binding"), CRD custom clientShim binding, and operator-tail
// against the REAL official docker.io/cloudflare/workerd:1.20261207.1 container!
func TestRealWorkerdDockerSmoke(t *testing.T) {
	if _, err := exec.LookPath("docker"); err != nil {
		t.Skip("docker binary not found; skipping real workerd integration test")
	}
	if err := exec.Command("docker", "image", "inspect", workerdTestImage).Run(); err != nil {
		t.Skipf("workerd image %s not available locally; skipping: %v", workerdTestImage, err)
	}

	// Start a real HTTP mock Erlang RPC server on the host reachable via --network=host.
	var (
		mu         sync.Mutex
		tailEvents []map[string]any
		kvStore    = map[string]string{"greeting": "hello-from-kv"}
	)

	rpcServer := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if got := r.Header.Get("X-Workerd-Operator-Token"); got != "test-rpc-token" {
			http.Error(w, "missing/invalid operator token", http.StatusUnauthorized)
			return
		}

		// Native workerd kvNamespace calls GET /<key> with X-KV-Namespace header.
		if kvNS := r.Header.Get("X-KV-Namespace"); kvNS != "" && !strings.HasPrefix(r.URL.Path, "/rpc/") {
			key := strings.TrimPrefix(r.URL.Path, "/")
			mu.Lock()
			val, ok := kvStore[key]
			mu.Unlock()
			if !ok {
				http.NotFound(w, r)
				return
			}
			w.WriteHeader(http.StatusOK)
			_, _ = w.Write([]byte(val))
			return
		}

		switch r.URL.Path {
		case "/rpc/v1/binding/invoke":
			var req struct {
				Worker      string         `json:"worker"`
				Namespace   string         `json:"namespace"`
				BindingType string         `json:"binding_type"`
				BindingName string         `json:"binding_name"`
				Config      map[string]any `json:"config"`
				Method      string         `json:"method"`
				Args        []any          `json:"args"`
			}
			if err := json.NewDecoder(r.Body).Decode(&req); err != nil {
				http.Error(w, err.Error(), http.StatusBadRequest)
				return
			}
			w.Header().Set("Content-Type", "application/json")
			_ = json.NewEncoder(w).Encode(map[string]any{
				"ok": true,
				"result": map[string]any{
					"worker":       req.Worker,
					"binding_type": req.BindingType,
					"binding_name": req.BindingName,
					"method":       req.Method,
					"args":         req.Args,
					"prefix":       req.Config["prefix"],
				},
			})

		case "/rpc/v1/tail":
			var payload map[string]any
			if err := json.NewDecoder(r.Body).Decode(&payload); err == nil {
				mu.Lock()
				tailEvents = append(tailEvents, payload)
				mu.Unlock()
			}
			w.Header().Set("Content-Type", "application/json")
			_, _ = w.Write([]byte(`{"ok":true,"accepted":1}`))

		default:
			http.NotFound(w, r)
		}
	}))
	defer rpcServer.Close()

	rpcAddr := strings.TrimPrefix(rpcServer.URL, "http://")

	// Allocate two free ephemeral ports for workerd http & health sockets.
	httpPort := freePort(t)
	healthPort := freePort(t)

	workerJS := `import helper from "./helper.js";
export default {
  async fetch(request, env) {
    console.log("handling real workerd request", request.url);
    const echoRes = await env.ECHO.ping("hello", 42);
    const fancyRes = env.FANCY.greet("world");
    const kvVal = await env.MY_KV.get("greeting");
    return new Response(JSON.stringify({
      helper: helper(),
      appEnv: env.APP_ENV,
      secret: env.API_SECRET,
      jsonVal: env.CFG.feature,
      kvVal,
      echoRes,
      fancyRes,
    }), {
      status: 200,
      headers: { "content-type": "application/json" },
    });
  },
};
`
	helperJS := `export default function() { return "esm-sub-module-ok"; }`

	tailTrue := true
	worker := &v1alpha1.Worker{
		ObjectMeta: metav1.ObjectMeta{Name: "smoke-worker", Namespace: "default"},
		Spec: v1alpha1.WorkerSpec{
			ScriptName:        "smoke-worker",
			Format:            v1alpha1.WorkerFormatESM,
			MainModule:        "index.js",
			CompatibilityDate: "2026-10-01",
			ActiveVersionID:   "v-smoke-1",
			TailEnabled:       &tailTrue,
			Bindings: []v1alpha1.BindingSpec{
				{Name: "APP_ENV", Type: v1alpha1.BindingTypePlainText, Text: "integration"},
				{Name: "API_SECRET", Type: v1alpha1.BindingTypeSecretText},
				{Name: "CFG", Type: v1alpha1.BindingTypeJSON, JSON: `{"feature":"enabled"}`},
				{Name: "MY_KV", Type: v1alpha1.BindingTypeKVNamespace, NamespaceID: "ns-smoke"},
				{Name: "ECHO", Type: "custom_echo", Config: v1alpha1.MustJSON(map[string]any{"prefix": "smoke:"})},
				{Name: "FANCY", Type: "custom_fancy", Config: v1alpha1.MustJSON(map[string]any{"tag": "v1"})},
			},
		},
	}

	customBindings := map[string]*v1alpha1.CustomBinding{
		"custom_fancy": {
			Spec: v1alpha1.CustomBindingSpec{
				BindingType: "custom_fancy",
				Provider:    v1alpha1.CustomBindingProvider{Kind: "echo"},
				ClientShim:  `export default function(innerEnv) { return { greet(who) { return "fancy:" + innerEnv.meta.config.tag + ":" + who; } }; }`,
			},
		},
	}

	modules := []ModuleFile{
		{Name: "index.js", SafeKey: "index.js", Type: "esm", Data: []byte(workerJS)},
		{Name: "helper.js", SafeKey: "helper.js", Type: "esm", Data: []byte(helperJS)},
	}

	rendered, err := Render(RenderInput{
		Worker:          worker,
		Modules:         modules,
		Secrets:         map[string]string{"API_SECRET": "top-secret-42"},
		CustomBindings:  customBindings,
		RPCHTTPAddress:  rpcAddr,
		RPCAuthToken:    "test-rpc-token",
		BaseDir:         "/etc/workerd",
		HTTPAddress:     fmt.Sprintf("127.0.0.1:%d", httpPort),
		HealthAddress:   fmt.Sprintf("127.0.0.1:%d", healthPort),
		ShutdownDelayMs: 100,
	})
	if err != nil {
		t.Fatalf("Render failed: %v", err)
	}

	// Materialize config.capnp, extensions/, and modules/ into a temp directory readable by UID 65532.
	tmpDir := t.TempDir()
	if err := os.Chmod(tmpDir, 0o755); err != nil {
		t.Fatalf("chmod tmpDir: %v", err)
	}
	extDir := filepath.Join(tmpDir, "extensions")
	modDir := filepath.Join(tmpDir, "modules")
	if err := os.MkdirAll(extDir, 0o755); err != nil {
		t.Fatalf("mkdir extensions: %v", err)
	}
	if err := os.MkdirAll(modDir, 0o755); err != nil {
		t.Fatalf("mkdir modules: %v", err)
	}
	if err := os.WriteFile(filepath.Join(tmpDir, "config.capnp"), []byte(rendered.ConfigCapnp), 0o644); err != nil {
		t.Fatalf("write config.capnp: %v", err)
	}
	for name, data := range rendered.Extensions {
		if err := os.WriteFile(filepath.Join(extDir, name), data, 0o644); err != nil {
			t.Fatalf("write extension %s: %v", name, err)
		}
	}
	for _, m := range modules {
		if err := os.WriteFile(filepath.Join(modDir, m.SafeKey), m.Data, 0o644); err != nil {
			t.Fatalf("write module %s: %v", m.SafeKey, err)
		}
	}

	ctx, cancel := context.WithTimeout(context.Background(), 20*time.Second)
	defer cancel()

	containerName := fmt.Sprintf("workerd-capnpgen-test-%d", time.Now().UnixNano())
	var logs bytes.Buffer
	cmd := exec.CommandContext(ctx,
		"docker", "run", "--rm",
		"--name", containerName,
		"--network", "host",
		"-v", tmpDir+":/etc/workerd:ro",
		"--entrypoint", "/usr/local/bin/workerd",
		workerdTestImage,
		"serve", "/etc/workerd/config.capnp", "--verbose",
	)
	cmd.Stdout = &logs
	cmd.Stderr = &logs
	if err := cmd.Start(); err != nil {
		t.Fatalf("failed to start workerd container: %v", err)
	}
	t.Cleanup(func() {
		_ = exec.Command("docker", "rm", "-f", containerName).Run()
		_ = cmd.Wait()
	})

	// 1. Wait for dedicated health socket (:healthPort /healthz) to return 200 OK.
	healthURL := fmt.Sprintf("http://127.0.0.1:%d/healthz", healthPort)
	var healthBody []byte
	ready := false
	for i := 0; i < 40; i++ {
		resp, err := http.Get(healthURL)
		if err == nil {
			healthBody, _ = io.ReadAll(resp.Body)
			resp.Body.Close()
			if resp.StatusCode == http.StatusOK {
				ready = true
				break
			}
		}
		time.Sleep(150 * time.Millisecond)
	}
	if !ready {
		t.Fatalf("workerd health endpoint never became ready.\nconfig.capnp:\n%s\ncontainer logs:\n%s", rendered.ConfigCapnp, logs.String())
	}

	var healthJSON map[string]any
	if err := json.Unmarshal(healthBody, &healthJSON); err != nil {
		t.Fatalf("health response not JSON: %s", string(healthBody))
	}
	if healthJSON["ok"] != true || healthJSON["worker"] != "smoke-worker" || healthJSON["version"] != "v-smoke-1" {
		t.Fatalf("unexpected health response: %v", healthJSON)
	}

	// 2. Send a real HTTP request to the user Worker socket (:httpPort).
	workerURL := fmt.Sprintf("http://127.0.0.1:%d/hello", httpPort)
	resp, err := http.Get(workerURL)
	if err != nil {
		t.Fatalf("HTTP GET to worker failed: %v\nlogs:\n%s", err, logs.String())
	}
	body, _ := io.ReadAll(resp.Body)
	resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("expected 200 from worker, got %d: %s\nlogs:\n%s", resp.StatusCode, string(body), logs.String())
	}

	var result map[string]any
	if err := json.Unmarshal(body, &result); err != nil {
		t.Fatalf("failed to parse worker JSON response %q: %v", string(body), err)
	}

	if result["helper"] != "esm-sub-module-ok" {
		t.Errorf("expected helper=esm-sub-module-ok, got %v", result["helper"])
	}
	if result["appEnv"] != "integration" {
		t.Errorf("expected appEnv=integration, got %v", result["appEnv"])
	}
	if result["secret"] != "top-secret-42" {
		t.Errorf("expected secret=top-secret-42, got %v", result["secret"])
	}
	if result["jsonVal"] != "enabled" {
		t.Errorf("expected jsonVal=enabled, got %v", result["jsonVal"])
	}
	if result["kvVal"] != "hello-from-kv" {
		t.Errorf("expected kvVal=hello-from-kv, got %v", result["kvVal"])
	}
	if result["fancyRes"] != "fancy:v1:world" {
		t.Errorf("expected fancyRes=fancy:v1:world, got %v", result["fancyRes"])
	}
	echoMap, ok := result["echoRes"].(map[string]any)
	if !ok || echoMap["method"] != "ping" || echoMap["prefix"] != "smoke:" || echoMap["binding_type"] != "custom_echo" {
		t.Errorf("unexpected wrapped Proxy binding echoRes: %v", result["echoRes"])
	}

	// 3. Verify operator-tail delivered TraceItem batch asynchronously to Erlang RPC /rpc/v1/tail.
	tailDelivered := false
	for i := 0; i < 20; i++ {
		mu.Lock()
		n := len(tailEvents)
		mu.Unlock()
		if n > 0 {
			tailDelivered = true
			break
		}
		time.Sleep(100 * time.Millisecond)
	}
	if !tailDelivered {
		t.Errorf("expected operator-tail to deliver at least one event to /rpc/v1/tail\nlogs:\n%s", logs.String())
	}
}

func TestRealWorkerdLegacySWAndModuleTypes(t *testing.T) {
	if _, err := exec.LookPath("docker"); err != nil {
		t.Skip("docker binary not found; skipping real workerd integration test")
	}
	if err := exec.Command("docker", "image", "inspect", workerdTestImage).Run(); err != nil {
		t.Skipf("workerd image %s not available locally; skipping: %v", workerdTestImage, err)
	}

	// 1. Test legacy Service Worker format (format: "sw") + data binding.
	httpPort := freePort(t)
	healthPort := freePort(t)
	tailFalse := false
	swWorker := &v1alpha1.Worker{
		ObjectMeta: metav1.ObjectMeta{Name: "legacy-sw", Namespace: "default"},
		Spec: v1alpha1.WorkerSpec{
			Format:            v1alpha1.WorkerFormatSW,
			MainModule:        "sw.js",
			CompatibilityDate: "2026-10-01",
			TailEnabled:       &tailFalse,
			Bindings: []v1alpha1.BindingSpec{
				{Name: "GREETING", Type: v1alpha1.BindingTypePlainText, Text: "hi-sw"},
				{Name: "RAW", Type: v1alpha1.BindingTypeData, Data: "base64:YWJj"},
			},
		},
	}
	swCode := `addEventListener("fetch", event => {
  const txt = new TextDecoder().decode(RAW);
  event.respondWith(new Response(GREETING + ":" + txt));
});`
	swMods := []ModuleFile{{Name: "sw.js", SafeKey: "sw.js", Type: "esm", Data: []byte(swCode)}}
	rendered, err := Render(RenderInput{
		Worker:          swWorker,
		Modules:         swMods,
		HTTPAddress:     fmt.Sprintf("127.0.0.1:%d", httpPort),
		HealthAddress:   fmt.Sprintf("127.0.0.1:%d", healthPort),
		ShutdownDelayMs: 100,
	})
	if err != nil {
		t.Fatalf("Render SW failed: %v", err)
	}

	tmpDir := t.TempDir()
	_ = os.Chmod(tmpDir, 0o755)
	_ = os.MkdirAll(filepath.Join(tmpDir, "extensions"), 0o755)
	_ = os.MkdirAll(filepath.Join(tmpDir, "modules"), 0o755)
	_ = os.WriteFile(filepath.Join(tmpDir, "config.capnp"), []byte(rendered.ConfigCapnp), 0o644)
	for name, data := range rendered.Extensions {
		_ = os.WriteFile(filepath.Join(tmpDir, "extensions", name), data, 0o644)
	}
	for _, m := range swMods {
		_ = os.WriteFile(filepath.Join(tmpDir, "modules", m.SafeKey), m.Data, 0o644)
	}

	ctx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
	defer cancel()
	containerName := fmt.Sprintf("workerd-sw-test-%d", time.Now().UnixNano())
	var logs bytes.Buffer
	cmd := exec.CommandContext(ctx,
		"docker", "run", "--rm",
		"--name", containerName,
		"--network", "host",
		"-v", tmpDir+":/etc/workerd:ro",
		"--entrypoint", "/usr/local/bin/workerd",
		workerdTestImage,
		"serve", "/etc/workerd/config.capnp",
	)
	cmd.Stdout = &logs
	cmd.Stderr = &logs
	if err := cmd.Start(); err != nil {
		t.Fatalf("start sw workerd failed: %v", err)
	}
	t.Cleanup(func() {
		_ = exec.Command("docker", "rm", "-f", containerName).Run()
		_ = cmd.Wait()
	})

	ready := false
	for i := 0; i < 40; i++ {
		if resp, err := http.Get(fmt.Sprintf("http://127.0.0.1:%d/healthz", healthPort)); err == nil {
			resp.Body.Close()
			if resp.StatusCode == http.StatusOK {
				ready = true
				break
			}
		}
		time.Sleep(100 * time.Millisecond)
	}
	if !ready {
		t.Fatalf("SW workerd not ready\nlogs:\n%s", logs.String())
	}

	resp, err := http.Get(fmt.Sprintf("http://127.0.0.1:%d/", httpPort))
	if err != nil {
		t.Fatalf("SW GET failed: %v", err)
	}
	body, _ := io.ReadAll(resp.Body)
	resp.Body.Close()
	if string(body) != "hi-sw:abc" {
		t.Fatalf("expected 'hi-sw:abc', got %q (status %d)", string(body), resp.StatusCode)
	}
}

// TestRealWorkerdAllNativeBindings executes a single real Worker exercising EVERY native
// Cloudflare binding type (Durable Objects, KV, R2, D1, Queue producer+consumer, Analytics Engine,
// RateLimit, Hyperdrive, CryptoKey, Wasm, Assets, Cron /__scheduled, Service binding with
// entrypoint+props, and Custom wrapped binding) LIVE inside docker.io/cloudflare/workerd:1.20261207.1!
func TestRealWorkerdAllNativeBindings(t *testing.T) {
	if _, err := exec.LookPath("docker"); err != nil {
		t.Skip("docker binary not found; skipping real workerd integration test")
	}
	if err := exec.Command("docker", "image", "inspect", workerdTestImage).Run(); err != nil {
		t.Skipf("workerd image %s not available locally; skipping: %v", workerdTestImage, err)
	}

	var (
		mu              sync.Mutex
		r2Objects       = map[string][]byte{}
		analyticsEvents []map[string]any
		queueMessages   []string
		rateLimitCalls  int
	)

	// Mock downstream Worker for Service binding (checks X-Workerd-Entrypoint & X-Workerd-Props).
	svcTarget := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		_ = json.NewEncoder(w).Encode(map[string]any{
			"entrypoint": r.Header.Get("X-Workerd-Entrypoint"),
			"props":      r.Header.Get("X-Workerd-Props"),
			"path":       r.URL.Path,
		})
	}))
	defer svcTarget.Close()
	svcTargetAddr := strings.TrimPrefix(svcTarget.URL, "http://")

	// Mock Erlang RPC HTTP bridge serving KV, R2, D1, Queue, Analytics, RateLimit, Custom Binding, and Tail.
	rpcServer := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Header.Get("X-Workerd-Operator-Token") != "p4-token" {
			http.Error(w, "unauthorized", http.StatusUnauthorized)
			return
		}
		// Native workerd KV ExternalServer
		if r.Header.Get("X-KV-Namespace") != "" && !strings.HasPrefix(r.URL.Path, "/rpc/") {
			w.WriteHeader(http.StatusOK)
			_, _ = w.Write([]byte("kv-value-p4"))
			return
		}
		// Native workerd Queue ExternalServer (POST /message or /batch)
		if r.Header.Get("X-Queue-Name") != "" && !strings.HasPrefix(r.URL.Path, "/rpc/") {
			raw, _ := io.ReadAll(r.Body)
			mu.Lock()
			queueMessages = append(queueMessages, string(raw))
			mu.Unlock()
			w.Header().Set("Content-Type", "application/json")
			_, _ = w.Write([]byte(`{"ok":true,"metadata":{"metrics":{"backlogCount":1,"backlogBytes":16,"oldestMessageTimestamp":0}}}`))
			return
		}

		p := r.URL.Path
		switch {
		case strings.HasPrefix(p, "/rpc/v1/r2/media/objects/"):
			key := strings.TrimPrefix(p, "/rpc/v1/r2/media/objects/")
			switch r.Method {
			case http.MethodPut:
				data, _ := io.ReadAll(r.Body)
				mu.Lock()
				r2Objects[key] = data
				mu.Unlock()
				w.Header().Set("Content-Type", "application/json")
				_ = json.NewEncoder(w).Encode(map[string]any{"ok": true, "result": map[string]any{"key": key, "size": len(data), "etag": "e1"}})
			case http.MethodGet:
				mu.Lock()
				data, ok := r2Objects[key]
				mu.Unlock()
				if !ok {
					http.NotFound(w, r)
					return
				}
				w.Header().Set("ETag", "e1")
				w.WriteHeader(http.StatusOK)
				_, _ = w.Write(data)
			case http.MethodHead:
				mu.Lock()
				_, ok := r2Objects[key]
				mu.Unlock()
				if !ok {
					http.NotFound(w, r)
					return
				}
				w.Header().Set("ETag", "e1")
				w.WriteHeader(http.StatusOK)
			case http.MethodDelete:
				mu.Lock()
				delete(r2Objects, key)
				mu.Unlock()
				w.WriteHeader(http.StatusOK)
			}

		case p == "/rpc/v1/r2/media/objects":
			mu.Lock()
			objs := make([]map[string]any, 0, len(r2Objects))
			for k, v := range r2Objects {
				objs = append(objs, map[string]any{"key": k, "size": len(v), "etag": "e1"})
			}
			mu.Unlock()
			w.Header().Set("Content-Type", "application/json")
			_ = json.NewEncoder(w).Encode(map[string]any{"ok": true, "result": map[string]any{"objects": objs, "truncated": false}})

		case p == "/rpc/v1/d1/app-db/query":
			var req struct {
				SQL    string `json:"sql"`
				Params []any  `json:"params"`
			}
			_ = json.NewDecoder(r.Body).Decode(&req)
			w.Header().Set("Content-Type", "application/json")
			_ = json.NewEncoder(w).Encode(map[string]any{
				"ok": true,
				"result": map[string]any{
					"success": true,
					"results": []map[string]any{{"id": 1, "name": "alice", "paramCount": len(req.Params)}},
					"meta":    map[string]any{"changes": 0},
				},
			})

		case p == "/rpc/v1/analytics/reqs/write":
			var pt map[string]any
			_ = json.NewDecoder(r.Body).Decode(&pt)
			mu.Lock()
			analyticsEvents = append(analyticsEvents, pt)
			mu.Unlock()
			w.Header().Set("Content-Type", "application/json")
			_, _ = w.Write([]byte(`{"ok":true,"metadata":{"metrics":{"backlogCount":1,"backlogBytes":16,"oldestMessageTimestamp":0}}}`))

		case p == "/rpc/v1/ratelimit/rl-main/check":
			mu.Lock()
			rateLimitCalls++
			allowed := rateLimitCalls <= 1
			mu.Unlock()
			w.Header().Set("Content-Type", "application/json")
			_ = json.NewEncoder(w).Encode(map[string]any{"ok": true, "result": map[string]any{"success": allowed, "remaining": 0}})

		case p == "/rpc/v1/binding/invoke":
			w.Header().Set("Content-Type", "application/json")
			_, _ = w.Write([]byte(`{"ok":true,"result":{"custom":"works"}}`))

		case p == "/rpc/v1/tail":
			w.Header().Set("Content-Type", "application/json")
			_, _ = w.Write([]byte(`{"ok":true,"accepted":1}`))

		default:
			http.NotFound(w, r)
		}
	}))
	defer rpcServer.Close()
	rpcAddr := strings.TrimPrefix(rpcServer.URL, "http://")

	// Minimal valid WebAssembly module exporting add(i32, i32) -> i32.
	wasmBytes := []byte{
		0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00,
		0x01, 0x07, 0x01, 0x60, 0x02, 0x7f, 0x7f, 0x01, 0x7f,
		0x03, 0x02, 0x01, 0x00,
		0x07, 0x07, 0x01, 0x03, 0x61, 0x64, 0x64, 0x00, 0x00,
		0x0a, 0x09, 0x01, 0x07, 0x00, 0x20, 0x00, 0x20, 0x01, 0x6a, 0x0b,
	}

	workerJS := `import addWasm from "./add.wasm";

export class Counter {
  constructor(state) { this.state = state; }
  async fetch() {
    let n = (await this.state.storage.get("n")) || 0;
    n += 1;
    await this.state.storage.put("n", n);
    return new Response(String(n));
  }
}

export default {
  async fetch(request, env, ctx) {
    // 1. Durable Object (native in-isolate state)
    const doId = env.COUNTER.idFromName("global");
    const doCount = await (await env.COUNTER.get(doId).fetch("http://do/")).text();

    // 2. KV
    const kvVal = await env.MY_KV.get("k1");

    // 3. R2 put/get/list
    await env.MY_R2.put("doc.txt", "hello-r2");
    const r2Obj = await env.MY_R2.get("doc.txt");
    const r2Text = r2Obj ? await r2Obj.text() : null;
    const r2List = await env.MY_R2.list();

    // 4. D1 prepare/bind/first
    const d1Row = await env.MY_D1.prepare("SELECT * FROM users WHERE id = ?").bind(1).first();

    // 5. Queue send
    await env.MY_QUEUE.send({ job: "resize" });

    // 6. Analytics Engine
    ctx.waitUntil(env.MY_AE.writeDataPoint({ blobs: ["p4"], doubles: [1.5], indexes: ["idx1"] }));

    // 7. RateLimit (call twice: 1st true, 2nd false)
    const rl1 = await env.MY_RL.limit({ key: "user-1" });
    const rl2 = await env.MY_RL.limit({ key: "user-1" });

    // 8. Hyperdrive
    const hdInfo = { host: env.MY_HD.host, port: env.MY_HD.port, db: env.MY_HD.database };

    // 9. CryptoKey (Web Crypto HMAC-SHA256)
    const sig = await crypto.subtle.sign("HMAC", env.HMAC_KEY, new TextEncoder().encode("payload"));

    // 10. Wasm module
    const wasmInst = await WebAssembly.instantiate(addWasm);
    const wasmSum = wasmInst.exports.add(19, 23);

    // 11. Static Assets
    const assetText = await (await env.ASSETS.fetch("http://assets/hello.txt")).text();

    // 12. Service Binding (with entrypoint + props)
    const svcRes = await (await env.AUTH_SVC.fetch("http://svc/verify")).json();

    // 13. Custom wrapped Proxy Binding
    const customRes = await env.ECHO.ping("p4");

    return new Response(JSON.stringify({
      doCount,
      kvVal,
      r2Text,
      r2Count: r2List.objects.length,
      d1Row,
      rl: [rl1.success, rl2.success],
      hdInfo,
      sigBytes: sig.byteLength,
      wasmSum,
      assetText,
      svcRes,
      customRes,
    }), { status: 200, headers: { "content-type": "application/json" } });
  },
  async scheduled(controller) {
    console.log("P4_CRON_EXECUTED", controller.cron, controller.scheduledTime);
  },
  async queue(batch) {
    console.log("P4_QUEUE_EXECUTED", batch.queue, batch.messages.length);
  },
};
`

	httpPort := freePort(t)
	healthPort := freePort(t)

	worker := &v1alpha1.Worker{
		ObjectMeta: metav1.ObjectMeta{Name: "p4-all-bindings", Namespace: "default"},
		Spec: v1alpha1.WorkerSpec{
			ScriptName:        "p4-all-bindings",
			Format:            v1alpha1.WorkerFormatESM,
			MainModule:        "index.js",
			CompatibilityDate: "2026-10-01",
			Crons:             []string{"*/5 * * * *"},
			QueueConsumers:    []v1alpha1.QueueConsumerSpec{{Queue: "jobs"}},
			Bindings: []v1alpha1.BindingSpec{
				{Name: "COUNTER", Type: v1alpha1.BindingTypeDurableObjectNamespace, ClassName: "Counter"},
				{Name: "MY_KV", Type: v1alpha1.BindingTypeKVNamespace, NamespaceID: "ns-p4"},
				{Name: "MY_R2", Type: v1alpha1.BindingTypeR2Bucket, BucketName: "media"},
				{Name: "MY_D1", Type: v1alpha1.BindingTypeD1, DatabaseID: "app-db"},
				{Name: "MY_QUEUE", Type: v1alpha1.BindingTypeQueue, QueueName: "jobs"},
				{Name: "MY_AE", Type: v1alpha1.BindingTypeAnalyticsEngine, Dataset: "reqs"},
				{Name: "MY_RL", Type: v1alpha1.BindingTypeRateLimit, NamespaceID: "rl-main", Simple: &v1alpha1.RateLimitSimpleSpec{Limit: 1, Period: 60}},
				{Name: "MY_HD", Type: v1alpha1.BindingTypeHyperdrive, ID: "hd-1", Config: v1alpha1.MustJSON(map[string]any{"connectionString": "postgres://app:pw@pg.internal:5432/prod"})},
				{Name: "HMAC_KEY", Type: v1alpha1.BindingTypeCryptoKey, CryptoKey: &v1alpha1.CryptoKeySpec{
					Format:    "hex",
					KeyData:   "0102030405060708",
					Algorithm: v1alpha1.MustJSON(map[string]any{"name": "HMAC", "hash": "SHA-256"}),
					Usages:    []string{"sign", "verify"},
				}},
				{Name: "ASSETS", Type: v1alpha1.BindingTypeAssets, Directory: "/etc/workerd/assets"},
				{Name: "AUTH_SVC", Type: v1alpha1.BindingTypeService, Service: svcTargetAddr, Entrypoint: "AuthEntrypoint", Props: v1alpha1.MustJSON(map[string]any{"tenant": "acme"})},
				{Name: "ECHO", Type: "custom_echo"},
			},
		},
	}

	modules := []ModuleFile{
		{Name: "index.js", SafeKey: "index.js", Type: "esm", Data: []byte(workerJS)},
		{Name: "add.wasm", SafeKey: "add.wasm", Type: "wasm", Data: wasmBytes},
	}

	rendered, err := Render(RenderInput{
		Worker:          worker,
		Modules:         modules,
		RPCHTTPAddress:  rpcAddr,
		RPCAuthToken:    "p4-token",
		HTTPAddress:     fmt.Sprintf("127.0.0.1:%d", httpPort),
		HealthAddress:   fmt.Sprintf("127.0.0.1:%d", healthPort),
		ShutdownDelayMs: 100,
	})
	if err != nil {
		t.Fatalf("Render all-bindings failed: %v", err)
	}

	tmpDir := t.TempDir()
	_ = os.Chmod(tmpDir, 0o755)
	_ = os.MkdirAll(filepath.Join(tmpDir, "extensions"), 0o755)
	_ = os.MkdirAll(filepath.Join(tmpDir, "modules"), 0o755)
	_ = os.MkdirAll(filepath.Join(tmpDir, "assets"), 0o755)
	_ = os.WriteFile(filepath.Join(tmpDir, "config.capnp"), []byte(rendered.ConfigCapnp), 0o644)
	_ = os.WriteFile(filepath.Join(tmpDir, "assets", "hello.txt"), []byte("static-asset-ok"), 0o644)
	for name, data := range rendered.Extensions {
		_ = os.WriteFile(filepath.Join(tmpDir, "extensions", name), data, 0o644)
	}
	for _, m := range modules {
		_ = os.WriteFile(filepath.Join(tmpDir, "modules", m.SafeKey), m.Data, 0o644)
	}

	ctx, cancel := context.WithTimeout(context.Background(), 20*time.Second)
	defer cancel()
	containerName := fmt.Sprintf("workerd-p4-all-%d", time.Now().UnixNano())
	var logs bytes.Buffer
	cmd := exec.CommandContext(ctx,
		"docker", "run", "--rm",
		"--name", containerName,
		"--network", "host",
		"-v", tmpDir+":/etc/workerd:ro",
		"--entrypoint", "/usr/local/bin/workerd",
		workerdTestImage,
		"serve", "/etc/workerd/config.capnp", "--verbose",
	)
	cmd.Stdout = &logs
	cmd.Stderr = &logs
	if err := cmd.Start(); err != nil {
		t.Fatalf("start p4 workerd failed: %v", err)
	}
	t.Cleanup(func() {
		_ = exec.Command("docker", "rm", "-f", containerName).Run()
		_ = cmd.Wait()
	})

	// Wait for /healthz.
	ready := false
	for i := 0; i < 40; i++ {
		if resp, err := http.Get(fmt.Sprintf("http://127.0.0.1:%d/healthz", healthPort)); err == nil {
			resp.Body.Close()
			if resp.StatusCode == http.StatusOK {
				ready = true
				break
			}
		}
		time.Sleep(100 * time.Millisecond)
	}
	if !ready {
		t.Fatalf("p4 workerd never became ready\nconfig.capnp:\n%s\nlogs:\n%s", rendered.ConfigCapnp, logs.String())
	}

	// Execute Worker request exercising all 13 bindings!
	resp, err := http.Get(fmt.Sprintf("http://127.0.0.1:%d/", httpPort))
	if err != nil {
		t.Fatalf("HTTP GET failed: %v\nlogs:\n%s", err, logs.String())
	}
	body, _ := io.ReadAll(resp.Body)
	resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("expected 200, got %d: %s\nlogs:\n%s", resp.StatusCode, string(body), logs.String())
	}

	var got map[string]any
	if err := json.Unmarshal(body, &got); err != nil {
		t.Fatalf("invalid JSON %q: %v", string(body), err)
	}
	if got["doCount"] != "1" {
		t.Errorf("expected doCount=1, got %v", got["doCount"])
	}
	if got["kvVal"] != "kv-value-p4" {
		t.Errorf("expected kvVal=kv-value-p4, got %v", got["kvVal"])
	}
	if got["r2Text"] != "hello-r2" || got["r2Count"] != float64(1) {
		t.Errorf("unexpected R2 result: text=%v count=%v", got["r2Text"], got["r2Count"])
	}
	if d1Map, ok := got["d1Row"].(map[string]any); !ok || d1Map["name"] != "alice" {
		t.Errorf("unexpected D1 result: %v", got["d1Row"])
	}
	if rlSlice, ok := got["rl"].([]any); !ok || len(rlSlice) != 2 || rlSlice[0] != true || rlSlice[1] != false {
		t.Errorf("expected RateLimit [true, false], got %v", got["rl"])
	}
	if hdMap, ok := got["hdInfo"].(map[string]any); !ok || hdMap["host"] != "pg.internal" || hdMap["db"] != "prod" {
		t.Errorf("unexpected Hyperdrive result: %v", got["hdInfo"])
	}
	if got["sigBytes"] != float64(32) {
		t.Errorf("expected 32-byte HMAC-SHA256 signature, got %v", got["sigBytes"])
	}
	if got["wasmSum"] != float64(42) {
		t.Errorf("expected wasmSum=42, got %v", got["wasmSum"])
	}
	if got["assetText"] != "static-asset-ok" {
		t.Errorf("expected assetText=static-asset-ok, got %v", got["assetText"])
	}
	if svcMap, ok := got["svcRes"].(map[string]any); !ok || svcMap["entrypoint"] != "AuthEntrypoint" || svcMap["props"] == "" {
		t.Errorf("unexpected Service binding result: %v", got["svcRes"])
	}
	if customMap, ok := got["customRes"].(map[string]any); !ok || customMap["custom"] != "works" {
		t.Errorf("unexpected Custom binding result: %v", got["customRes"])
	}

	// Second request confirms Durable Object state incremented 1 -> 2!
	resp2, err := http.Get(fmt.Sprintf("http://127.0.0.1:%d/", httpPort))
	if err == nil {
		b2, _ := io.ReadAll(resp2.Body)
		resp2.Body.Close()
		var got2 map[string]any
		_ = json.Unmarshal(b2, &got2)
		if got2["doCount"] != "2" {
			t.Errorf("expected second DO count=2, got %v", got2["doCount"])
		}
	}

	// Verify Cron /__workerd_cron dispatch triggers scheduled()!
	cronResp, err := http.Post(
		fmt.Sprintf("http://127.0.0.1:%d/__workerd_cron", httpPort),
		"application/json",
		strings.NewReader(`{"cron":"*/5 * * * *","scheduledTime":1765220000000}`),
	)
	if err != nil {
		t.Fatalf("cron dispatch failed: %v", err)
	}
	cronBody, _ := io.ReadAll(cronResp.Body)
	cronResp.Body.Close()
	if cronResp.StatusCode != http.StatusOK || !strings.Contains(string(cronBody), `"ok":true`) {
		t.Fatalf("unexpected cron response %d: %s", cronResp.StatusCode, string(cronBody))
	}

	// Verify Queue consumer /__workerd_queue dispatch triggers queue()!
	qResp, err := http.Post(
		fmt.Sprintf("http://127.0.0.1:%d/__workerd_queue", httpPort),
		"application/json",
		strings.NewReader(`{"queue":"jobs","messages":[{"id":"m1","timestamp":1765220000000,"body":{"job":"resize"}}]}`),
	)
	if err != nil {
		t.Fatalf("queue consumer dispatch failed: %v", err)
	}
	qBody, _ := io.ReadAll(qResp.Body)
	qResp.Body.Close()
	if qResp.StatusCode != http.StatusOK || !strings.Contains(string(qBody), `"delivered":1`) {
		t.Fatalf("unexpected queue consumer response %d: %s", qResp.StatusCode, string(qBody))
	}

	// Verify Queue producer & Analytics Engine deliveries reached mock Erlang RPC!
	mu.Lock()
	qCount := len(queueMessages)
	aeCount := len(analyticsEvents)
	mu.Unlock()
	if qCount == 0 {
		t.Errorf("expected at least 1 Queue producer message delivered to Erlang RPC")
	}
	if aeCount == 0 {
		t.Errorf("expected at least 1 Analytics Engine writeDataPoint delivered to Erlang RPC")
	}
}

func freePort(t *testing.T) int {
	t.Helper()
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatalf("allocate free port: %v", err)
	}
	defer ln.Close()
	return ln.Addr().(*net.TCPAddr).Port
}
