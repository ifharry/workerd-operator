package model

import (
	"encoding/json"
	"os"
	"strings"

	"github.com/ifharry/workerd-operator/api/internal/config"
)

// BindingCatalogEntry represents one of the 26 official Cloudflare Workers bindings
// documented in docs/BINDINGS_MATRIX.md.
type BindingCatalogEntry struct {
	Key                  string   `json:"key"`
	Name                 string   `json:"name"`
	Category             string   `json:"category"`
	Description          string   `json:"description"`
	WranglerTypes        []string `json:"wrangler_types"`
	TomlBlock            string   `json:"toml_block"`
	HelmFlag             string   `json:"helm_flag"`
	Enabled              bool     `json:"enabled"`
	Backend              string   `json:"backend"`
	WorkerCount          int      `json:"worker_count"`
	ResourceCount        int      `json:"resource_count"`
	DocsURL              string   `json:"docs_url"`
	Methods              []string `json:"methods"`
	RequiresDownstream   bool     `json:"requires_downstream"`
	DownstreamConfigured bool     `json:"downstream_configured"`
	DownstreamProvider   string   `json:"downstream_provider,omitempty"`
	DownstreamHint       string   `json:"downstream_hint,omitempty"`
}

// OfficialBindingCatalog returns all 26 official Cloudflare Workers bindings matching
// docs/BINDINGS_MATRIX.md §1, with Enabled evaluated against cfg / BINDINGS_CONFIG_JSON / BINDING_*_ENABLED.
func OfficialBindingCatalog(cfg config.Config) []BindingCatalogEntry {
	entries := []BindingCatalogEntry{
		{
			Key:           "ai",
			Name:          "AI",
			Category:      "AI & ML",
			Description:   "Run machine learning models (chat, embeddings, classification, translation) on Workers AI or upstream OpenAI/Ollama endpoints.",
			WranglerTypes: []string{"ai"},
			TomlBlock:     "[ai]",
			HelmFlag:      "bindings.ai.enabled",
			Backend:       "erlang-native",
			DocsURL:       "https://developers.cloudflare.com/workers-ai/get-started/workers-wrangler/",
			Methods:       []string{"run", "models", "gateway_log"},
		},
		{
			Key:           "ai_search",
			Name:          "AI Search",
			Category:      "AI & ML",
			Description:   "Managed RAG search & chat completions over indexed document collections.",
			WranglerTypes: []string{"ai_search", "ai_search_namespace"},
			TomlBlock:     "[[ai_search]]",
			HelmFlag:      "bindings.ai_search.enabled",
			Backend:       "erlang-ets",
			DocsURL:       "https://developers.cloudflare.com/ai-search/api/search/workers-binding/",
			Methods:       []string{"search", "chat_completions", "index_document", "delete_document", "list_instances"},
		},
		{
			Key:           "analytics_engine",
			Name:          "Analytics Engine",
			Category:      "Observability",
			Description:   "High-cardinality time-series event ingestion via writeDataPoint().",
			WranglerTypes: []string{"analytics_engine"},
			TomlBlock:     "[[analytics_engine_datasets]]",
			HelmFlag:      "bindings.analytics_engine.enabled",
			Backend:       "erlang-ets",
			DocsURL:       "https://developers.cloudflare.com/analytics/analytics-engine/",
			Methods:       []string{"writeDataPoint", "query"},
		},
		{
			Key:           "analytics_sql",
			Name:          "Analytics SQL binding",
			Category:      "Observability",
			Description:   "Query Analytics Engine datasets and platform telemetry via parameterized SQL.",
			WranglerTypes: []string{"analytics_sql", "analytics"},
			TomlBlock:     "[analytics]",
			HelmFlag:      "bindings.analytics_sql.enabled",
			Backend:       "erlang-ets",
			DocsURL:       "https://developers.cloudflare.com/workers/runtime-apis/bindings/analytics-sql/",
			Methods:       []string{"query", "datasets"},
		},
		{
			Key:           "assets",
			Name:          "Assets",
			Category:      "Compute & Assets",
			Description:   "Serve static files and SPAs alongside your Worker via env.ASSETS.fetch().",
			WranglerTypes: []string{"assets"},
			TomlBlock:     "[assets]",
			HelmFlag:      "bindings.assets.enabled",
			Backend:       "in-isolate-disk",
			DocsURL:       "https://developers.cloudflare.com/workers/static-assets/binding/",
			Methods:       []string{"fetch"},
		},
		{
			Key:           "browser_run",
			Name:          "Browser Run",
			Category:      "Compute & Browser",
			Description:   "Headless browser automation, screenshots, PDF rendering, HTML extraction, and CDP sessions.",
			WranglerTypes: []string{"browser"},
			TomlBlock:     "[browser]",
			HelmFlag:      "bindings.browser_run.enabled",
			Backend:       "erlang-cdp",
			DocsURL:       "https://developers.cloudflare.com/browser-run/",
			Methods:       []string{"quick_action", "fetch", "sessions", "limits"},
		},
		{
			Key:           "d1",
			Name:          "D1",
			Category:      "Storage & Data",
			Description:   "Serverless SQLite SQL databases with prepared statements and batch execution.",
			WranglerTypes: []string{"d1"},
			TomlBlock:     "[[d1_databases]]",
			HelmFlag:      "bindings.d1.enabled",
			Backend:       "sqlite",
			DocsURL:       "https://developers.cloudflare.com/d1/",
			Methods:       []string{"prepare", "exec", "batch", "dump"},
		},
		{
			Key:           "dispatcher",
			Name:          "Dispatcher (Workers for Platforms)",
			Category:      "Compute & Routing",
			Description:   "Dynamically dispatch HTTP requests to user Workers inside dispatch namespaces.",
			WranglerTypes: []string{"dispatch_namespace"},
			TomlBlock:     "[[dispatch_namespaces]]",
			HelmFlag:      "bindings.dispatcher.enabled",
			Backend:       "erlang-dispatch",
			DocsURL:       "https://developers.cloudflare.com/cloudflare-for-platforms/workers-for-platforms/configuration/dynamic-dispatch/",
			Methods:       []string{"dispatch", "register_script", "unregister_script", "list_scripts", "list_namespaces"},
		},
		{
			Key:           "durable_objects",
			Name:          "Durable Objects",
			Category:      "Compute & State",
			Description:   "Strongly consistent stateful actors with transactional storage and alarms.",
			WranglerTypes: []string{"durable_object_namespace"},
			TomlBlock:     "[[durable_objects.bindings]]",
			HelmFlag:      "bindings.durable_objects.enabled",
			Backend:       "erlang-ets",
			DocsURL:       "https://developers.cloudflare.com/durable-objects/",
			Methods:       []string{"idFromName", "newUniqueId", "get", "fetch", "storage"},
		},
		{
			Key:           "worker_loader",
			Name:          "Dynamic Worker Loaders",
			Category:      "Compute & Sandboxing",
			Description:   "Dynamically load and execute isolated Workers at runtime with custom modules and outbound controls.",
			WranglerTypes: []string{"worker_loader"},
			TomlBlock:     "[[worker_loaders]]",
			HelmFlag:      "bindings.worker_loader.enabled",
			Backend:       "erlang-sandbox",
			DocsURL:       "https://developers.cloudflare.com/dynamic-workers/",
			Methods:       []string{"load", "get", "invoke", "evict", "list"},
		},
		{
			Key:           "vars",
			Name:          "Environment Variables",
			Category:      "Configuration",
			Description:   "Plain-text and JSON configuration variables injected directly into isolate env.",
			WranglerTypes: []string{"plain_text", "json"},
			TomlBlock:     "[vars]",
			HelmFlag:      "bindings.vars.enabled",
			Backend:       "in-isolate",
			DocsURL:       "https://developers.cloudflare.com/workers/configuration/environment-variables/",
			Methods:       []string{"read"},
		},
		{
			Key:           "hyperdrive",
			Name:          "Hyperdrive",
			Category:      "Networking & DB",
			Description:   "Connection pooling and query caching acceleration for PostgreSQL/MySQL databases.",
			WranglerTypes: []string{"hyperdrive"},
			TomlBlock:     "[[hyperdrive]]",
			HelmFlag:      "bindings.hyperdrive.enabled",
			Backend:       "erlang-pool",
			DocsURL:       "https://developers.cloudflare.com/hyperdrive/",
			Methods:       []string{"connectionString", "host", "port", "database"},
		},
		{
			Key:           "images",
			Name:          "Images",
			Category:      "Media",
			Description:   "Inspect image metadata and apply resize, rotate, overlay, and format transformation pipelines.",
			WranglerTypes: []string{"images"},
			TomlBlock:     "[images]",
			HelmFlag:      "bindings.images.enabled",
			Backend:       "erlang-media",
			DocsURL:       "https://developers.cloudflare.com/images/optimization/binding/",
			Methods:       []string{"info", "transform"},
		},
		{
			Key:           "kv",
			Name:          "KV",
			Category:      "Storage & Data",
			Description:   "Globally replicated, eventually-consistent HLC CRDT key-value store backed by Redis or ETS.",
			WranglerTypes: []string{"kv_namespace"},
			TomlBlock:     "[[kv_namespaces]]",
			HelmFlag:      "bindings.kv.enabled",
			Backend:       "redis-hlc",
			DocsURL:       "https://developers.cloudflare.com/kv/",
			Methods:       []string{"get", "put", "delete", "list", "getWithMetadata"},
		},
		{
			Key:           "media",
			Name:          "Media Transformations",
			Category:      "Media",
			Description:   "Video/audio transcoding, frame extraction, spritesheets, and container probing.",
			WranglerTypes: []string{"media"},
			TomlBlock:     "[media]",
			HelmFlag:      "bindings.media.enabled",
			Backend:       "erlang-media",
			DocsURL:       "https://developers.cloudflare.com/stream/transform-videos/bindings/",
			Methods:       []string{"transform", "probe"},
		},
		{
			Key:           "mtls",
			Name:          "mTLS",
			Category:      "Security & Networking",
			Description:   "Outbound mutual-TLS HTTPS fetch presenting client X.509 certificates.",
			WranglerTypes: []string{"mtls_certificate"},
			TomlBlock:     "[[mtls_certificates]]",
			HelmFlag:      "bindings.mtls.enabled",
			Backend:       "erlang-ssl",
			DocsURL:       "https://developers.cloudflare.com/workers/runtime-apis/bindings/mtls/",
			Methods:       []string{"fetch", "upsert_cert", "list_certs", "get_cert", "delete_cert"},
		},
		{
			Key:           "queues",
			Name:          "Queues",
			Category:      "Messaging",
			Description:   "Asynchronous message producer and consumer queues with retries and dead-letter queues.",
			WranglerTypes: []string{"queue"},
			TomlBlock:     "[[queues.producers]]",
			HelmFlag:      "bindings.queues.enabled",
			Backend:       "redis-ets",
			DocsURL:       "https://developers.cloudflare.com/queues/",
			Methods:       []string{"send", "sendBatch", "stats"},
		},
		{
			Key:           "r2",
			Name:          "R2",
			Category:      "Storage & Data",
			Description:   "S3-compatible object storage backed by AWS S3, MinIO, filesystem, or memory.",
			WranglerTypes: []string{"r2_bucket"},
			TomlBlock:     "[[r2_buckets]]",
			HelmFlag:      "bindings.r2.enabled",
			Backend:       "s3-filesystem",
			DocsURL:       "https://developers.cloudflare.com/r2/",
			Methods:       []string{"get", "put", "delete", "head", "list"},
		},
		{
			Key:           "rate_limiting",
			Name:          "Rate Limiting",
			Category:      "Security & Networking",
			Description:   "Low-latency sliding-window per-key rate limiting enforced in Erlang RPC.",
			WranglerTypes: []string{"ratelimit"},
			TomlBlock:     "[[ratelimits]]",
			HelmFlag:      "bindings.rate_limiting.enabled",
			Backend:       "erlang-ets",
			DocsURL:       "https://developers.cloudflare.com/workers/runtime-apis/bindings/rate-limit/",
			Methods:       []string{"limit"},
		},
		{
			Key:           "secrets",
			Name:          "Secrets",
			Category:      "Security & Config",
			Description:   "Encrypted per-worker secret strings and CryptoKeys persisted in Kubernetes Secrets.",
			WranglerTypes: []string{"secret_text", "secret_key"},
			TomlBlock:     "wrangler secret put",
			HelmFlag:      "bindings.secrets.enabled",
			Backend:       "k8s-secret",
			DocsURL:       "https://developers.cloudflare.com/workers/configuration/secrets/",
			Methods:       []string{"read"},
		},
		{
			Key:           "secrets_store",
			Name:          "Secrets Store",
			Category:      "Security & Config",
			Description:   "Account-level centralized secrets store with runtime resolution and rotation.",
			WranglerTypes: []string{"secrets_store_secret"},
			TomlBlock:     "[[secrets_store_secrets]]",
			HelmFlag:      "bindings.secrets_store.enabled",
			Backend:       "erlang-aes-gcm",
			DocsURL:       "https://developers.cloudflare.com/secrets-store/integrations/workers/",
			Methods:       []string{"get", "put", "delete", "list_stores", "list_secrets"},
		},
		{
			Key:           "services",
			Name:          "Service bindings",
			Category:      "Compute & Routing",
			Description:   "Zero-overhead Worker-to-Worker RPC and HTTP fetch over internal ClusterIP services.",
			WranglerTypes: []string{"service"},
			TomlBlock:     "[[services]]",
			HelmFlag:      "bindings.services.enabled",
			Backend:       "k8s-service",
			DocsURL:       "https://developers.cloudflare.com/workers/runtime-apis/bindings/service-bindings/",
			Methods:       []string{"fetch", "rpc"},
		},
		{
			Key:           "stream",
			Name:          "Stream",
			Category:      "Media",
			Description:   "Video library uploads, direct upload URLs, signed playback tokens, and watermarks.",
			WranglerTypes: []string{"stream"},
			TomlBlock:     "[stream]",
			HelmFlag:      "bindings.stream.enabled",
			Backend:       "erlang-ets",
			DocsURL:       "https://developers.cloudflare.com/stream/manage-video-library/bindings/",
			Methods:       []string{"upload", "create_direct_upload", "list", "video_get", "video_update", "video_delete", "video_sign", "watermarks_list", "watermarks_create", "watermarks_delete"},
		},
		{
			Key:           "vectorize",
			Name:          "Vectorize",
			Category:      "AI & Data",
			Description:   "Vector database with cosine, euclidean, and dot-product k-NN similarity search and metadata filters.",
			WranglerTypes: []string{"vectorize"},
			TomlBlock:     "[[vectorize]]",
			HelmFlag:      "bindings.vectorize.enabled",
			Backend:       "erlang-knn",
			DocsURL:       "https://developers.cloudflare.com/vectorize/reference/client-api/",
			Methods:       []string{"create_index", "delete_index", "list_indexes", "describe", "insert", "upsert", "query", "query_by_id", "get_by_ids", "delete_by_ids", "create_metadata_index", "list_metadata_indexes", "delete_metadata_index"},
		},
		{
			Key:           "version_metadata",
			Name:          "Version metadata",
			Category:      "Observability",
			Description:   "In-isolate deployment version ID, tag, and timestamp metadata.",
			WranglerTypes: []string{"version_metadata"},
			TomlBlock:     "[version_metadata]",
			HelmFlag:      "bindings.version_metadata.enabled",
			Backend:       "in-isolate",
			DocsURL:       "https://developers.cloudflare.com/workers/runtime-apis/bindings/version-metadata/",
			Methods:       []string{"inspect"},
		},
		{
			Key:           "workflows",
			Name:          "Workflows",
			Category:      "Orchestration",
			Description:   "Durable multi-step execution engine with memoized steps, sleeps, retries, and event waiting.",
			WranglerTypes: []string{"workflow"},
			TomlBlock:     "[[workflows]]",
			HelmFlag:      "bindings.workflows.enabled",
			Backend:       "erlang-fsm",
			DocsURL:       "https://developers.cloudflare.com/workflows/build/workers-api/",
			Methods:       []string{"create", "create_batch", "get", "status", "pause", "resume", "terminate", "restart", "send_event", "list_instances", "list_workflows"},
		},
	}

	rawCfg := parseBindingsRawObjects(os.Getenv("BINDINGS_CONFIG_JSON"))
	for i := range entries {
		entries[i].Enabled = cfg.IsBindingEnabled(entries[i].Key)
		populateDownstreamMetadata(&entries[i], rawCfg[entries[i].Key])
	}
	return entries
}

