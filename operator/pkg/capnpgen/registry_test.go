package capnpgen

import (
	"strings"
	"testing"

	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"

	"github.com/ifharry/workerd-operator/operator/api/v1alpha1"
)

type stubVectorPlugin struct{}

func (stubVectorPlugin) Key() string             { return "test_vector" }
func (stubVectorPlugin) WranglerTypes() []string { return []string{"test_vector_idx", "test_vector_alias"} }
func (stubVectorPlugin) Render(ctx *RenderContext, idx int, b v1alpha1.BindingSpec) (string, error) {
	ctx.RegisterExtension("workerd-operator:test-vector-binding", "test-vector-binding.js", []byte(`export default function(env){ return { query: () => env.meta }; }`))
	headers := ctx.RPCAuthHeaders()
	headers["X-Vector-Index"] = b.IndexName
	ctx.AddExternalService("test-vec-ext", ctx.RPCHTTPAddress(), headers)
	return ctx.RenderWrappedBinding(b.Name, "workerd-operator:test-vector-binding", true, map[string]any{
		"worker":    ctx.WorkerName(),
		"namespace": ctx.WorkerNamespace(),
		"version":   ctx.ActiveVersionID(),
		"indexName": b.IndexName,
		"tag":       ctx.Annotations()["workers/tag"],
	})
}

type stubMetaPlugin struct{}

func (stubMetaPlugin) Key() string             { return "test_meta" }
func (stubMetaPlugin) WranglerTypes() []string { return []string{"test_meta"} }
func (stubMetaPlugin) Render(ctx *RenderContext, idx int, b v1alpha1.BindingSpec) (string, error) {
	return ctx.RenderJSONBinding(b.Name, map[string]string{
		"id":  ctx.ActiveVersionID(),
		"tag": ctx.Annotations()["workers/tag"],
	})
}

func TestNativeBindingRegistryAndDispatch(t *testing.T) {
	RegisterNativeBinding(stubVectorPlugin{})
	RegisterNativeBinding(stubMetaPlugin{})
	t.Cleanup(func() {
		UnregisterNativeBinding("test_vector")
		UnregisterNativeBinding("test_meta")
	})

	if _, ok := LookupNativeBinding("test_vector_idx"); !ok {
		t.Fatal("expected test_vector_idx to resolve in registry")
	}
	if _, ok := LookupNativeBinding("test_vector_alias"); !ok {
		t.Fatal("expected test_vector_alias to resolve in registry")
	}
	if _, ok := LookupNativeBindingByKey("test_vector"); !ok {
		t.Fatal("expected LookupNativeBindingByKey(test_vector) to succeed")
	}
	if len(RegisteredNativeBindings()) < 2 {
		t.Fatalf("expected at least 2 registered plugins, got %d", len(RegisteredNativeBindings()))
	}

	w := &v1alpha1.Worker{
		ObjectMeta: metav1.ObjectMeta{Name: "rag-worker", Namespace: "prod"},
		Spec: v1alpha1.WorkerSpec{
			ScriptName:      "rag-worker",
			MainModule:      "index.js",
			ActiveVersionID: "ver-999",
			Annotations:     map[string]string{"workers/tag": "release-v2"},
			Bindings: []v1alpha1.BindingSpec{
				{Name: "VEC", Type: "test_vector_idx", IndexName: "docs-index"},
				{Name: "META", Type: "test_meta"},
				{Name: "CUSTOM_ECHO", Type: "custom_echo"},
			},
		},
	}

	out, err := Generate(RenderInput{
		Worker: w,
		Modules: []ModuleFile{
			{Name: "index.js", Type: "esm", Data: []byte(`export default { fetch() { return new Response("ok"); } }`)},
		},
		RPCHTTPAddress: "workerd-rpc:8081",
		RPCAuthToken:   "secret-tok",
	})
	if err != nil {
		t.Fatalf("Generate failed: %v", err)
	}

	checks := []string{
		`name = "workerd-operator:test-vector-binding"`,
		`esModule = embed "extensions/test-vector-binding.js"`,
		`name = "test-vec-ext"`,
		`X-Vector-Index`,
		`docs-index`,
		`X-Workerd-Operator-Token`,
		`secret-tok`,
		`name = "VEC"`,
		`moduleName = "workerd-operator:test-vector-binding"`,
		`\"version\":\"ver-999\"`,
		`\"tag\":\"release-v2\"`,
		`name = "META", json = "{\"id\":\"ver-999\",\"tag\":\"release-v2\"}"`,
		// Unregistered type falls through to CustomBinding rpc-binding shim.
		`moduleName = "workerd-operator:rpc-binding"`,
	}
	for _, want := range checks {
		if !strings.Contains(out.ConfigCapnp, want) {
			t.Errorf("expected config.capnp to contain %q\n%s", want, out.ConfigCapnp)
		}
	}
	if len(out.Extensions["test-vector-binding.js"]) == 0 {
		t.Fatal("expected test-vector-binding.js extension bytes in RenderOutput.Extensions")
	}
}

