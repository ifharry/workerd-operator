package capnpgen

import (
	"strings"
	"testing"

	apiextensionsv1 "k8s.io/apiextensions-apiserver/pkg/apis/apiextensions/v1"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"

	"github.com/ifharry/workerd-operator/operator/api/v1alpha1"
)

func TestBrowserRunBindingRegistration(t *testing.T) {
	plugin, ok := LookupNativeBinding("browser")
	if !ok {
		t.Fatal("expected init() to register wrangler type 'browser'")
	}
	if plugin.Key() != BrowserRunBindingKey {
		t.Fatalf("expected key %q, got %q", BrowserRunBindingKey, plugin.Key())
	}
	if _, ok := LookupNativeBinding("browser_run"); !ok {
		t.Fatal("expected LookupNativeBinding('browser_run') to succeed")
	}
	if _, ok := LookupNativeBindingByKey("browser_run"); !ok {
		t.Fatal("expected LookupNativeBindingByKey('browser_run') to succeed")
	}
	if got := CanonicalBindingKey("browser"); got != "browser_run" {
		t.Fatalf("expected CanonicalBindingKey('browser') == 'browser_run', got %q", got)
	}
}

func TestBrowserRunBindingDisabledError(t *testing.T) {
	baseModules := []ModuleFile{
		{Name: "index.js", Type: "esm", Data: []byte(`export default { async fetch(req, env) { return env.BROWSER.fetch(req); } }`)},
	}
	worker := &v1alpha1.Worker{
		ObjectMeta: metav1.ObjectMeta{Name: "crawler", Namespace: "default"},
		Spec: v1alpha1.WorkerSpec{
			ScriptName: "crawler",
			MainModule: "index.js",
			Bindings: []v1alpha1.BindingSpec{
				{Name: "BROWSER", Type: "browser"},
			},
		},
	}

	t.Run("disabled via BINDING_BROWSER_RUN_ENABLED=false", func(t *testing.T) {
		t.Setenv("BINDING_BROWSER_RUN_ENABLED", "false")
		if BindingEnabled("browser_run") {
			t.Fatal("expected BindingEnabled('browser_run') == false")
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
		if disabledErr.Key != "browser_run" || disabledErr.BindingName != "BROWSER" || disabledErr.BindingType != "browser" {
			t.Fatalf("unexpected BindingDisabledError: %+v", disabledErr)
		}
	})

	t.Run("disabled via BINDINGS_CONFIG_JSON", func(t *testing.T) {
		t.Setenv("BINDING_BROWSER_RUN_ENABLED", "")
		t.Setenv("BINDINGS_CONFIG_JSON", `{"browser_run":{"enabled":false}}`)
		if BindingEnabled("browser_run") {
			t.Fatal("expected BindingEnabled('browser_run') == false from BINDINGS_CONFIG_JSON")
		}
		_, err := Generate(RenderInput{
			Worker:         worker,
			Modules:        baseModules,
			RPCHTTPAddress: "workerd-rpc:8081",
		})
		disabledErr, ok := IsBindingDisabledError(err)
		if !ok || disabledErr.Key != "browser_run" {
			t.Fatalf("expected *BindingDisabledError for browser_run, got %v", err)
		}
	})

	t.Run("disabled via RenderInput.BindingToggles", func(t *testing.T) {
		t.Setenv("BINDING_BROWSER_RUN_ENABLED", "true")
		_, err := Generate(RenderInput{
			Worker:         worker,
			Modules:        baseModules,
			BindingToggles: map[string]bool{"browser_run": false},
			RPCHTTPAddress: "workerd-rpc:8081",
		})
		disabledErr, ok := IsBindingDisabledError(err)
		if !ok || disabledErr.Key != "browser_run" {
			t.Fatalf("expected *BindingDisabledError via BindingToggles, got %v", err)
		}
	})
}

func TestBrowserRunBindingRenderAndShimAPI(t *testing.T) {
	t.Setenv("BINDING_BROWSER_RUN_ENABLED", "true")
	t.Setenv("BINDINGS_CONFIG_JSON", "")

	worker := &v1alpha1.Worker{
		ObjectMeta: metav1.ObjectMeta{Name: "screenshot-worker", Namespace: "prod"},
		Spec: v1alpha1.WorkerSpec{
			ScriptName: "screenshot-worker",
			MainModule: "index.js",
			Bindings: []v1alpha1.BindingSpec{
				{
					Name: "BROWSER",
					Type: "browser",
					Config: &apiextensionsv1.JSON{
						Raw: []byte(`{"keep_alive":60000}`),
					},
				},
			},
		},
	}

	out, err := Generate(RenderInput{
		Worker: worker,
		Modules: []ModuleFile{
			{
				Name: "index.js",
				Type: "esm",
				Data: []byte(`export default { async fetch(req, env) { const png = await env.BROWSER.screenshot({ url: "https://example.com" }); return new Response(png, { headers: { "content-type": "image/png" } }); } }`),
			},
		},
		RPCHTTPAddress: "workerd-rpc.default.svc.cluster.local:8081",
		RPCAuthToken:   "rpc-secret-123",
	})
	if err != nil {
		t.Fatalf("Generate failed: %v", err)
	}

	capnpChecks := []string{
		`name = "workerd-operator:browser-run-binding"`,
		`esModule = embed "extensions/browser-run-binding.js"`,
		`internal = true`,
		`name = "BROWSER"`,
		`moduleName = "workerd-operator:browser-run-binding"`,
		`( name = "rpc", service = "erlang-rpc" )`,
		`name = "erlang-rpc"`,
		`workerd-rpc.default.svc.cluster.local:8081`,
		`X-Workerd-Operator-Token`,
		`rpc-secret-123`,
		`\"bindingName\":\"BROWSER\"`,
		`\"bindingType\":\"browser\"`,
		`\"worker\":\"screenshot-worker\"`,
		`\"namespace\":\"prod\"`,
		`\"keep_alive\":60000`,
	}
	for _, want := range capnpChecks {
		if !strings.Contains(out.ConfigCapnp, want) {
			t.Errorf("expected config.capnp to contain %q\n%s", want, out.ConfigCapnp)
		}
	}

	shimBytes, ok := out.Extensions[BrowserRunBindingFile]
	if !ok || len(shimBytes) == 0 {
		t.Fatalf("expected extension %q in RenderOutput.Extensions", BrowserRunBindingFile)
	}
	shim := string(shimBytes)

	shimChecks := []string{
		`http://erlang-rpc.internal/rpc/v1/native/browser_run`,
		`async fetch(input, init)`,
		`quickAction`,
		`async screenshot(options = {})`,
		`async content(options = {})`,
		`async pdf(options = {})`,
		`async scrape(options = {})`,
		`async markdown(options = {})`,
		`async json(options = {})`,
		`async links(options = {})`,
		`async acquireSession(options = {})`,
		`async sessions()`,
		`async limits()`,
	}
	for _, want := range shimChecks {
		if !strings.Contains(shim, want) {
			t.Errorf("expected JS shim %q to contain %q", BrowserRunBindingFile, want)
		}
	}
}

func TestBrowserRunBindingRequiresRPCHTTPAddress(t *testing.T) {
	t.Setenv("BINDING_BROWSER_RUN_ENABLED", "true")
	_, err := Generate(RenderInput{
		Worker: &v1alpha1.Worker{
			ObjectMeta: metav1.ObjectMeta{Name: "w", Namespace: "default"},
			Spec: v1alpha1.WorkerSpec{
				Bindings: []v1alpha1.BindingSpec{
					{Name: "BROWSER", Type: "browser"},
				},
			},
		},
		Modules: []ModuleFile{
			{Name: "index.js", Type: "esm", Data: []byte(`export default { fetch() { return new Response("ok"); } }`)},
		},
		RPCHTTPAddress: "",
	})
	if err == nil {
		t.Fatal("expected error when RPCHTTPAddress is empty")
	}
	if !strings.Contains(err.Error(), "RPCHTTPAddress") {
		t.Fatalf("expected RPCHTTPAddress error, got: %v", err)
	}
}
