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
			POP: &POPSpec{
				ID:        "pop-east",
				Region:    "us-east",
				Priority:  100,
				PublicURL: "https://pop-east.example.com",
			},
			Federation: &FederationSpec{
				Enabled:             true,
				SyncIntervalSeconds: 5,
				Peers: []FederationPeerSpec{
					{ID: "pop-west", Region: "us-west", Endpoint: "https://pop-west:8081", Priority: 90},
				},
			},
		},
		Status: WorkerdClusterStatus{
			LeaderStatus:    &LeaderStatusSummary{GlobalLeaderPop: "pop-east", IsGlobalLeader: true, GlobalTerm: 3},
			FederationPeers: []FederationPeerStatus{{ID: "pop-west", Status: "healthy"}},
		},
	}
	wcCopy := wc.DeepCopy()
	wcCopy.Spec.Federation.Peers[0].ID = "mutated"
	wcCopy.Status.LeaderStatus.GlobalTerm = 99
	if wc.Spec.Federation.Peers[0].ID != "pop-west" || wc.Status.LeaderStatus.GlobalTerm != 3 {
		t.Fatal("WorkerdCluster DeepCopy aliased Federation/LeaderStatus")
	}
	if wc.DeepCopyObject() == nil {
		t.Fatal("WorkerdCluster DeepCopyObject returned nil")
	}

	// Verify native bindings helpers & cron/queue merging.
	w2 := &Worker{
		Spec: WorkerSpec{
			Crons:    []string{"*/5 * * * *"},
			Triggers: &WorkerTriggersSpec{Crons: []string{"*/5 * * * *", "0 * * * *"}},
			QueueConsumers: []QueueConsumerSpec{
				{Queue: "jobs", MaxBatchSize: 10},
			},
			Queues: &WorkerQueuesSpec{
				Consumers: []QueueConsumerSpec{{Queue: "events"}},
			},
			Bindings: []BindingSpec{
				{Name: "DO", Type: BindingTypeDurableObjectNamespace, ClassName: "Counter"},
				{Name: "R2", Type: BindingTypeR2Bucket, BucketName: "media"},
				{Name: "DB", Type: BindingTypeD1, DatabaseID: "db-1"},
				{Name: "AE", Type: BindingTypeAnalyticsEngine, Dataset: "reqs"},
				{Name: "HD", Type: BindingTypeHyperdrive, ID: "hd-1"},
				{Name: "RL", Type: BindingTypeRateLimit, NamespaceID: "rl-1", Simple: &RateLimitSimpleSpec{Limit: 10, Period: 60}},
				{Name: "ASSETS", Type: BindingTypeAssets, AssetConfigMap: "assets-cm"},
				{Name: "KEY", Type: BindingTypeCryptoKey, CryptoKey: &CryptoKeySpec{Format: "hex", KeyData: "0102", Usages: []string{"sign"}}},
			},
		},
	}
	if len(w2.EffectiveCrons()) != 2 {
		t.Fatalf("expected 2 deduplicated crons, got %v", w2.EffectiveCrons())
	}
	if len(w2.EffectiveQueueConsumers()) != 2 {
		t.Fatalf("expected 2 queue consumers, got %v", w2.EffectiveQueueConsumers())
	}
	for _, b := range w2.Spec.Bindings {
		if !IsStandardBindingType(b.Type) {
			t.Fatalf("expected %q to be recognized as a standard binding type", b.Type)
		}
	}
	w2Copy := w2.DeepCopy()
	w2Copy.Spec.Bindings[5].Simple.Limit = 999
	if w2.Spec.Bindings[5].Simple.Limit != 10 {
		t.Fatal("Worker DeepCopy aliased RateLimitSimpleSpec")
	}
}
