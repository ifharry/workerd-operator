package v1alpha1

import (
	"encoding/json"

	corev1 "k8s.io/api/core/v1"
	apiextensionsv1 "k8s.io/apiextensions-apiserver/pkg/apis/apiextensions/v1"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
)

// Well-known labels, annotations, and finalizers used across workerd-operator.
const (
	LabelAccountID  = "workerd.io/account-id"
	LabelScriptName = "workerd.io/script-name"
	LabelWorkerName = "workerd.io/worker"
	LabelManagedBy  = "app.kubernetes.io/managed-by"
	ManagedByValue  = "workerd-operator"

	AnnotationConfigHash  = "workerd.io/config-hash"
	AnnotationModuleTypes = "workerd.io/module-types"
	AnnotationModuleFiles = "workerd.io/module-files"

	FinalizerWorker        = "workerd.io/worker-finalizer"
	FinalizerCustomBinding = "workerd.io/custom-binding-finalizer"
)

// WorkerFormat defines the Cloudflare Worker bundle format.
type WorkerFormat string

const (
	WorkerFormatESM WorkerFormat = "esm"
	WorkerFormatSW  WorkerFormat = "sw"
)

// WorkerPhase describes the lifecycle phase of a Worker.
type WorkerPhase string

const (
	WorkerPhasePending   WorkerPhase = "Pending"
	WorkerPhaseDeploying WorkerPhase = "Deploying"
	WorkerPhaseReady     WorkerPhase = "Ready"
	WorkerPhaseFailed    WorkerPhase = "Failed"
)

// CustomBindingPhase describes the lifecycle phase of a CustomBinding.
type CustomBindingPhase string

const (
	CustomBindingPhasePending CustomBindingPhase = "Pending"
	CustomBindingPhaseReady   CustomBindingPhase = "Ready"
	CustomBindingPhaseError   CustomBindingPhase = "Error"
)

// ClusterPhase describes the lifecycle phase of a WorkerdCluster.
type ClusterPhase string

const (
	ClusterPhasePending  ClusterPhase = "Pending"
	ClusterPhaseDegraded ClusterPhase = "Degraded"
	ClusterPhaseReady    ClusterPhase = "Ready"
)

// Standard / native Cloudflare Workers binding type constants (docs/PROTOCOL.md §7.1).
const (
	BindingTypePlainText              = "plain_text"
	BindingTypeSecretText             = "secret_text"
	BindingTypeJSON                   = "json"
	BindingTypeData                   = "data"
	BindingTypeDataBlob               = "data_blob"
	BindingTypeTextBlob               = "text_blob"
	BindingTypeWasmModule             = "wasm_module"
	BindingTypeCryptoKey              = "crypto_key"
	BindingTypeService                = "service"
	BindingTypeKVNamespace            = "kv_namespace"
	BindingTypeDurableObjectNamespace = "durable_object_namespace"
	BindingTypeR2Bucket               = "r2_bucket"
	BindingTypeD1                     = "d1"
	BindingTypeQueue                  = "queue"
	BindingTypeAnalyticsEngine        = "analytics_engine"
	BindingTypeHyperdrive             = "hyperdrive"
	BindingTypeRateLimit              = "ratelimit"
	BindingTypeAssets                 = "assets"
)

// IsStandardBindingType reports whether bindingType is handled directly as a native Cloudflare binding.
func IsStandardBindingType(bindingType string) bool {
	switch bindingType {
	case BindingTypePlainText,
		BindingTypeSecretText,
		BindingTypeJSON,
		BindingTypeData,
		BindingTypeDataBlob,
		BindingTypeTextBlob,
		BindingTypeWasmModule,
		BindingTypeCryptoKey,
		BindingTypeService,
		BindingTypeKVNamespace,
		BindingTypeDurableObjectNamespace,
		BindingTypeR2Bucket,
		BindingTypeD1,
		BindingTypeQueue,
		BindingTypeAnalyticsEngine,
		BindingTypeHyperdrive,
		BindingTypeRateLimit,
		BindingTypeAssets:
		return true
	default:
		return false
	}
}

// BundleRef points to a Kubernetes ConfigMap containing Worker module files.
type BundleRef struct {
	ConfigMapName string `json:"configMapName"`
	ETag          string `json:"etag,omitempty"`
}

