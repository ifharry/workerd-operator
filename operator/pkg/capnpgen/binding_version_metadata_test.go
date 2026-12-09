package capnpgen

import (
	"encoding/json"
	"regexp"
	"strconv"
	"strings"
	"testing"
	"time"

	apiextensionsv1 "k8s.io/apiextensions-apiserver/pkg/apis/apiextensions/v1"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"

	"github.com/ifharry/workerd-operator/operator/api/v1alpha1"
)

func extractCapnpJSONBinding(t *testing.T, configCapnp, bindingName string) VersionMetadataValue {
	t.Helper()
	pattern := `\(\s*name\s*=\s*"` + regexp.QuoteMeta(bindingName) + `",\s*json\s*=\s*("(?:[^"\\]|\\.)*")\s*\)`
	re := regexp.MustCompile(pattern)
	m := re.FindStringSubmatch(configCapnp)
	if len(m) != 2 {
		t.Fatalf("could not find json binding %q in config.capnp:\n%s", bindingName, configCapnp)
	}
	rawJSON, err := strconv.Unquote(m[1])
	if err != nil {
		t.Fatalf("failed to unquote capnp json literal %s: %v", m[1], err)
	}
	var got VersionMetadataValue
	if err := json.Unmarshal([]byte(rawJSON), &got); err != nil {
		t.Fatalf("failed to unmarshal version_metadata JSON %q: %v", rawJSON, err)
	}
	// Also verify all 3 Cloudflare fields are present as keys in the serialized JSON object.
	var rawMap map[string]any
	if err := json.Unmarshal([]byte(rawJSON), &rawMap); err != nil {
		t.Fatalf("failed to unmarshal raw map %q: %v", rawJSON, err)
	}
	for _, field := range []string{"id", "tag", "timestamp"} {
		if _, ok := rawMap[field]; !ok {
			t.Errorf("expected version_metadata JSON to contain key %q, got %s", field, rawJSON)
		}
	}
	return got
}

func TestVersionMetadataBindingRegistration(t *testing.T) {
	renderer, ok := LookupNativeBinding("version_metadata")
	if !ok {
		t.Fatal("expected version_metadata plugin to self-register via init()")
	}
	if renderer.Key() != "version_metadata" {
		t.Fatalf("expected Key()=version_metadata, got %q", renderer.Key())
	}
	types := renderer.WranglerTypes()
	if len(types) != 1 || types[0] != "version_metadata" {
		t.Fatalf("unexpected WranglerTypes(): %v", types)
	}
	if _, ok := LookupNativeBindingByKey("version_metadata"); !ok {
		t.Fatal("expected LookupNativeBindingByKey(version_metadata) to succeed")
	}
	if got := CanonicalBindingKey("version_metadata"); got != "version_metadata" {
		t.Fatalf("expected CanonicalBindingKey(version_metadata)=version_metadata, got %q", got)
	}
}

func TestVersionMetadataBindingRenderInIsolateJSON(t *testing.T) {
	createdAt := time.Date(2026, 12, 9, 18, 30, 0, 0, time.UTC)
	worker := &v1alpha1.Worker{
		ObjectMeta: metav1.ObjectMeta{
			Name:              "obs-worker",
			Namespace:         "prod",
			CreationTimestamp: metav1.NewTime(createdAt),
			Annotations: map[string]string{
				"workers/tag": "meta-fallback-tag",
			},
		},
		Spec: v1alpha1.WorkerSpec{
			ScriptName:      "obs-worker",
			MainModule:      "index.js",
			ActiveVersionID: "7f4e9b2a-1111-4444-8888-abcdef123456",
			Annotations: map[string]string{
				"workers/tag": "release-2026.12.09",
			},
			Bindings: []v1alpha1.BindingSpec{
				{Name: "CF_VERSION_METADATA", Type: "version_metadata"},
			},
		},
	}

	in := RenderInput{
		Worker: worker,
		Modules: []ModuleFile{
			{
				Name: "index.js",
				Type: "esm",
				Data: []byte(`export default { fetch(_req, env) { return Response.json(env.CF_VERSION_METADATA); } }`),
			},
		},
		// Explicitly omit RPCHTTPAddress to prove version_metadata is purely in-isolate (zero RPC dependency).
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
		t.Fatal("expected deterministic config.capnp and ConfigHash for version_metadata binding")
	}

	// Must NOT require erlang-rpc service or custom wrapped shim extension.
	if strings.Contains(out1.ConfigCapnp, `name = "erlang-rpc"`) {
		t.Errorf("version_metadata should not require erlang-rpc service:\n%s", out1.ConfigCapnp)
	}
	if strings.Contains(out1.ConfigCapnp, `wrapped =`) {
		t.Errorf("version_metadata should render as native json binding, not wrapped:\n%s", out1.ConfigCapnp)
	}

	got := extractCapnpJSONBinding(t, out1.ConfigCapnp, "CF_VERSION_METADATA")
	if got.ID != "7f4e9b2a-1111-4444-8888-abcdef123456" {
		t.Errorf("expected id=7f4e9b2a-1111-4444-8888-abcdef123456, got %q", got.ID)
	}
	if got.Tag != "release-2026.12.09" {
		t.Errorf("expected Spec.Annotations workers/tag to win, got %q", got.Tag)
	}
	if got.Timestamp != "2026-12-09T18:30:00Z" {
		t.Errorf("expected RFC3339 UTC CreationTimestamp 2026-12-09T18:30:00Z, got %q", got.Timestamp)
	}
}

