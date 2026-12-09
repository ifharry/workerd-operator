package controller

import (
	"context"
	"encoding/base64"
	"encoding/json"
	"strings"
	"sync"
	"testing"
	"time"

	appsv1 "k8s.io/api/apps/v1"
	corev1 "k8s.io/api/core/v1"
	networkingv1 "k8s.io/api/networking/v1"
	apimeta "k8s.io/apimachinery/pkg/api/meta"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/runtime"
	"k8s.io/apimachinery/pkg/types"
	clientgoscheme "k8s.io/client-go/kubernetes/scheme"
	ctrl "sigs.k8s.io/controller-runtime"
	"sigs.k8s.io/controller-runtime/pkg/client/fake"

	"github.com/ifharry/workerd-operator/operator/api/v1alpha1"
	"github.com/ifharry/workerd-operator/operator/pkg/capnpgen"
	"github.com/ifharry/workerd-operator/operator/pkg/rpcclient"
)

type mockRPCClient struct {
	mu                 sync.Mutex
	pingErr            error
	upsertedWorkers    []rpcclient.UpsertRouteParams
	deletedWorkers     []rpcclient.DeleteRouteParams
	upsertedBindings   []rpcclient.RegisterBindingParams
	deletedBindings    []rpcclient.UnregisterBindingParams
	configuredPOPs     []rpcclient.ConfigurePOPParams
	upsertedCrons      []rpcclient.UpsertCronsParams
	deletedCrons       []rpcclient.DeleteCronsParams
	configuredR2       []rpcclient.ConfigureR2BucketParams
	upsertedDomains    []rpcclient.DomainUpsertParams
	deletedDomains     []rpcclient.DomainDeleteParams
	upsertedRoutes     []rpcclient.RoutePatternUpsertParams
	deletedRoutes      []rpcclient.RoutePatternDeleteParams
	scalingPolicies    []rpcclient.ScalingPolicyParams
	scalingStatuses    map[string]*rpcclient.ScalingStatusResult
	popStatus          *rpcclient.POPStatusResult
	replicatedVersions []rpcclient.ReplicatedWorkerVersion
}

func (m *mockRPCClient) Ping(ctx context.Context) (*rpcclient.PingResult, error) {
	m.mu.Lock()
	defer m.mu.Unlock()
	if m.pingErr != nil {
		return nil, m.pingErr
	}
	return &rpcclient.PingResult{Pong: true, Node: "workerd_rpc@mock", OTPRelease: "29"}, nil
}

func (m *mockRPCClient) ClusterInfo(ctx context.Context) (*rpcclient.ClusterInfoResult, error) {
	return &rpcclient.ClusterInfoResult{Node: "workerd_rpc@mock", OTPRelease: "29"}, nil
}

func (m *mockRPCClient) UpsertWorker(ctx context.Context, req rpcclient.UpsertRouteParams) (*rpcclient.UpsertRouteResult, error) {
	m.mu.Lock()
	defer m.mu.Unlock()
	m.upsertedWorkers = append(m.upsertedWorkers, req)
	return &rpcclient.UpsertRouteResult{Upserted: true}, nil
}

func (m *mockRPCClient) DeleteWorker(ctx context.Context, req rpcclient.DeleteRouteParams) (*rpcclient.DeleteRouteResult, error) {
	m.mu.Lock()
	defer m.mu.Unlock()
	m.deletedWorkers = append(m.deletedWorkers, req)
	return &rpcclient.DeleteRouteResult{Deleted: true}, nil
}

func (m *mockRPCClient) UpsertBinding(ctx context.Context, req rpcclient.RegisterBindingParams) (*rpcclient.RegisterBindingResult, error) {
	m.mu.Lock()
	defer m.mu.Unlock()
	m.upsertedBindings = append(m.upsertedBindings, req)
	return &rpcclient.RegisterBindingResult{Registered: true, BindingType: req.BindingType, Namespace: req.Namespace}, nil
}

func (m *mockRPCClient) DeleteBinding(ctx context.Context, req rpcclient.UnregisterBindingParams) (*rpcclient.UnregisterBindingResult, error) {
	m.mu.Lock()
	defer m.mu.Unlock()
	m.deletedBindings = append(m.deletedBindings, req)
	return &rpcclient.UnregisterBindingResult{Unregistered: true}, nil
}

func (m *mockRPCClient) ListBindings(ctx context.Context, namespace string) (*rpcclient.ListBindingsResult, error) {
	return &rpcclient.ListBindingsResult{}, nil
}

func (m *mockRPCClient) InvokeBinding(ctx context.Context, req rpcclient.InvokeBindingParams) (json.RawMessage, error) {
	return json.RawMessage(`{"ok":true}`), nil
}

func (m *mockRPCClient) POPStatus(ctx context.Context) (*rpcclient.POPStatusResult, error) {
	m.mu.Lock()
	defer m.mu.Unlock()
	if m.popStatus != nil {
		return m.popStatus, nil
	}
	return &rpcclient.POPStatusResult{
		POPID:           "pop-east",
		Region:          "us-east",
		LocalLeader:     "workerd_rpc@mock",
		IsLocalLeader:   true,
		LocalTerm:       1,
		GlobalLeaderPop: "pop-east",
		IsGlobalLeader:  true,
		GlobalTerm:      3,
		Peers: []rpcclient.POPPeerStatus{
			{ID: "pop-west", Region: "us-west", Status: "healthy", LatencyMs: 14},
		},
		VersionCount: 2,
	}, nil
}

func (m *mockRPCClient) ConfigurePOP(ctx context.Context, req rpcclient.ConfigurePOPParams) (*rpcclient.ConfigurePOPResult, error) {
	m.mu.Lock()
	defer m.mu.Unlock()
	m.configuredPOPs = append(m.configuredPOPs, req)
	return &rpcclient.ConfigurePOPResult{Configured: true, POPID: req.POPID}, nil
}

func (m *mockRPCClient) LeaderStatus(ctx context.Context) (*rpcclient.LeaderStatusResult, error) {
	return &rpcclient.LeaderStatusResult{LocalLeader: "workerd_rpc@mock", IsLocalLeader: true, GlobalLeaderPop: "pop-east", IsGlobalLeader: true, GlobalTerm: 3}, nil
}

func (m *mockRPCClient) LeaderStepDown(ctx context.Context) (*rpcclient.LeaderStepDownResult, error) {
	return &rpcclient.LeaderStepDownResult{SteppedDown: true, Term: 4}, nil
}

func (m *mockRPCClient) PublishVersion(ctx context.Context, req rpcclient.ReplicatedWorkerVersion) (*rpcclient.PublishVersionResult, error) {
	return &rpcclient.PublishVersionResult{Published: true, VersionID: req.VersionID}, nil
}

func (m *mockRPCClient) ListReplicatedVersions(ctx context.Context) (*rpcclient.ListReplicatedVersionsResult, error) {
	m.mu.Lock()
	defer m.mu.Unlock()
	out := make([]rpcclient.ReplicatedWorkerVersion, len(m.replicatedVersions))
	copy(out, m.replicatedVersions)
	return &rpcclient.ListReplicatedVersionsResult{Versions: out}, nil
}

func (m *mockRPCClient) UpsertCrons(ctx context.Context, req rpcclient.UpsertCronsParams) (*rpcclient.UpsertCronsResult, error) {
	m.mu.Lock()
	defer m.mu.Unlock()
	m.upsertedCrons = append(m.upsertedCrons, req)
	return &rpcclient.UpsertCronsResult{Upserted: true}, nil
}