// InlineModule embeds a single Worker module directly in the Worker CR spec.
type InlineModule struct {
	Name       string `json:"name"`
	Type       string `json:"type,omitempty"` // "esm" | "cjs" | "text" | "data" | "wasm" | "json"
	Content    string `json:"content,omitempty"`
	BinaryData []byte `json:"binaryData,omitempty"`
}

// SecretsRef points to a Kubernetes Secret storing secret_text binding values.
type SecretsRef struct {
	SecretName string `json:"secretName"`
}

// CryptoKeySpec defines an in-isolate Web Crypto key binding.
type CryptoKeySpec struct {
	Format      string                `json:"format"` // "raw" | "hex" | "base64" | "pkcs8" | "spki" | "jwk"
	KeyData     string                `json:"keyData"`
	Algorithm   *apiextensionsv1.JSON `json:"algorithm,omitempty"`
	Extractable bool                  `json:"extractable,omitempty"`
	Usages      []string              `json:"usages,omitempty"`
}

// RateLimitSimpleSpec configures a simple fixed/sliding window rate limit.
type RateLimitSimpleSpec struct {
	Limit  int64 `json:"limit"`
	Period int64 `json:"period"` // seconds
}

// BindingSpec declares a native Cloudflare or CustomBinding exposed on a Worker's env.
type BindingSpec struct {
	Name string `json:"name"`
	Type string `json:"type"`

	// In-isolate primitives
	Text      string         `json:"text,omitempty"`
	JSON      string         `json:"json,omitempty"`
	Data      string         `json:"data,omitempty"`
	Part      string         `json:"part,omitempty"` // references a module part for data_blob / text_blob / wasm_module
	CryptoKey *CryptoKeySpec `json:"cryptoKey,omitempty"`

	// Service binding
	Service    string                `json:"service,omitempty"`
	Entrypoint string                `json:"entrypoint,omitempty"`
	Props      *apiextensionsv1.JSON `json:"props,omitempty"`

	// KV / RateLimit
	NamespaceID string               `json:"namespaceId,omitempty"`
	Simple      *RateLimitSimpleSpec `json:"simple,omitempty"`

	// Durable Objects
	ClassName  string `json:"className,omitempty"`
	ScriptName string `json:"scriptName,omitempty"`
	UniqueKey  string `json:"uniqueKey,omitempty"`
	EnableSQL  bool   `json:"enableSql,omitempty"`

	// R2
	BucketName   string `json:"bucketName,omitempty"`
	Jurisdiction string `json:"jurisdiction,omitempty"`

	// D1
	DatabaseID   string `json:"databaseId,omitempty"`
	DatabaseName string `json:"databaseName,omitempty"`

	// Queue producer
	QueueName     string `json:"queueName,omitempty"`
	DeliveryDelay int32  `json:"deliveryDelay,omitempty"`

	// Analytics Engine
	Dataset string `json:"dataset,omitempty"`

	// Hyperdrive
	ID string `json:"id,omitempty"`

	// Static Assets
	Directory      string `json:"directory,omitempty"`
	AssetConfigMap string `json:"assetConfigMap,omitempty"`

	// Phase 6 native binding fields (AI Search, Dispatcher, mTLS, Secrets Store, Vectorize, Workflows)
	InstanceName  string `json:"instanceName,omitempty"`
	Namespace     string `json:"namespace,omitempty"`
	CertificateID string `json:"certificateId,omitempty"`
	StoreID       string `json:"storeId,omitempty"`
	SecretName    string `json:"secretName,omitempty"`
	IndexName     string `json:"indexName,omitempty"`
	WorkflowName  string `json:"workflowName,omitempty"`

	// Arbitrary extra config (custom bindings, hyperdrive connection params, DO backend hints)
	Config *apiextensionsv1.JSON `json:"config,omitempty"`
}

// ConfigMap decodes BindingSpec.Config into a Go map. Returns an empty map if unset.
func (b *BindingSpec) ConfigMap() (map[string]any, error) {
	if b == nil || b.Config == nil || len(b.Config.Raw) == 0 {
		return map[string]any{}, nil
	}
	var out map[string]any
	if err := json.Unmarshal(b.Config.Raw, &out); err != nil {
		return nil, err
	}
	if out == nil {
		return map[string]any{}, nil
	}
	return out, nil
}

