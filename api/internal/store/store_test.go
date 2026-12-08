package store

import (
	"context"
	"encoding/json"
	"testing"

	"k8s.io/apimachinery/pkg/runtime"
	"k8s.io/apimachinery/pkg/runtime/schema"
	dynamicfake "k8s.io/client-go/dynamic/fake"
	"k8s.io/client-go/kubernetes/fake"

	"github.com/ifharry/workerd-operator/api/internal/config"
	"github.com/ifharry/workerd-operator/api/internal/model"
)

func TestSafeModuleKey(t *testing.T) {
	used := map[string]bool{}
	k1 := SafeModuleKey("chunks/util.js", used)
	k2 := SafeModuleKey("chunks/util.js", used)
	k3 := SafeModuleKey("index.js", used)
	if k1 != "chunks__util.js" {
		t.Fatalf("expected chunks__util.js, got %q", k1)
	}
	if k2 != "chunks__util.js_2" {
		t.Fatalf("expected deduplicated key, got %q", k2)
	}
	if k3 != "index.js" {
		t.Fatalf("expected index.js, got %q", k3)
	}
}

func TestMergeBindingsKeepSecrets(t *testing.T) {
	existingBindings := []model.Binding{
		{Name: "OLD_VAR", Type: "plain_text", Text: "old"},
		{Name: "API_SECRET", Type: "secret_text"},
	}
	existingSecrets := map[string]string{
		"API_SECRET": "super-secret",
	}
	incoming := []model.Binding{
		{Name: "NEW_VAR", Type: "plain_text", Text: "new"},
		{Name: "REDIS", Type: "custom_redis", Config: map[string]any{"endpoint": "redis://local:6379", "db": float64(0)}},
	}

	merged, secrets := MergeBindings(existingBindings, existingSecrets, incoming, []string{"secret_text", "secret_key"})
	if secrets["API_SECRET"] != "super-secret" {
		t.Fatalf("expected API_SECRET to be preserved, got %+v", secrets)
	}
	foundSecretBinding := false
	foundCustom := false
	for _, b := range merged {
		if b.Name == "API_SECRET" && b.Type == "secret_text" && b.Text == "" {
			foundSecretBinding = true
		}
		if b.Name == "REDIS" && b.Type == "custom_redis" && b.Config["endpoint"] == "redis://local:6379" {
			foundCustom = true
		}
	}
	if !foundSecretBinding || !foundCustom {
		t.Fatalf("missing expected bindings in merged=%+v", merged)
	}
}

func TestMemoryStoreLifecycle(t *testing.T) {
	cfg := config.Config{
		AccountID:         "default",
		AccountName:       "workerd-operator",
		UserEmail:         "dev@workerd.local",
		Subdomain:         "workerd-local",
		PublicBaseURL:     "http://localhost:8787",
		WorkersNamespace:  "default",
		OperatorNamespace: "workerd-system",
	}
	st := NewMemoryStore(cfg, nil)
	ctx := context.Background()

	// 1. Deploy worker via Path A
	w, v1, d1, err := st.PutWorkerScript(ctx, UploadRequest{
		AccountID:         "default",
		Name:              "demo",
		Format:            "esm",
		MainModule:        "index.js",
		CompatibilityDate: "2025-08-01",
		Modules:           []model.Module{{Name: "index.js", Type: "esm", Content: []byte("export default {}")}},
		UnsafeMetadata:    map[string]any{"x_workerd_operator": map[string]any{"replicas": float64(3)}},
	})
	if err != nil {
		t.Fatalf("PutWorkerScript: %v", err)
	}
	if w.Replicas != 3 || v1.Number != 1 || d1.Versions[0].VersionID != v1.ID {
		t.Fatalf("unexpected deploy1 state: replicas=%d v1=%+v d1=%+v", w.Replicas, v1, d1)
	}

	// 2. Add secret, then deploy Path B with keep_bindings
	if err := st.PutSecret(ctx, "demo", "DB_PASS", "s3cr3t"); err != nil {
		t.Fatalf("PutSecret: %v", err)
	}
	v2, err := st.CreateVersion(ctx, "demo", UploadRequest{
		AccountID:    "default",
		Name:         "demo",
		MainModule:   "index.js",
		KeepBindings: []string{"secret_text"},
		Modules:      []model.Module{{Name: "index.js", Type: "esm", Content: []byte("export default { fetch(){} }")}},
	})
	if err != nil {
		t.Fatalf("CreateVersion: %v", err)
	}
	if v2.Number != 2 {
		t.Fatalf("expected version 2, got %d", v2.Number)
	}
	d2, err := st.CreateDeployment(ctx, "demo", "percentage", []model.DeploymentVersion{{VersionID: v2.ID, Percentage: 100}}, nil, "dev@workerd.local")
	if err != nil {
		t.Fatalf("CreateDeployment: %v", err)
	}

	deps, _ := st.ListDeployments(ctx, "demo")
	if len(deps) != 2 || deps[0].ID != d2.ID {
		t.Fatalf("deployments must be newest-first: %+v", deps)
	}

	secrets, _ := st.ListSecrets(ctx, "demo")
	if len(secrets) != 1 || secrets[0] != "DB_PASS" {
		t.Fatalf("expected DB_PASS preserved, got %+v", secrets)
	}

	// 3. Bulk secrets merge-patch (upsert + null delete)
	vNew := "new-val"
	if err := st.PatchSecretsBulk(ctx, "demo", map[string]*string{"DB_PASS": nil, "NEW_KEY": &vNew}); err != nil {
		t.Fatalf("PatchSecretsBulk: %v", err)
	}
	secrets, _ = st.ListSecrets(ctx, "demo")
	if len(secrets) != 1 || secrets[0] != "NEW_KEY" {
		t.Fatalf("expected [NEW_KEY], got %+v", secrets)
	}

	// 4. Local tail pub/sub
	tailCtx, cancel := context.WithCancel(ctx)
	defer cancel()
	sub := st.SubscribeLocalTail(tailCtx, "demo")
	ev := json.RawMessage(`{"outcome":"ok"}`)
	st.PublishLocalTail("demo", ev)
	got := <-sub
	if string(got) != `{"outcome":"ok"}` {
		t.Fatalf("unexpected tail event: %s", string(got))
	}
}