func (m *mockRPCClient) DeleteCrons(ctx context.Context, req rpcclient.DeleteCronsParams) (*rpcclient.DeleteCronsResult, error) {
	m.mu.Lock()
	defer m.mu.Unlock()
	m.deletedCrons = append(m.deletedCrons, req)
	return &rpcclient.DeleteCronsResult{Deleted: true}, nil
}

func (m *mockRPCClient) ConfigureR2Bucket(ctx context.Context, req rpcclient.ConfigureR2BucketParams) (*rpcclient.ConfigureR2BucketResult, error) {
	m.mu.Lock()
	defer m.mu.Unlock()
	m.configuredR2 = append(m.configuredR2, req)
	return &rpcclient.ConfigureR2BucketResult{Configured: true, Bucket: req.Bucket, Provider: req.Provider}, nil
}

func (m *mockRPCClient) DomainUpsert(ctx context.Context, req rpcclient.DomainUpsertParams) (*rpcclient.DomainUpsertResult, error) {
	m.mu.Lock()
	defer m.mu.Unlock()
	m.upsertedDomains = append(m.upsertedDomains, req)
	return &rpcclient.DomainUpsertResult{Upserted: true, Hostname: req.Hostname, Worker: req.Worker, Status: "active"}, nil
}

func (m *mockRPCClient) DomainDelete(ctx context.Context, req rpcclient.DomainDeleteParams) (*rpcclient.DomainDeleteResult, error) {
	m.mu.Lock()
	defer m.mu.Unlock()
	m.deletedDomains = append(m.deletedDomains, req)
	return &rpcclient.DomainDeleteResult{Deleted: true}, nil
}

func (m *mockRPCClient) DomainList(ctx context.Context, worker string) (*rpcclient.DomainListResult, error) {
	return &rpcclient.DomainListResult{}, nil
}

func (m *mockRPCClient) RoutePatternUpsert(ctx context.Context, req rpcclient.RoutePatternUpsertParams) (*rpcclient.RoutePatternUpsertResult, error) {
	m.mu.Lock()
	defer m.mu.Unlock()
	m.upsertedRoutes = append(m.upsertedRoutes, req)
	return &rpcclient.RoutePatternUpsertResult{Upserted: true, ID: req.ID, Pattern: req.Pattern}, nil
}

func (m *mockRPCClient) RoutePatternDelete(ctx context.Context, req rpcclient.RoutePatternDeleteParams) (*rpcclient.RoutePatternDeleteResult, error) {
	m.mu.Lock()
	defer m.mu.Unlock()
	m.deletedRoutes = append(m.deletedRoutes, req)
	return &rpcclient.RoutePatternDeleteResult{Deleted: true}, nil
}

func (m *mockRPCClient) RoutePatternList(ctx context.Context, worker string) (*rpcclient.RoutePatternListResult, error) {
	return &rpcclient.RoutePatternListResult{}, nil
}

func (m *mockRPCClient) ScalingSetPolicy(ctx context.Context, req rpcclient.ScalingPolicyParams) (*rpcclient.ScalingPolicyResult, error) {
	m.mu.Lock()
	defer m.mu.Unlock()
	m.scalingPolicies = append(m.scalingPolicies, req)
	return &rpcclient.ScalingPolicyResult{Updated: true, Worker: req.Worker}, nil
}

func (m *mockRPCClient) ScalingGetStatus(ctx context.Context, worker string) (*rpcclient.ScalingStatusResult, error) {
	m.mu.Lock()
	defer m.mu.Unlock()
	if m.scalingStatuses != nil {
		if st, ok := m.scalingStatuses[worker]; ok {
			cp := *st
			return &cp, nil
		}
	}
	return &rpcclient.ScalingStatusResult{Worker: worker, ActiveIsolates: 1, DesiredIsolates: 1}, nil
}

func (m *mockRPCClient) BindingCatalog(ctx context.Context) (*rpcclient.BindingCatalogResult, error) {
	return &rpcclient.BindingCatalogResult{TotalCount: 26, EnabledCount: 26}, nil
}

func (m *mockRPCClient) Close() error { return nil }

func newTestScheme(t *testing.T) *runtime.Scheme {
	t.Helper()
	s := runtime.NewScheme()
	if err := clientgoscheme.AddToScheme(s); err != nil {
		t.Fatalf("add k8s scheme: %v", err)
	}
	if err := v1alpha1.AddToScheme(s); err != nil {
		t.Fatalf("add v1alpha1 scheme: %v", err)
	}
	return s
}

func TestCustomBindingReconcileLifecycle(t *testing.T) {
	scheme := newTestScheme(t)
	ctx := context.Background()

	secret := &corev1.Secret{
		ObjectMeta: metav1.ObjectMeta{Name: "redis-creds", Namespace: "workerd-system"},
		Data:       map[string][]byte{"password": []byte("s3cr3t")},
	}
	cb := &v1alpha1.CustomBinding{
		ObjectMeta: metav1.ObjectMeta{Name: "custom-redis", Namespace: "workerd-system"},
		Spec: v1alpha1.CustomBindingSpec{
			BindingType: "custom_redis",
			Description: "Shared Redis cache",
			Provider: v1alpha1.CustomBindingProvider{
				Kind:      "redis",
				Endpoint:  "redis://redis.default.svc:6379",
				SecretRef: &v1alpha1.SecretKeyRef{Name: "redis-creds", Key: "password"},
				TimeoutMs: 3000,
			},
			Methods: []string{"get", "set"},
		},
	}

	k8sClient := fake.NewClientBuilder().
		WithScheme(scheme).
		WithStatusSubresource(&v1alpha1.CustomBinding{}, &v1alpha1.Worker{}, &v1alpha1.WorkerdCluster{}).
		WithObjects(secret, cb).
		Build()

	mockRPC := &mockRPCClient{}
	reconciler := &CustomBindingReconciler{
		Client:    k8sClient,
		Scheme:    scheme,
		Config:    OperatorConfig{}.WithDefaults(),
		RPCClient: mockRPC,
	}

	key := types.NamespacedName{Name: "custom-redis", Namespace: "workerd-system"}

	// First reconcile installs finalizer.
	if _, err := reconciler.Reconcile(ctx, ctrl.Request{NamespacedName: key}); err != nil {
		t.Fatalf("reconcile #1 failed: %v", err)
	}
	// Second reconcile syncs to Erlang RPC and sets Ready status.
	if _, err := reconciler.Reconcile(ctx, ctrl.Request{NamespacedName: key}); err != nil {
		t.Fatalf("reconcile #2 failed: %v", err)
	}

	var updated v1alpha1.CustomBinding
	if err := k8sClient.Get(ctx, key, &updated); err != nil {
		t.Fatalf("get updated CustomBinding: %v", err)
	}
	if !updated.Status.Registered || updated.Status.Phase != v1alpha1.CustomBindingPhaseReady {
		t.Fatalf("expected Registered+Ready status, got %+v", updated.Status)
	}
	if len(mockRPC.upsertedBindings) != 1 || mockRPC.upsertedBindings[0].Provider.Secret != "s3cr3t" {
		t.Fatalf("expected RPC upsert with resolved secret, got %+v", mockRPC.upsertedBindings)
	}

	// Delete CR and reconcile -> must call DeleteBinding and remove finalizer.
	if err := k8sClient.Delete(ctx, &updated); err != nil {
		t.Fatalf("delete CustomBinding: %v", err)
	}
	if _, err := reconciler.Reconcile(ctx, ctrl.Request{NamespacedName: key}); err != nil {
		t.Fatalf("reconcile delete failed: %v", err)
	}
	if len(mockRPC.deletedBindings) != 1 || mockRPC.deletedBindings[0].BindingType != "custom_redis" {
		t.Fatalf("expected RPC delete for custom_redis, got %+v", mockRPC.deletedBindings)
	}
}

