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

func freePort(t *testing.T) int {
	t.Helper()
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatalf("allocate free port: %v", err)
	}
	defer ln.Close()
	return ln.Addr().(*net.TCPAddr).Port
}
