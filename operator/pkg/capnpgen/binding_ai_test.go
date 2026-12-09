package capnpgen

import (
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"net/http/httptest"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"
	"time"

	apiextensionsv1 "k8s.io/apiextensions-apiserver/pkg/apis/apiextensions/v1"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"

	"github.com/ifharry/workerd-operator/operator/api/v1alpha1"
)

func TestAIBindingRegistration(t *testing.T) {
	plugin, ok := LookupNativeBinding("ai")
	if !ok {
		t.Fatal("expected 'ai' binding plugin to be auto-registered via init()")
	}
	if plugin.Key() != "ai" {
		t.Fatalf("expected plugin.Key() == 'ai', got %q", plugin.Key())
	}
	if byKey, ok := LookupNativeBindingByKey("ai"); !ok || byKey.Key() != "ai" {
		t.Fatal("expected LookupNativeBindingByKey('ai') to succeed")
	}
	if got := CanonicalBindingKey("ai"); got != "ai" {
		t.Fatalf("expected CanonicalBindingKey('ai') == 'ai', got %q", got)
	}
}

func TestAIBindingDisabledRejection(t *testing.T) {
	baseModules := []ModuleFile{
		{Name: "index.js", Type: "esm", Data: []byte(`export default { async fetch(_req, env) { return Response.json(await env.AI.run("@cf/meta/llama-3.1-8b-instruct", { prompt: "hi" })); } }`)},
	}
	worker := &v1alpha1.Worker{
		ObjectMeta: metav1.ObjectMeta{Name: "ai-worker", Namespace: "prod"},
		Spec: v1alpha1.WorkerSpec{
			ScriptName: "ai-worker",
			MainModule: "index.js",
			Bindings: []v1alpha1.BindingSpec{
				{Name: "AI", Type: "ai"},
			},
		},
	}

	// 1. Disabled via BINDING_AI_ENABLED=false
	t.Run("env var disabled", func(t *testing.T) {
		t.Setenv("BINDING_AI_ENABLED", "false")
		if BindingEnabled("ai") {
			t.Fatal("expected BindingEnabled('ai') == false when BINDING_AI_ENABLED=false")
		}
		_, err := Generate(RenderInput{
			Worker:         worker,
			Modules:        baseModules,
			RPCHTTPAddress: "workerd-rpc:8081",
		})
		disabledErr, ok := IsBindingDisabledError(err)
		if !ok {
			t.Fatalf("expected *BindingDisabledError, got: %v", err)
		}
		if disabledErr.Key != "ai" || disabledErr.BindingName != "AI" || disabledErr.BindingType != "ai" {
			t.Fatalf("unexpected BindingDisabledError: %+v", disabledErr)
		}
	})

	// 2. Disabled via BINDINGS_CONFIG_JSON
	t.Run("BINDINGS_CONFIG_JSON disabled", func(t *testing.T) {
		t.Setenv("BINDINGS_CONFIG_JSON", `{"ai":{"enabled":false}}`)
		if BindingEnabled("ai") {
			t.Fatal("expected BindingEnabled('ai') == false from BINDINGS_CONFIG_JSON")
		}
		_, err := Generate(RenderInput{
			Worker:         worker,
			Modules:        baseModules,
			RPCHTTPAddress: "workerd-rpc:8081",
		})
		disabledErr, ok := IsBindingDisabledError(err)
		if !ok || disabledErr.Key != "ai" {
			t.Fatalf("expected *BindingDisabledError for ai, got: %v", err)
		}
	})

	// 3. Disabled via WorkerdCluster BindingToggles
	t.Run("BindingToggles disabled", func(t *testing.T) {
		t.Setenv("BINDING_AI_ENABLED", "true")
		_, err := Generate(RenderInput{
			Worker:         worker,
			Modules:        baseModules,
			BindingToggles: map[string]bool{"ai": false},
			RPCHTTPAddress: "workerd-rpc:8081",
		})
		disabledErr, ok := IsBindingDisabledError(err)
		if !ok || disabledErr.Key != "ai" {
			t.Fatalf("expected *BindingDisabledError for ai via BindingToggles, got: %v", err)
		}
	})
}

