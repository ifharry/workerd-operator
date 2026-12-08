package capnpgen

import (
	"strings"
	"testing"

	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"

	"github.com/ifharry/workerd-operator/operator/api/v1alpha1"
)

func TestRenderDeterministicAllBindings(t *testing.T) {
	tailTrue := true
	w := &v1alpha1.Worker{
		ObjectMeta: metav1.ObjectMeta{Name: "demo", Namespace: "default"},
		Spec: v1alpha1.WorkerSpec{
			ScriptName:         "demo",
			Format:             v1alpha1.WorkerFormatESM,
			MainModule:         "index.js",
			CompatibilityDate:  "2026-10-01",
			CompatibilityFlags: []string{"nodejs_compat"},
			ActiveVersionID:    "ver-123",
			TailEnabled:        &tailTrue,
			Bindings: []v1alpha1.BindingSpec{
				{Name: "APP_ENV", Type: v1alpha1.BindingTypePlainText, Text: "prod"},
				{Name: "SECRET_KEY", Type: v1alpha1.BindingTypeSecretText},
				{Name: "CFG", Type: v1alpha1.BindingTypeJSON, JSON: `{"enabled":true}`},
				{Name: "RAW_BYTES", Type: v1alpha1.BindingTypeData, Data: "base64:aGVsbG8="},
				{Name: "MY_KV", Type: v1alpha1.BindingTypeKVNamespace, NamespaceID: "kv-main"},
				{Name: "MY_QUEUE", Type: v1alpha1.BindingTypeQueue, QueueName: "jobs"},
				{Name: "AUTH_SVC", Type: v1alpha1.BindingTypeService, Service: "auth-worker"},
				{Name: "ECHO", Type: "custom_echo", Config: v1alpha1.MustJSON(map[string]any{"greeting": "hi"})},
				{Name: "CUSTOM_SHIM", Type: "custom_fancy", Config: v1alpha1.MustJSON(map[string]any{"level": 3})},
			},
		},
	}

	customBindings := map[string]*v1alpha1.CustomBinding{
		"custom_echo": {
			Spec: v1alpha1.CustomBindingSpec{
				BindingType: "custom_echo",
				Provider: v1alpha1.CustomBindingProvider{
					Kind:          "echo",
					DefaultConfig: v1alpha1.MustJSON(map[string]any{"defaultFlag": true, "greeting": "default"}),
				},
			},
		},
		"custom_fancy": {
			Spec: v1alpha1.CustomBindingSpec{
				BindingType: "custom_fancy",
				Provider:    v1alpha1.CustomBindingProvider{Kind: "http_service"},
				ClientShim:  `export default function(env) { return { hello: () => "fancy:" + env.meta.config.level }; }`,
			},
		},
	}

	in := RenderInput{
		Worker: w,
		Modules: []ModuleFile{
			{Name: "chunks/util.js", SafeKey: "chunks__util.js", Type: "esm", Data: []byte("export const x = 1;")},
			{Name: "index.js", SafeKey: "index.js", Type: "esm", Data: []byte("export default { fetch() { return new Response('ok'); } }")},
			{Name: "data.json", SafeKey: "data.json", Type: "json", Data: []byte(`{"a":1}`)},
		},
		Secrets:        map[string]string{"SECRET_KEY": "super-secret"},
		CustomBindings: customBindings,
		RPCHTTPAddress: "workerd-rpc.workerd-system.svc.cluster.local:8081",
		RPCAuthToken:   "tok-xyz",
	}

	out1, err := Render(in)
	if err != nil {
		t.Fatalf("Render #1 failed: %v", err)
	}
	out2, err := Render(in)
	if err != nil {
		t.Fatalf("Render #2 failed: %v", err)
	}
	if out1.ConfigCapnp != out2.ConfigCapnp || out1.ConfigHash != out2.ConfigHash {
		t.Fatal("Render output is not deterministic")
	}

	cfg := out1.ConfigCapnp
	checks := []string{
		`using Workerd = import "/workerd/workerd.capnp";`,
		`name = "http"`,
		`name = "health"`,
		`address = "*:8081"`,
		`service = "operator-health"`,
		`structuredLogging = true`,
		`shutdownDelayMs = 5000`,
		`name = "workerd-operator:rpc-binding"`,
		`name = "workerd-operator:binding-custom-fancy"`,
		`internal = true`,
		`( name = "APP_ENV", text = "prod" )`,
		`( name = "SECRET_KEY", text = "super-secret" )`,
		`( name = "RAW_BYTES", data = 0x"68656c6c6f" )`,
		`X-KV-Namespace`,
		`X-Workerd-Binding-Namespace`,
		`X-Queue-Name`,
		`X-Workerd-Operator-Token`,
		`worker-auth-worker.default.svc.cluster.local:8080`,
		`moduleName = "workerd-operator:rpc-binding"`,
		`moduleName = "workerd-operator:binding-custom-fancy"`,
		`\"defaultFlag\":true`,
		`\"greeting\":\"hi\"`,
		`tails = ["operator-tail"]`,
	}
	for _, want := range checks {
		if !strings.Contains(cfg, want) {
			t.Errorf("generated config.capnp missing %q\n--- config.capnp ---\n%s", want, cfg)
		}
	}

	// Verify index.js (mainModule) appears BEFORE chunks/util.js in modules list.
	idxMain := strings.Index(cfg, `name = "index.js"`)
	idxChunk := strings.Index(cfg, `name = "chunks/util.js"`)
	if idxMain < 0 || idxChunk < 0 || idxMain > idxChunk {
		t.Fatalf("mainModule must be first in modules list: main=%d chunk=%d", idxMain, idxChunk)
	}
}

func TestRenderServiceWorkerFormat(t *testing.T) {
	tailFalse := false
	w := &v1alpha1.Worker{
		ObjectMeta: metav1.ObjectMeta{Name: "legacy-sw", Namespace: "default"},
		Spec: v1alpha1.WorkerSpec{
			Format:            v1alpha1.WorkerFormatSW,
			MainModule:        "sw.js",
			CompatibilityDate: "2026-10-01",
			TailEnabled:       &tailFalse,
		},
	}

	out, err := Render(RenderInput{
		Worker: w,
		Modules: []ModuleFile{
			{Name: "sw.js", Type: "esm", Data: []byte(`addEventListener("fetch", e => e.respondWith(new Response("sw")));`)},
		},
	})
	if err != nil {
		t.Fatalf("Render SW failed: %v", err)
	}
	if !strings.Contains(out.ConfigCapnp, `serviceWorkerScript = embed "modules/sw.js"`) {
		t.Fatalf("expected serviceWorkerScript in config:\n%s", out.ConfigCapnp)
	}
	if strings.Contains(out.ConfigCapnp, "operator-tail") {
		t.Fatalf("expected tail to be disabled:\n%s", out.ConfigCapnp)
	}
}
