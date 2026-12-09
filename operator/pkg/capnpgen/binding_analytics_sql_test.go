package capnpgen

import (
	"strings"
	"testing"

	apiextensionsv1 "k8s.io/apiextensions-apiserver/pkg/apis/apiextensions/v1"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"

	"github.com/ifharry/workerd-operator/operator/api/v1alpha1"
)

func TestAnalyticsSQLBindingRegistration(t *testing.T) {
	plugin, ok := LookupNativeBindingByKey("analytics_sql")
	if !ok {
		t.Fatal("expected analytics_sql plugin to self-register via init()")
	}
	if plugin.Key() != "analytics_sql" {
		t.Fatalf("expected key=analytics_sql, got %q", plugin.Key())
	}

	for _, typ := range []string{"analytics_sql", "analytics"} {
		resolved, found := LookupNativeBinding(typ)
		if !found {
			t.Fatalf("expected Wrangler type %q to resolve to analytics_sql plugin", typ)
		}
		if resolved.Key() != "analytics_sql" {
			t.Fatalf("expected %q to resolve to key analytics_sql, got %q", typ, resolved.Key())
		}
		if got := CanonicalBindingKey(typ); got != "analytics_sql" {
			t.Fatalf("expected CanonicalBindingKey(%q)=analytics_sql, got %q", typ, got)
		}
	}
}

func TestAnalyticsSQLBindingDisabledRejection(t *testing.T) {
	baseModules := []ModuleFile{
		{Name: "index.js", Type: "esm", Data: []byte(`export default { fetch() { return new Response("ok"); } }`)},
	}

	// 1. Disabled via BINDING_ANALYTICS_SQL_ENABLED=false
	t.Run("env_var_disabled", func(t *testing.T) {
		t.Setenv("BINDING_ANALYTICS_SQL_ENABLED", "false")
		if BindingEnabled("analytics_sql") {
			t.Fatal("expected BindingEnabled(analytics_sql) == false")
		}
		_, err := Generate(RenderInput{
			Worker: &v1alpha1.Worker{
				ObjectMeta: metav1.ObjectMeta{Name: "obs-worker", Namespace: "default"},
				Spec: v1alpha1.WorkerSpec{
					Bindings: []v1alpha1.BindingSpec{
						{Name: "ANALYTICS", Type: "analytics_sql"},
					},
				},
			},
			Modules:        baseModules,
			RPCHTTPAddress: "workerd-rpc:8081",
		})
		disabledErr, ok := IsBindingDisabledError(err)
		if !ok {
			t.Fatalf("expected *BindingDisabledError, got: %v", err)
		}
		if disabledErr.Key != "analytics_sql" || disabledErr.BindingName != "ANALYTICS" {
			t.Fatalf("unexpected BindingDisabledError: %+v", disabledErr)
		}
	})

	// 2. Disabled via BINDINGS_CONFIG_JSON with Wrangler alias "analytics"
	t.Run("config_json_disabled_alias", func(t *testing.T) {
		t.Setenv("BINDING_ANALYTICS_SQL_ENABLED", "")
		t.Setenv("BINDINGS_CONFIG_JSON", `{"analytics_sql":{"enabled":false}}`)
		if BindingEnabled("analytics_sql") {
			t.Fatal("expected BindingEnabled(analytics_sql) == false from BINDINGS_CONFIG_JSON")
		}
		_, err := Generate(RenderInput{
			Worker: &v1alpha1.Worker{
				ObjectMeta: metav1.ObjectMeta{Name: "obs-worker-2", Namespace: "default"},
				Spec: v1alpha1.WorkerSpec{
					Bindings: []v1alpha1.BindingSpec{
						{Name: "ANALYTICS", Type: "analytics"},
					},
				},
			},
			Modules:        baseModules,
			RPCHTTPAddress: "workerd-rpc:8081",
		})
		disabledErr, ok := IsBindingDisabledError(err)
		if !ok || disabledErr.Key != "analytics_sql" {
			t.Fatalf("expected *BindingDisabledError for analytics_sql, got: %v", err)
		}
	})

	// 3. Disabled via RenderInput.BindingToggles
	t.Run("binding_toggles_disabled", func(t *testing.T) {
		_, err := Generate(RenderInput{
			Worker: &v1alpha1.Worker{
				ObjectMeta: metav1.ObjectMeta{Name: "obs-worker-3", Namespace: "default"},
				Spec: v1alpha1.WorkerSpec{
					Bindings: []v1alpha1.BindingSpec{
						{Name: "ANALYTICS", Type: "analytics_sql"},
					},
				},
			},
			Modules:        baseModules,
			BindingToggles: map[string]bool{"analytics_sql": false},
			RPCHTTPAddress: "workerd-rpc:8081",
		})
		disabledErr, ok := IsBindingDisabledError(err)
		if !ok || disabledErr.Key != "analytics_sql" {
			t.Fatalf("expected *BindingDisabledError via BindingToggles, got: %v", err)
		}
	})
}