func parseBindingsRawObjects(raw string) map[string]map[string]any {
	raw = strings.TrimSpace(raw)
	if raw == "" {
		return nil
	}
	var top map[string]json.RawMessage
	if err := json.Unmarshal([]byte(raw), &top); err != nil {
		return nil
	}
	out := make(map[string]map[string]any, len(top))
	for k, v := range top {
		var obj map[string]any
		if json.Unmarshal(v, &obj) == nil {
			out[strings.ToLower(strings.TrimSpace(k))] = obj
		}
	}
	return out
}

func hasNonEmptyEnv(keys ...string) bool {
	for _, k := range keys {
		if strings.TrimSpace(os.Getenv(k)) != "" {
			return true
		}
	}
	return false
}

func firstNonEmptyEnv(keys ...string) string {
	for _, k := range keys {
		if v := strings.TrimSpace(os.Getenv(k)); v != "" {
			return v
		}
	}
	return ""
}

func cfgHasNonEmpty(m map[string]any, keys ...string) bool {
	if m == nil {
		return false
	}
	for _, k := range keys {
		v, ok := m[k]
		if !ok || v == nil {
			continue
		}
		switch t := v.(type) {
		case string:
			if strings.TrimSpace(t) != "" {
				return true
			}
		case map[string]any:
			if len(t) > 0 {
				return true
			}
		case []any:
			if len(t) > 0 {
				return true
			}
		}
	}
	return false
}