func TestWorkerReconcileEndToEndAndDependentWatch(t *testing.T) {
	scheme := newTestScheme(t)
	ctx := context.Background()

	bundleCM := &corev1.ConfigMap{
		ObjectMeta: metav1.ObjectMeta{
			Name:      "worker-bundle-hello",
			Namespace: "default",
			Annotations: map[string]string{
				v1alpha1.AnnotationModuleTypes: `{"index.js":"esm","chunks/util.js":"esm"}`,
				v1alpha1.AnnotationModuleFiles: `{"index.js":"index.js","chunks__util.js":"chunks/util.js"}`,
			},
		},
		Data: map[string]string{
			"index.js":        `import { hi } from "./chunks/util.js"; export default { async fetch(req, env) { return new Response(hi()); } }`,
			"chunks__util.js": `export const hi = () => "hello";`,
		},
	}

	workerSecret := &corev1.Secret{
		ObjectMeta: metav1.ObjectMeta{Name: "worker-secrets-hello", Namespace: "default"},
		Data:       map[string][]byte{"API_KEY": []byte("tok-secret-123")},
	}

	sharedCB := &v1alpha1.CustomBinding{
		ObjectMeta: metav1.ObjectMeta{Name: "custom-echo", Namespace: "workerd-system"},
		Spec: v1alpha1.CustomBindingSpec{
			BindingType: "custom_echo",
			Provider: v1alpha1.CustomBindingProvider{
				Kind:          "echo",
				DefaultConfig: v1alpha1.MustJSON(map[string]any{"origin": "cluster"}),
			},
		},
	}

	replicas := int32(2)
	worker := &v1alpha1.Worker{
		ObjectMeta: metav1.ObjectMeta{Name: "hello", Namespace: "default"},
		Spec: v1alpha1.WorkerSpec{
			AccountID:         "default",
			ScriptName:        "hello",
			Format:            v1alpha1.WorkerFormatESM,
			MainModule:        "index.js",
			CompatibilityDate: "2026-10-01",
			Replicas:          &replicas,
			ActiveVersionID:   "ver-1",
			BundleRef:         &v1alpha1.BundleRef{ConfigMapName: "worker-bundle-hello"},
			SecretsRef:        &v1alpha1.SecretsRef{SecretName: "worker-secrets-hello"},
			Bindings: []v1alpha1.BindingSpec{
				{Name: "API_KEY", Type: v1alpha1.BindingTypeSecretText},
				{Name: "ECHO", Type: "custom_echo", Config: v1alpha1.MustJSON(map[string]any{"tag": "w1"})},
			},
		},
	}

	k8sClient := fake.NewClientBuilder().
		WithScheme(scheme).
		WithStatusSubresource(&v1alpha1.Worker{}, &v1alpha1.CustomBinding{}, &v1alpha1.WorkerdCluster{}).
		WithObjects(bundleCM, workerSecret, sharedCB, worker).
		Build()

	mockRPC := &mockRPCClient{}
	reconciler := &WorkerReconciler{
		Client:    k8sClient,
		Scheme:    scheme,
		Config:    OperatorConfig{RPCAuthToken: "op-token"}.WithDefaults(),
		RPCClient: mockRPC,
	}

	key := types.NamespacedName{Name: "hello", Namespace: "default"}

	// Reconcile #1 installs finalizer; #2 creates Secret, Deployment, Service, and syncs RPC route.
	if _, err := reconciler.Reconcile(ctx, ctrl.Request{NamespacedName: key}); err != nil {
		t.Fatalf("reconcile #1 failed: %v", err)
	}
	if _, err := reconciler.Reconcile(ctx, ctrl.Request{NamespacedName: key}); err != nil {
		t.Fatalf("reconcile #2 failed: %v", err)
	}

	// Verify rendered config Secret.
	var cfgSecret corev1.Secret
	if err := k8sClient.Get(ctx, types.NamespacedName{Name: "workerd-cfg-hello", Namespace: "default"}, &cfgSecret); err != nil {
		t.Fatalf("expected workerd-cfg-hello Secret: %v", err)
	}
	capnpStr := string(cfgSecret.Data["config.capnp"])
	if !strings.Contains(capnpStr, `tok-secret-123`) || !strings.Contains(capnpStr, `workerd-operator:rpc-binding`) {
		t.Fatalf("rendered config.capnp missing secret or wrapped binding:\n%s", capnpStr)
	}
	if len(cfgSecret.Data["ext__rpc-binding.js"]) == 0 || len(cfgSecret.Data["ext__health-worker.js"]) == 0 {
		t.Fatalf("expected extension files in workerd-cfg-hello Secret, got keys: %v", cfgSecret.Data)
	}

	// Verify Deployment security context, probes, env, and projected volume.
	var dep appsv1.Deployment
	if err := k8sClient.Get(ctx, types.NamespacedName{Name: "worker-hello", Namespace: "default"}, &dep); err != nil {
		t.Fatalf("expected worker-hello Deployment: %v", err)
	}
	if *dep.Spec.Replicas != 2 {
		t.Fatalf("expected replicas=2, got %d", *dep.Spec.Replicas)
	}
	c := dep.Spec.Template.Spec.Containers[0]
	if c.Image != DefaultWorkerdImage {
		t.Fatalf("unexpected image %q", c.Image)
	}
	if *c.SecurityContext.RunAsUser != 65532 || !*c.SecurityContext.ReadOnlyRootFilesystem || !*c.SecurityContext.RunAsNonRoot {
		t.Fatalf("unexpected container securityContext: %+v", c.SecurityContext)
	}
	if c.ReadinessProbe.HTTPGet.Path != "/healthz" || c.ReadinessProbe.HTTPGet.Port.StrVal != "health" {
		t.Fatalf("unexpected readiness probe: %+v", c.ReadinessProbe)
	}
	if dep.Spec.Template.Annotations[v1alpha1.AnnotationConfigHash] == "" {
		t.Fatal("expected config-hash annotation on PodTemplate")
	}
	if dep.Spec.Template.Spec.Volumes[0].Projected == nil || len(dep.Spec.Template.Spec.Volumes[0].Projected.Sources) != 2 {
		t.Fatalf("expected 2 projected volume sources (Secret + bundle ConfigMap), got %+v", dep.Spec.Template.Spec.Volumes)
	}

	// Verify Service.
	var svc corev1.Service
	if err := k8sClient.Get(ctx, types.NamespacedName{Name: "worker-hello", Namespace: "default"}, &svc); err != nil {
		t.Fatalf("expected worker-hello Service: %v", err)
	}
	if svc.Spec.Type != corev1.ServiceTypeClusterIP || len(svc.Spec.Ports) != 2 {
		t.Fatalf("unexpected Service spec: %+v", svc.Spec)
	}

	// Verify RPC route upsert and Worker.Status.
	if len(mockRPC.upsertedWorkers) != 1 || mockRPC.upsertedWorkers[0].Worker != "hello" {
		t.Fatalf("expected RPC route upsert for hello, got %+v", mockRPC.upsertedWorkers)
	}

	// Simulate Deployment becoming ready and re-reconcile -> Worker phase should transition to Ready!
	dep.Status.ReadyReplicas = 2
	if err := k8sClient.Status().Update(ctx, &dep); err != nil {
		t.Fatalf("update dep status: %v", err)
	}
	if _, err := reconciler.Reconcile(ctx, ctrl.Request{NamespacedName: key}); err != nil {
		t.Fatalf("reconcile #3 failed: %v", err)
	}
	var updatedWorker v1alpha1.Worker
	if err := k8sClient.Get(ctx, key, &updatedWorker); err != nil {
		t.Fatalf("get updated Worker: %v", err)
	}
	if updatedWorker.Status.Phase != v1alpha1.WorkerPhaseReady || updatedWorker.Status.ReadyReplicas != 2 {
		t.Fatalf("expected Ready phase with 2 ready replicas, got %+v", updatedWorker.Status)
	}

	// Verify CustomBinding change maps to dependent Worker reconcile request!
	reqs := reconciler.WorkersForCustomBinding(ctx, sharedCB)
	if len(reqs) != 1 || reqs[0].Name != "hello" || reqs[0].Namespace != "default" {
		t.Fatalf("expected WorkersForCustomBinding to enqueue default/hello, got %+v", reqs)
	}

	// Delete Worker -> must unregister route from Erlang RPC and strip finalizer.
	if err := k8sClient.Delete(ctx, &updatedWorker); err != nil {
		t.Fatalf("delete Worker: %v", err)
	}
	if _, err := reconciler.Reconcile(ctx, ctrl.Request{NamespacedName: key}); err != nil {
		t.Fatalf("reconcile delete failed: %v", err)
	}
	if len(mockRPC.deletedWorkers) != 1 || mockRPC.deletedWorkers[0].Worker != "hello" {
		t.Fatalf("expected RPC route delete for hello, got %+v", mockRPC.deletedWorkers)
	}
}

