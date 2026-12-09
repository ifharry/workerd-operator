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

func TestDispatcherBindingRegistration(t *testing.T) {
	p1, ok := LookupNativeBinding(BindingTypeDispatchNamespace)
	if !ok {
		t.Fatalf("expected %q to be registered via init()", BindingTypeDispatchNamespace)
	}
	if p1.Key() != DispatcherBindingKey {
		t.Fatalf("expected key %q, got %q", DispatcherBindingKey, p1.Key())
	}

	if _, ok := LookupNativeBinding("dispatcher"); !ok {
		t.Fatal("expected canonical key 'dispatcher' to resolve via LookupNativeBinding")
	}
	if _, ok := LookupNativeBindingByKey("dispatcher"); !ok {
		t.Fatal("expected LookupNativeBindingByKey('dispatcher') to succeed")
	}
	if got := CanonicalBindingKey("dispatch_namespace"); got != "dispatcher" {
		t.Fatalf("expected CanonicalBindingKey('dispatch_namespace') = 'dispatcher', got %q", got)
	}
}

func TestDispatcherBindingRenderCapnpAndShim(t *testing.T) {
	t.Setenv("BINDING_DISPATCHER_ENABLED", "")
	t.Setenv("BINDINGS_CONFIG_JSON", "")

	w := &v1alpha1.Worker{
		ObjectMeta: metav1.ObjectMeta{Name: "platform-router", Namespace: "prod"},
		Spec: v1alpha1.WorkerSpec{
			ScriptName:        "platform-router",
			MainModule:        "index.js",
			CompatibilityDate: "2026-10-01",
			Bindings: []v1alpha1.BindingSpec{
				{
					Name:      "DISPATCHER",
					Type:      BindingTypeDispatchNamespace,
					Namespace: "customer-workers",
					Config: v1alpha1.MustJSON(map[string]any{
						"outbound": map[string]any{
							"service":    "egress-guard",
							"parameters": []string{"customer_id"},
						},
						"limits": map[string]any{
							"cpuMs":       50,
							"subRequests": 20,
						},
					}),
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
				Data: []byte(`export default { async fetch(req, env) { return env.DISPATCHER.get("acme").fetch(req); } }`),
			},
		},
		RPCHTTPAddress: "workerd-rpc.workerd-system.svc.cluster.local:8081",
		RPCAuthToken:   "dispatch-tok-123",
	}

	out1, err := Generate(in)
	if err != nil {
		t.Fatalf("Generate failed: %v", err)
	}
	out2, err := Generate(in)
	if err != nil {
		t.Fatalf("second Generate failed: %v", err)
	}
	if out1.ConfigCapnp != out2.ConfigCapnp || out1.ConfigHash != out2.ConfigHash {
		t.Fatal("dispatcher binding render output is not deterministic")
	}

	checks := []string{
		`name = "workerd-operator:dispatcher-binding"`,
		`esModule = embed "extensions/dispatcher-binding.js"`,
		`internal = true`,
		`name = "DISPATCHER"`,
		`moduleName = "workerd-operator:dispatcher-binding"`,
		`( name = "rpc", service = "erlang-rpc" )`,
		`name = "erlang-rpc"`,
		`workerd-rpc.workerd-system.svc.cluster.local:8081`,
		`X-Workerd-Operator-Token`,
		`dispatch-tok-123`,
		`\"dispatchNamespace\":\"customer-workers\"`,
		`\"worker\":\"platform-router\"`,
		`\"namespace\":\"prod\"`,
		`\"egress-guard\"`,
		`\"cpuMs\":50`,
	}
	for _, want := range checks {
		if !strings.Contains(out1.ConfigCapnp, want) {
			t.Errorf("expected config.capnp to contain %q\n--- config.capnp ---\n%s", want, out1.ConfigCapnp)
		}
	}

	shimBytes, ok := out1.Extensions[DispatcherBindingFile]
	if !ok || len(shimBytes) == 0 {
		t.Fatalf("expected extension %q to be populated", DispatcherBindingFile)
	}
	shimStr := string(shimBytes)
	for _, want := range []string{
		"export default function createDispatcherBinding",
		"get(scriptName, args, options)",
		"async fetch(input, init)",
		"x-workerd-dispatch-namespace",
		"x-workerd-dispatch-script",
		"x-workerd-props",
		"x-workerd-dispatch-limits",
		"x-workerd-limit-cpu-ms",
		"x-workerd-limit-subrequests",
		"/rpc/v1/native/dispatcher/proxy/",
		"x-workerd-dispatch-error",
	} {
		if !strings.Contains(shimStr, want) {
			t.Errorf("expected dispatcher shim JS to contain %q", want)
		}
	}
}

func TestDispatcherBindingNamespaceFallbacksAndMissingRPC(t *testing.T) {
	t.Setenv("BINDING_DISPATCHER_ENABLED", "")
	t.Setenv("BINDINGS_CONFIG_JSON", "")

	baseMods := []ModuleFile{
		{Name: "index.js", Type: "esm", Data: []byte(`export default { fetch() { return new Response("ok"); } }`)},
	}

	// Fallback to Config["namespace"] when b.Namespace and b.NamespaceID are empty.
	out, err := Generate(RenderInput{
		Worker: &v1alpha1.Worker{
			ObjectMeta: metav1.ObjectMeta{Name: "router", Namespace: "default"},
			Spec: v1alpha1.WorkerSpec{
				Bindings: []v1alpha1.BindingSpec{
					{
						Name:   "DISPATCH",
						Type:   BindingTypeDispatchNamespace,
						Config: v1alpha1.MustJSON(map[string]any{"namespace": "cfg-ns"}),
					},
				},
			},
		},
		Modules:        baseMods,
		RPCHTTPAddress: "workerd-rpc:8081",
	})
	if err != nil {
		t.Fatalf("Generate failed: %v", err)
	}
	if !strings.Contains(out.ConfigCapnp, `\"dispatchNamespace\":\"cfg-ns\"`) {
		t.Fatalf("expected fallback dispatchNamespace cfg-ns in config.capnp:\n%s", out.ConfigCapnp)
	}

	// Missing RPCHTTPAddress must fail cleanly.
	_, err = Generate(RenderInput{
		Worker: &v1alpha1.Worker{
			ObjectMeta: metav1.ObjectMeta{Name: "router", Namespace: "default"},
			Spec: v1alpha1.WorkerSpec{
				Bindings: []v1alpha1.BindingSpec{
					{Name: "DISPATCH", Type: BindingTypeDispatchNamespace, Namespace: "my-ns"},
				},
			},
		},
		Modules: baseMods,
	})
	if err == nil || !strings.Contains(err.Error(), "RPCHTTPAddress") {
		t.Fatalf("expected error mentioning RPCHTTPAddress, got: %v", err)
	}
}

func TestDispatcherBindingDisabledPolicy(t *testing.T) {
	baseMods := []ModuleFile{
		{Name: "index.js", Type: "esm", Data: []byte(`export default { fetch() { return new Response("ok"); } }`)},
	}
	makeWorker := func() *v1alpha1.Worker {
		return &v1alpha1.Worker{
			ObjectMeta: metav1.ObjectMeta{Name: "router", Namespace: "default"},
			Spec: v1alpha1.WorkerSpec{
				Bindings: []v1alpha1.BindingSpec{
					{Name: "DISPATCHER", Type: BindingTypeDispatchNamespace, Namespace: "tenants"},
				},
			},
		}
	}

	// 1. Env var BINDING_DISPATCHER_ENABLED=false
	t.Setenv("BINDING_DISPATCHER_ENABLED", "false")
	if BindingEnabled(DispatcherBindingKey) {
		t.Fatal("expected BindingEnabled('dispatcher') == false when BINDING_DISPATCHER_ENABLED=false")
	}
	_, err := Generate(RenderInput{
		Worker:         makeWorker(),
		Modules:        baseMods,
		RPCHTTPAddress: "workerd-rpc:8081",
	})
	disabledErr, ok := IsBindingDisabledError(err)
	if !ok {
		t.Fatalf("expected *BindingDisabledError, got: %v", err)
	}
	if disabledErr.Key != "dispatcher" || disabledErr.BindingName != "DISPATCHER" || disabledErr.BindingType != "dispatch_namespace" {
		t.Fatalf("unexpected BindingDisabledError: %+v", disabledErr)
	}

	// 2. BINDINGS_CONFIG_JSON disables dispatcher when env override is unset
	t.Setenv("BINDING_DISPATCHER_ENABLED", "")
	t.Setenv("BINDINGS_CONFIG_JSON", `{"dispatcher":{"enabled":false}}`)
	if BindingEnabled(DispatcherBindingKey) {
		t.Fatal("expected BindingEnabled('dispatcher') == false via BINDINGS_CONFIG_JSON")
	}

	// 3. BindingToggles map disables dispatcher even when env allows it
	t.Setenv("BINDINGS_CONFIG_JSON", "")
	_, err = Generate(RenderInput{
		Worker:         makeWorker(),
		Modules:        baseMods,
		BindingToggles: map[string]bool{"dispatcher": false},
		RPCHTTPAddress: "workerd-rpc:8081",
	})
	if disabledErr, ok = IsBindingDisabledError(err); !ok || disabledErr.Key != "dispatcher" {
		t.Fatalf("expected *BindingDisabledError via BindingToggles, got: %v", err)
	}
}

func TestDispatcherBindingShimJSRuntimeBehavior(t *testing.T) {
	nodeBin, err := exec.LookPath("node")
	if err != nil {
		t.Skip("node not available in PATH; skipping JS runtime shim execution check")
	}

	dir := t.TempDir()
	shimPath := filepath.Join(dir, "dispatcher-binding.mjs")
	if err := os.WriteFile(shimPath, []byte(DispatcherBindingShimJS), 0o600); err != nil {
		t.Fatalf("write shim: %v", err)
	}

	driver := `
import assert from "node:assert/strict";
import createDispatcherBinding from "./dispatcher-binding.mjs";

const calls = [];
const rpc = {
  async fetch(url, init) {
    const hdrs = Object.fromEntries(new Headers(init.headers).entries());
    const bodyText = init.body ? await new Response(init.body).text() : "";
    calls.push({ url, method: init.method, headers: hdrs, bodyText });

    if (url.includes("/missing-script")) {
      return new Response(
        JSON.stringify({ ok: false, error: { code: "script_not_found", message: "Script 'missing-script' not found" } }),
        { status: 404, headers: { "content-type": "application/json", "x-workerd-dispatch-error": "script_not_found" } }
      );
    }
    if (url.includes("/worker-404")) {
      return new Response("page not found", { status: 404, headers: { "content-type": "text/plain" } });
    }
    if (url.includes("/disabled")) {
      return new Response(
        JSON.stringify({ ok: false, error: { code: "binding_disabled", message: "Dispatcher disabled" } }),
        { status: 403, headers: { "content-type": "application/json" } }
      );
    }
    return new Response("hello-from-user-worker", { status: 201, headers: { "x-tenant": "acme" } });
  },
};

const dispatcher = createDispatcherBinding({
  rpc,
  meta: {
    worker: "platform-router",
    namespace: "prod",
    bindingName: "DISPATCHER",
    dispatchNamespace: "customers-ns",
    outbound: { service: "egress-guard", parameters: ["tenant"] },
  },
});

// 1. Valid script dispatch with args, props (including UTF-8), and limits
const stub = dispatcher.get("acme-store", { tenant: "acme" }, {
  props: { plan: "enterprise", emoji: "🚀" },
  limits: { cpuMs: 50, subRequests: 10 },
});
assert.equal(stub.scriptName, "acme-store");
assert.equal(stub.namespace, "customers-ns");

const res = await stub.fetch("https://acme.example.com/checkout?item=1&item=2", {
  method: "POST",
  headers: { "content-type": "application/json", "x-req": "abc" },
  body: JSON.stringify({ qty: 3 }),
});
assert.equal(res.status, 201);
assert.equal(res.headers.get("x-tenant"), "acme");
assert.equal(await res.text(), "hello-from-user-worker");

assert.equal(calls.length, 1);
assert.equal(calls[0].url, "http://erlang-rpc.internal/rpc/v1/native/dispatcher/proxy/customers-ns/acme-store/checkout?item=1&item=2");
assert.equal(calls[0].method, "POST");
assert.equal(calls[0].bodyText, '{"qty":3}');
assert.equal(calls[0].headers["x-workerd-dispatch-namespace"], "customers-ns");
assert.equal(calls[0].headers["x-workerd-dispatch-script"], "acme-store");
assert.equal(calls[0].headers["x-workerd-limit-cpu-ms"], "50");
assert.equal(calls[0].headers["x-workerd-limit-subrequests"], "10");
const decodedProps = JSON.parse(Buffer.from(calls[0].headers["x-workerd-props"], "base64").toString("utf8"));
assert.deepEqual(decodedProps, { plan: "enterprise", emoji: "🚀" });
const decodedArgs = JSON.parse(Buffer.from(calls[0].headers["x-workerd-dispatch-args"], "base64").toString("utf8"));
assert.deepEqual(decodedArgs, { tenant: "acme" });

// 2. Normal 404 returned by user worker does NOT throw
const r404 = await dispatcher.get("acme-store").fetch("/worker-404");
assert.equal(r404.status, 404);
assert.equal(await r404.text(), "page not found");

// 3. Missing script throws Error with err.code === "script_not_found"
await assert.rejects(
  () => dispatcher.get("missing-script").fetch("/"),
  (err) => err instanceof Error && err.code === "script_not_found"
);

// 4. Disabled binding throws Error with err.code === "binding_disabled"
await assert.rejects(
  () => dispatcher.get("disabled").fetch("/"),
  (err) => err instanceof Error && err.code === "binding_disabled"
);

// 5. Empty scriptName throws synchronously
assert.throws(() => dispatcher.get(""), /scriptName/);
`
	driverPath := filepath.Join(dir, "test_driver.mjs")
	if err := os.WriteFile(driverPath, []byte(driver), 0o600); err != nil {
		t.Fatalf("write driver: %v", err)
	}

	cmd := exec.Command(nodeBin, driverPath)
	out, err := cmd.CombinedOutput()
	if err != nil {
		t.Fatalf("node JS shim verification failed: %v\noutput:\n%s", err, string(out))
	}
}
