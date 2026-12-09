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

// Binding represents any standard native Cloudflare binding or custom binding attached to a Worker.
// Standard types: plain_text, json, secret_text, secret_key, kv_namespace, service, r2_bucket,
// d1, durable_object_namespace, queue, analytics_engine, hyperdrive, ratelimit, version_metadata,
// wasm_module, text_blob, data_blob, data, crypto_key, assets, inherit.
// Any other type (from [[unsafe.bindings]]) is preserved verbatim via Type + Config.
type Binding struct {
	Name           string          `json:"name"`
	Type           string          `json:"type"`
	Text           string          `json:"text,omitempty"`
	JSON           json.RawMessage `json:"json,omitempty"`
	Data           string          `json:"data,omitempty"` // Base64 binary data for data/data_blob/wasm_module
	NamespaceID    string          `json:"namespace_id,omitempty"`
	Service        string          `json:"service,omitempty"`
	Environment    string          `json:"environment,omitempty"`
	Entrypoint     string          `json:"entrypoint,omitempty"`
	Props          map[string]any  `json:"props,omitempty"`
	BucketName     string          `json:"bucket_name,omitempty"`
	Jurisdiction   string          `json:"jurisdiction,omitempty"`
	DatabaseID     string          `json:"database_id,omitempty"`
	DatabaseName   string          `json:"database_name,omitempty"`
	ClassName      string          `json:"class_name,omitempty"`
	ScriptName     string          `json:"script_name,omitempty"`
	UniqueKey      string          `json:"unique_key,omitempty"`
	EnableSQL      bool            `json:"enable_sql,omitempty"`
	QueueName      string          `json:"queue_name,omitempty"`
	DeliveryDelay  *int            `json:"delivery_delay,omitempty"`
	Dataset        string          `json:"dataset,omitempty"`
	CryptoKey      map[string]any  `json:"crypto_key,omitempty"`
	Directory      string          `json:"directory,omitempty"`
	AssetConfigMap string          `json:"asset_config_map,omitempty"`
	ID             string          `json:"id,omitempty"`
	Part           string          `json:"part,omitempty"`
	Simple         map[string]any  `json:"simple,omitempty"`
	Config         map[string]any  `json:"config,omitempty"` // Arbitrary extra fields for custom bindings or hyperdrive
}

