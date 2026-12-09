package store_test

import (
	"context"
	"testing"

	"k8s.io/apimachinery/pkg/runtime"
	"k8s.io/apimachinery/pkg/runtime/schema"
	dynamicfake "k8s.io/client-go/dynamic/fake"
	"k8s.io/client-go/kubernetes/fake"

	"github.com/ifharry/workerd-operator/api/internal/config"
	"github.com/ifharry/workerd-operator/api/internal/model"
	"github.com/ifharry/workerd-operator/api/internal/store"
)

func TestK8sStorePersistsPhase6Fields(t *testing.T) {
	scheme := runtime.NewScheme()
	dyn := dynamicfake.NewSimpleDynamicClientWithCustomListKinds(scheme, map[schema.GroupVersionResource]string{
		{Group: "workerd.io", Version: "v1alpha1", Resource: "workers"}:        "WorkerList",
		{Group: "workerd.io", Version: "v1alpha1", Resource: "custombindings"}: "CustomBindingList",
	})
	clients := fake.NewSimpleClientset()
	cfg := config.Config{
		WorkersNamespace:  "default",
		OperatorNamespace: "workerd-system",
		AccountID:         "acct-k8s",
		UserEmail:         "dev@workerd.local",
		PublicBaseURL:     "http://localhost:8787",
	}
	ks := store.NewK8sStoreWithClients(cfg, dyn, clients, nil)
	ctx := context.Background()

	sc := model.IsolateScalingConfig{
		MinIsolates:              2,
		MaxIsolates:              12,
		MaxRequestsPerIsolate:    5,
		ScaleUpThresholdPct:      80,
		ScaleDownCooldownSeconds: 45,
	}
	_, _, _, err := ks.PutWorkerScript(ctx, store.UploadRequest{
		Name:       "k8s-worker",
		MainModule: "index.js",
		Placement:  "smart",
		UsageModel: "unbound",
		Scaling:    &sc,
		Modules:    []model.Module{{Name: "index.js", Type: "esm", Content: []byte("export default {}")}},
		Bindings:   []model.Binding{{Name: "KV", Type: "kv_namespace", NamespaceID: "ns-1"}},
	})
	if err != nil {
		t.Fatalf("PutWorkerScript: %v", err)
	}

	if _, err := ks.AddCustomDomain(ctx, model.CustomDomain{
		WorkerName:   "k8s-worker",
		Hostname:     "app.k8s.example.com",
		TLSSecretRef: "k8s-tls",
	}); err != nil {
		t.Fatalf("AddCustomDomain: %v", err)
	}
	if _, err := ks.AddCustomRoute(ctx, model.CustomRoute{
		WorkerName: "k8s-worker",
		Pattern:    "*.k8s.example.com/api/*",
		Priority:   20,
	}); err != nil {
		t.Fatalf("AddCustomRoute: %v", err)
	}

	got, err := ks.GetWorker(ctx, "k8s-worker")
	if err != nil {
		t.Fatalf("GetWorker: %v", err)
	}
	if got.Placement != "smart" || got.UsageModel != "unbound" {
		t.Fatalf("expected placement=smart usageModel=unbound, got %q / %q", got.Placement, got.UsageModel)
	}
	if got.Scaling.MinIsolates != 2 || got.Scaling.MaxIsolates != 12 || got.Scaling.MaxRequestsPerIsolate != 5 {
		t.Fatalf("scaling round-trip mismatch: %+v", got.Scaling)
	}
	if len(got.CustomDomains) != 1 || got.CustomDomains[0].Hostname != "app.k8s.example.com" || got.CustomDomains[0].TLSSecretRef != "k8s-tls" {
		t.Fatalf("customDomains round-trip mismatch: %+v", got.CustomDomains)
	}
	if len(got.Routes) != 1 || got.Routes[0].Pattern != "*.k8s.example.com/api/*" || got.Routes[0].Priority != 20 {
		t.Fatalf("routes round-trip mismatch: %+v", got.Routes)
	}
}
