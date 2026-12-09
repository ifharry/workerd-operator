package capnpgen

import (
	"strings"
	"testing"

	apiextensionsv1 "k8s.io/apiextensions-apiserver/pkg/apis/apiextensions/v1"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"

	"github.com/ifharry/workerd-operator/operator/api/v1alpha1"
)

func TestMTLSBindingRegistration(t *testing.T) {
	r, ok := LookupNativeBinding("mtls_certificate")
	if !ok {
		t.Fatal("expected mtls_certificate to be auto-registered via init()")
	}
	if r.Key() != "mtls" {
		t.Fatalf("expected canonical key 'mtls', got %q", r.Key())
	}
	if _, ok := LookupNativeBindingByKey("mtls"); !ok {
		t.Fatal("expected LookupNativeBindingByKey('mtls') to succeed")
	}
	if got := CanonicalBindingKey("mtls_certificate"); got != "mtls" {
		t.Fatalf("expected CanonicalBindingKey('mtls_certificate')='mtls', got %q", got)
	}
}

func TestMTLSBindingDisabledRejection(t *testing.T) {
	baseModules := []ModuleFile{
		{Name: "index.js", Type: "esm", Data: []byte(`export default { async fetch(req, env) { return env.MTLS_CERT.fetch("https://origin.example.com/"); } }`)},
	}
	worker := &v1alpha1.Worker{
		ObjectMeta: metav1.ObjectMeta{Name: "mtls-worker", Namespace: "prod"},
		Spec: v1alpha1.WorkerSpec{
			MainModule: "index.js",
			Bindings: []v1alpha1.BindingSpec{
				{
					Name:          "MTLS_CERT",
					Type:          "mtls_certificate",
					CertificateID: "origin-cert-1",
				},
			},
		},
	}

	// 1. Disabled via BINDING_MTLS_ENABLED=false
	t.Run("env_var_disabled", func(t *testing.T) {
		t.Setenv("BINDING_MTLS_ENABLED", "false")
		if BindingEnabled("mtls") {
			t.Fatal("expected BindingEnabled('mtls') to be false when BINDING_MTLS_ENABLED=false")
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
		if disabledErr.Key != "mtls" || disabledErr.BindingName != "MTLS_CERT" || disabledErr.BindingType != "mtls_certificate" {
			t.Fatalf("unexpected BindingDisabledError: %+v", disabledErr)
		}
	})

	// 2. Disabled via BINDINGS_CONFIG_JSON
	t.Run("config_json_disabled", func(t *testing.T) {
		t.Setenv("BINDING_MTLS_ENABLED", "")
		t.Setenv("BINDINGS_CONFIG_JSON", `{"mtls":{"enabled":false}}`)
		if BindingEnabled("mtls") {
			t.Fatal("expected BindingEnabled('mtls') to be false via BINDINGS_CONFIG_JSON")
		}
		_, err := Generate(RenderInput{
			Worker:         worker,
			Modules:        baseModules,
			RPCHTTPAddress: "workerd-rpc:8081",
		})
		disabledErr, ok := IsBindingDisabledError(err)
		if !ok || disabledErr.Key != "mtls" {
			t.Fatalf("expected *BindingDisabledError for mtls, got: %v", err)
		}
	})

	// 3. Disabled via RenderInput.BindingToggles
	t.Run("binding_toggles_disabled", func(t *testing.T) {
		t.Setenv("BINDING_MTLS_ENABLED", "true")
		_, err := Generate(RenderInput{
			Worker:         worker,
			Modules:        baseModules,
			BindingToggles: map[string]bool{"mtls": false},
			RPCHTTPAddress: "workerd-rpc:8081",
		})
		disabledErr, ok := IsBindingDisabledError(err)
		if !ok || disabledErr.Key != "mtls" {
			t.Fatalf("expected *BindingDisabledError for mtls via BindingToggles, got: %v", err)
		}
	})
}

func TestMTLSBindingCapnpRenderAndShim(t *testing.T) {
	t.Setenv("BINDING_MTLS_ENABLED", "true")
	t.Setenv("BINDINGS_CONFIG_JSON", "")

	baseModules := []ModuleFile{
		{Name: "index.js", Type: "esm", Data: []byte(`export default { async fetch(req, env) { return env.MTLS_CERT.fetch("https://origin.internal/v1/data"); } }`)},
	}

	worker := &v1alpha1.Worker{
		ObjectMeta: metav1.ObjectMeta{Name: "payments-worker", Namespace: "fin"},
		Spec: v1alpha1.WorkerSpec{
			ScriptName: "payments-worker",
			MainModule: "index.js",
			Bindings: []v1alpha1.BindingSpec{
				{
					Name:          "MTLS_CERT",
					Type:          "mtls_certificate",
					CertificateID: "origin-cert-1",
				},
				{
					Name: "SECONDARY_CERT",
					Type: "mtls_certificate",
					Config: &apiextensionsv1.JSON{
						Raw: []byte(`{"certificate_id":"partner-cert-2","timeout_ms":8000,"verify_peer":true}`),
					},
				},
			},
		},
	}

	in := RenderInput{
		Worker:         worker,
		Modules:        baseModules,
		RPCHTTPAddress: "workerd-rpc.system.svc:8081",
		RPCAuthToken:   "rpc-secret",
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
		t.Fatal("expected deterministic config.capnp and ConfigHash across identical renders")
	}

	capnpChecks := []string{
		`name = "erlang-rpc"`,
		`address = "workerd-rpc.system.svc:8081"`,
		`X-Workerd-Operator-Token`,
		`name = "workerd-operator:mtls-binding"`,
		`esModule = embed "extensions/mtls-binding.js"`,
		`internal = true`,
		`name = "MTLS_CERT"`,
		`moduleName = "workerd-operator:mtls-binding"`,
		`\"certificateId\":\"origin-cert-1\"`,
		`name = "SECONDARY_CERT"`,
		`\"certificateId\":\"partner-cert-2\"`,
		`\"timeoutMs\":8000`,
		`\"verifyPeer\":true`,
	}
	for _, want := range capnpChecks {
		if !strings.Contains(out1.ConfigCapnp, want) {
			t.Errorf("expected config.capnp to contain %q\n%s", want, out1.ConfigCapnp)
		}
	}

	shimBytes, ok := out1.Extensions[MTLSBindingFile]
	if !ok || len(shimBytes) == 0 {
		t.Fatalf("expected %s extension in RenderOutput.Extensions", MTLSBindingFile)
	}
	shim := string(shimBytes)
	shimChecks := []string{
		`export default function createMTLSBinding(innerEnv)`,
		`async fetch(input, init)`,
		`http://erlang-rpc.internal/rpc/v1/native/mtls/fetch`,
		`certificate_id`,
		`body_encoding`,
		`new Response(`,
		`err.code = errInfo.code`,
	}
	for _, want := range shimChecks {
		if !strings.Contains(shim, want) {
			t.Errorf("expected mtls-binding.js shim to contain %q", want)
		}
	}
}

func TestMTLSBindingRequiresRPCHTTPAddress(t *testing.T) {
	t.Setenv("BINDING_MTLS_ENABLED", "true")

	_, err := Generate(RenderInput{
		Worker: &v1alpha1.Worker{
			ObjectMeta: metav1.ObjectMeta{Name: "w-no-rpc", Namespace: "default"},
			Spec: v1alpha1.WorkerSpec{
				MainModule: "index.js",
				Bindings: []v1alpha1.BindingSpec{
					{Name: "MTLS_CERT", Type: "mtls_certificate", CertificateID: "cert-1"},
				},
			},
		},
		Modules: []ModuleFile{
			{Name: "index.js", Type: "esm", Data: []byte(`export default { fetch() { return new Response("ok"); } }`)},
		},
	})
	if err == nil || !strings.Contains(err.Error(), "RPCHTTPAddress") {
		t.Fatalf("expected RPCHTTPAddress error, got: %v", err)
	}
}
