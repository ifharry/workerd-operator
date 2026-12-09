package capnpgen

import (
	"encoding/json"
	"os/exec"
	"strings"
	"testing"

	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"

	"github.com/ifharry/workerd-operator/operator/api/v1alpha1"
)

func TestWorkerLoaderBindingRegistration(t *testing.T) {
	plugin, ok := LookupNativeBinding("worker_loader")
	if !ok {
		t.Fatal("expected worker_loader plugin to self-register via init()")
	}
	if plugin.Key() != WorkerLoaderBindingKey {
		t.Fatalf("expected Key()=%q, got %q", WorkerLoaderBindingKey, plugin.Key())
	}
	if got := CanonicalBindingKey("worker_loader"); got != WorkerLoaderBindingKey {
		t.Fatalf("expected CanonicalBindingKey(worker_loader)=%q, got %q", WorkerLoaderBindingKey, got)
	}
	byKey, ok := LookupNativeBindingByKey("worker_loader")
	if !ok || byKey.Key() != WorkerLoaderBindingKey {
		t.Fatal("expected LookupNativeBindingByKey(worker_loader) to succeed")
	}
	types := plugin.WranglerTypes()
	if len(types) != 1 || types[0] != "worker_loader" {
		t.Fatalf("unexpected WranglerTypes(): %v", types)
	}
}

func TestWorkerLoaderBindingRenderAndDeterminism(t *testing.T) {
	t.Setenv("BINDING_WORKER_LOADER_ENABLED", "")
	t.Setenv("BINDINGS_CONFIG_JSON", "")

	w := &v1alpha1.Worker{
		ObjectMeta: metav1.ObjectMeta{Name: "host-worker", Namespace: "prod"},
		Spec: v1alpha1.WorkerSpec{
			ScriptName:        "host-worker",
			MainModule:        "index.js",
			CompatibilityDate: "2026-10-15",
			ActiveVersionID:   "ver-wl-42",
			Bindings: []v1alpha1.BindingSpec{
				{
					Name:   "LOADER",
					Type:   WorkerLoaderBindingType,
					Config: v1alpha1.MustJSON(map[string]any{"maxCachedIsolates": 32}),
				},
			},
		},
	}

	in := RenderInput{
		Worker: w,
		Modules: []ModuleFile{
			{
				Name: "index.js",
				Type: "esm",
				Data: []byte(`export default { async fetch(req, env) { return env.LOADER.get("t1", () => ({ compatibilityDate: "2026-10-15", mainModule: "index.js", modules: { "index.js": "export default { fetch(){ return new Response('ok'); } }" } })).getEntrypoint().fetch(req); } };`),
			},
		},
		RPCHTTPAddress: "workerd-rpc.workerd-system.svc.cluster.local:8081",
		RPCAuthToken:   "wl-secret-token",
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
		t.Fatal("expected deterministic config.capnp output for worker_loader binding")
	}

	checks := []string{
		`name = "workerd-operator:worker_loader-binding"`,
		`esModule = embed "extensions/worker_loader-binding.js"`,
		`internal = true`,
		`name = "LOADER"`,
		`moduleName = "workerd-operator:worker_loader-binding"`,
		`( name = "rpc", service = "erlang-rpc" )`,
		`name = "erlang-rpc"`,
		`X-Workerd-Operator-Token`,
		`wl-secret-token`,
		`\"worker\":\"host-worker\"`,
		`\"namespace\":\"prod\"`,
		`\"bindingName\":\"LOADER\"`,
		`\"version\":\"ver-wl-42\"`,
		`\"compatibilityDate\":\"2026-10-15\"`,
		`\"maxCachedIsolates\":32`,
	}
	for _, want := range checks {
		if !strings.Contains(out1.ConfigCapnp, want) {
			t.Errorf("generated config.capnp missing %q\n--- config.capnp ---\n%s", want, out1.ConfigCapnp)
		}
	}

	shimBytes, ok := out1.Extensions[WorkerLoaderBindingFile]
	if !ok || len(shimBytes) == 0 {
		t.Fatalf("expected extension %q in RenderOutput.Extensions", WorkerLoaderBindingFile)
	}
	shim := string(shimBytes)
	shimChecks := []string{
		`/rpc/v1/native/worker_loader`,
		`get(id, getCodeCallback)`,
		`getEntrypoint`,
		`load(code)`,
		`evict(id)`,
		`list(options`,
		`globalOutbound`,
		`compatibilityDate`,
	}
	for _, want := range shimChecks {
		if !strings.Contains(shim, want) {
			t.Errorf("worker_loader JS shim missing %q", want)
		}
	}
}

