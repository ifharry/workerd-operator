package v1alpha1

import (
	"encoding/json"

	corev1 "k8s.io/api/core/v1"
	apiextensionsv1 "k8s.io/apiextensions-apiserver/pkg/apis/apiextensions/v1"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
)

// Well-known labels, annotations, and finalizers used across workerd-operator.
const (
	LabelAccountID   = "workerd.io/account-id"
	LabelScriptName  = "workerd.io/script-name"
	LabelWorkerName  = "workerd.io/worker"
	LabelManagedBy   = "app.kubernetes.io/managed-by"
	ManagedByValue   = "workerd-operator"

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

// Standard binding type constants.
const (
	BindingTypePlainText   = "plain_text"
	BindingTypeSecretText  = "secret_text"
	BindingTypeJSON        = "json"
	BindingTypeData        = "data"
	BindingTypeKVNamespace = "kv_namespace"
	BindingTypeQueue       = "queue"
	BindingTypeService     = "service"
)

// IsStandardBindingType reports whether bindingType is handled directly as a standard workerd binding.
func IsStandardBindingType(bindingType string) bool {
	switch bindingType {
	case BindingTypePlainText,
		BindingTypeSecretText,
		BindingTypeJSON,
		BindingTypeData,
		BindingTypeKVNamespace,
		BindingTypeQueue,
		BindingTypeService:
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

// BindingSpec declares a standard or custom binding exposed on a Worker's env.
type BindingSpec struct {
	Name        string                `json:"name"`
	Type        string                `json:"type"`
	Text        string                `json:"text,omitempty"`
	JSON        string                `json:"json,omitempty"`
	Data        string                `json:"data,omitempty"`
	NamespaceID string                `json:"namespaceId,omitempty"`
	QueueName   string                `json:"queueName,omitempty"`
	Service     string                `json:"service,omitempty"`
	Entrypoint  string                `json:"entrypoint,omitempty"`
	Config      *apiextensionsv1.JSON `json:"config,omitempty"`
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
	ActiveVersionID    string                      `json:"activeVersionId,omitempty"`
	BundleRef          *BundleRef                  `json:"bundleRef,omitempty"`
	InlineModules      []InlineModule              `json:"inlineModules,omitempty"`
	SecretsRef         *SecretsRef                 `json:"secretsRef,omitempty"`
	Bindings           []BindingSpec               `json:"bindings,omitempty"`
	Annotations        map[string]string           `json:"annotations,omitempty"`
	Resources          corev1.ResourceRequirements `json:"resources,omitempty"`
}

// WorkerStatus defines the observed state of a Worker.
type WorkerStatus struct {
	Phase              WorkerPhase        `json:"phase,omitempty"`
	ReadyReplicas      int32              `json:"readyReplicas,omitempty"`
	DesiredReplicas    int32              `json:"desiredReplicas,omitempty"`
	ObservedGeneration int64              `json:"observedGeneration,omitempty"`
	ActiveVersionID    string             `json:"activeVersionId,omitempty"`
	ServiceName        string             `json:"serviceName,omitempty"`
	ServiceURL         string             `json:"serviceURL,omitempty"`
	PublicURL          string             `json:"publicURL,omitempty"`
	ConfigHash         string             `json:"configHash,omitempty"`
	Message            string             `json:"message,omitempty"`
	Conditions         []metav1.Condition `json:"conditions,omitempty"`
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

// WorkerdClusterSpec defines cluster-wide defaults and control-plane endpoints.
type WorkerdClusterSpec struct {
	DefaultImage     string                      `json:"defaultImage,omitempty"`
	RPCTCPAddress    string                      `json:"rpcTcpAddress,omitempty"`
	RPCHTTPAddress   string                      `json:"rpcHttpAddress,omitempty"`
	PublicBaseURL    string                      `json:"publicBaseURL,omitempty"`
	PublicDomain     string                      `json:"publicDomain,omitempty"`
	ShutdownDelayMs  int32                       `json:"shutdownDelayMs,omitempty"`
	DefaultResources corev1.ResourceRequirements `json:"defaultResources,omitempty"`
}

// WorkerdClusterStatus reports the observed state of the workerd-operator control plane.
type WorkerdClusterStatus struct {
	Phase              ClusterPhase       `json:"phase,omitempty"`
	ObservedGeneration int64              `json:"observedGeneration,omitempty"`
	WorkerCount        int32              `json:"workerCount,omitempty"`
	CustomBindingCount int32              `json:"customBindingCount,omitempty"`
	RPCConnected       bool               `json:"rpcConnected,omitempty"`
	RPCNode            string             `json:"rpcNode,omitempty"`
	RPCReadyReplicas   int32              `json:"rpcReadyReplicas,omitempty"`
	APIReadyReplicas   int32              `json:"apiReadyReplicas,omitempty"`
	Message            string             `json:"message,omitempty"`
	Conditions         []metav1.Condition `json:"conditions,omitempty"`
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