// WorkerTriggersSpec declares cron schedule triggers for a Worker.
type WorkerTriggersSpec struct {
	Crons []string `json:"crons,omitempty"`
}

// QueueConsumerSpec configures a Queue consumer subscription for a Worker.
type QueueConsumerSpec struct {
	Queue           string `json:"queue"`
	MaxBatchSize    int32  `json:"maxBatchSize,omitempty"`
	MaxBatchTimeout int32  `json:"maxBatchTimeout,omitempty"`
	MaxRetries      int32  `json:"maxRetries,omitempty"`
	DeadLetterQueue string `json:"deadLetterQueue,omitempty"`
}

// WorkerQueuesSpec groups queue consumer declarations (matching Wrangler structure).
type WorkerQueuesSpec struct {
	Consumers []QueueConsumerSpec `json:"consumers,omitempty"`
}

// RenamedClass describes a Durable Object class rename inside a migration.
type RenamedClass struct {
	From string `json:"from"`
	To   string `json:"to"`
}

// DurableObjectMigration describes a Durable Object schema migration tag.
type DurableObjectMigration struct {
	Tag              string         `json:"tag"`
	NewClasses       []string       `json:"newClasses,omitempty"`
	NewSQLiteClasses []string       `json:"newSqliteClasses,omitempty"`
	DeletedClasses   []string       `json:"deletedClasses,omitempty"`
	RenamedClasses   []RenamedClass `json:"renamedClasses,omitempty"`
}

// CustomDomainSpec binds a custom FQDN (and optional TLS Secret) directly to a Worker.
type CustomDomainSpec struct {
	Hostname            string `json:"hostname"`
	ZoneName            string `json:"zoneName,omitempty"`
	TLSSecretRef        string `json:"tlsSecretRef,omitempty"`
	OverrideExistingDNS bool   `json:"overrideExistingDNS,omitempty"`
}

// CustomRouteSpec binds a Cloudflare-compatible wildcard URL pattern to a Worker.
type CustomRouteSpec struct {
	ID           string `json:"id,omitempty"`
	Pattern      string `json:"pattern"`
	ZoneName     string `json:"zoneName,omitempty"`
	Priority     int32  `json:"priority,omitempty"`
	CustomDomain bool   `json:"customDomain,omitempty"`
}

// IsolateScalingSpec configures concurrency-driven per-Worker isolate autoscaling.
type IsolateScalingSpec struct {
	MinIsolates              int32 `json:"minIsolates,omitempty"`
	MaxIsolates              int32 `json:"maxIsolates,omitempty"`
	MaxRequestsPerIsolate    int32 `json:"maxRequestsPerIsolate,omitempty"`
	ScaleUpThresholdPct      int32 `json:"scaleUpThresholdPct,omitempty"`
	ScaleDownCooldownSeconds int32 `json:"scaleDownCooldownSeconds,omitempty"`
	TargetConcurrency        int32 `json:"targetConcurrency,omitempty"`
}

// Normalized returns a copy of IsolateScalingSpec with safe default bounds applied.
func (s IsolateScalingSpec) Normalized() IsolateScalingSpec {
	out := s
	if out.MinIsolates < 0 {
		out.MinIsolates = 0
	}
	if out.MaxIsolates <= 0 {
		if out.MinIsolates > 10 {
			out.MaxIsolates = out.MinIsolates
		} else if out.MinIsolates > 0 {
			out.MaxIsolates = 10
		} else {
			out.MaxIsolates = 10
		}
	}
	if out.MaxIsolates < out.MinIsolates {
		out.MaxIsolates = out.MinIsolates
	}
	if out.MaxRequestsPerIsolate <= 0 {
		out.MaxRequestsPerIsolate = 100
	}
	if out.ScaleUpThresholdPct <= 0 {
		out.ScaleUpThresholdPct = 75
	} else if out.ScaleUpThresholdPct < 10 {
		out.ScaleUpThresholdPct = 10
	} else if out.ScaleUpThresholdPct > 100 {
		out.ScaleUpThresholdPct = 100
	}
	if out.ScaleDownCooldownSeconds <= 0 {
		out.ScaleDownCooldownSeconds = 60
	}
	return out
}

// PlacementSpec configures Worker execution placement ("off" | "smart").
type PlacementSpec struct {
	Mode string `json:"mode,omitempty"`
}