func TestWorkerLoaderBindingDisabledErrors(t *testing.T) {
	baseModules := []ModuleFile{
		{Name: "index.js", Type: "esm", Data: []byte(`export default { fetch() { return new Response("ok"); } }`)},
	}
	worker := &v1alpha1.Worker{
		ObjectMeta: metav1.ObjectMeta{Name: "wl-disabled", Namespace: "default"},
		Spec: v1alpha1.WorkerSpec{
			Bindings: []v1alpha1.BindingSpec{
				{Name: "LOADER", Type: "worker_loader"},
			},
		},
	}

	t.Run("disabled via BINDING_WORKER_LOADER_ENABLED=false", func(t *testing.T) {
		t.Setenv("BINDING_WORKER_LOADER_ENABLED", "false")
		if BindingEnabled("worker_loader") {
			t.Fatal("expected BindingEnabled(worker_loader) == false")
		}
		_, err := Generate(RenderInput{
			Worker:         worker,
			Modules:        baseModules,
			RPCHTTPAddress: "workerd-rpc:8081",
		})
		disabledErr, ok := IsBindingDisabledError(err)
		if !ok {
			t.Fatalf("expected *BindingDisabledError, got %v", err)
		}
		if disabledErr.Key != "worker_loader" || disabledErr.BindingName != "LOADER" || disabledErr.BindingType != "worker_loader" {
			t.Fatalf("unexpected BindingDisabledError: %+v", disabledErr)
		}
	})

	t.Run("disabled via BINDINGS_CONFIG_JSON", func(t *testing.T) {
		t.Setenv("BINDING_WORKER_LOADER_ENABLED", "")
		t.Setenv("BINDINGS_CONFIG_JSON", `{"worker_loader":{"enabled":false}}`)
		if BindingEnabled("worker_loader") {
			t.Fatal("expected BindingEnabled(worker_loader) == false via BINDINGS_CONFIG_JSON")
		}
		_, err := Generate(RenderInput{
			Worker:         worker,
			Modules:        baseModules,
			RPCHTTPAddress: "workerd-rpc:8081",
		})
		disabledErr, ok := IsBindingDisabledError(err)
		if !ok || disabledErr.Key != "worker_loader" {
			t.Fatalf("expected *BindingDisabledError for worker_loader, got %v", err)
		}
	})

	t.Run("disabled via BindingToggles", func(t *testing.T) {
		t.Setenv("BINDING_WORKER_LOADER_ENABLED", "")
		t.Setenv("BINDINGS_CONFIG_JSON", "")
		_, err := Generate(RenderInput{
			Worker:         worker,
			Modules:        baseModules,
			BindingToggles: map[string]bool{"worker_loader": false},
			RPCHTTPAddress: "workerd-rpc:8081",
		})
		disabledErr, ok := IsBindingDisabledError(err)
		if !ok || disabledErr.Key != "worker_loader" {
			t.Fatalf("expected *BindingDisabledError via BindingToggles, got %v", err)
		}
	})

	t.Run("requires RPCHTTPAddress", func(t *testing.T) {
		t.Setenv("BINDING_WORKER_LOADER_ENABLED", "")
		t.Setenv("BINDINGS_CONFIG_JSON", "")
		_, err := Generate(RenderInput{
			Worker:  worker,
			Modules: baseModules,
		})
		if err == nil || !strings.Contains(err.Error(), "RPCHTTPAddress") {
			t.Fatalf("expected RPCHTTPAddress error, got %v", err)
		}
	})
}