func cfgStr(m map[string]any, key string) string {
	if m == nil {
		return ""
	}
	s, _ := m[key].(string)
	return strings.TrimSpace(s)
}

func populateDownstreamMetadata(e *BindingCatalogEntry, rawCfg map[string]any) {
	switch e.Key {
	case "ai":
		e.RequiresDownstream = true
		e.DownstreamProvider = firstNonEmptyStr(firstNonEmptyEnv("BINDING_AI_PROVIDER"), cfgStr(rawCfg, "provider"), "OpenAI / vLLM / Ollama")
		e.DownstreamHint = "Configure OpenAI/vLLM/Ollama model endpoints & API keys via bindings.ai.models or BINDING_AI_MODELS_JSON"
		e.DownstreamConfigured = hasNonEmptyEnv("BINDING_AI_MODELS_JSON", "BINDING_AI_BASE_URL", "AI_UPSTREAM_URL") ||
			cfgHasNonEmpty(rawCfg, "models", "baseUrl", "baseURL", "upstreamURL", "endpoint")
	case "ai_search":
		e.RequiresDownstream = true
		e.DownstreamProvider = firstNonEmptyStr(firstNonEmptyEnv("BINDING_AI_SEARCH_PROVIDER"), cfgStr(rawCfg, "provider"), "Qdrant / Meilisearch")
		e.DownstreamHint = "Configure Qdrant, Meilisearch, or HTTP RAG search endpoint via bindings.ai_search.endpoint"
		e.DownstreamConfigured = hasNonEmptyEnv("BINDING_AI_SEARCH_ENDPOINT") || cfgHasNonEmpty(rawCfg, "endpoint")
	case "analytics_sql":
		e.RequiresDownstream = true
		e.DownstreamProvider = "ClickHouse"
		e.DownstreamHint = "Configure ClickHouse URL & credentials via bindings.analytics_sql.clickhouseUrl"
		e.DownstreamConfigured = hasNonEmptyEnv("BINDING_ANALYTICS_SQL_CLICKHOUSE_URL") || cfgHasNonEmpty(rawCfg, "clickhouseUrl", "clickhouseURL", "endpoint")
	case "browser_run":
		e.RequiresDownstream = true
		e.DownstreamProvider = firstNonEmptyStr(firstNonEmptyEnv("BINDING_BROWSER_RUN_PROVIDER"), cfgStr(rawCfg, "provider"), "Browserless / Browser-Use / CDP")
		e.DownstreamHint = "Connect Browserless, Playwright, Browser-Use, or CDP URL via bindings.browser_run.endpoint"
		e.DownstreamConfigured = hasNonEmptyEnv("BINDING_BROWSER_RUN_ENDPOINT", "BROWSER_CDP_URL") || cfgHasNonEmpty(rawCfg, "endpoint", "cdpURL", "cdpUrl")
	case "images":
		e.RequiresDownstream = true
		e.DownstreamProvider = firstNonEmptyStr(firstNonEmptyEnv("BINDING_IMAGES_PROVIDER"), cfgStr(rawCfg, "provider"), "imgproxy / Thumbor / Imaginary")
		e.DownstreamHint = "Configure imgproxy, Thumbor, or Imaginary endpoint via bindings.images.endpoint"
		e.DownstreamConfigured = hasNonEmptyEnv("BINDING_IMAGES_ENDPOINT") || cfgHasNonEmpty(rawCfg, "endpoint")
	case "media":
		e.RequiresDownstream = true
		e.DownstreamProvider = firstNonEmptyStr(firstNonEmptyEnv("BINDING_MEDIA_PROVIDER"), cfgStr(rawCfg, "provider"), "FFmpeg / Mux / Livepeer")
		e.DownstreamHint = "Configure FFmpeg worker, Mux, or Livepeer endpoint via bindings.media.endpoint"
		e.DownstreamConfigured = hasNonEmptyEnv("BINDING_MEDIA_ENDPOINT") || cfgHasNonEmpty(rawCfg, "endpoint", "ffmpegBinary")
	case "stream":
		e.RequiresDownstream = true
		e.DownstreamProvider = firstNonEmptyStr(firstNonEmptyEnv("BINDING_STREAM_PROVIDER"), cfgStr(rawCfg, "provider"), "Mux / MediaMTX / Livepeer")
		e.DownstreamHint = "Configure Mux, MediaMTX, or Livepeer endpoint via bindings.stream.endpoint"
		e.DownstreamConfigured = hasNonEmptyEnv("BINDING_STREAM_ENDPOINT") || cfgHasNonEmpty(rawCfg, "endpoint")
	case "vectorize":
		e.RequiresDownstream = true
		e.DownstreamProvider = firstNonEmptyStr(firstNonEmptyEnv("BINDING_VECTORIZE_PROVIDER"), cfgStr(rawCfg, "provider"), "Qdrant / Milvus / pgvector")
		e.DownstreamHint = "Configure Qdrant, Milvus, pgvector, or Pinecone endpoint via bindings.vectorize.endpoint"
		e.DownstreamConfigured = hasNonEmptyEnv("BINDING_VECTORIZE_ENDPOINT") || cfgHasNonEmpty(rawCfg, "endpoint")
	case "mtls":
		e.RequiresDownstream = true
		e.DownstreamProvider = "Kubernetes TLS Secrets"
		e.DownstreamHint = "Attach client X.509 Kubernetes TLS Secrets via bindings.mtls.certificates[]"
		e.DownstreamConfigured = hasNonEmptyEnv("BINDING_MTLS_CERTS_JSON") || cfgHasNonEmpty(rawCfg, "certificates")
	case "secrets_store":
		e.RequiresDownstream = true
		e.DownstreamProvider = firstNonEmptyStr(firstNonEmptyEnv("BINDING_SECRETS_STORE_PROVIDER"), cfgStr(rawCfg, "provider"), "Vault / K8s Secrets / Azure Key Vault")
		e.DownstreamHint = "Configure Vault, Kubernetes Secrets, or Azure Key Vault via bindings.secrets_store"
		e.DownstreamConfigured = hasNonEmptyEnv("BINDING_SECRETS_STORE_PROVIDER", "BINDING_SECRETS_STORE_ENDPOINT") || cfgHasNonEmpty(rawCfg, "provider", "endpoint")
	default:
		// Native operator/Erlang runtime bindings work out of the box (optional external backing like Redis/S3/ClickHouse).
		e.RequiresDownstream = false
		e.DownstreamConfigured = true
	}
}