func TestVersionMetadataBindingAnnotationsConfigAndFallbackTimestamp(t *testing.T) {
	// 1. Explicit annotation timestamp with timezone offset normalizes to UTC RFC3339.
	w1 := &v1alpha1.Worker{
		ObjectMeta: metav1.ObjectMeta{
			Name:      "annotated-worker",
			Namespace: "staging",
			Annotations: map[string]string{
				"workerd.io/version-tag": "canary-42",
				"workers/timestamp":      "2026-12-09T20:00:00+02:00",
			},
		},
		Spec: v1alpha1.WorkerSpec{
			ActiveVersionID: "ver-canary-42",
			Bindings: []v1alpha1.BindingSpec{
				{Name: "MY_VER", Type: "version_metadata"},
			},
		},
	}
	out1, err := Generate(RenderInput{
		Worker:  w1,
		Modules: []ModuleFile{{Name: "index.js", Type: "esm", Data: []byte(`export default { fetch() { return new Response("ok"); } }`)}},
	})
	if err != nil {
		t.Fatalf("Generate(w1) failed: %v", err)
	}
	got1 := extractCapnpJSONBinding(t, out1.ConfigCapnp, "MY_VER")
	if got1.ID != "ver-canary-42" || got1.Tag != "canary-42" || got1.Timestamp != "2026-12-09T18:00:00Z" {
		t.Fatalf("unexpected metadata for w1: %+v", got1)
	}

	// 2. Fallback to BindingSpec.Config when Worker Spec/Annotations are empty.
	w2 := &v1alpha1.Worker{
		ObjectMeta: metav1.ObjectMeta{Name: "cfg-worker", Namespace: "default"},
		Spec: v1alpha1.WorkerSpec{
			Bindings: []v1alpha1.BindingSpec{
				{
					Name:   "CF_VERSION_METADATA",
					Type:   "version_metadata",
					Config: v1alpha1.MustJSON(map[string]any{"id": "cfg-ver-1", "tag": "cfg-tag", "timestamp": "2026-11-01T00:00:00Z"}),
				},
			},
		},
	}
	out2, err := Generate(RenderInput{
		Worker:  w2,
		Modules: []ModuleFile{{Name: "index.js", Type: "esm", Data: []byte(`export default { fetch() { return new Response("ok"); } }`)}},
	})
	if err != nil {
		t.Fatalf("Generate(w2) failed: %v", err)
	}
	got2 := extractCapnpJSONBinding(t, out2.ConfigCapnp, "CF_VERSION_METADATA")
	if got2.ID != "cfg-ver-1" || got2.Tag != "cfg-tag" || got2.Timestamp != "2026-11-01T00:00:00Z" {
		t.Fatalf("unexpected metadata for w2: %+v", got2)
	}

	// 3. No CreationTimestamp / no tag annotation -> empty tag "" + valid RFC3339 UTC timestamp.
	w3 := &v1alpha1.Worker{
		ObjectMeta: metav1.ObjectMeta{Name: "minimal-worker", Namespace: "default"},
		Spec: v1alpha1.WorkerSpec{
			ActiveVersionID: "ver-minimal",
			Bindings: []v1alpha1.BindingSpec{
				{Name: "CF_VERSION_METADATA", Type: "version_metadata"},
			},
		},
	}
	out3, err := Generate(RenderInput{
		Worker:  w3,
		Modules: []ModuleFile{{Name: "index.js", Type: "esm", Data: []byte(`export default { fetch() { return new Response("ok"); } }`)}},
	})
	if err != nil {
		t.Fatalf("Generate(w3) failed: %v", err)
	}
	got3 := extractCapnpJSONBinding(t, out3.ConfigCapnp, "CF_VERSION_METADATA")
	if got3.ID != "ver-minimal" {
		t.Fatalf("expected id=ver-minimal, got %q", got3.ID)
	}
	if got3.Tag != "" {
		t.Fatalf("expected empty tag, got %q", got3.Tag)
	}
	if _, err := time.Parse(time.RFC3339, got3.Timestamp); err != nil {
		t.Fatalf("expected valid RFC3339 fallback timestamp, got %q: %v", got3.Timestamp, err)
	}
}