func TestAIBindingRenderAndShim(t *testing.T) {
	t.Setenv("BINDING_AI_ENABLED", "true")

	worker := &v1alpha1.Worker{
		ObjectMeta: metav1.ObjectMeta{Name: "chat-worker", Namespace: "ai-ns"},
		Spec: v1alpha1.WorkerSpec{
			ScriptName: "chat-worker",
			MainModule: "index.js",
			Bindings: []v1alpha1.BindingSpec{
				{
					Name:   "AI",
					Type:   "ai",
					Config: &apiextensionsv1.JSON{Raw: []byte(`{"gateway":{"id":"default-gw"}}`)},
				},
			},
		},
	}
	modules := []ModuleFile{
		{Name: "index.js", Type: "esm", Data: []byte(`export default { async fetch(_req, env) { return Response.json(await env.AI.run("@cf/meta/llama-3.1-8b-instruct", { prompt: "hello" })); } }`)},
	}

	// Missing RPCHTTPAddress must fail cleanly.
	if _, err := Generate(RenderInput{Worker: worker, Modules: modules}); err == nil {
		t.Fatal("expected error when RPCHTTPAddress is omitted for ai binding")
	}

	out1, err := Generate(RenderInput{
		Worker:         worker,
		Modules:        modules,
		RPCHTTPAddress: "workerd-rpc.ai-ns.svc.cluster.local:8081",
		RPCAuthToken:   "rpc-secret-token",
	})
	if err != nil {
		t.Fatalf("Generate failed: %v", err)
	}

	out2, err := Generate(RenderInput{
		Worker:         worker,
		Modules:        modules,
		RPCHTTPAddress: "workerd-rpc.ai-ns.svc.cluster.local:8081",
		RPCAuthToken:   "rpc-secret-token",
	})
	if err != nil {
		t.Fatalf("second Generate failed: %v", err)
	}
	if out1.ConfigHash != out2.ConfigHash {
		t.Fatalf("expected deterministic ConfigHash, got %q != %q", out1.ConfigHash, out2.ConfigHash)
	}

	capnpChecks := []string{
		`name = "erlang-rpc"`,
		`X-Workerd-Operator-Token`,
		`rpc-secret-token`,
		`name = "workerd-operator:ai-binding"`,
		`esModule = embed "extensions/ai-binding.js"`,
		`internal = true`,
		`name = "AI"`,
		`moduleName = "workerd-operator:ai-binding"`,
		`( name = "rpc", service = "erlang-rpc" )`,
		`\"bindingName\":\"AI\"`,
		`\"worker\":\"chat-worker\"`,
		`\"namespace\":\"ai-ns\"`,
		`default-gw`,
	}
	for _, want := range capnpChecks {
		if !strings.Contains(out1.ConfigCapnp, want) {
			t.Errorf("expected config.capnp to contain %q\n%s", want, out1.ConfigCapnp)
		}
	}

	shimBytes, ok := out1.Extensions[AIBindingFile]
	if !ok || len(shimBytes) == 0 {
		t.Fatalf("expected extension %q to be emitted", AIBindingFile)
	}
	shim := string(shimBytes)
	shimChecks := []string{
		`export default function createAIBinding`,
		`http://erlang-rpc.internal/rpc/v1/native/ai`,
		`async run(model, inputs = {}, options = {})`,
		`async models(params = {})`,
		`gateway(gatewayId)`,
		`async getLog(id)`,
		`async patchLog(id, data = {})`,
		`async getUrl(provider)`,
		`downstream_not_configured`,
		`returnRawResponse`,
	}
	for _, want := range shimChecks {
		if !strings.Contains(shim, want) {
			t.Errorf("expected AI JS shim to contain %q", want)
		}
	}
}