func TestWorkerdClusterReconcile(t *testing.T) {
	scheme := newTestScheme(t)
	ctx := context.Background()

	r2Creds := &corev1.Secret{
		ObjectMeta: metav1.ObjectMeta{Name: "r2-s3-creds", Namespace: "workerd-system"},
		Data: map[string][]byte{
			"accessKeyId":     []byte("AKIA_TEST"),
			"secretAccessKey": []byte("SECRET_TEST"),
		},
	}
	reqBacking := true
	cluster := &v1alpha1.WorkerdCluster{
		ObjectMeta: metav1.ObjectMeta{Name: "default", Namespace: "workerd-system"},
		Spec: v1alpha1.WorkerdClusterSpec{
			DefaultImage:    DefaultWorkerdImage,
			ShutdownDelayMs: 5000,
			Storage: &v1alpha1.StorageSpec{
				KV: &v1alpha1.KVStorageSpec{Backend: "redis", RedisURL: "redis://redis:6379"},
				R2: &v1alpha1.R2StorageSpec{
					Backend:              "s3",
					RequireBackingBucket: &reqBacking,
					DefaultS3: &v1alpha1.R2S3DefaultsSpec{
						Endpoint:             "https://minio.local:9000",
						Region:               "us-east-1",
						CredentialsSecretRef: &v1alpha1.SecretNameRef{Name: "r2-s3-creds"},
					},
					Buckets: []v1alpha1.R2BucketBackingSpec{
						{Name: "media", Provider: "s3", BackingBucket: "corp-media", Prefix: "prod/"},
					},
				},
			},
			POP: &v1alpha1.POPSpec{
				ID:       "pop-east",
				Region:   "us-east",
				Priority: 100,
			},
			Federation: &v1alpha1.FederationSpec{
				Enabled: true,
				Peers: []v1alpha1.FederationPeerSpec{
					{ID: "pop-west", Region: "us-west", Endpoint: "http://pop-west:8081", Priority: 90},
				},
			},
		},
	}
	rpcSts := &appsv1.StatefulSet{
		ObjectMeta: metav1.ObjectMeta{Name: "workerd-rpc", Namespace: "workerd-system"},
		Status:     appsv1.StatefulSetStatus{ReadyReplicas: 1},
	}
	apiDep := &appsv1.Deployment{
		ObjectMeta: metav1.ObjectMeta{Name: "workerd-api", Namespace: "workerd-system"},
		Status:     appsv1.DeploymentStatus{ReadyReplicas: 1},
	}
	w1 := &v1alpha1.Worker{ObjectMeta: metav1.ObjectMeta{Name: "w1", Namespace: "default"}}
	cb1 := &v1alpha1.CustomBinding{ObjectMeta: metav1.ObjectMeta{Name: "cb1", Namespace: "workerd-system"}}

	k8sClient := fake.NewClientBuilder().
		WithScheme(scheme).
		WithStatusSubresource(&v1alpha1.WorkerdCluster{}).
		WithObjects(cluster, r2Creds, rpcSts, apiDep, w1, cb1).
		Build()

	mockRPC := &mockRPCClient{}
	reconciler := &WorkerdClusterReconciler{
		Client:    k8sClient,
		Scheme:    scheme,
		Config:    OperatorConfig{}.WithDefaults(),
		RPCClient: mockRPC,
	}

	key := types.NamespacedName{Name: "default", Namespace: "workerd-system"}
	res, err := reconciler.Reconcile(ctx, ctrl.Request{NamespacedName: key})
	if err != nil {
		t.Fatalf("cluster reconcile failed: %v", err)
	}
	if res.RequeueAfter == 0 {
		t.Fatal("expected periodic requeue for WorkerdCluster telemetry")
	}

	var updated v1alpha1.WorkerdCluster
	if err := k8sClient.Get(ctx, key, &updated); err != nil {
		t.Fatalf("get updated cluster: %v", err)
	}
	if updated.Status.Phase != v1alpha1.ClusterPhaseReady ||
		!updated.Status.RPCConnected ||
		updated.Status.WorkerCount != 1 ||
		updated.Status.CustomBindingCount != 1 ||
		updated.Status.RPCReadyReplicas != 1 ||
		updated.Status.APIReadyReplicas != 1 ||
		updated.Status.POPID != "pop-east" ||
		!updated.Status.IsGlobalLeader ||
		updated.Status.GlobalLeaderTerm != 3 ||
		updated.Status.ConnectedPeers != 1 ||
		updated.Status.ReplicatedVersions != 2 ||
		updated.Status.LeaderStatus == nil ||
		len(updated.Status.FederationPeers) != 1 {
		t.Fatalf("unexpected WorkerdCluster status: %+v", updated.Status)
	}
	if len(mockRPC.configuredPOPs) != 1 || mockRPC.configuredPOPs[0].POPID != "pop-east" {
		t.Fatalf("expected pop.configure to be called for pop-east, got %+v", mockRPC.configuredPOPs)
	}
	if len(mockRPC.configuredR2) != 1 || mockRPC.configuredR2[0].Bucket != "media" ||
		mockRPC.configuredR2[0].AccessKeyID != "AKIA_TEST" || mockRPC.configuredR2[0].Endpoint != "https://minio.local:9000" {
		t.Fatalf("expected r2.configure_bucket with resolved S3 creds & default endpoint, got %+v", mockRPC.configuredR2)
	}
}