func firstNonEmptyStr(vals ...string) string {
	for _, v := range vals {
		if strings.TrimSpace(v) != "" {
			return strings.TrimSpace(v)
		}
	}
	return ""
}

// CanonicalKeyForBindingType maps a Wrangler metadata binding type (e.g. "kv_namespace")
// to its canonical Helm key (e.g. "kv"), or returns "" for custom bindings.
func CanonicalKeyForBindingType(bindingType string) string {
	bt := strings.ToLower(strings.TrimSpace(bindingType))
	switch bt {
	case "ai":
		return "ai"
	case "ai_search", "ai_search_namespace":
		return "ai_search"
	case "analytics_engine":
		return "analytics_engine"
	case "analytics_sql", "analytics":
		return "analytics_sql"
	case "assets":
		return "assets"
	case "browser", "browser_run":
		return "browser_run"
	case "d1":
		return "d1"
	case "dispatch_namespace", "dispatcher":
		return "dispatcher"
	case "durable_object_namespace", "durable_objects":
		return "durable_objects"
	case "worker_loader":
		return "worker_loader"
	case "plain_text", "json", "vars":
		return "vars"
	case "hyperdrive":
		return "hyperdrive"
	case "images":
		return "images"
	case "kv_namespace", "kv":
		return "kv"
	case "media":
		return "media"
	case "mtls_certificate", "mtls":
		return "mtls"
	case "queue", "queues":
		return "queues"
	case "r2_bucket", "r2":
		return "r2"
	case "ratelimit", "rate_limiting":
		return "rate_limiting"
	case "secret_text", "secret_key", "secrets":
		return "secrets"
	case "secrets_store_secret", "secrets_store":
		return "secrets_store"
	case "service", "services":
		return "services"
	case "stream":
		return "stream"
	case "vectorize":
		return "vectorize"
	case "version_metadata":
		return "version_metadata"
	case "workflow", "workflows":
		return "workflows"
	default:
		return ""
	}
}
