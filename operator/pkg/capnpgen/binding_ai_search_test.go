package capnpgen

import (
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"

	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"

	"github.com/ifharry/workerd-operator/operator/api/v1alpha1"
)

func TestAISearchBindingRegistration(t *testing.T) {
	byKey, ok := LookupNativeBindingByKey("ai_search")
	if !ok {
		t.Fatal("expected ai_search plugin to self-register via init()")
	}
	if byKey.Key() != "ai_search" {
		t.Fatalf("unexpected key: %q", byKey.Key())
	}

	for _, wt := range []string{"ai_search", "ai_search_namespace"} {
		if _, ok := LookupNativeBinding(wt); !ok {
			t.Fatalf("expected LookupNativeBinding(%q) to succeed", wt)
		}
		if got := CanonicalBindingKey(wt); got != "ai_search" {
			t.Fatalf("expected CanonicalBindingKey(%q) == %q, got %q", wt, "ai_search", got)
		}
	}
}

func TestAISearchBindingDisabledRejection(t *testing.T) {
	baseModules := []ModuleFile{
		{Name: "index.js", Type: "esm", Data: []byte(`export default { fetch() { return new Response("ok"); } }`)},
	}

	makeWorker := func(bindingType string) *v1alpha1.Worker {
		return &v1alpha1.Worker{
			ObjectMeta: metav1.ObjectMeta{Name: "rag-app", Namespace: "prod"},
			Spec: v1alpha1.WorkerSpec{
				Bindings: []v1alpha1.BindingSpec{
					{Name: "AI_SEARCH", Type: bindingType, InstanceName: "docs-rag"},
				},
			},
		}
	}

	// 1. Disabled via BINDING_AI_SEARCH_ENABLED=false
	t.Run("env_var_disabled", func(t *testing.T) {
		t.Setenv("BINDING_AI_SEARCH_ENABLED", "false")
		if BindingEnabled("ai_search") {
			t.Fatal("expected BindingEnabled(\"ai_search\") == false")
		}
		for _, typ := range []string{"ai_search", "ai_search_namespace"} {
			_, err := Generate(RenderInput{
				Worker:         makeWorker(typ),
				Modules:        baseModules,
				RPCHTTPAddress: "workerd-rpc:8081",
			})
			disabledErr, ok := IsBindingDisabledError(err)
			if !ok {
				t.Fatalf("type=%q: expected *BindingDisabledError, got: %v", typ, err)
			}
			if disabledErr.Key != "ai_search" || disabledErr.BindingName != "AI_SEARCH" {
				t.Fatalf("type=%q: unexpected BindingDisabledError: %+v", typ, disabledErr)
			}
		}
	})

	// 2. Disabled via BINDINGS_CONFIG_JSON
	t.Run("json_config_disabled", func(t *testing.T) {
		t.Setenv("BINDINGS_CONFIG_JSON", `{"ai_search":{"enabled":false}}`)
		if BindingEnabled("ai_search") {
			t.Fatal("expected BindingEnabled(\"ai_search\") == false from BINDINGS_CONFIG_JSON")
		}
		_, err := Generate(RenderInput{
			Worker:         makeWorker("ai_search"),
			Modules:        baseModules,
			RPCHTTPAddress: "workerd-rpc:8081",
		})
		disabledErr, ok := IsBindingDisabledError(err)
		if !ok || disabledErr.Key != "ai_search" {
			t.Fatalf("expected *BindingDisabledError for ai_search, got: %v", err)
		}
	})

	// 3. Disabled via RenderInput.BindingToggles
	t.Run("binding_toggles_disabled", func(t *testing.T) {
		_, err := Generate(RenderInput{
			Worker:         makeWorker("ai_search_namespace"),
			Modules:        baseModules,
			BindingToggles: map[string]bool{"ai_search": false},
			RPCHTTPAddress: "workerd-rpc:8081",
		})
		disabledErr, ok := IsBindingDisabledError(err)
		if !ok || disabledErr.Key != "ai_search" {
			t.Fatalf("expected *BindingDisabledError for ai_search, got: %v", err)
		}
	})
}