// CustomDomainStatus reports observed reconciliation status of a Worker custom domain.
type CustomDomainStatus struct {
	Hostname     string `json:"hostname"`
	ZoneName     string `json:"zoneName,omitempty"`
	TLSSecretRef string `json:"tlsSecretRef,omitempty"`
	IngressName  string `json:"ingressName,omitempty"`
	Status       string `json:"status,omitempty"` // "active" | "pending" | "error"
	Message      string `json:"message,omitempty"`
}

// ScaleEvent records a single isolate autoscaling transition.
type ScaleEvent struct {
	Timestamp        string  `json:"timestamp"`
	FromIsolates     int32   `json:"fromIsolates"`
	ToIsolates       int32   `json:"toIsolates"`
	Reason           string  `json:"reason,omitempty"`
	InFlightRequests int64   `json:"inFlightRequests,omitempty"`
	UtilizationPct   float64 `json:"utilizationPct,omitempty"`
}

// WorkerScalingStatus summarizes live concurrency & latency telemetry for a Worker.
type WorkerScalingStatus struct {
	ActiveIsolates   int32        `json:"activeIsolates,omitempty"`
	DesiredIsolates  int32        `json:"desiredIsolates,omitempty"`
	InFlightRequests int64        `json:"inFlightRequests,omitempty"`
	TotalRequests    int64        `json:"totalRequests,omitempty"`
	ErrorCount       int64        `json:"errorCount,omitempty"`
	P50Ms            float64      `json:"p50Ms,omitempty"`
	P95Ms            float64      `json:"p95Ms,omitempty"`
	P99Ms            float64      `json:"p99Ms,omitempty"`
	UtilizationPct   float64      `json:"utilizationPct,omitempty"`
	LastScaleTime    string       `json:"lastScaleTime,omitempty"`
	ScaleEvents      []ScaleEvent `json:"scaleEvents,omitempty"`
}

// BindingToggleSpec controls whether a canonical Cloudflare binding key is enabled on a cluster.
type BindingToggleSpec struct {
	Enabled bool                  `json:"enabled"`
	Config  *apiextensionsv1.JSON `json:"config,omitempty"`
}

// WorkerSpec defines the desired state of a Worker.
type WorkerSpec struct {
	AccountID          string                      `json:"accountId,omitempty"`
	ScriptName         string                      `json:"scriptName,omitempty"`
	Format             WorkerFormat                `json:"format,omitempty"`
	MainModule         string                      `json:"mainModule,omitempty"`
	CompatibilityDate  string                      `json:"compatibilityDate,omitempty"`
	CompatibilityFlags []string                    `json:"compatibilityFlags,omitempty"`
	Replicas           *int32                      `json:"replicas,omitempty"`
	Image              string                      `json:"image,omitempty"`
	SubdomainEnabled   *bool                       `json:"subdomainEnabled,omitempty"`
	TailEnabled        *bool                       `json:"tailEnabled,omitempty"`
	TailConsumers      []string                    `json:"tailConsumers,omitempty"`
	Logpush            *bool                       `json:"logpush,omitempty"`
	Placement          *PlacementSpec              `json:"placement,omitempty"`
	UsageModel         string                      `json:"usageModel,omitempty"`
	CustomDomains      []CustomDomainSpec          `json:"customDomains,omitempty"`
	Routes             []CustomRouteSpec           `json:"routes,omitempty"`
	Scaling            *IsolateScalingSpec         `json:"scaling,omitempty"`
	ActiveVersionID    string                      `json:"activeVersionId,omitempty"`
	BundleRef          *BundleRef                  `json:"bundleRef,omitempty"`
	InlineModules      []InlineModule              `json:"inlineModules,omitempty"`
	SecretsRef         *SecretsRef                 `json:"secretsRef,omitempty"`
	Bindings           []BindingSpec               `json:"bindings,omitempty"`
	Crons              []string                    `json:"crons,omitempty"`
	Triggers           *WorkerTriggersSpec         `json:"triggers,omitempty"`
	QueueConsumers     []QueueConsumerSpec         `json:"queueConsumers,omitempty"`
	Queues             *WorkerQueuesSpec           `json:"queues,omitempty"`
	Migrations         []DurableObjectMigration    `json:"migrations,omitempty"`
	SourcePOP          string                      `json:"sourcePOP,omitempty"`
	ReplicatedVersion  string                      `json:"replicatedVersion,omitempty"`
	Annotations        map[string]string           `json:"annotations,omitempty"`
	Resources          corev1.ResourceRequirements `json:"resources,omitempty"`
}