func TestK8sStoreWithFakeClients(t *testing.T) {
	cfg := config.Config{
		AccountID:         "default",
		AccountName:       "workerd-operator",
		UserEmail:         "dev@workerd.local",
		Subdomain:         "k8s-local",
		PublicBaseURL:     "http://localhost:8787",
		WorkersNamespace:  "default",
		OperatorNamespace: "workerd-system",
	}
	scheme := runtime.NewScheme()
	dyn := dynamicfake.NewSimpleDynamicClientWithCustomListKinds(scheme, map[schema.GroupVersionResource]string{
		workerGVR:        "WorkerList",
		customBindingGVR: "CustomBindingList",
	})
	typed := fake.NewSimpleClientset()

	st := NewK8sStoreWithClients(cfg, dyn, typed, nil)
	ctx := context.Background()

	w, v1, _, err := st.PutWorkerScript(ctx, UploadRequest{
		AccountID:         "default",
		Name:              "k8s-demo",
		Format:            "esm",
		MainModule:        "index.js",
		CompatibilityDate: "2026-01-01",
		Modules: []model.Module{
			{Name: "index.js", Type: "esm", Content: []byte("export default {}")},
			{Name: "chunks/helper.js", Type: "esm", Content: []byte("export const x = 1;")},
			{Name: "mod.wasm", Type: "wasm", Content: []byte{0x00, 0x61, 0x73, 0x6d}},
		},
		Bindings: []model.Binding{
			{Name: "REDIS", Type: "custom_redis", Config: map[string]any{"endpoint": "redis://svc:6379"}},
		},
	})
	if err != nil {
		t.Fatalf("K8sStore PutWorkerScript: %v", err)
	}
	if w.ActiveVersionID != v1.ID {
		t.Fatalf("unexpected active version: %s vs %s", w.ActiveVersionID, v1.ID)
	}

	// Put secret and verify round-trip
	if err := st.PutSecret(ctx, "k8s-demo", "API_TOKEN", "top-secret"); err != nil {
		t.Fatalf("K8sStore PutSecret: %v", err)
	}

	got, err := st.GetWorker(ctx, "k8s-demo")
	if err != nil {
		t.Fatalf("K8sStore GetWorker: %v", err)
	}
	if len(got.Modules) != 3 {
		t.Fatalf("expected 3 modules restored from ConfigMap, got %d: %+v", len(got.Modules), got.Modules)
	}
	if len(got.SecretNames) != 1 || got.SecretNames[0] != "API_TOKEN" {
		t.Fatalf("expected API_TOKEN secret, got %+v", got.SecretNames)
	}

	// CustomBinding CRD round-trip
	cb, err := st.UpsertCustomBinding(ctx, &model.CustomBinding{
		Name:         "my-redis",
		BindingType:  "custom_redis_prod",
		Description:  "Prod Redis",
		ProviderKind: "redis",
		Endpoint:     "redis://redis.prod.svc:6379",
		Methods:      []string{"get", "set"},
	})
	if err != nil {
		t.Fatalf("UpsertCustomBinding: %v", err)
	}
	if cb.BindingType != "custom_redis_prod" {
		t.Fatalf("unexpected custom binding: %+v", cb)
	}

	// Delete worker cleans up CR, ConfigMap, Secret
	if err := st.DeleteWorker(ctx, "k8s-demo"); err != nil {
		t.Fatalf("DeleteWorker: %v", err)
	}
	if _, err := st.GetWorker(ctx, "k8s-demo"); err != ErrNotFound {
		t.Fatalf("expected ErrNotFound after delete, got %v", err)
	}
}