func TestAISearchBindingRenderAndDeterministicCapnp(t *testing.T) {
	t.Setenv("BINDING_AI_SEARCH_ENABLED", "true")

	w := &v1alpha1.Worker{
		ObjectMeta: metav1.ObjectMeta{Name: "autorag-worker", Namespace: "ai-ns"},
		Spec: v1alpha1.WorkerSpec{
			ScriptName: "autorag-worker",
			MainModule: "index.js",
			Bindings: []v1alpha1.BindingSpec{
				{
					Name:         "MY_SEARCH",
					Type:         "ai_search",
					InstanceName: "docs-index",
				},
				{
					Name:      "AI_SEARCH",
					Type:      "ai_search_namespace",
					Namespace: "enterprise-rag",
					Config:    v1alpha1.MustJSON(map[string]any{"provider": "qdrant"}),
				},
			},
		},
	}

	in := RenderInput{
		Worker: w,
		Modules: []ModuleFile{
			{Name: "index.js", Type: "esm", Data: []byte(`export default { async fetch(req, env) { return Response.json(await env.MY_SEARCH.aiSearch({ query: "hello" })); } }`)},
		},
		RPCHTTPAddress: "workerd-rpc.workerd-system.svc.cluster.local:8081",
		RPCAuthToken:   "rpc-secret-token",
	}

	out1, err := Generate(in)
	if err != nil {
		t.Fatalf("Generate #1 failed: %v", err)
	}
	out2, err := Generate(in)
	if err != nil {
		t.Fatalf("Generate #2 failed: %v", err)
	}
	if out1.ConfigCapnp != out2.ConfigCapnp || out1.ConfigHash != out2.ConfigHash {
		t.Fatal("expected deterministic config.capnp output")
	}

	checks := []string{
		`name = "workerd-operator:ai-search-binding"`,
		`esModule = embed "extensions/ai-search-binding.js"`,
		`internal = true`,
		`name = "erlang-rpc"`,
		`address = "workerd-rpc.workerd-system.svc.cluster.local:8081"`,
		`X-Workerd-Operator-Token`,
		`rpc-secret-token`,
		`name = "MY_SEARCH"`,
		`name = "AI_SEARCH"`,
		`moduleName = "workerd-operator:ai-search-binding"`,
		`( name = "rpc", service = "erlang-rpc" )`,
		`\"instanceName\":\"docs-index\"`,
		`\"isNamespace\":false`,
		`\"isNamespace\":true`,
		`\"namespace\":\"enterprise-rag\"`,
		`\"provider\":\"qdrant\"`,
	}
	for _, want := range checks {
		if !strings.Contains(out1.ConfigCapnp, want) {
			t.Errorf("expected config.capnp to contain %q\n%s", want, out1.ConfigCapnp)
		}
	}

	shimBytes, ok := out1.Extensions[AISearchBindingFile]
	if !ok || len(shimBytes) == 0 {
		t.Fatalf("expected %q extension bytes in RenderOutput.Extensions", AISearchBindingFile)
	}
	shim := string(shimBytes)
	for _, method := range []string{
		"async search(",
		"async aiSearch(",
		"async chatCompletions(",
		"get(instanceName)",
		"async listInstances()",
		"/rpc/v1/native/ai_search/",
	} {
		if !strings.Contains(shim, method) {
			t.Errorf("expected JS shim to contain %q", method)
		}
	}

	// Missing RPCHTTPAddress returns a clear error.
	inNoRPC := in
	inNoRPC.RPCHTTPAddress = ""
	if _, err := Generate(inNoRPC); err == nil {
		t.Fatal("expected error when RPCHTTPAddress is empty")
	}
}