func TestAnalyticsSQLBindingRenderAndShim(t *testing.T) {
	t.Setenv("BINDING_ANALYTICS_SQL_ENABLED", "true")

	w := &v1alpha1.Worker{
		ObjectMeta: metav1.ObjectMeta{Name: "analytics-reader", Namespace: "observability"},
		Spec: v1alpha1.WorkerSpec{
			ScriptName: "analytics-reader",
			MainModule: "index.js",
			Bindings: []v1alpha1.BindingSpec{
				{
					Name:         "ANALYTICS",
					Type:         "analytics_sql",
					DatabaseName: "analytics_prod",
					Dataset:      "http_logs",
				},
				{
					Name: "ANALYTICS_ALIAS",
					Type: "analytics",
					Config: &apiextensionsv1.JSON{
						Raw: []byte(`{"database":"telemetry","timeoutMs":10000}`),
					},
				},
			},
		},
	}

	out, err := Generate(RenderInput{
		Worker: w,
		Modules: []ModuleFile{
			{
				Name: "index.js",
				Type: "esm",
				Data: []byte(`export default {
					async fetch(_req, env) {
						const res = await env.ANALYTICS.query("SELECT count() FROM http_logs WHERE status = {s:UInt16}", { s: 200 });
						await env.ANALYTICS.exec("OPTIMIZE TABLE http_logs");
						return Response.json(res);
					}
				}`),
			},
		},
		RPCHTTPAddress: "workerd-rpc.obs.svc:8081",
		RPCAuthToken:   "rpc-secret-token",
	})
	if err != nil {
		t.Fatalf("Generate failed: %v", err)
	}

	capnpChecks := []string{
		`name = "workerd-operator:analytics_sql-binding"`,
		`esModule = embed "extensions/analytics_sql-binding.js"`,
		`internal = true`,
		`name = "erlang-rpc"`,
		`address = "workerd-rpc.obs.svc:8081"`,
		`X-Workerd-Operator-Token`,
		`rpc-secret-token`,
		`name = "ANALYTICS"`,
		`name = "ANALYTICS_ALIAS"`,
		`moduleName = "workerd-operator:analytics_sql-binding"`,
		`( name = "rpc", service = "erlang-rpc" )`,
		`\"database\":\"analytics_prod\"`,
		`\"dataset\":\"http_logs\"`,
		`\"database\":\"telemetry\"`,
		`\"worker\":\"analytics-reader\"`,
		`\"namespace\":\"observability\"`,
	}
	for _, want := range capnpChecks {
		if !strings.Contains(out.ConfigCapnp, want) {
			t.Errorf("expected config.capnp to contain %q\n%s", want, out.ConfigCapnp)
		}
	}

	shimBytes, ok := out.Extensions[AnalyticsSQLBindingFile]
	if !ok || len(shimBytes) == 0 {
		t.Fatalf("expected extension %q in RenderOutput.Extensions", AnalyticsSQLBindingFile)
	}
	shim := string(shimBytes)
	shimChecks := []string{
		`export default function createAnalyticsSQLBinding`,
		`/rpc/v1/native/analytics_sql`,
		`async query(sqlOrOpts, params)`,
		`async exec(sqlOrOpts, params)`,
		`async datasets(opts = {})`,
		`rows_before_limit_at_least`,
		`statistics`,
		`err.code = errObj.code`,
		`err.status = res.status`,
	}
	for _, want := range shimChecks {
		if !strings.Contains(shim, want) {
			t.Errorf("expected JS shim to contain %q", want)
		}
	}
}

func TestAnalyticsSQLBindingRequiresRPCAddress(t *testing.T) {
	t.Setenv("BINDING_ANALYTICS_SQL_ENABLED", "true")

	_, err := Generate(RenderInput{
		Worker: &v1alpha1.Worker{
			ObjectMeta: metav1.ObjectMeta{Name: "no-rpc", Namespace: "default"},
			Spec: v1alpha1.WorkerSpec{
				Bindings: []v1alpha1.BindingSpec{
					{Name: "ANALYTICS", Type: "analytics_sql"},
				},
			},
		},
		Modules: []ModuleFile{
			{Name: "index.js", Type: "esm", Data: []byte(`export default { fetch() { return new Response("ok"); } }`)},
		},
		RPCHTTPAddress: "",
	})
	if err == nil || !strings.Contains(err.Error(), "RPCHTTPAddress") {
		t.Fatalf("expected RPCHTTPAddress error, got: %v", err)
	}
}
