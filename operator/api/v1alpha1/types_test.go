package v1alpha1

import (
	"encoding/json"
	"testing"

	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/runtime"
)

func TestAddToSchemeAndDeepCopy(t *testing.T) {
	scheme := runtime.NewScheme()
	if err := AddToScheme(scheme); err != nil {
		t.Fatalf("AddToScheme failed: %v", err)
	}

	replicas := int32(2)
	tail := true
	w := &Worker{
		ObjectMeta: metav1.ObjectMeta{Name: "hello", Namespace: "default"},
		Spec: WorkerSpec{
			AccountID:         "default",
			ScriptName:        "hello",
			Format:            WorkerFormatESM,
			MainModule:        "index.js",
			CompatibilityDate: "2026-10-01",
			Replicas:          &replicas,
			TailEnabled:       &tail,
			Bindings: []BindingSpec{
				{
					Name:   "ECHO",
					Type:   "custom_echo",
					Config: MustJSON(map[string]any{"greeting": "hi"}),
				},
			},
			InlineModules: []InlineModule{
				{Name: "index.js", Type: "esm", Content: "export default {}"},
			},
		},
	}

	copied := w.DeepCopy()
	*copied.Spec.Replicas = 5
	copied.Spec.Bindings[0].Config.Raw[0] = 'X'

	if *w.Spec.Replicas != 2 {
		t.Fatalf("expected original replicas=2, got %d", *w.Spec.Replicas)
	}
	cfgMap, err := w.Spec.Bindings[0].ConfigMap()
	if err != nil {
		t.Fatalf("ConfigMap decode failed: %v", err)
	}
	if cfgMap["greeting"] != "hi" {
		t.Fatalf("expected greeting=hi, got %v", cfgMap["greeting"])
	}

	// Verify round-trip JSON matches PROTOCOL.md field names.
	raw, err := json.Marshal(w)
	if err != nil {
		t.Fatalf("json.Marshal failed: %v", err)
	}
	var decoded Worker
	if err := json.Unmarshal(raw, &decoded); err != nil {
		t.Fatalf("json.Unmarshal failed: %v", err)
	}
	if decoded.EffectiveScriptName() != "hello" || decoded.EffectiveReplicas() != 2 || !decoded.IsTailEnabled() {
		t.Fatalf("unexpected decoded worker: %+v", decoded)
	}

	cb := &CustomBinding{
		ObjectMeta: metav1.ObjectMeta{Name: "custom-echo", Namespace: "workerd-system"},
		Spec: CustomBindingSpec{
			BindingType: "custom_echo",
			Provider: CustomBindingProvider{
				Kind:          "echo",
				Headers:       map[string]string{"X-Test": "1"},
				DefaultConfig: MustJSON(map[string]any{"mode": "fast"}),
			},
			Methods: []string{"ping", "echo"},
		},
	}
	cbCopy := cb.DeepCopy()
	cbCopy.Spec.Provider.Headers["X-Test"] = "2"
	if cb.Spec.Provider.Headers["X-Test"] != "1" {
		t.Fatal("CustomBinding DeepCopy aliased Headers map")
	}

	wc := &WorkerdCluster{
		ObjectMeta: metav1.ObjectMeta{Name: "default", Namespace: "workerd-system"},
		Spec: WorkerdClusterSpec{
			DefaultImage:    "docker.io/cloudflare/workerd:1.20261207.1",
			ShutdownDelayMs: 5000,
		},
	}
	if wc.DeepCopyObject() == nil {
		t.Fatal("WorkerdCluster DeepCopyObject returned nil")
	}
}