// WorkerStatus defines the observed state of a Worker.
type WorkerStatus struct {
	Phase              WorkerPhase          `json:"phase,omitempty"`
	ReadyReplicas      int32                `json:"readyReplicas,omitempty"`
	DesiredReplicas    int32                `json:"desiredReplicas,omitempty"`
	ActiveIsolates     int32                `json:"activeIsolates,omitempty"`
	DesiredIsolates    int32                `json:"desiredIsolates,omitempty"`
	InFlightRequests   int64                `json:"inFlightRequests,omitempty"`
	CustomDomains      []CustomDomainStatus `json:"customDomains,omitempty"`
	ScaleEvents        []ScaleEvent         `json:"scaleEvents,omitempty"`
	Scaling            *WorkerScalingStatus `json:"scaling,omitempty"`
	ObservedGeneration int64                `json:"observedGeneration,omitempty"`
	ActiveVersionID    string               `json:"activeVersionId,omitempty"`
	ServiceName        string               `json:"serviceName,omitempty"`
	ServiceURL         string               `json:"serviceURL,omitempty"`
	PublicURL          string               `json:"publicURL,omitempty"`
	ConfigHash         string               `json:"configHash,omitempty"`
	Message            string               `json:"message,omitempty"`
	Conditions         []metav1.Condition   `json:"conditions,omitempty"`
}

// Worker is the Schema for the workers API.
// +kubebuilder:object:root=true
// +kubebuilder:subresource:status
// +kubebuilder:resource:shortName=wk
type Worker struct {
	metav1.TypeMeta   `json:",inline"`
	metav1.ObjectMeta `json:"metadata,omitempty"`

	Spec   WorkerSpec   `json:"spec,omitempty"`
	Status WorkerStatus `json:"status,omitempty"`
}

// EffectiveScriptName returns Spec.ScriptName if set, otherwise Metadata.Name.
func (w *Worker) EffectiveScriptName() string {
	if w.Spec.ScriptName != "" {
		return w.Spec.ScriptName
	}
	return w.Name
}

// EffectiveReplicas returns Spec.Replicas if non-nil, otherwise 1.
func (w *Worker) EffectiveReplicas() int32 {
	if w.Spec.Replicas != nil {
		return *w.Spec.Replicas
	}
	return 1
}

// IsTailEnabled returns true unless explicitly disabled in Spec.TailEnabled.
func (w *Worker) IsTailEnabled() bool {
	if w.Spec.TailEnabled != nil {
		return *w.Spec.TailEnabled
	}
	return true
}

// EffectiveCrons merges Spec.Crons and Spec.Triggers.Crons deduplicated in order.
func (w *Worker) EffectiveCrons() []string {
	seen := map[string]struct{}{}
	var out []string
	add := func(list []string) {
		for _, c := range list {
			if c == "" {
				continue
			}
			if _, ok := seen[c]; !ok {
				seen[c] = struct{}{}
				out = append(out, c)
			}
		}
	}
	add(w.Spec.Crons)
	if w.Spec.Triggers != nil {
		add(w.Spec.Triggers.Crons)
	}
	return out
}

// EffectiveQueueConsumers merges Spec.QueueConsumers and Spec.Queues.Consumers.
func (w *Worker) EffectiveQueueConsumers() []QueueConsumerSpec {
	seen := map[string]struct{}{}
	var out []QueueConsumerSpec
	add := func(list []QueueConsumerSpec) {
		for _, qc := range list {
			if qc.Queue == "" {
				continue
			}
			if _, ok := seen[qc.Queue]; !ok {
				seen[qc.Queue] = struct{}{}
				out = append(out, qc)
			}
		}
	}
	add(w.Spec.QueueConsumers)
	if w.Spec.Queues != nil {
		add(w.Spec.Queues.Consumers)
	}
	return out
}

// WorkerList contains a list of Worker.
// +kubebuilder:object:root=true
type WorkerList struct {
	metav1.TypeMeta `json:",inline"`
	metav1.ListMeta `json:"metadata,omitempty"`
	Items           []Worker `json:"items"`
}

// SecretKeyRef selects a key from a Kubernetes Secret in the same namespace.
type SecretKeyRef struct {
	Name string `json:"name,omitempty"`
	Key  string `json:"key,omitempty"`
}