// IsStandardBindingType returns true if the binding type is a built-in Cloudflare binding type.
func IsStandardBindingType(t string) bool {
	switch t {
	case "plain_text", "json", "secret_text", "secret_key",
		"kv_namespace", "service", "r2_bucket", "d1",
		"durable_object_namespace", "queue", "analytics_engine",
		"hyperdrive", "ratelimit", "version_metadata",
		"wasm_module", "text_blob", "data_blob", "data",
		"crypto_key", "assets", "inherit",
		// Phase 6: 14 additional official Cloudflare bindings
		"ai", "ai_search", "ai_search_namespace",
		"analytics_sql", "analytics", "browser",
		"dispatch_namespace", "worker_loader",
		"images", "media", "mtls_certificate",
		"secrets_store_secret", "stream", "vectorize", "workflow":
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
		if b.DatabaseName != "" {
			out["database_name"] = b.DatabaseName
		}
	case "durable_object_namespace":
		out["class_name"] = b.ClassName
		if b.ScriptName != "" {
			out["script_name"] = b.ScriptName
		}
		if b.Environment != "" {
			out["environment"] = b.Environment
		}
		if b.UniqueKey != "" {
			out["unique_key"] = b.UniqueKey
		}
	case "queue":
		out["queue_name"] = b.QueueName
		if b.DeliveryDelay != nil {
			out["delivery_delay"] = *b.DeliveryDelay
		}
	case "analytics_engine":
		out["dataset"] = b.Dataset
	case "hyperdrive":
		out["id"] = b.ID
		if len(b.Config) > 0 {
			out["config"] = b.Config
		}
	case "ratelimit":
		out["namespace_id"] = b.NamespaceID
		if len(b.Simple) > 0 {
			out["simple"] = b.Simple
		}
	case "crypto_key":
		if len(b.CryptoKey) > 0 {
			out["crypto_key"] = b.CryptoKey
		}
	case "assets":
		if b.Directory != "" {
			out["directory"] = b.Directory
		}
	case "wasm_module", "text_blob", "data_blob", "data":
		if b.Part != "" {
			out["part"] = b.Part
		}
		if b.Data != "" {
			out["data"] = b.Data
		}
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

// Migration represents a Durable Object migration entry parsed from Wrangler upload metadata.
type Migration struct {
	Tag              string           `json:"tag,omitempty"`
	NewTag           string           `json:"new_tag,omitempty"`
	OldTag           string           `json:"old_tag,omitempty"`
	NewClasses       []string         `json:"new_classes,omitempty"`
	NewSQLiteClasses []string         `json:"new_sqlite_classes,omitempty"`
	DeletedClasses   []string         `json:"deleted_classes,omitempty"`
	RenamedClasses   []map[string]any `json:"renamed_classes,omitempty"`
	Steps            []Migration      `json:"steps,omitempty"`
}

// QueueConsumer configures a Worker as a consumer of a Queue.
type QueueConsumer struct {
	ID              string `json:"id,omitempty"`
	Queue           string `json:"queue"`
	ScriptName      string `json:"script_name,omitempty"`
	Type            string `json:"type,omitempty"`
	MaxBatchSize    int    `json:"max_batch_size,omitempty"`
	MaxBatchTimeout int    `json:"max_batch_timeout,omitempty"`
	MaxRetries      int    `json:"max_retries,omitempty"`
	DeadLetterQueue string `json:"dead_letter_queue,omitempty"`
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

// CustomDomain represents a custom FQDN bound directly to a Worker (docs/PROTOCOL.md §11).
type CustomDomain struct {
	ID                  string    `json:"id"`
	WorkerName          string    `json:"worker_name"`
	Hostname            string    `json:"hostname"`
	ZoneName            string    `json:"zone_name,omitempty"`
	TLSSecretRef        string    `json:"tls_secret_ref,omitempty"`
	OverrideExistingDNS bool      `json:"override_existing_dns,omitempty"`
	Status              string    `json:"status"` // "active" | "pending" | "error"
	CreatedAt           time.Time `json:"created_at"`
}

// CustomRoute represents a Cloudflare-style wildcard URL route bound to a Worker (docs/PROTOCOL.md §11).
type CustomRoute struct {
	ID           string    `json:"id"`
	WorkerName   string    `json:"worker_name"`
	Pattern      string    `json:"pattern"` // e.g. "api.example.com/v1/*" or "*.example.com/app/*"
	ZoneName     string    `json:"zone_name,omitempty"`
	Priority     int       `json:"priority"` // Lower wins; default 100
	CustomDomain bool      `json:"custom_domain,omitempty"`
	CreatedAt    time.Time `json:"created_at"`
}

// IsolateScalingConfig controls per-worker isolate concurrency autoscaling (docs/PROTOCOL.md §12).
type IsolateScalingConfig struct {
	MinIsolates              int `json:"min_isolates"`
	MaxIsolates              int `json:"max_isolates"`
	MaxRequestsPerIsolate    int `json:"max_requests_per_isolate"`
	ScaleUpThresholdPct      int `json:"scale_up_threshold_pct"`
	ScaleDownCooldownSeconds int `json:"scale_down_cooldown_seconds"`
	TargetConcurrency        int `json:"target_concurrency"`
}

// DefaultIsolateScalingConfig returns safe defaults for per-worker isolate autoscaling.
func DefaultIsolateScalingConfig() IsolateScalingConfig {
	return IsolateScalingConfig{
		MinIsolates:              1,
		MaxIsolates:              10,
		MaxRequestsPerIsolate:    100,
		ScaleUpThresholdPct:      75,
		ScaleDownCooldownSeconds: 60,
		TargetConcurrency:        0,
	}
}

// Normalized fills zero/invalid fields with safe defaults while preserving explicit minIsolates=0 (scale-to-zero).
func (c IsolateScalingConfig) Normalized(hasExplicitMin bool) IsolateScalingConfig {
	out := c
	if !hasExplicitMin && out.MinIsolates <= 0 && out.MaxIsolates == 0 {
		out.MinIsolates = 1
	}
	if out.MinIsolates < 0 {
		out.MinIsolates = 0
	}
	if out.MaxIsolates <= 0 {
		out.MaxIsolates = 10
	}
	if out.MaxIsolates < out.MinIsolates {
		out.MaxIsolates = out.MinIsolates
	}
	if out.MaxIsolates == 0 {
		out.MaxIsolates = 1
	}
	if out.MaxRequestsPerIsolate <= 0 {
		out.MaxRequestsPerIsolate = 100
	}
	if out.ScaleUpThresholdPct <= 0 {
		out.ScaleUpThresholdPct = 75
	}
	if out.ScaleUpThresholdPct < 10 {
		out.ScaleUpThresholdPct = 10
	}
	if out.ScaleUpThresholdPct > 100 {
		out.ScaleUpThresholdPct = 100
	}
	if out.ScaleDownCooldownSeconds < 0 {
		out.ScaleDownCooldownSeconds = 60
	}
	if out.TargetConcurrency < 0 {
		out.TargetConcurrency = 0
	}
	return out
}

// ScaleEvent records a single isolate pool scaling transition.
type ScaleEvent struct {
	Timestamp        time.Time `json:"timestamp"`
	FromIsolates     int       `json:"from_isolates"`
	ToIsolates       int       `json:"to_isolates"`
	Reason           string    `json:"reason"`
	InFlightRequests int64     `json:"in_flight_requests"`
	UtilizationPct   float64   `json:"utilization_pct"`
}

// WorkerSettingsPatch carries partial updates for WorkerService/UpdateWorkerSettings & REST settings.
type WorkerSettingsPatch struct {
	CompatibilityDate  *string  `json:"compatibility_date,omitempty"`
	CompatibilityFlags []string `json:"compatibility_flags,omitempty"`
	HasCompatFlags     bool     `json:"-"`
	Placement          *string  `json:"placement,omitempty"`
	UsageModel         *string  `json:"usage_model,omitempty"`
	Logpush            *bool    `json:"logpush,omitempty"`
	TailEnabled        *bool    `json:"tail_enabled,omitempty"`
	TailConsumers      []string `json:"tail_consumers,omitempty"`
	HasTailConsumers   bool     `json:"-"`
	SubdomainEnabled   *bool    `json:"subdomain_enabled,omitempty"`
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
	SourcePOP          string               `json:"source_pop,omitempty"`
	Placement          string               `json:"placement,omitempty"` // "off" | "smart"
	UsageModel         string               `json:"usage_model"`
	Limits             map[string]any       `json:"limits,omitempty"`
	Scaling            IsolateScalingConfig `json:"scaling"`
	Subdomain          SubdomainSettings    `json:"subdomain"`
	Settings           ScriptSettings       `json:"settings"`
	TailEnabled        bool                 `json:"tail_enabled"`
	Modules            []Module             `json:"modules,omitempty"`
	Bindings           []Binding            `json:"bindings"`
	SecretNames        []string             `json:"secret_names"`
	CustomDomains      []CustomDomain       `json:"custom_domains,omitempty"`
	Routes             []CustomRoute        `json:"routes,omitempty"`
	Annotations        map[string]string    `json:"annotations,omitempty"`
	UnsafeMetadata     map[string]any     `json:"unsafe_metadata,omitempty"`
	Schedules          []Schedule         `json:"schedules,omitempty"`
	Migrations         *Migration         `json:"migrations,omitempty"`
	QueueConsumers     []QueueConsumer    `json:"queue_consumers,omitempty"`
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

// --- Phase 4 Native Resource Registry Models ---

type KVNamespace struct {
	ID        string    `json:"id"`
	Title     string    `json:"title"`
	CreatedAt time.Time `json:"created_at,omitempty"`
}

type R2Bucket struct {
	Name         string           `json:"name"`
	CreationDate time.Time        `json:"creation_date"`
	Location     string           `json:"location,omitempty"`
	Backing      *R2BackingConfig `json:"backing,omitempty"`
}

type D1Database struct {
	UUID      string    `json:"uuid"`
	Name      string    `json:"name"`
	Version   string    `json:"version"`
	CreatedAt time.Time `json:"created_at"`
}

type QueueResource struct {
	QueueID    string          `json:"queue_id"`
	QueueName  string          `json:"queue_name"`
	CreatedOn  time.Time       `json:"created_on"`
	ModifiedOn time.Time       `json:"modified_on"`
	Producers  []string        `json:"producers"`
	Consumers  []QueueConsumer `json:"consumers"`
}

type DONamespace struct {
	ID         string `json:"id"`
	Name       string `json:"name"`
	Script     string `json:"script"`
	Class      string `json:"class"`
	UseSQLite  bool   `json:"use_sqlite,omitempty"`
}

// --- Phase 4 Multi-POP & Version Replication Models ---

type HLC struct {
	WallMs  int64  `json:"wall_ms"`
	Logical int64  `json:"logical"`
	POPID   string `json:"pop_id"`
}

type ReplicatedModule struct {
	Name       string `json:"name"`
	Type       string `json:"type"`
	ContentB64 string `json:"content_b64"`
}

type ReplicatedVersion struct {
	ScriptName         string             `json:"script_name"`
	Namespace          string             `json:"namespace"`
	AccountID          string             `json:"account_id"`
	VersionID          string             `json:"version_id"`
	Format             string             `json:"format"`
	MainModule         string             `json:"main_module"`
	CompatibilityDate  string             `json:"compatibility_date"`
	CompatibilityFlags []string           `json:"compatibility_flags"`
	Modules            []ReplicatedModule `json:"modules"`
	Bindings           []Binding          `json:"bindings"`
	Replicas           int                `json:"replicas"`
	Crons              []string           `json:"crons"`
	OriginPOP          string             `json:"origin_pop"`
	HLC                HLC                `json:"hlc"`
	Deleted            bool               `json:"deleted"`
}