func TestVersionMetadataBindingDisabledAndInvalidConfig(t *testing.T) {
	baseModules := []ModuleFile{
		{Name: "index.js", Type: "esm", Data: []byte(`export default { fetch() { return new Response("ok"); } }`)},
	}
	worker := &v1alpha1.Worker{
		ObjectMeta: metav1.ObjectMeta{Name: "gated-worker", Namespace: "default"},
		Spec: v1alpha1.WorkerSpec{
			ActiveVersionID: "ver-gated",
			Bindings: []v1alpha1.BindingSpec{
				{Name: "CF_VERSION_METADATA", Type: "version_metadata"},
			},
		},
	}

	// 1. Disabled via BINDING_VERSION_METADATA_ENABLED=false.
	t.Run("env_var_disabled", func(t *testing.T) {
		t.Setenv("BINDING_VERSION_METADATA_ENABLED", "false")
		if BindingEnabled("version_metadata") {
			t.Fatal("expected BindingEnabled(version_metadata) to be false")
		}
		_, err := Generate(RenderInput{Worker: worker, Modules: baseModules})
		disabledErr, ok := IsBindingDisabledError(err)
		if !ok {
			t.Fatalf("expected *BindingDisabledError, got %v", err)
		}
		if disabledErr.Key != "version_metadata" || disabledErr.BindingName != "CF_VERSION_METADATA" || disabledErr.BindingType != "version_metadata" {
			t.Fatalf("unexpected BindingDisabledError: %+v", disabledErr)
		}
	})

	// 2. Disabled via BINDINGS_CONFIG_JSON.
	t.Run("json_config_disabled", func(t *testing.T) {
		t.Setenv("BINDINGS_CONFIG_JSON", `{"version_metadata":{"enabled":false}}`)
		if BindingEnabled("version_metadata") {
			t.Fatal("expected BindingEnabled(version_metadata) to be false via BINDINGS_CONFIG_JSON")
		}
		_, err := Generate(RenderInput{Worker: worker, Modules: baseModules})
		disabledErr, ok := IsBindingDisabledError(err)
		if !ok || disabledErr.Key != "version_metadata" {
			t.Fatalf("expected *BindingDisabledError for version_metadata, got %v", err)
		}
	})

	// 3. Disabled via RenderInput.BindingToggles.
	t.Run("render_input_toggle_disabled", func(t *testing.T) {
		_, err := Generate(RenderInput{
			Worker:         worker,
			Modules:        baseModules,
			BindingToggles: map[string]bool{"version_metadata": false},
		})
		disabledErr, ok := IsBindingDisabledError(err)
		if !ok || disabledErr.Key != "version_metadata" {
			t.Fatalf("expected *BindingDisabledError via BindingToggles, got %v", err)
		}
	})

	// 4. Malformed binding config JSON returns a clean error.
	t.Run("invalid_config_json", func(t *testing.T) {
		badWorker := worker.DeepCopy()
		badWorker.Spec.Bindings[0].Config = &apiextensionsv1.JSON{Raw: []byte(`{not-json`)}
		if _, err := Generate(RenderInput{Worker: badWorker, Modules: baseModules}); err == nil {
			t.Fatal("expected error for invalid binding config JSON")
		}
	})
}