// CustomBindingProvider configures the Erlang RPC backend provider for a CustomBinding.
type CustomBindingProvider struct {
	Kind          string                `json:"kind"`
	Endpoint      string                `json:"endpoint,omitempty"`
	Headers       map[string]string     `json:"headers,omitempty"`
	SecretRef     *SecretKeyRef         `json:"secretRef,omitempty"`
	TimeoutMs     int32                 `json:"timeoutMs,omitempty"`
	DefaultConfig *apiextensionsv1.JSON `json:"defaultConfig,omitempty"`
}

// DefaultConfigMap decodes Provider.DefaultConfig into a Go map. Returns an empty map if unset.
func (p *CustomBindingProvider) DefaultConfigMap() (map[string]any, error) {
	if p == nil || p.DefaultConfig == nil || len(p.DefaultConfig.Raw) == 0 {
		return map[string]any{}, nil
	}
	var out map[string]any
	if err := json.Unmarshal(p.DefaultConfig.Raw, &out); err != nil {
		return nil, err
	}
	if out == nil {
		return map[string]any{}, nil
	}
	return out, nil
}

// CustomBindingSpec defines the desired state of a CustomBinding.
type CustomBindingSpec struct {
	BindingType string                `json:"bindingType"`
	Description string                `json:"description,omitempty"`
	Provider    CustomBindingProvider `json:"provider"`
	Methods     []string              `json:"methods,omitempty"`
	ClientShim  string                `json:"clientShim,omitempty"`
}

// CustomBindingStatus defines the observed state of a CustomBinding.
type CustomBindingStatus struct {
	Registered         bool               `json:"registered,omitempty"`
	Phase              CustomBindingPhase `json:"phase,omitempty"`
	ObservedGeneration int64              `json:"observedGeneration,omitempty"`
	RPCNode            string             `json:"rpcNode,omitempty"`
	Message            string             `json:"message,omitempty"`
	Conditions         []metav1.Condition `json:"conditions,omitempty"`
}

// CustomBinding is the Schema for the custombindings API.
// +kubebuilder:object:root=true
// +kubebuilder:subresource:status
// +kubebuilder:resource:shortName=cb
type CustomBinding struct {
	metav1.TypeMeta   `json:",inline"`
	metav1.ObjectMeta `json:"metadata,omitempty"`

	Spec   CustomBindingSpec   `json:"spec,omitempty"`
	Status CustomBindingStatus `json:"status,omitempty"`
}

// CustomBindingList contains a list of CustomBinding.
// +kubebuilder:object:root=true
type CustomBindingList struct {
	metav1.TypeMeta `json:",inline"`
	metav1.ListMeta `json:"metadata,omitempty"`
	Items           []CustomBinding `json:"items"`
}

// POPSpec identifies this Kubernetes cluster's Point of Presence (POP) in a multi-POP mesh.
type POPSpec struct {
	ID        string `json:"id,omitempty"`
	Region    string `json:"region,omitempty"`
	Priority  int32  `json:"priority,omitempty"`
	PublicURL string `json:"publicURL,omitempty"`
}

// FederationPeerSpec describes a remote federated POP endpoint.
type FederationPeerSpec struct {
	ID       string `json:"id"`
	Region   string `json:"region,omitempty"`
	Endpoint string `json:"endpoint"`
	Priority int32  `json:"priority,omitempty"`
}

// FederationSpec configures inter-POP federation, KV CRDT sync, and version replication.
type FederationSpec struct {
	Enabled              bool                 `json:"enabled,omitempty"`
	SharedSecretRef      *SecretKeyRef        `json:"sharedSecretRef,omitempty"`
	Peers                []FederationPeerSpec `json:"peers,omitempty"`
	SyncIntervalSeconds  int32                `json:"syncIntervalSeconds,omitempty"`
	LeaseDurationSeconds int32                `json:"leaseDurationSeconds,omitempty"`
}

// LeaderElectionSpec configures Kubernetes Lease leader election parameters.
type LeaderElectionSpec struct {
	Enabled              *bool `json:"enabled,omitempty"`
	LeaseDurationSeconds int32 `json:"leaseDurationSeconds,omitempty"`
	RenewDeadlineSeconds int32 `json:"renewDeadlineSeconds,omitempty"`
	RetryPeriodSeconds   int32 `json:"retryPeriodSeconds,omitempty"`
}