func TestWorkerLoaderShimJSExecution(t *testing.T) {
	nodeBin, err := exec.LookPath("node")
	if err != nil {
		t.Skip("node not available in PATH; skipping JS shim runtime execution test")
	}

	shimJSON, err := json.Marshal(WorkerLoaderBindingShimJS)
	if err != nil {
		t.Fatalf("marshal shim: %v", err)
	}

	script := `
const shimSrc = ` + string(shimJSON) + `;
const dataUrl = "data:text/javascript;base64," + Buffer.from(shimSrc, "utf8").toString("base64");
const { default: createWorkerLoaderBinding } = await import(dataUrl);

const calls = [];
const cache = new Map();
const rpc = {
  async fetch(url, init) {
    const op = url.split("/").pop();
    const payload = JSON.parse(init.body || "{}");
    calls.push({ op, payload });
    if (op === "get") {
      return new Response(JSON.stringify({ ok: true, result: { found: cache.has(payload.id) } }), { status: 200 });
    }
    if (op === "load") {
      cache.set(payload.id, payload.code);
      return new Response(JSON.stringify({ ok: true, result: { loaded: true } }), { status: 200 });
    }
    if (op === "invoke") {
      if (payload.rpcMethod) {
        return new Response(JSON.stringify({
          ok: true,
          result: { result: { called: payload.rpcMethod, args: payload.rpcArgs, ep: payload.entrypoint, props: payload.props } }
        }), { status: 200 });
      }
      return new Response(JSON.stringify({
        ok: true,
        result: {
          status: 201,
          headers: { "content-type": "text/plain", "x-ep": payload.entrypoint },
          body: "hello:" + payload.id + ":" + payload.entrypoint + ":" + payload.request.method
        }
      }), { status: 200 });
    }
    if (op === "evict") {
      cache.delete(payload.id);
      return new Response(JSON.stringify({ ok: true, result: { evicted: true } }), { status: 200 });
    }
    if (op === "list") {
      return new Response(JSON.stringify({ ok: true, result: { workers: [...cache.keys()], count: cache.size } }), { status: 200 });
    }
    return new Response("not found", { status: 404 });
  }
};

const loader = createWorkerLoaderBinding({
  rpc,
  meta: { worker: "host", namespace: "default", bindingName: "LOADER", compatibilityDate: "2026-10-01" }
});

let callbackCount = 0;
const stub = loader.get("tenant-9", async () => {
  callbackCount++;
  return {
    compatibilityDate: "2026-10-15",
    mainModule: "index.js",
    modules: { "index.js": "export default { fetch() { return new Response('hi'); } }" },
    globalOutbound: null
  };
});

// Must be synchronous stub with id
if (stub.id !== "tenant-9") throw new Error("unexpected stub.id");
if (callbackCount !== 0) throw new Error("loaderFn must be lazy");

const res = await stub.getEntrypoint("AdminApi", { props: { role: "owner" } }).fetch("https://dyn.local/test", { method: "POST", body: "abc" });
if (res.status !== 201) throw new Error("unexpected status: " + res.status);
const text = await res.text();
if (text !== "hello:tenant-9:AdminApi:POST") throw new Error("unexpected text: " + text);
if (callbackCount !== 1) throw new Error("expected callbackCount=1, got " + callbackCount);

// Second call hits cache without re-running loaderFn
const rpcRes = await stub.getEntrypoint("AdminApi", { props: { role: "owner" } }).summarize("hello");
if (rpcRes.called !== "summarize" || rpcRes.args[0] !== "hello") throw new Error("unexpected rpcRes: " + JSON.stringify(rpcRes));
if (callbackCount !== 1) throw new Error("expected cached hit, callbackCount=" + callbackCount);

// Ephemeral load(code)
const ephRes = await loader.load({ mainModule: "index.js", modules: { "index.js": "export default {}" } }).fetch("https://dyn.local/eph");
if (ephRes.status !== 201) throw new Error("unexpected ephemeral status");
const ephCall = calls[calls.length - 1];
if (!ephCall.payload.ephemeral || !ephCall.payload.code) throw new Error("ephemeral payload missing flags");

console.log("SHIM_OK");
`

	cmd := exec.Command(nodeBin, "--input-type=module", "-e", script)
	out, err := cmd.CombinedOutput()
	if err != nil {
		t.Fatalf("node execution of worker_loader JS shim failed: %v\noutput:\n%s", err, string(out))
	}
	if !strings.Contains(string(out), "SHIM_OK") {
		t.Fatalf("expected SHIM_OK in node output, got:\n%s", string(out))
	}
}