func TestWorkerInlineModulesAndCustomShimRollout(t *testing.T) {
	scheme := newTestScheme(t)
	ctx := context.Background()

	cb := &v1alpha1.CustomBinding{
		ObjectMeta: metav1.ObjectMeta{Name: "custom-http", Namespace: "default"},
		Spec: v1alpha1.CustomBindingSpec{
			BindingType: "custom_http",
			Provider: v1alpha1.CustomBindingProvider{
				Kind:     "http_service",
				Endpoint: "http://backend.default.svc:8080",
			},
			ClientShim: `export default function(env) { return { ver: () => 1 }; }`,
		},
	}
	w := &v1alpha1.Worker{
		ObjectMeta: metav1.ObjectMeta{Name: "inline-w", Namespace: "default"},
		Spec: v1alpha1.WorkerSpec{
			MainModule:        "index.js",
			CompatibilityDate: "2026-10-01",
			InlineModules: []v1alpha1.InlineModule{
				{Name: "index.js", Type: "esm", Content: `export default { fetch(r, env) { return new Response(String(env.API.ver())); } }`},
			},
			Bindings: []v1alpha1.BindingSpec{
				{Name: "API", Type: "custom_http"},
			},
		},
	}

	k8sClient := fake.NewClientBuilder().
		WithScheme(scheme).
		WithStatusSubresource(&v1alpha1.Worker{}, &v1alpha1.CustomBinding{}).
		WithObjects(cb, w).
		Build()

	reconciler := &WorkerReconciler{
		Client:    k8sClient,
		Scheme:    scheme,
		Config:    OperatorConfig{}.WithDefaults(),
		RPCClient: &mockRPCClient{},
	}

	key := types.NamespacedName{Name: "inline-w", Namespace: "default"}
	_, _ = reconciler.Reconcile(ctx, ctrl.Request{NamespacedName: key})
	if _, err := reconciler.Reconcile(ctx, ctrl.Request{NamespacedName: key}); err != nil {
		t.Fatalf("reconcile inline worker failed: %v", err)
	}

	var dep1 appsv1.Deployment
	if err := k8sClient.Get(ctx, types.NamespacedName{Name: "worker-inline-w", Namespace: "default"}, &dep1); err != nil {
		t.Fatalf("get dep1: %v", err)
	}
	hash1 := dep1.Spec.Template.Annotations[v1alpha1.AnnotationConfigHash]
	if len(dep1.Spec.Template.Spec.Volumes[0].Projected.Sources) != 1 {
		t.Fatalf("expected 1 projected volume source for inline modules, got %d", len(dep1.Spec.Template.Spec.Volumes[0].Projected.Sources))
	}

	// Update CustomBinding clientShim -> re-reconciling Worker must change configHash to trigger rolling reload!
	cb.Spec.ClientShim = `export default function(env) { return { ver: () => 2 }; }`
	if err := k8sClient.Update(ctx, cb); err != nil {
		t.Fatalf("update cb: %v", err)
	}
	if _, err := reconciler.Reconcile(ctx, ctrl.Request{NamespacedName: key}); err != nil {
		t.Fatalf("reconcile after shim update failed: %v", err)
	}

	var dep2 appsv1.Deployment
	if err := k8sClient.Get(ctx, types.NamespacedName{Name: "worker-inline-w", Namespace: "default"}, &dep2); err != nil {
		t.Fatalf("get dep2: %v", err)
	}
	hash2 := dep2.Spec.Template.Annotations[v1alpha1.AnnotationConfigHash]
	if hash1 == hash2 {
		t.Fatalf("expected config-hash to change when CustomBinding clientShim changes (both=%q)", hash1)
	}
}

func TestCustomBindingValidationError(t *testing.T) {
	scheme := newTestScheme(t)
	ctx := context.Background()

	badCB := &v1alpha1.CustomBinding{
		ObjectMeta: metav1.ObjectMeta{Name: "bad-http", Namespace: "default"},
		Spec: v1alpha1.CustomBindingSpec{
			BindingType: "custom_broken",
			Provider:    v1alpha1.CustomBindingProvider{Kind: "http_service"}, // missing endpoint!
		},
	}

	k8sClient := fake.NewClientBuilder().
		WithScheme(scheme).
		WithStatusSubresource(&v1alpha1.CustomBinding{}).
		WithObjects(badCB).
		Build()

	reconciler := &CustomBindingReconciler{
		Client:    k8sClient,
		Scheme:    scheme,
		Config:    OperatorConfig{}.WithDefaults(),
		RPCClient: &mockRPCClient{},
	}

	key := types.NamespacedName{Name: "bad-http", Namespace: "default"}
	_, _ = reconciler.Reconcile(ctx, ctrl.Request{NamespacedName: key})
	if _, err := reconciler.Reconcile(ctx, ctrl.Request{NamespacedName: key}); err != nil {
		t.Fatalf("expected validation failure to record Error status without returning error, got: %v", err)
	}

	var updated v1alpha1.CustomBinding
	if err := k8sClient.Get(ctx, key, &updated); err != nil {
		t.Fatalf("get bad-http: %v", err)
	}
	if updated.Status.Phase != v1alpha1.CustomBindingPhaseError || updated.Status.Registered {
		t.Fatalf("expected Error phase and Registered=false, got %+v", updated.Status)
	}
}