// SecretNameRef references a Kubernetes Secret by name in the same namespace.
type SecretNameRef struct {
	Name string `json:"name"`
}

// KVStorageSpec configures the backing store for KV namespaces.
type KVStorageSpec struct {
	Backend   string        `json:"backend,omitempty"` // "ets" | "redis"
	RedisURL  string        `json:"redisURL,omitempty"`
	SecretRef *SecretKeyRef `json:"secretRef,omitempty"`
}

// R2S3DefaultsSpec configures default S3/MinIO/GCS/R2 backing coordinates for R2 buckets.
type R2S3DefaultsSpec struct {
	Endpoint             string         `json:"endpoint,omitempty"`
	Region               string         `json:"region,omitempty"`
	BackingBucket        string         `json:"backingBucket,omitempty"`
	Prefix               string         `json:"prefix,omitempty"`
	CredentialsSecretRef *SecretNameRef `json:"credentialsSecretRef,omitempty"`
}

// R2BucketBackingSpec maps a logical Worker R2 bucket to a concrete S3, filesystem, or memory backend.
type R2BucketBackingSpec struct {
	Name                 string         `json:"name"`
	Provider             string         `json:"provider"` // "s3" | "filesystem" | "memory"
	Endpoint             string         `json:"endpoint,omitempty"`
	Region               string         `json:"region,omitempty"`
	BackingBucket        string         `json:"backingBucket,omitempty"`
	Prefix               string         `json:"prefix,omitempty"`
	Path                 string         `json:"path,omitempty"`
	CredentialsSecretRef *SecretNameRef `json:"credentialsSecretRef,omitempty"`
}

// R2StorageSpec configures R2 object storage backends and per-bucket backing mappings.
type R2StorageSpec struct {
	Backend              string                `json:"backend,omitempty"` // "s3" | "filesystem" | "memory"
	RequireBackingBucket *bool                 `json:"requireBackingBucket,omitempty"`
	DataDir              string                `json:"dataDir,omitempty"`
	DefaultS3            *R2S3DefaultsSpec     `json:"defaultS3,omitempty"`
	Buckets              []R2BucketBackingSpec `json:"buckets,omitempty"`
}

// D1StorageSpec configures D1 SQL storage backend.
type D1StorageSpec struct {
	Backend string `json:"backend,omitempty"` // "sqlite" | "memory"
	DataDir string `json:"dataDir,omitempty"`
}

// DOStorageSpec configures Durable Objects backing storage.
type DOStorageSpec struct {
	Backend  string `json:"backend,omitempty"` // "ets" | "redis" | "filesystem"
	RedisURL string `json:"redisURL,omitempty"`
	DataDir  string `json:"dataDir,omitempty"`
}

// QueueStorageSpec configures Queue backing storage.
type QueueStorageSpec struct {
	Backend  string `json:"backend,omitempty"` // "ets" | "redis"
	RedisURL string `json:"redisURL,omitempty"`
}

// StorageSpec configures pluggable storage backends for all stateful Cloudflare bindings.
type StorageSpec struct {
	KV             *KVStorageSpec    `json:"kv,omitempty"`
	R2             *R2StorageSpec    `json:"r2,omitempty"`
	D1             *D1StorageSpec    `json:"d1,omitempty"`
	DurableObjects *DOStorageSpec    `json:"durableObjects,omitempty"`
	Queues         *QueueStorageSpec `json:"queues,omitempty"`
}

// WorkerdClusterSpec defines cluster-wide defaults, storage backends, POP identity, and federation settings.
type WorkerdClusterSpec struct {
	DefaultImage     string                       `json:"defaultImage,omitempty"`
	RPCTCPAddress    string                       `json:"rpcTcpAddress,omitempty"`
	RPCHTTPAddress   string                       `json:"rpcHttpAddress,omitempty"`
	PublicBaseURL    string                       `json:"publicBaseURL,omitempty"`
	PublicDomain     string                       `json:"publicDomain,omitempty"`
	ShutdownDelayMs  int32                        `json:"shutdownDelayMs,omitempty"`
	DefaultResources corev1.ResourceRequirements  `json:"defaultResources,omitempty"`
	Storage          *StorageSpec                 `json:"storage,omitempty"`
	Bindings         map[string]BindingToggleSpec `json:"bindings,omitempty"`
	POP              *POPSpec                     `json:"pop,omitempty"`
	Federation       *FederationSpec              `json:"federation,omitempty"`
	LeaderElection   *LeaderElectionSpec          `json:"leaderElection,omitempty"`
}