func TestBindingEnabledEnvAndJSONPrecedence(t *testing.T) {
	// Default enabled when unset.
	t.Setenv("BINDINGS_CONFIG_JSON", "")
	if !BindingEnabled("vectorize") {
		t.Fatal("expected vectorize to default to enabled=true")
	}

	// BINDINGS_CONFIG_JSON disables ai and stream.
	t.Setenv("BINDINGS_CONFIG_JSON", `{"ai":{"enabled":false},"stream":false,"vectorize":{"enabled":true}}`)
	if BindingEnabled("ai") {
		t.Fatal("expected ai to be disabled via BINDINGS_CONFIG_JSON object")
	}
	if BindingEnabled("stream") {
		t.Fatal("expected stream to be disabled via BINDINGS_CONFIG_JSON bool")
	}
	if !BindingEnabled("vectorize") {
		t.Fatal("expected vectorize to remain enabled")
	}

	// BINDING_<KEY_UPPER>_ENABLED overrides BINDINGS_CONFIG_JSON in both directions.
	t.Setenv("BINDING_AI_ENABLED", "true")
	t.Setenv("BINDING_VECTORIZE_ENABLED", "false")
	if !BindingEnabled("ai") {
		t.Fatal("expected BINDING_AI_ENABLED=true to override BINDINGS_CONFIG_JSON")
	}
	if BindingEnabled("vectorize") {
		t.Fatal("expected BINDING_VECTORIZE_ENABLED=false to override BINDINGS_CONFIG_JSON")
	}
}

func TestDisabledBindingRejection(t *testing.T) {
	RegisterNativeBinding(stubVectorPlugin{})
	t.Cleanup(func() { UnregisterNativeBinding("test_vector") })

	baseModules := []ModuleFile{
		{Name: "index.js", Type: "esm", Data: []byte(`export default { fetch() { return new Response("ok"); } }`)},
	}

	// 1. Disabled via env var BINDING_TEST_VECTOR_ENABLED=false.
	t.Setenv("BINDING_TEST_VECTOR_ENABLED", "false")
	_, err := Generate(RenderInput{
		Worker: &v1alpha1.Worker{
			ObjectMeta: metav1.ObjectMeta{Name: "w1", Namespace: "default"},
			Spec: v1alpha1.WorkerSpec{
				Bindings: []v1alpha1.BindingSpec{
					{Name: "VEC", Type: "test_vector_idx", IndexName: "idx"},
				},
			},
		},
		Modules:        baseModules,
		RPCHTTPAddress: "workerd-rpc:8081",
	})
	disabledErr, ok := IsBindingDisabledError(err)
	if !ok {
		t.Fatalf("expected BindingDisabledError, got: %v", err)
	}
	if disabledErr.Key != "test_vector" || disabledErr.BindingName != "VEC" {
		t.Fatalf("unexpected BindingDisabledError: %+v", disabledErr)
	}

	// 2. Built-in binding disabled via BindingToggles (WorkerdCluster.spec.bindings).
	_, err = Generate(RenderInput{
		Worker: &v1alpha1.Worker{
			ObjectMeta: metav1.ObjectMeta{Name: "w2", Namespace: "default"},
			Spec: v1alpha1.WorkerSpec{
				Bindings: []v1alpha1.BindingSpec{
					{Name: "BUCKET", Type: v1alpha1.BindingTypeR2Bucket, BucketName: "media"},
				},
			},
		},
		Modules:        baseModules,
		BindingToggles: map[string]bool{"r2": false},
		RPCHTTPAddress: "workerd-rpc:8081",
	})
	disabledErr, ok = IsBindingDisabledError(err)
	if !ok || disabledErr.Key != "r2" {
		t.Fatalf("expected BindingDisabledError for r2, got: %v", err)
	}
}

func TestRenderContextHelpers(t *testing.T) {
	rctx := &RenderContext{
		in: RenderInput{
			Worker:         &v1alpha1.Worker{ObjectMeta: metav1.ObjectMeta{Name: "w", Namespace: "ns"}},
			RPCHTTPAddress: "rpc:8081",
			RPCAuthToken:   "tok",
		},
		workerName:      "w",
		workerNamespace: "ns",
		clusterDomain:   DefaultClusterDomain,
		extensions:      map[string][]byte{},
		extModulesMap:   map[string]extensionDef{},
		extraExternals:  &[]externalServiceDef{},
		diskServices:    &[]diskServiceDef{},
		needsErlangRPC:  new(bool),
	}

	if got := rctx.RenderTextBinding("T", "hello"); got != `    ( name = "T", text = "hello" ),` {
		t.Fatalf("unexpected RenderTextBinding: %s", got)
	}
	if got := rctx.RenderDataBinding("D", []byte("hi")); got != `    ( name = "D", data = 0x"6869" ),` {
		t.Fatalf("unexpected RenderDataBinding: %s", got)
	}
	if got := rctx.RenderServiceBinding("S", "svc-1"); got != `    ( name = "S", service = "svc-1" ),` {
		t.Fatalf("unexpected RenderServiceBinding: %s", got)
	}
	rctx.AddDiskService("disk-0", "/etc/workerd/static")
	if len(*rctx.diskServices) != 1 || (*rctx.diskServices)[0].Path != "/etc/workerd/static" {
		t.Fatalf("unexpected diskServices: %+v", *rctx.diskServices)
	}
}