func TestFederationSyncReplicateAndTombstone(t *testing.T) {
	scheme := newTestScheme(t)
	ctx := context.Background()

	k8sClient := fake.NewClientBuilder().
		WithScheme(scheme).
		WithStatusSubresource(&v1alpha1.Worker{}).
		Build()

	mockRPC := &mockRPCClient{
		replicatedVersions: []rpcclient.ReplicatedWorkerVersion{
			{
				ScriptName:        "edge-app",
				Namespace:         "default",
				AccountID:         "default",
				VersionID:         "ver-east-1",
				Format:            "esm",
				MainModule:        "index.js",
				CompatibilityDate: "2026-10-01",
				OriginPOP:         "pop-east",
				Replicas:          2,
				Crons:             []string{"*/10 * * * *"},
				Modules: []rpcclient.ReplicatedModule{
					{
						Name:       "index.js",
						Type:       "esm",
						ContentB64: base64.StdEncoding.EncodeToString([]byte(`export default { fetch() { return new Response("from-east"); } }`)),
					},
				},
				Bindings: []json.RawMessage{
					json.RawMessage(`{"name":"ENV_NAME","type":"plain_text","text":"global"}`),
				},
			},
		},
	}

	syncer := &FederationSync{
		Client:    k8sClient,
		Config:    OperatorConfig{POPID: "pop-west"}.WithDefaults(),
		RPCClient: mockRPC,
	}
	if !syncer.NeedLeaderElection() {
		t.Fatal("FederationSync must require Kubernetes Lease leader election")
	}

	// Pass 1: creates local Worker CR + bundle ConfigMap.
	if err := syncer.SyncOnce(ctx); err != nil {
		t.Fatalf("SyncOnce #1 failed: %v", err)
	}
	var w v1alpha1.Worker
	if err := k8sClient.Get(ctx, types.NamespacedName{Name: "edge-app", Namespace: "default"}, &w); err != nil {
		t.Fatalf("expected replicated Worker CR: %v", err)
	}
	if w.Spec.SourcePOP != "pop-east" || w.Spec.ReplicatedVersion != "ver-east-1" || *w.Spec.Replicas != 2 {
		t.Fatalf("unexpected replicated Worker spec: %+v", w.Spec)
	}
	rv1 := w.ResourceVersion

	var cm corev1.ConfigMap
	if err := k8sClient.Get(ctx, types.NamespacedName{Name: "worker-bundle-edge-app", Namespace: "default"}, &cm); err != nil {
		t.Fatalf("expected replicated bundle ConfigMap: %v", err)
	}
	if !strings.Contains(cm.Data["index.js"], "from-east") {
		t.Fatalf("unexpected replicated bundle data: %+v", cm.Data)
	}

	// Pass 2 (same version): must be strictly idempotent (ResourceVersion unchanged).
	if err := syncer.SyncOnce(ctx); err != nil {
		t.Fatalf("SyncOnce #2 failed: %v", err)
	}
	var w2 v1alpha1.Worker
	_ = k8sClient.Get(ctx, types.NamespacedName{Name: "edge-app", Namespace: "default"}, &w2)
	if w2.ResourceVersion != rv1 {
		t.Fatalf("expected idempotent no-op sync, ResourceVersion changed %s -> %s", rv1, w2.ResourceVersion)
	}

	// Pass 3 (tombstone deletion): removes local Worker CR and bundle ConfigMap.
	mockRPC.replicatedVersions[0].VersionID = "ver-east-2"
	mockRPC.replicatedVersions[0].Deleted = true
	if err := syncer.SyncOnce(ctx); err != nil {
		t.Fatalf("SyncOnce #3 (tombstone) failed: %v", err)
	}
	if err := k8sClient.Get(ctx, types.NamespacedName{Name: "edge-app", Namespace: "default"}, &w); err == nil {
		t.Fatal("expected replicated Worker CR to be deleted on tombstone")
	}
}

func TestWorkerCronAndAssetsReconcile(t *testing.T) {
	scheme := newTestScheme(t)
	ctx := context.Background()

	assetsCM := &corev1.ConfigMap{
		ObjectMeta: metav1.ObjectMeta{Name: "site-assets", Namespace: "default"},
		Data:       map[string]string{"index.html": "<h1>hi</h1>"},
	}
	w := &v1alpha1.Worker{
		ObjectMeta: metav1.ObjectMeta{Name: "cron-worker", Namespace: "default"},
		Spec: v1alpha1.WorkerSpec{
			MainModule:        "index.js",
			CompatibilityDate: "2026-10-01",
			Crons:             []string{"*/5 * * * *"},
			InlineModules: []v1alpha1.InlineModule{
				{Name: "index.js", Type: "esm", Content: `export default { fetch(r, env) { return env.ASSETS.fetch(r); }, scheduled() {} }`},
			},
			Bindings: []v1alpha1.BindingSpec{
				{Name: "ASSETS", Type: v1alpha1.BindingTypeAssets, AssetConfigMap: "site-assets"},
			},
		},
	}

	k8sClient := fake.NewClientBuilder().
		WithScheme(scheme).
		WithStatusSubresource(&v1alpha1.Worker{}).
		WithObjects(assetsCM, w).
		Build()

	mockRPC := &mockRPCClient{}
	reconciler := &WorkerReconciler{
		Client:    k8sClient,
		Scheme:    scheme,
		Config:    OperatorConfig{}.WithDefaults(),
		RPCClient: mockRPC,
	}

	key := types.NamespacedName{Name: "cron-worker", Namespace: "default"}
	_, _ = reconciler.Reconcile(ctx, ctrl.Request{NamespacedName: key})
	if _, err := reconciler.Reconcile(ctx, ctrl.Request{NamespacedName: key}); err != nil {
		t.Fatalf("reconcile cron worker failed: %v", err)
	}

	if len(mockRPC.upsertedCrons) != 1 || mockRPC.upsertedCrons[0].Crons[0] != "*/5 * * * *" {
		t.Fatalf("expected cron.upsert with */5 * * * *, got %+v", mockRPC.upsertedCrons)
	}

	var dep appsv1.Deployment
	if err := k8sClient.Get(ctx, types.NamespacedName{Name: "worker-cron-worker", Namespace: "default"}, &dep); err != nil {
		t.Fatalf("get deployment: %v", err)
	}
	if len(dep.Spec.Template.Spec.Volumes[0].Projected.Sources) != 2 {
		t.Fatalf("expected 2 projected sources (config Secret + site-assets ConfigMap), got %d", len(dep.Spec.Template.Spec.Volumes[0].Projected.Sources))
	}
}

type testPluginRenderer struct{}

func (testPluginRenderer) Key() string             { return "ai_test_ctrl" }
func (testPluginRenderer) WranglerTypes() []string { return []string{"ai_test_ctrl"} }
func (testPluginRenderer) Render(ctx *capnpgen.RenderContext, idx int, b v1alpha1.BindingSpec) (string, error) {
	return ctx.RenderJSONBinding(b.Name, map[string]any{"enabled": true})
}

func TestWorkerDisabledBindingCondition(t *testing.T) {
	capnpgen.RegisterNativeBinding(testPluginRenderer{})
	t.Cleanup(func() { capnpgen.UnregisterNativeBinding("ai_test_ctrl") })

	scheme := newTestScheme(t)
	ctx := context.Background()

	cluster := &v1alpha1.WorkerdCluster{
		ObjectMeta: metav1.ObjectMeta{Name: "default", Namespace: "workerd-system"},
		Spec: v1alpha1.WorkerdClusterSpec{
			Bindings: map[string]v1alpha1.BindingToggleSpec{
				"ai_test_ctrl": {Enabled: false},
			},
		},
	}
	w := &v1alpha1.Worker{
		ObjectMeta: metav1.ObjectMeta{Name: "ai-disabled", Namespace: "default"},
		Spec: v1alpha1.WorkerSpec{
			MainModule: "index.js",
			InlineModules: []v1alpha1.InlineModule{
				{Name: "index.js", Type: "esm", Content: `export default { fetch() { return new Response("ok"); } }`},
			},
			Bindings: []v1alpha1.BindingSpec{
				{Name: "AI", Type: "ai_test_ctrl"},
			},
		},
	}

	k8sClient := fake.NewClientBuilder().
		WithScheme(scheme).
		WithStatusSubresource(&v1alpha1.Worker{}, &v1alpha1.WorkerdCluster{}).
		WithObjects(cluster, w).
		Build()

	reconciler := &WorkerReconciler{
		Client:    k8sClient,
		Scheme:    scheme,
		Config:    OperatorConfig{}.WithDefaults(),
		RPCClient: &mockRPCClient{},
	}

	key := types.NamespacedName{Name: "ai-disabled", Namespace: "default"}
	_, _ = reconciler.Reconcile(ctx, ctrl.Request{NamespacedName: key})
	if _, err := reconciler.Reconcile(ctx, ctrl.Request{NamespacedName: key}); err != nil {
		t.Fatalf("expected disabled binding to record Condition without requeue error, got: %v", err)
	}

	var updated v1alpha1.Worker
	if err := k8sClient.Get(ctx, key, &updated); err != nil {
		t.Fatalf("get worker: %v", err)
	}
	if updated.Status.Phase != v1alpha1.WorkerPhaseFailed {
		t.Fatalf("expected Failed phase, got %q", updated.Status.Phase)
	}
	cond := apimeta.FindStatusCondition(updated.Status.Conditions, "BindingDisabled")
	if cond == nil || cond.Status != metav1.ConditionTrue || cond.Reason != "BindingDisabled" {
		t.Fatalf("expected BindingDisabled=True condition, got %+v", updated.Status.Conditions)
	}
}

