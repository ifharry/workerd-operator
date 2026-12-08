package model

import (
	"encoding/json"
	"time"
)

// Module represents a single source or asset module inside a Worker bundle.
type Module struct {
	Name        string `json:"name"`
	Type        string `json:"type"` // "esm" | "cjs" | "text" | "data" | "wasm" | "json" | "python" | "python_requirement" | "source_map"
	ContentType string `json:"content_type,omitempty"`
	Content     []byte `json:"-"`
	Text        string `json:"content,omitempty"` // UTF-8 content for text-based modules in UI API
}

// IsBinary reports whether the module should be stored in binaryData rather than UTF-8 data.
func (m Module) IsBinary() bool {
	return m.Type == "wasm" || m.Type == "data"
}

// Binding represents any standard or custom binding attached to a Worker.
// Standard types include plain_text, json, secret_text, secret_key, kv_namespace,
// service, r2_bucket, d1, durable_object_namespace, queue, hyperdrive, ratelimit,
// version_metadata, wasm_module, text_blob, data_blob.
// Any other type (from [[unsafe.bindings]]) is preserved verbatim via Type + Config.
type Binding struct {
	Name           string          `json:"name"`
	Type           string          `json:"type"`
	Text           string          `json:"text,omitempty"`
	JSON           json.RawMessage `json:"json,omitempty"`
	NamespaceID    string          `json:"namespace_id,omitempty"`
	Service        string          `json:"service,omitempty"`
	Environment    string          `json:"environment,omitempty"`
	Entrypoint     string          `json:"entrypoint,omitempty"`
	Props          map[string]any  `json:"props,omitempty"`
	BucketName     string          `json:"bucket_name,omitempty"`
	Jurisdiction   string          `json:"jurisdiction,omitempty"`
	DatabaseID     string          `json:"database_id,omitempty"`
	ClassName      string          `json:"class_name,omitempty"`
	ScriptName     string          `json:"script_name,omitempty"`
	QueueName      string          `json:"queue_name,omitempty"`
	DeliveryDelay  *int            `json:"delivery_delay,omitempty"`
	ID             string          `json:"id,omitempty"`
	Part           string          `json:"part,omitempty"`
	Simple         map[string]any  `json:"simple,omitempty"`
	Config         map[string]any  `json:"config,omitempty"` // Arbitrary extra fields for custom bindings
}

// IsStandardBindingType returns true if the binding type is a built-in Cloudflare binding type.
func IsStandardBindingType(t string) bool {
	switch t {
	case "plain_text", "json", "secret_text", "secret_key",
		"kv_namespace", "service", "r2_bucket", "d1",
		"durable_object_namespace", "queue", "hyperdrive",
		"ratelimit", "version_metadata", "wasm_module",
		"text_blob", "data_blob", "inherit":
		return true
	default:
		return false
	}
}

// ToWranglerJSON converts the Binding back to the exact Cloudflare API JSON shape
// (without exposing secret text values).
func (b Binding) ToWranglerJSON() map[string]any {
	out := map[string]any{
		"name": b.Name,
		"type": b.Type,
	}
	switch b.Type {
	case "plain_text":
		out["text"] = b.Text
	case "secret_text", "secret_key":
		// Never return secret text in read responses.
	case "json":
		if len(b.JSON) > 0 {
			var v any
			if err := json.Unmarshal(b.JSON, &v); err == nil {
				out["json"] = v
			}
		}
	case "kv_namespace":
		out["namespace_id"] = b.NamespaceID
	case "service":
		out["service"] = b.Service
		if b.Environment != "" {
			out["environment"] = b.Environment
		}
		if b.Entrypoint != "" {
			out["entrypoint"] = b.Entrypoint
		}
		if len(b.Props) > 0 {
			out["props"] = b.Props
		}
	case "r2_bucket":
		out["bucket_name"] = b.BucketName
		if b.Jurisdiction != "" {
			out["jurisdiction"] = b.Jurisdiction
		}
	case "d1":
		out["database_id"] = b.DatabaseID
	case "durable_object_namespace":
		out["class_name"] = b.ClassName
		if b.ScriptName != "" {
			out["script_name"] = b.ScriptName
		}
		if b.Environment != "" {
			out["environment"] = b.Environment
		}
	case "queue":
		out["queue_name"] = b.QueueName
		if b.DeliveryDelay != nil {
			out["delivery_delay"] = *b.DeliveryDelay
		}
	case "hyperdrive":
		out["id"] = b.ID
	case "ratelimit":
		out["namespace_id"] = b.NamespaceID
		if len(b.Simple) > 0 {
			out["simple"] = b.Simple
		}
	case "wasm_module", "text_blob", "data_blob":
		out["part"] = b.Part
	default:
		// Custom binding: flatten Config fields onto the top-level object as Wrangler expects.
		for k, v := range b.Config {
			if k == "name" || k == "type" {
				continue
			}
			out[k] = v
		}
	}
	return out
}

// WorkerVersion represents an immutable uploaded version of a Worker.
type WorkerVersion struct {
	ID                 string            `json:"id"`
	Number             int               `json:"number"`
	CreatedOn          time.Time         `json:"created_on"`
	ModifiedOn         time.Time         `json:"modified_on"`
	Source             string            `json:"source"`
	AuthorID           string            `json:"author_id"`
	AuthorEmail        string            `json:"author_email"`
	ETag               string            `json:"etag"`
	Format             string            `json:"format"`
	MainModule         string            `json:"main_module"`
	CompatibilityDate  string            `json:"compatibility_date"`
	CompatibilityFlags []string          `json:"compatibility_flags,omitempty"`
	UsageModel         string            `json:"usage_model,omitempty"`
	Limits             map[string]any    `json:"limits,omitempty"`
	Annotations        map[string]string `json:"annotations,omitempty"`
	Bindings           []Binding         `json:"bindings,omitempty"`
	Modules            []Module          `json:"-"` // Stored in memory for version rollback / staged promotion
	StartupTimeMs      int               `json:"startup_time_ms"`
}

