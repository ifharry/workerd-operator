package capnpgen

import (
	"strings"
	"testing"

	apiextensionsv1 "k8s.io/apiextensions-apiserver/pkg/apis/apiextensions/v1"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"

	"github.com/ifharry/workerd-operator/operator/api/v1alpha1"
)

func TestSecretsStoreBindingRegistration(t *testing.T) {
	plugin, ok := LookupNativeBinding("secrets_store_secret")
	if !ok {
		t.Fatal("expected secrets_store_secret to be registered via init()")
	}
	if plugin.Key() != "secrets_store" {
		t.Fatalf("expected canonical key secrets_store, got %q", plugin.Key())
	}
	if _, ok := LookupNativeBindingByKey("secrets_store"); !ok {
		t.Fatal("expected LookupNativeBindingByKey(secrets_store) to succeed")
	}
	if got := CanonicalBindingKey("secrets_store_secret"); got != "secrets_store" {
		t.Fatalf("expected CanonicalBindingKey(secrets_store_secret)=secrets_store, got %q", got)
	}
}

func TestSecretsStoreBindingRenderAndShim(t *testing.T) {
	t.Setenv("BINDING_SECRETS_STORE_ENABLED", "true")

	w := &v1alpha1.Worker{
		ObjectMeta: metav1.ObjectMeta{Name: "payments-api", Namespace: "prod"},
		Spec: v1alpha1.WorkerSpec{
			ScriptName: "payments-api",
			MainModule: "index.js",
			Bindings: []v1alpha1.BindingSpec{
				{
					Name:       "STRIPE_SECRET",
					Type:       "secrets_store_secret",
					StoreID:    "prod-store-01",
					SecretName: "STRIPE_LIVE_KEY",
				},
				{
					Name:   "VAULT_CUSTOM_SECRET",
					Type:   "secrets_store_secret",
					Config: &apiextensionsv1.JSON{Raw: []byte(`{"store_id":"alt-store","secret_name":"DB_PASSWORD","mount":"corp-kv","key":"password"}`)},
				},
			},
		},
	}

	out, err := Generate(RenderInput{
		Worker: w,
		Modules: []ModuleFile{
			{Name: "index.js", Type: "esm", Data: []byte(`export default { async fetch(_req, env) { return new Response(await env.STRIPE_SECRET.get()); } }`)},
		},
		RPCHTTPAddress: "workerd-rpc.workerd-system.svc.cluster.local:8081",
		RPCAuthToken:   "rpc-secret-tok",
	})
	if err != nil {
		t.Fatalf("Generate failed: %v", err)
	}

	checks := []string{
		`name = "workerd-operator:secrets_store-binding"`,
		`esModule = embed "extensions/secrets-store-binding.js"`,
		`name = "STRIPE_SECRET"`,
		`moduleName = "workerd-operator:secrets_store-binding"`,
		`( name = "rpc", service = "erlang-rpc" )`,
		`\"storeId\":\"prod-store-01\"`,
		`\"secretName\":\"STRIPE_LIVE_KEY\"`,
		`name = "VAULT_CUSTOM_SECRET"`,
		`\"storeId\":\"alt-store\"`,
		`\"secretName\":\"DB_PASSWORD\"`,
		`\"mount\":\"corp-kv\"`,
		`\"key\":\"password\"`,
		`name = "erlang-rpc"`,
	}
	for _, want := range checks {
		if !strings.Contains(out.ConfigCapnp, want) {
			t.Errorf("expected config.capnp to contain %q\n%s", want, out.ConfigCapnp)
		}
	}

	shimBytes, ok := out.Extensions[SecretsStoreBindingFile]
	if !ok || len(shimBytes) == 0 {
		t.Fatalf("expected %s extension to be emitted", SecretsStoreBindingFile)
	}
	shim := string(shimBytes)
	for _, want := range []string{
		"async get()",
		"/rpc/v1/native/secrets_store/",
		"store_id: meta.storeId",
		"secret_name: meta.secretName",
		"err.code = code",
		"err.status = res.status",
	} {
		if !strings.Contains(shim, want) {
			t.Errorf("expected secrets-store-binding.js shim to contain %q", want)
		}
	}
}

func TestSecretsStoreBindingDisabledRejection(t *testing.T) {
	baseModules := []ModuleFile{
		{Name: "index.js", Type: "esm", Data: []byte(`export default { fetch() { return new Response("ok"); } }`)},
	}

	// 1. Disabled via BINDING_SECRETS_STORE_ENABLED=false
	t.Setenv("BINDING_SECRETS_STORE_ENABLED", "false")
	if BindingEnabled("secrets_store") {
		t.Fatal("expected BindingEnabled(secrets_store) to be false")
	}

	_, err := Generate(RenderInput{
		Worker: &v1alpha1.Worker{
			ObjectMeta: metav1.ObjectMeta{Name: "w1", Namespace: "default"},
			Spec: v1alpha1.WorkerSpec{
				Bindings: []v1alpha1.BindingSpec{
					{Name: "MY_SECRET", Type: "secrets_store_secret", StoreID: "s1", SecretName: "API_KEY"},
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
	if disabledErr.Key != "secrets_store" || disabledErr.BindingName != "MY_SECRET" || disabledErr.BindingType != "secrets_store_secret" {
		t.Fatalf("unexpected BindingDisabledError: %+v", disabledErr)
	}

	// 2. Disabled via BINDINGS_CONFIG_JSON
	t.Setenv("BINDING_SECRETS_STORE_ENABLED", "")
	t.Setenv("BINDINGS_CONFIG_JSON", `{"secrets_store":{"enabled":false}}`)
	if BindingEnabled("secrets_store") {
		t.Fatal("expected BindingEnabled(secrets_store) to be false from BINDINGS_CONFIG_JSON")
	}

	// 3. Disabled via BindingToggles override
	t.Setenv("BINDINGS_CONFIG_JSON", "")
	_, err = Generate(RenderInput{
		Worker: &v1alpha1.Worker{
			ObjectMeta: metav1.ObjectMeta{Name: "w2", Namespace: "default"},
			Spec: v1alpha1.WorkerSpec{
				Bindings: []v1alpha1.BindingSpec{
					{Name: "MY_SECRET", Type: "secrets_store_secret", SecretName: "TOKEN"},
				},
			},
		},
		Modules:        baseModules,
		BindingToggles: map[string]bool{"secrets_store": false},
		RPCHTTPAddress: "workerd-rpc:8081",
	})
	disabledErr, ok = IsBindingDisabledError(err)
	if !ok || disabledErr.Key != "secrets_store" {
		t.Fatalf("expected *BindingDisabledError for secrets_store via BindingToggles, got: %v", err)
	}
}

func TestSecretsStoreBindingRequiresRPCHTTPAddress(t *testing.T) {
	t.Setenv("BINDING_SECRETS_STORE_ENABLED", "true")
	_, err := Generate(RenderInput{
		Worker: &v1alpha1.Worker{
			ObjectMeta: metav1.ObjectMeta{Name: "w-no-rpc", Namespace: "default"},
			Spec: v1alpha1.WorkerSpec{
				Bindings: []v1alpha1.BindingSpec{
					{Name: "MY_SECRET", Type: "secrets_store_secret", SecretName: "TOKEN"},
				},
			},
		},
		Modules: []ModuleFile{
			{Name: "index.js", Type: "esm", Data: []byte(`export default { fetch() { return new Response("ok"); } }`)},
		},
	})
	if err == nil || !strings.Contains(err.Error(), "RPCHTTPAddress") {
		t.Fatalf("expected error requiring RPCHTTPAddress, got: %v", err)
	}
}