func TestWorkerCustomDomainsAndRoutesIngressReconcile(t *testing.T) {
	scheme := newTestScheme(t)
	ctx := context.Background()

	w := &v1alpha1.Worker{
		ObjectMeta: metav1.ObjectMeta{Name: "gateway", Namespace: "default"},
		Spec: v1alpha1.WorkerSpec{
			ScriptName: "gateway",
			MainModule: "index.js",
			InlineModules: []v1alpha1.InlineModule{
				{Name: "index.js", Type: "esm", Content: `export default { fetch() { return new Response("gw"); } }`},
			},
			CustomDomains: []v1alpha1.CustomDomainSpec{
				{Hostname: "api.acme.example.com", ZoneName: "acme.example.com", TLSSecretRef: "acme-api-tls"},
				{Hostname: "edge.acme.example.com", ZoneName: "acme.example.com"},
			},
			Routes: []v1alpha1.CustomRouteSpec{
				{ID: "r-api", Pattern: "acme.example.com/v1/*", ZoneName: "acme.example.com", Priority: 10},
				{ID: "r-wild", Pattern: "*.acme.example.com/app/*", ZoneName: "acme.example.com", Priority: 20},
				{ID: "r-health", Pattern: "*/health", Priority: 30},
			},
		},
	}

	k8sClient := fake.NewClientBuilder().
		WithScheme(scheme).
		WithStatusSubresource(&v1alpha1.Worker{}).
		WithObjects(w).
		Build()

	mockRPC := &mockRPCClient{}
	reconciler := &WorkerReconciler{
		Client:    k8sClient,
		Scheme:    scheme,
		Config:    OperatorConfig{}.WithDefaults(),
		RPCClient: mockRPC,
	}

	key := types.NamespacedName{Name: "gateway", Namespace: "default"}
	_, _ = reconciler.Reconcile(ctx, ctrl.Request{NamespacedName: key})
	if _, err := reconciler.Reconcile(ctx, ctrl.Request{NamespacedName: key}); err != nil {
		t.Fatalf("reconcile gateway failed: %v", err)
	}

	// Verify Ingress created with rules and TLS block.
	var ing networkingv1.Ingress
	ingKey := types.NamespacedName{Name: IngressName("gateway"), Namespace: "default"}
	if err := k8sClient.Get(ctx, ingKey, &ing); err != nil {
		t.Fatalf("expected Ingress %s to be created: %v", ingKey, err)
	}
	if len(ing.Spec.TLS) != 1 || ing.Spec.TLS[0].SecretName != "acme-api-tls" || len(ing.Spec.TLS[0].Hosts) != 1 || ing.Spec.TLS[0].Hosts[0] != "api.acme.example.com" {
		t.Fatalf("unexpected Ingress TLS config: %+v", ing.Spec.TLS)
	}
	if len(ing.Spec.Rules) != 5 {
		t.Fatalf("expected 5 Ingress rules (2 custom domains + 3 distinct route hosts), got %d: %+v", len(ing.Spec.Rules), ing.Spec.Rules)
	}
	ruleByHost := map[string]string{}
	for _, rule := range ing.Spec.Rules {
		if rule.HTTP != nil && len(rule.HTTP.Paths) > 0 {
			ruleByHost[rule.Host] = rule.HTTP.Paths[0].Path
			if rule.HTTP.Paths[0].Backend.Service.Name != "worker-gateway" || rule.HTTP.Paths[0].Backend.Service.Port.Number != 8080 {
				t.Fatalf("unexpected backend on rule %q: %+v", rule.Host, rule.HTTP.Paths[0].Backend)
			}
		}
	}
	if ruleByHost["api.acme.example.com"] != "/" ||
		ruleByHost["acme.example.com"] != "/v1" ||
		ruleByHost["*.acme.example.com"] != "/app" ||
		ruleByHost[""] != "/health" {
		t.Fatalf("unexpected parsed Ingress rules: %+v", ruleByHost)
	}

	// Verify Erlang RPC received domain.upsert & route.pattern_upsert.
	if len(mockRPC.upsertedDomains) != 2 || mockRPC.upsertedDomains[0].Hostname != "api.acme.example.com" {
		t.Fatalf("expected 2 domain.upsert calls, got %+v", mockRPC.upsertedDomains)
	}
	if len(mockRPC.upsertedRoutes) != 3 || mockRPC.upsertedRoutes[0].Pattern != "acme.example.com/v1/*" {
		t.Fatalf("expected 3 route.pattern_upsert calls, got %+v", mockRPC.upsertedRoutes)
	}

	// Verify Worker.Status.CustomDomains populated.
	var updated v1alpha1.Worker
	if err := k8sClient.Get(ctx, key, &updated); err != nil {
		t.Fatalf("get updated worker: %v", err)
	}
	if len(updated.Status.CustomDomains) != 2 || updated.Status.CustomDomains[0].IngressName != IngressName("gateway") {
		t.Fatalf("unexpected Worker.Status.CustomDomains: %+v", updated.Status.CustomDomains)
	}

	// Remove custom domains & routes -> Ingress must be deleted cleanly!
	updated.Spec.CustomDomains = nil
	updated.Spec.Routes = nil
	if err := k8sClient.Update(ctx, &updated); err != nil {
		t.Fatalf("clear domains/routes: %v", err)
	}
	if _, err := reconciler.Reconcile(ctx, ctrl.Request{NamespacedName: key}); err != nil {
		t.Fatalf("reconcile after clearing domains/routes failed: %v", err)
	}
	if err := k8sClient.Get(ctx, ingKey, &ing); err == nil {
		t.Fatal("expected Ingress to be deleted when customDomains and routes are empty")
	}

	// Re-add one domain + route and delete Worker -> finalizer must call DomainDelete + RoutePatternDelete.
	if err := k8sClient.Get(ctx, key, &updated); err != nil {
		t.Fatalf("re-fetch worker: %v", err)
	}
	updated.Spec.CustomDomains = []v1alpha1.CustomDomainSpec{{Hostname: "api.acme.example.com"}}
	updated.Spec.Routes = []v1alpha1.CustomRouteSpec{{ID: "r-api", Pattern: "acme.example.com/v1/*"}}
	if err := k8sClient.Update(ctx, &updated); err != nil {
		t.Fatalf("re-add domain/route: %v", err)
	}
	if err := k8sClient.Delete(ctx, &updated); err != nil {
		t.Fatalf("delete worker: %v", err)
	}
	if _, err := reconciler.Reconcile(ctx, ctrl.Request{NamespacedName: key}); err != nil {
		t.Fatalf("reconcile delete failed: %v", err)
	}
	if len(mockRPC.deletedDomains) != 1 || mockRPC.deletedDomains[0].Hostname != "api.acme.example.com" {
		t.Fatalf("expected domain.delete on worker deletion, got %+v", mockRPC.deletedDomains)
	}
	if len(mockRPC.deletedRoutes) != 1 || mockRPC.deletedRoutes[0].ID != "r-api" {
		t.Fatalf("expected route.pattern_delete on worker deletion, got %+v", mockRPC.deletedRoutes)
	}
}