func TestAISearchBindingJSShimRuntimeBehavior(t *testing.T) {
	nodeBin, err := exec.LookPath("node")
	if err != nil {
		t.Skip("node not installed; skipping JS shim runtime execution test")
	}

	t.Setenv("BINDING_AI_SEARCH_ENABLED", "true")
	out, err := Generate(RenderInput{
		Worker: &v1alpha1.Worker{
			ObjectMeta: metav1.ObjectMeta{Name: "rag-worker", Namespace: "default"},
			Spec: v1alpha1.WorkerSpec{
				Bindings: []v1alpha1.BindingSpec{
					{Name: "AI_SEARCH", Type: "ai_search", InstanceName: "kb-main"},
				},
			},
		},
		Modules: []ModuleFile{
			{Name: "index.js", Type: "esm", Data: []byte(`export default { fetch() { return new Response("ok"); } }`)},
		},
		RPCHTTPAddress: "workerd-rpc:8081",
	})
	if err != nil {
		t.Fatalf("Generate failed: %v", err)
	}

	tmpDir := t.TempDir()
	shimPath := filepath.Join(tmpDir, "ai-search-binding.mjs")
	if err := os.WriteFile(shimPath, out.Extensions[AISearchBindingFile], 0o600); err != nil {
		t.Fatalf("write shim: %v", err)
	}

	harness := `
import assert from "node:assert/strict";
import createAISearchBinding from "./ai-search-binding.mjs";

const calls = [];
let nextStatus = 200;
let nextBody = null;

const rpc = {
  async fetch(url, init) {
    const parsedBody = JSON.parse(init.body || "{}");
    calls.push({ url, method: init.method, headers: init.headers, body: parsedBody });
    const status = nextStatus;
    const body = nextBody ?? { ok: true, result: { echo: parsedBody, url } };
    nextStatus = 200;
    nextBody = null;
    return {
      ok: status >= 200 && status < 300,
      status,
      async text() { return JSON.stringify(body); },
    };
  },
};

const binding = createAISearchBinding({
  rpc,
  meta: {
    worker: "rag-worker",
    namespace: "default",
    bindingName: "AI_SEARCH",
    bindingType: "ai_search",
    isNamespace: false,
    instanceName: "kb-main",
  },
});

// 1. Direct search({ query })
const s1 = await binding.search({ query: "edge compute", max_num_results: 3 });
assert.equal(calls[0].url, "http://erlang-rpc.internal/rpc/v1/native/ai_search/search");
assert.equal(calls[0].body.instance, "kb-main");
assert.equal(calls[0].body.query, "edge compute");
assert.equal(calls[0].body.max_num_results, 3);
assert.equal(s1.echo.query, "edge compute");

// 2. Direct aiSearch({ query, model })
await binding.aiSearch({ query: "what is workerd?", model: "@cf/meta/llama-3.1-8b-instruct" });
assert.equal(calls[1].url, "http://erlang-rpc.internal/rpc/v1/native/ai_search/ai_search");
assert.equal(calls[1].body.instance, "kb-main");
assert.equal(calls[1].body.query, "what is workerd?");

// 3. Namespace .get(instance).search(...) and .aiSearch(...)
const docsInst = binding.get("docs-v2");
assert.equal(docsInst.instanceName, "docs-v2");
await docsInst.search({ query: "routing" });
assert.equal(calls[2].url, "http://erlang-rpc.internal/rpc/v1/native/ai_search/search");
assert.equal(calls[2].body.instance, "docs-v2");

await docsInst.aiSearch({ query: "explain routing" });
assert.equal(calls[3].url, "http://erlang-rpc.internal/rpc/v1/native/ai_search/ai_search");
assert.equal(calls[3].body.instance, "docs-v2");

// 4. Namespace-style 2-arg call: chatCompletions(instance, params)
await binding.chatCompletions("support-kb", { messages: [{ role: "user", content: "hi" }] });
assert.equal(calls[4].url, "http://erlang-rpc.internal/rpc/v1/native/ai_search/chat_completions");
assert.equal(calls[4].body.instance, "support-kb");

// 5. listInstances()
await binding.listInstances();
assert.equal(calls[5].url, "http://erlang-rpc.internal/rpc/v1/native/ai_search/list_instances");

// 6. 412 downstream_not_configured error propagation
nextStatus = 412;
nextBody = { ok: false, error: { code: "downstream_not_configured", message: "Configure BINDING_AI_SEARCH_ENDPOINT" } };
await assert.rejects(
  () => binding.search({ query: "fail" }),
  (err) => err.status === 412 && err.code === "downstream_not_configured" && /BINDING_AI_SEARCH_ENDPOINT/.test(err.message)
);

console.log("SHIM_OK");
`
	harnessPath := filepath.Join(tmpDir, "harness.mjs")
	if err := os.WriteFile(harnessPath, []byte(harness), 0o600); err != nil {
		t.Fatalf("write harness: %v", err)
	}

	cmd := exec.Command(nodeBin, harnessPath)
	cmd.Dir = tmpDir
	output, err := cmd.CombinedOutput()
	if err != nil {
		t.Fatalf("node shim harness failed: %v\noutput:\n%s", err, string(output))
	}
	if !strings.Contains(string(output), "SHIM_OK") {
		t.Fatalf("expected SHIM_OK in output, got: %s", string(output))
	}
}