// DeploymentVersion specifies a version and traffic weight in a Deployment.
type DeploymentVersion struct {
	VersionID  string  `json:"version_id"`
	Percentage float64 `json:"percentage"`
}

// WorkerDeployment represents a traffic promotion of one or more WorkerVersions.
type WorkerDeployment struct {
	ID          string              `json:"id"`
	Source      string              `json:"source"`
	Strategy    string              `json:"strategy"`
	AuthorEmail string              `json:"author_email"`
	CreatedOn   time.Time           `json:"created_on"`
	Annotations map[string]string   `json:"annotations,omitempty"`
	Versions    []DeploymentVersion `json:"versions"`
}

// SubdomainSettings tracks workers.dev / cluster subdomain enablement.
type SubdomainSettings struct {
	Enabled         bool `json:"enabled"`
	PreviewsEnabled bool `json:"previews_enabled"`
}

// ScriptSettings tracks non-versioned script settings updated via PATCH /script-settings.
type ScriptSettings struct {
	TailConsumers []map[string]any `json:"tail_consumers"`
	Logpush       bool             `json:"logpush"`
	Observability map[string]any   `json:"observability,omitempty"`
	Tags          []string         `json:"tags"`
}

// Schedule represents a cron trigger schedule for a Worker.
type Schedule struct {
	Cron      string    `json:"cron"`
	CreatedOn time.Time `json:"created_on,omitempty"`
}

// Worker represents a complete Worker resource managed by workerd-api.
type Worker struct {
	Name               string             `json:"name"`
	Namespace          string             `json:"namespace"`
	AccountID          string             `json:"account_id"`
	Tag                string             `json:"tag"`
	ETag               string             `json:"etag"`
	Format             string             `json:"format"` // "esm" | "sw"
	MainModule         string             `json:"main_module"`
	CompatibilityDate  string             `json:"compatibility_date"`
	CompatibilityFlags []string           `json:"compatibility_flags"`
	Replicas           int                `json:"replicas"`
	ReadyReplicas      int                `json:"ready_replicas"`
	Image              string             `json:"image,omitempty"`
	Phase              string             `json:"phase"` // "Pending" | "Deploying" | "Ready" | "Failed"
	ServiceName        string             `json:"service_name,omitempty"`
	ServiceURL         string             `json:"service_url,omitempty"`
	PublicURL          string             `json:"public_url,omitempty"`
	ActiveVersionID    string             `json:"active_version_id"`
	UsageModel         string             `json:"usage_model"`
	Limits             map[string]any     `json:"limits,omitempty"`
	Subdomain          SubdomainSettings  `json:"subdomain"`
	Settings           ScriptSettings     `json:"settings"`
	TailEnabled        bool               `json:"tail_enabled"`
	Modules            []Module           `json:"modules,omitempty"`
	Bindings           []Binding          `json:"bindings"`
	SecretNames        []string           `json:"secret_names"`
	Annotations        map[string]string  `json:"annotations,omitempty"`
	UnsafeMetadata     map[string]any     `json:"unsafe_metadata,omitempty"`
	Schedules          []Schedule         `json:"schedules,omitempty"`
	Versions           []WorkerVersion    `json:"versions,omitempty"`
	Deployments        []WorkerDeployment `json:"deployments,omitempty"` // Newest-first!
	CreatedAt          time.Time          `json:"created_at"`
	UpdatedAt          time.Time          `json:"updated_at"`
}

// CustomBinding represents a CustomBinding CRD or built-in Erlang binding provider.
type CustomBinding struct {
	Name          string            `json:"name"`
	Namespace     string            `json:"namespace"`
	BindingType   string            `json:"binding_type"`
	Description   string            `json:"description"`
	ProviderKind  string            `json:"provider_kind"` // "echo" | "kv" | "pubsub" | "redis" | "http_service"
	Endpoint      string            `json:"endpoint,omitempty"`
	Headers       map[string]string `json:"headers,omitempty"`
	SecretRefName string            `json:"secret_ref_name,omitempty"`
	SecretRefKey  string            `json:"secret_ref_key,omitempty"`
	TimeoutMs     int               `json:"timeout_ms,omitempty"`
	DefaultConfig map[string]any    `json:"default_config,omitempty"`
	Methods       []string          `json:"methods"`
	ClientShim    string            `json:"client_shim,omitempty"`
	Registered    bool              `json:"registered"`
	Builtin       bool              `json:"builtin"`
	Phase         string            `json:"phase,omitempty"`
	Message       string            `json:"message,omitempty"`
}

// Route represents a Worker routing entry synchronized with Erlang RPC.
type Route struct {
	Worker     string `json:"worker"`
	Namespace  string `json:"namespace"`
	AccountID  string `json:"account_id,omitempty"`
	ServiceURL string `json:"service_url"`
	PublicURL  string `json:"public_url,omitempty"`
	VersionID  string `json:"version_id,omitempty"`
	Ready      bool   `json:"ready"`
}

// TailSession tracks an active `wrangler tail` session.
type TailSession struct {
	ID         string           `json:"id"`
	WorkerName string           `json:"worker_name"`
	AccountID  string           `json:"account_id"`
	Filters    []map[string]any `json:"filters,omitempty"`
	ExpiresAt  time.Time        `json:"expires_at"`
	CreatedAt  time.Time        `json:"created_at"`
}