func TestIsolateAutoscalerScaleUpClampAndScaleDown(t *testing.T) {
	scheme := newTestScheme(t)
	ctx := context.Background()

	initReplicas := int32(1)
	w := &v1alpha1.Worker{
		ObjectMeta: metav1.ObjectMeta{Name: "burst-api", Namespace: "default"},
		Spec: v1alpha1.WorkerSpec{
			ScriptName: "burst-api",
			Scaling: &v1alpha1.IsolateScalingSpec{
				MinIsolates:              1,
				MaxIsolates:              5,
				MaxRequestsPerIsolate:    100,
				ScaleUpThresholdPct:      75,
				ScaleDownCooldownSeconds: 60,
				TargetConcurrency:        50,
			},
		},
	}
	dep := &appsv1.Deployment{
		ObjectMeta: metav1.ObjectMeta{Name: WorkloadName("burst-api"), Namespace: "default"},
		Spec:       appsv1.DeploymentSpec{Replicas: &initReplicas},
		Status:     appsv1.DeploymentStatus{ReadyReplicas: 1},
	}

	k8sClient := fake.NewClientBuilder().
		WithScheme(scheme).
		WithStatusSubresource(&v1alpha1.Worker{}, &appsv1.Deployment{}).
		WithObjects(w, dep).
		Build()

	mockRPC := &mockRPCClient{
		scalingStatuses: map[string]*rpcclient.ScalingStatusResult{
			"burst-api": {
				Worker:          "burst-api",
				ActiveIsolates:  1,
				DesiredIsolates: 4,
				InFlight:        190,
				TotalRequests:   500,
				UtilizationPct:  190.0,
			},
		},
	}

	now := time.Date(2026, 12, 9, 22, 0, 0, 0, time.UTC)
	autoscaler := &IsolateAutoscaler{
		Client:    k8sClient,
		Config:    OperatorConfig{}.WithDefaults(),
		RPCClient: mockRPC,
		Now:       func() time.Time { return now },
	}
	if !autoscaler.NeedLeaderElection() {
		t.Fatal("IsolateAutoscaler must require Kubernetes Lease leader election")
	}

	// Pass 1: scale up 1 -> 4.
	if err := autoscaler.ReconcileOnce(ctx); err != nil {
		t.Fatalf("ReconcileOnce (scale-up) failed: %v", err)
	}
	if len(mockRPC.scalingPolicies) != 1 || mockRPC.scalingPolicies[0].MaxIsolates != 5 {
		t.Fatalf("expected scaling.set_policy sync, got %+v", mockRPC.scalingPolicies)
	}
	var gotDep appsv1.Deployment
	if err := k8sClient.Get(ctx, types.NamespacedName{Name: WorkloadName("burst-api"), Namespace: "default"}, &gotDep); err != nil {
		t.Fatalf("get dep: %v", err)
	}
	if *gotDep.Spec.Replicas != 4 {
		t.Fatalf("expected replicas scaled up to 4, got %d", *gotDep.Spec.Replicas)
	}
	var gotW v1alpha1.Worker
	if err := k8sClient.Get(ctx, types.NamespacedName{Name: "burst-api", Namespace: "default"}, &gotW); err != nil {
		t.Fatalf("get worker: %v", err)
	}
	if gotW.Status.DesiredIsolates != 4 || gotW.Status.InFlightRequests != 190 || len(gotW.Status.ScaleEvents) != 1 {
		t.Fatalf("unexpected Worker scaling status after scale-up: %+v", gotW.Status)
	}

	// Pass 2: desiredIsolates=99 must clamp to maxIsolates=5!
	now = now.Add(10 * time.Second)
	mockRPC.scalingStatuses["burst-api"].DesiredIsolates = 99
	mockRPC.scalingStatuses["burst-api"].InFlight = 800
	if err := autoscaler.ReconcileOnce(ctx); err != nil {
		t.Fatalf("ReconcileOnce (clamp max) failed: %v", err)
	}
	_ = k8sClient.Get(ctx, types.NamespacedName{Name: WorkloadName("burst-api"), Namespace: "default"}, &gotDep)
	if *gotDep.Spec.Replicas != 5 {
		t.Fatalf("expected replicas clamped to maxIsolates=5, got %d", *gotDep.Spec.Replicas)
	}

	// Pass 3: scale down 5 -> 1 when traffic subsides.
	now = now.Add(90 * time.Second)
	mockRPC.scalingStatuses["burst-api"].DesiredIsolates = 1
	mockRPC.scalingStatuses["burst-api"].InFlight = 10
	mockRPC.scalingStatuses["burst-api"].UtilizationPct = 2.0
	if err := autoscaler.ReconcileOnce(ctx); err != nil {
		t.Fatalf("ReconcileOnce (scale-down) failed: %v", err)
	}
	_ = k8sClient.Get(ctx, types.NamespacedName{Name: WorkloadName("burst-api"), Namespace: "default"}, &gotDep)
	if *gotDep.Spec.Replicas != 1 {
		t.Fatalf("expected replicas scaled down to 1, got %d", *gotDep.Spec.Replicas)
	}
	_ = k8sClient.Get(ctx, types.NamespacedName{Name: "burst-api", Namespace: "default"}, &gotW)
	if len(gotW.Status.ScaleEvents) != 3 || gotW.Status.ScaleEvents[2].FromIsolates != 5 || gotW.Status.ScaleEvents[2].ToIsolates != 1 {
		t.Fatalf("expected 3 recorded scale events ending with 5->1, got %+v", gotW.Status.ScaleEvents)
	}

	// Verify ComputeDesiredIsolates threshold & cooldown logic directly.
	pol := v1alpha1.IsolateScalingSpec{
		MinIsolates:              0,
		MaxIsolates:              6,
		MaxRequestsPerIsolate:    100,
		ScaleUpThresholdPct:      75,
		ScaleDownCooldownSeconds: 60,
	}
	baseTime := time.Date(2026, 12, 9, 22, 0, 0, 0, time.UTC)
	// Wake from zero: 0 active + 1 in-flight -> 1 isolate.
	if d, _, _ := ComputeDesiredIsolates(0, 1, pol, time.Time{}, baseTime); d != 1 {
		t.Fatalf("expected wake-from-zero desired=1, got %d", d)
	}
	// Scale up at 80% utilization (>= 75%): 1 active + 80 in-flight -> 2 isolates.
	if d, _, _ := ComputeDesiredIsolates(1, 80, pol, baseTime, baseTime.Add(5*time.Second)); d != 2 {
		t.Fatalf("expected threshold breach scale-up desired=2, got %d", d)
	}
	// Cooldown blocks scale-down within 60s of lastScaleTime.
	if d, _, _ := ComputeDesiredIsolates(3, 0, pol, baseTime, baseTime.Add(30*time.Second)); d != 3 {
		t.Fatalf("expected cooldown to hold replicas at 3, got %d", d)
	}
	// After cooldown expires (65s), scales down to minIsolates=0.
	if d, _, _ := ComputeDesiredIsolates(3, 0, pol, baseTime, baseTime.Add(65*time.Second)); d != 0 {
		t.Fatalf("expected scale-to-zero after cooldown, got %d", d)
	}
}