// LeaderStatusSummary reports intra-POP and inter-POP leader election state.
type LeaderStatusSummary struct {
	LocalLeader      string `json:"localLeader,omitempty"`
	IsLocalLeader    bool   `json:"isLocalLeader,omitempty"`
	LocalTerm        int64  `json:"localTerm,omitempty"`
	GlobalLeaderPop  string `json:"globalLeaderPop,omitempty"`
	IsGlobalLeader   bool   `json:"isGlobalLeader,omitempty"`
	GlobalTerm       int64  `json:"globalTerm,omitempty"`
	LeaseExpiresAtMs int64  `json:"leaseExpiresAtMs,omitempty"`
}

// FederationPeerStatus reports observed status of a federated peer POP.
type FederationPeerStatus struct {
	ID             string `json:"id"`
	Region         string `json:"region,omitempty"`
	Endpoint       string `json:"endpoint,omitempty"`
	Priority       int32  `json:"priority,omitempty"`
	Status         string `json:"status,omitempty"`
	LatencyMs      int64  `json:"latencyMs,omitempty"`
	LastSeenMs     int64  `json:"lastSeenMs,omitempty"`
	IsGlobalLeader bool   `json:"isGlobalLeader,omitempty"`
}

// WorkerdClusterStatus reports the observed state of the workerd-operator control plane & POP mesh.
type WorkerdClusterStatus struct {
	Phase              ClusterPhase           `json:"phase,omitempty"`
	ObservedGeneration int64                  `json:"observedGeneration,omitempty"`
	WorkerCount        int32                  `json:"workerCount,omitempty"`
	CustomBindingCount int32                  `json:"customBindingCount,omitempty"`
	RPCConnected       bool                   `json:"rpcConnected,omitempty"`
	RPCNode            string                 `json:"rpcNode,omitempty"`
	RPCReadyReplicas   int32                  `json:"rpcReadyReplicas,omitempty"`
	APIReadyReplicas   int32                  `json:"apiReadyReplicas,omitempty"`
	POPID              string                 `json:"popId,omitempty"`
	Region             string                 `json:"region,omitempty"`
	LocalLeader        string                 `json:"localLeader,omitempty"`
	GlobalLeaderPop    string                 `json:"globalLeaderPop,omitempty"`
	GlobalLeaderTerm   int64                  `json:"globalLeaderTerm,omitempty"`
	IsGlobalLeader     bool                   `json:"isGlobalLeader,omitempty"`
	ConnectedPeers     int32                  `json:"connectedPeers,omitempty"`
	ReplicatedVersions int32                  `json:"replicatedVersions,omitempty"`
	LeaderStatus       *LeaderStatusSummary   `json:"leaderStatus,omitempty"`
	FederationPeers    []FederationPeerStatus `json:"federationPeers,omitempty"`
	Message            string                 `json:"message,omitempty"`
	Conditions         []metav1.Condition     `json:"conditions,omitempty"`
}

// WorkerdCluster is the Schema for the workerdclusters API.
// +kubebuilder:object:root=true
// +kubebuilder:subresource:status
// +kubebuilder:resource:shortName=wc
type WorkerdCluster struct {
	metav1.TypeMeta   `json:",inline"`
	metav1.ObjectMeta `json:"metadata,omitempty"`

	Spec   WorkerdClusterSpec   `json:"spec,omitempty"`
	Status WorkerdClusterStatus `json:"status,omitempty"`
}

// WorkerdClusterList contains a list of WorkerdCluster.
// +kubebuilder:object:root=true
type WorkerdClusterList struct {
	metav1.TypeMeta `json:",inline"`
	metav1.ListMeta `json:"metadata,omitempty"`
	Items           []WorkerdCluster `json:"items"`
}

// MustJSON encodes v into an *apiextensionsv1.JSON. Panics on marshal error (intended for tests/builders).
func MustJSON(v any) *apiextensionsv1.JSON {
	raw, err := json.Marshal(v)
	if err != nil {
		panic(err)
	}
	return &apiextensionsv1.JSON{Raw: raw}
}