func TestAIBindingWorkerdRuntime(t *testing.T) {
	if _, err := exec.LookPath("docker"); err != nil {
		t.Skip("docker binary not found; skipping real workerd AI binding test")
	}
	if err := exec.Command("docker", "image", "inspect", workerdTestImage).Run(); err != nil {
		t.Skipf("workerd image %s not available locally; skipping: %v", workerdTestImage, err)
	}

	t.Setenv("BINDING_AI_ENABLED", "true")

	rpcServer := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if got := r.Header.Get("X-Workerd-Operator-Token"); got != "ai-rpc-tok" {
			http.Error(w, "unauthorized", http.StatusUnauthorized)
			return
		}
		var body map[string]any
		_ = json.NewDecoder(r.Body).Decode(&body)
		w.Header().Set("Content-Type", "application/json")

		switch r.URL.Path {
		case "/rpc/v1/native/ai/run":
			model, _ := body["model"].(string)
			if model == "@cf/unconfigured/model" {
				w.WriteHeader(http.StatusPreconditionFailed)
				_ = json.NewEncoder(w).Encode(map[string]any{
					"ok": false,
					"error": map[string]any{
						"code":    "downstream_not_configured",
						"message": "Configure BINDING_AI_MODELS_JSON or BINDING_AI_BASE_URL",
					},
				})
				return
			}
			inputs, _ := body["inputs"].(map[string]any)
			if _, hasText := inputs["text"]; hasText {
				_ = json.NewEncoder(w).Encode(map[string]any{
					"ok": true,
					"result": map[string]any{
						"shape": []int{1, 3},
						"data":  [][]float64{{0.1, 0.2, 0.3}},
						"model": model,
					},
				})
				return
			}
			_ = json.NewEncoder(w).Encode(map[string]any{
				"ok": true,
				"result": map[string]any{
					"response": "hello from mock downstream",
					"model":    model,
					"usage":    map[string]any{"prompt_tokens": 5, "completion_tokens": 4, "total_tokens": 9},
				},
			})
		case "/rpc/v1/native/ai/models":
			_ = json.NewEncoder(w).Encode(map[string]any{
				"ok": true,
				"result": map[string]any{
					"models": []map[string]any{
						{"id": "@cf/meta/llama-3.1-8b-instruct", "provider": "openai"},
					},
					"count": 1,
				},
			})
		case "/rpc/v1/native/ai/gateway_log":
			_ = json.NewEncoder(w).Encode(map[string]any{
				"ok": true,
				"result": map[string]any{
					"id":         body["log_id"],
					"gateway_id": body["gateway_id"],
					"action":     body["action"],
				},
			})
		default:
			w.WriteHeader(http.StatusNotFound)
			_ = json.NewEncoder(w).Encode(map[string]any{"ok": false, "error": map[string]any{"code": "not_found", "message": "not found"}})
		}
	}))
	defer rpcServer.Close()

	httpPort := freePort(t)
	healthPort := freePort(t)
	rpcAddr := strings.TrimPrefix(rpcServer.URL, "http://")

	workerJS := `export default {
  async fetch(_req, env) {
    const chat = await env.AI.run("@cf/meta/llama-3.1-8b-instruct", { prompt: "hi" });
    const emb = await env.AI.run("@cf/baai/bge-base-en-v1.5", { text: ["hello"] });
    const models = await env.AI.models({ search: "llama" });
    const gw = env.AI.gateway("my-gw");
    const gwLog = await gw.getLog("log_1");
    const gwUrl = await gw.getUrl("openai");
    let unconfCode = "";
    let unconfStatus = 0;
    try {
      await env.AI.run("@cf/unconfigured/model", { prompt: "fail" });
    } catch (e) {
      unconfCode = e.code || "";
      unconfStatus = e.status || 0;
    }
    return Response.json({ chat, emb, models, gwLog, gwUrl, unconfCode, unconfStatus });
  }
};`

	out, err := Generate(RenderInput{
		Worker: &v1alpha1.Worker{
			ObjectMeta: metav1.ObjectMeta{Name: "ai-smoke", Namespace: "default"},
			Spec: v1alpha1.WorkerSpec{
				ScriptName: "ai-smoke",
				MainModule: "index.js",
				Bindings:   []v1alpha1.BindingSpec{{Name: "AI", Type: "ai"}},
			},
		},
		Modules:        []ModuleFile{{Name: "index.js", Type: "esm", Data: []byte(workerJS)}},
		RPCHTTPAddress: rpcAddr,
		RPCAuthToken:   "ai-rpc-tok",
		HTTPAddress:    fmt.Sprintf("127.0.0.1:%d", httpPort),
		HealthAddress:  fmt.Sprintf("127.0.0.1:%d", healthPort),
	})
	if err != nil {
		t.Fatalf("Generate failed: %v", err)
	}

	tmpDir := t.TempDir()
	if err := os.MkdirAll(filepath.Join(tmpDir, "modules"), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.MkdirAll(filepath.Join(tmpDir, "extensions"), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(tmpDir, "config.capnp"), []byte(out.ConfigCapnp), 0o644); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(tmpDir, "modules", "index.js"), []byte(workerJS), 0o644); err != nil {
		t.Fatal(err)
	}
	for name, content := range out.Extensions {
		if err := os.WriteFile(filepath.Join(tmpDir, "extensions", name), content, 0o644); err != nil {
			t.Fatal(err)
		}
	}

	ctx, cancel := context.WithTimeout(context.Background(), 20*time.Second)
	defer cancel()
	containerName := fmt.Sprintf("workerd-ai-binding-test-%d", time.Now().UnixNano())
	var stderr bytes.Buffer
	cmd := exec.CommandContext(ctx, "docker", "run", "--rm",
		"--name", containerName,
		"--network=host",
		"-v", tmpDir+":/etc/workerd:ro",
		"--entrypoint", "/usr/local/bin/workerd",
		workerdTestImage, "serve", "/etc/workerd/config.capnp")
	cmd.Stderr = &stderr
	if err := cmd.Start(); err != nil {
		t.Fatalf("start workerd container: %v", err)
	}
	stopped := false
	stopContainer := func() {
		if stopped {
			return
		}
		stopped = true
		_ = exec.Command("docker", "rm", "-f", containerName).Run()
		cancel()
		_ = cmd.Wait()
	}
	t.Cleanup(stopContainer)

	ready := false
	for i := 0; i < 40; i++ {
		resp, err := http.Get(fmt.Sprintf("http://127.0.0.1:%d/healthz", healthPort))
		if err == nil {
			resp.Body.Close()
			if resp.StatusCode == http.StatusOK {
				ready = true
				break
			}
		}
		time.Sleep(100 * time.Millisecond)
	}
	if !ready {
		stopContainer()
		t.Fatalf("workerd did not become ready: %s", stderr.String())
	}

	resp, err := http.Get(fmt.Sprintf("http://127.0.0.1:%d/", httpPort))
	if err != nil {
		t.Fatalf("GET worker failed: %v", err)
	}
	defer resp.Body.Close()
	raw, _ := io.ReadAll(resp.Body)
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("expected 200 from worker, got %d: %s", resp.StatusCode, string(raw))
	}

	var got map[string]any
	if err := json.Unmarshal(raw, &got); err != nil {
		t.Fatalf("unmarshal worker response: %v (%s)", err, string(raw))
	}
	chat, _ := got["chat"].(map[string]any)
	if chat["response"] != "hello from mock downstream" {
		t.Errorf("unexpected chat result: %v", chat)
	}
	emb, _ := got["emb"].(map[string]any)
	if emb["model"] != "@cf/baai/bge-base-en-v1.5" {
		t.Errorf("unexpected emb result: %v", emb)
	}
	models, _ := got["models"].([]any)
	if len(models) != 1 {
		t.Errorf("expected 1 model, got %v", models)
	}
	gwLog, _ := got["gwLog"].(map[string]any)
	if gwLog["id"] != "log_1" || gwLog["gateway_id"] != "my-gw" {
		t.Errorf("unexpected gwLog: %v", gwLog)
	}
	if gwUrl, _ := got["gwUrl"].(string); !strings.Contains(gwUrl, "/my-gw/openai") {
		t.Errorf("unexpected gwUrl: %q", gwUrl)
	}
	if got["unconfCode"] != "downstream_not_configured" || got["unconfStatus"] != float64(412) {
		t.Errorf("expected 412 downstream_not_configured error propagation, got code=%v status=%v", got["unconfCode"], got["unconfStatus"])
	}
}
