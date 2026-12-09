/* ============================================================================
 * Phase 6 Types — Aligned with proto/workerd/v1/management.proto + REST fallback
 * ============================================================================ */

export interface RpcHealthInfo {
  connected: boolean;
  node?: string;
  otp_release?: string;
  uptime_ms?: number;
  processes?: number;
  registered_bindings?: number;
  active_routes?: number;
  tail_subscribers?: number;
}

export interface WranglerConfigInfo {
  api_base_url: string;
  account_id: string;
  subdomain: string;
  public_base_url?: string;
  public_domain?: string;
  auth_url?: string;
  token_url?: string;
  revoke_url?: string;
}

export interface HealthResponse {
  status: string;
  backend: 'k8s' | 'memory' | string;
  rpc: RpcHealthInfo;
  wrangler: WranglerConfigInfo;
  pop?: {
    pop_id: string;
    region: string;
    is_global_leader?: boolean;
  };
}

export interface RpcRoute {
  worker: string;
  namespace: string;
  account_id?: string;
  service_url: string;
  public_url: string;
  version_id: string;
  ready: boolean;
}

export interface RpcStatusDetails {
  node: string;
  otp_release: string;
  uptime_ms: number;
  processes: number;
  registered_bindings: number;
  active_routes: number;
  tail_subscribers: number;
  connected_nodes?: string[];
}

export interface RpcStatusResponse {
  connected: boolean;
  status?: RpcStatusDetails;
  routes: RpcRoute[];
}

export interface WorkerSettings {
  compatibility_date: string;
  compatibility_flags: string[];
  placement: 'off' | 'smart' | string;
  usage_model: 'standard' | 'unbound' | 'bundled' | string;
  logpush: boolean;
  tail_enabled: boolean;
  tail_consumers: string[];
  subdomain_enabled: boolean;
}

export interface WorkerScalingConfig {
  min_isolates: number;
  max_isolates: number;
  max_requests_per_isolate: number;
  scale_up_threshold_pct: number;
  scale_down_cooldown_seconds: number;
  target_concurrency: number;
}

export interface ScaleEvent {
  timestamp: string;
  from_isolates: number;
  to_isolates: number;
  reason: string;
  in_flight_requests: number;
  utilization_pct: number;
}

export interface WorkerScalingStatus {
  active_isolates: number;
  desired_isolates: number;
  in_flight_requests: number;
  total_requests: number;
  utilization_pct: number;
  last_scale_time?: string;
  scale_events: ScaleEvent[];
}

export interface MetricPoint {
  timestamp: string;
  requests: number;
  errors: number;
  p50_ms: number;
  p95_ms: number;
  p99_ms: number;
  active_isolates: number;
  in_flight_requests: number;
}

export interface WorkerMetrics {
  worker_name: string;
  requests: number;
  errors: number;
  error_rate_pct: number;
  p50_ms: number;
  p95_ms: number;
  p99_ms: number;
  active_isolates: number;
  desired_isolates: number;
  in_flight_requests: number;
  max_requests_per_isolate: number;
  utilization_pct: number;
  scale_events: ScaleEvent[];
  series: MetricPoint[];
}

export interface CustomDomain {
  id: string;
  worker_name: string;
  hostname: string;
  zone_name: string;
  tls_secret_ref: string;
  override_existing_dns: boolean;
  status: 'active' | 'pending' | 'error' | string;
  created_at: string;
}

export interface CustomRoute {
  id: string;
  worker_name: string;
  pattern: string;
  zone_name: string;
  priority: number;
  custom_domain: boolean;
  created_at: string;
}

export interface CronTrigger {
  worker_name: string;
  cron: string;
  next_run_at?: string;
  last_run_at?: string;
  last_status?: string;
}

export interface WorkerBinding {
  name: string;
  type: string;
  text?: string;
  json?: string;
  data?: string;
  namespace_id?: string;
  service?: string;
  entrypoint?: string;
  bucket_name?: string;
  database_id?: string;
  database_name?: string;
  class_name?: string;
  script_name?: string;
  queue_name?: string;
  dataset?: string;
  id?: string;
  directory?: string;
  index_name?: string;
  store_id?: string;
  secret_name?: string;
  certificate_id?: string;
  namespace?: string;
  instance_name?: string;
  workflow_name?: string;
  simple?: { limit: number; period: number };
  config?: Record<string, unknown>;
}

export interface WorkerModule {
  name: string;
  type: 'esm' | 'cjs' | 'text' | 'data' | 'wasm' | 'json' | string;
  content: string;
}

export interface WorkerDeployment {
  id: string;
  version_id: string;
  version_number: number;
  author: string;
  source: string;
  message: string;
  origin_pop: string;
  compatibility_date?: string;
  percentage?: number;
  active: boolean;
  created_at: string;
}

export interface WorkerSummary {
  name: string;
  namespace: string;
  format: 'esm' | 'sw' | string;
  main_module: string;
  compatibility_date: string;
  compatibility_flags: string[];
  phase: 'Ready' | 'Deploying' | 'Pending' | 'Failed' | string;
  replicas: number;
  ready_replicas: number;
  active_version_id: string;
  service_url: string;
  public_url: string;
  settings: WorkerSettings;
  scaling: WorkerScalingConfig;
  scaling_status: WorkerScalingStatus;
  bindings: WorkerBinding[];
  secret_names: string[];
  custom_domains: CustomDomain[];
  routes: CustomRoute[];
  crons: string[];
  queue_consumers?: string[];
  origin_pop?: string;
  requests_24h?: number;
  errors_24h?: number;
  updated_at: string;
  created_at?: string;
}

export interface WorkerDetail extends WorkerSummary {
  modules: WorkerModule[];
  deployments: WorkerDeployment[];
}

export interface CreateWorkerRequest {
  name: string;
  code: string;
  main_module?: string;
  format?: 'esm' | 'sw';
  compatibility_date?: string;
  compatibility_flags?: string[];
  placement?: 'off' | 'smart';
  usage_model?: 'standard' | 'unbound';
  bindings?: WorkerBinding[];
  crons?: string[];
  scaling?: Partial<WorkerScalingConfig>;
  modules?: WorkerModule[];
  message?: string;
}

export interface InvokeWorkerRequest {
  method: string;
  path: string;
  headers: Record<string, string>;
  body: string;
  host_override?: string;
}

export interface InvokeWorkerResponse {
  status: number;
  headers: Record<string, string>;
  body: string;
  duration_ms: number;
}

export interface TraceLogEntry {
  level: 'log' | 'info' | 'warn' | 'error' | 'debug' | string;
  message: unknown[];
  timestamp: number;
}

export interface TraceException {
  name: string;
  message: string;
  timestamp: number;
}

export interface TraceItem {
  scriptName?: string;
  outcome?: 'ok' | 'exception' | 'exceededCpu' | 'canceled' | string;
  eventTimestamp?: number;
  event?: {
    request?: {
      method?: string;
      url?: string;
      headers?: Record<string, string>;
    };
    response?: {
      status?: number;
    };
  };
  logs?: TraceLogEntry[];
  exceptions?: TraceException[];
}

/* ========================= 26 Official Bindings Catalog ========================= */

export interface BindingCatalogEntry {
  key: string;
  name: string;
  category: string;
  description: string;
  wrangler_types: string[];
  toml_block: string;
  helm_flag: string;
  enabled: boolean;
  backend: string;
  worker_count: number;
  resource_count: number;
  docs_url: string;
  methods: string[];
  requires_downstream?: boolean;
  downstream_configured?: boolean;
  downstream_provider?: string;
  downstream_hint?: string;
}

/* ========================= Custom Bindings (Erlang RPC) ========================= */

export type ProviderKind = 'echo' | 'kv' | 'pubsub' | 'redis' | 'http_service' | string;

export interface CustomBinding {
  name: string;
  namespace: string;
  binding_type: string;
  description: string;
  provider_kind: ProviderKind;
  endpoint?: string;
  headers?: Record<string, string>;
  timeout_ms?: number;
  default_config?: Record<string, unknown>;
  methods: string[];
  client_shim?: string;
  registered: boolean;
  builtin: boolean;
}

export interface CreateBindingRequest {
  name: string;
  binding_type: string;
  description: string;
  provider_kind: ProviderKind;
  endpoint?: string;
  headers?: Record<string, string>;
  timeout_ms?: number;
  default_config?: Record<string, unknown>;
  methods?: string[];
  client_shim?: string;
}

export interface BindingTestRequest {
  method: string;
  args: unknown[];
  config?: Record<string, unknown>;
  worker?: string;
  binding_name?: string;
}

export interface BindingTestResponse {
  ok: boolean;
  result?: unknown;
  error?: { code?: string; message?: string } | string;
  duration_ms: number;
}

/* ========================= Native Resources ========================= */

export interface HlcTimestamp {
  wall_ms: number;
  logical: number;
  pop_id: string;
}

export interface KvNamespaceInfo {
  id: string;
  title: string;
  key_count?: number;
}

export interface KvKeyEntry {
  name: string;
  value?: string;
  expiration?: number;
  hlc?: HlcTimestamp;
  origin_pop?: string;
  deleted?: boolean;
}

export interface R2BackingConfig {
  configured?: boolean;
  provider: 's3' | 'filesystem' | 'memory' | string;
  endpoint?: string;
  region?: string;
  backing_bucket?: string;
  prefix?: string;
  access_key_id?: string;
  secret_access_key?: string;
  path?: string;
}

export interface R2BucketInfo {
  name: string;
  creation_date?: string;
  object_count?: number;
  total_bytes?: number;
  backing?: R2BackingConfig | null;
}

export interface R2ObjectEntry {
  key: string;
  size: number;
  etag?: string;
  content_type?: string;
  uploaded?: string;
  body?: string;
}

export interface StorageBackendsResponse {
  kv: string;
  r2: string;
  r2_require_backing_bucket?: boolean;
  d1: string;
  do: string;
  queues: string;
}

export interface D1DatabaseInfo {
  uuid: string;
  name: string;
  backend?: string;
  tables?: string[];
}

export interface D1QueryResult {
  success: boolean;
  results: Record<string, unknown>[];
  columns?: string[];
  meta?: {
    duration_ms?: number;
    changes?: number;
    rows_read?: number;
    rows_written?: number;
  };
  error?: string;
}

export interface DurableObjectNamespaceInfo {
  id: string;
  name: string;
  class_name: string;
  script_name: string;
  backend?: string;
  active_objects?: number;
  object_ids?: string[];
}

export interface QueueInfo {
  name: string;
  producers?: string[];
  consumers?: string[];
  depth: number;
  delivered?: number;
  dead_letter?: number;
}

export interface AnalyticsDataPoint {
  dataset: string;
  timestamp_ms: number;
  indexes: string[];
  blobs: string[];
  doubles: number[];
}

export interface VectorizeIndexInfo {
  name: string;
  dimensions: number;
  metric: 'cosine' | 'euclidean' | 'dot-product' | string;
  vector_count: number;
}

export interface WorkflowSummaryInfo {
  name: string;
  class_name: string;
  script_name: string;
  instance_count: number;
}

export interface SecretsStoreSecretInfo {
  store_id: string;
  name: string;
  updated_at: string;
}

/* ========================= Multi-POP Clusters & Lag ========================= */

export interface AnycastSummary {
  enabled: boolean;
  vips: string[];
  single_domain: string;
  primary_ingress_pop: string;
  router_url?: string;
  healthy_pops: number;
  total_pops: number;
  routing_policy?: string;
  requests_by_pop?: Record<string, number>;
}

export interface ClusterPeerLag {
  pop_id: string;
  region: string;
  url?: string;
  status: 'healthy' | 'degraded' | 'unreachable' | string;
  rtt_ms: number;
  kv_lag_ms: number;
  hlc_drift_ms: number;
  version_lag_ms: number;
  version_parity: boolean;
  missing_versions?: number;
  last_sync_ms?: number;
}

export interface ClusterPopInfo {
  pop_id: string;
  name: string;
  region: string;
  coast?: 'east' | 'west' | string;
  role: 'primary_ingress' | 'edge' | string;
  status: 'healthy' | 'degraded' | 'unreachable' | string;
  public_url?: string;
  anycast_ips?: string[];
  is_global_leader: boolean;
  global_leader_pop?: string;
  global_term: number;
  intra_pop_leader?: string;
  is_local_leader?: boolean;
  local_term?: number;
  lease_expires_at_ms?: number;
  erlang_nodes: string[];
  workerd_healthy: boolean;
  active_workers: number;
  replicated_versions: number;
  kv_keys: number;
  storage_backends: Record<string, string>;
  lag_behind_leader_ms: number;
  kv_lag_ms: number;
  version_lag_ms: number;
  hlc_drift_ms?: number;
  peers: ClusterPeerLag[];
}

export interface RegionLagEntry {
  from_pop: string;
  from_region: string;
  to_pop: string;
  to_region: string;
  rtt_ms: number;
  kv_lag_ms: number;
  version_lag_ms: number;
  hlc_drift_ms: number;
  version_parity: boolean;
  missing_versions?: number;
  status: 'healthy' | 'degraded' | 'unreachable' | string;
}

export interface ClustersResponse {
  primary_ingress_pop: string;
  single_domain: string;
  anycast: AnycastSummary;
  clusters: ClusterPopInfo[];
  lag_matrix: RegionLagEntry[];
  measured_at_ms?: number;
}

export interface ReplicatedWorkerVersion {
  script_name: string;
  namespace: string;
  version_id: string;
  format: string;
  origin_pop: string;
  hlc: HlcTimestamp;
  replicas?: number;
  deleted?: boolean;
}

export interface ClusterDetailResponse {
  cluster: ClusterPopInfo;
  anycast?: AnycastSummary;
  lag_from_pop: RegionLagEntry[];
  lag_to_pop: RegionLagEntry[];
  versions?: ReplicatedWorkerVersion[];
}

export interface PopStatusResponse {
  pop_id: string;
  region: string;
  priority: number;
  public_url: string;
  federation_enabled: boolean;
  local_leader: string;
  is_local_leader: boolean;
  local_term: number;
  global_leader_pop: string;
  is_global_leader: boolean;
  global_term: number;
  lease_expires_at_ms: number;
  peers: Array<{
    id: string;
    region: string;
    endpoint: string;
    priority: number;
    status: string;
    latency_ms?: number;
    last_seen_ms?: number;
    is_global_leader?: boolean;
    kv_lag_ms?: number;
    replicated_versions?: number;
  }>;
  kv_stats: { entries: number; tombstones: number; sync_count: number };
  version_count: number;
}

/* ========================= Auth, OAuth & Branding ========================= */

export type UserRole = 'admin' | 'developer' | 'viewer' | string;

export interface AuthUser {
  id: string;
  username: string;
  email: string;
  display_name: string;
  role: UserRole;
  provider: 'local' | 'oidc' | 'saml' | 'token' | string;
  groups?: string[];
  created_at?: string;
}

export interface AuthProvidersResponse {
  auth_enabled: boolean;
  auth_mode?: 'disabled' | 'optional' | 'required' | string;
  local: boolean;
  oidc: { enabled: boolean; name: string; login_url: string };
  saml: { enabled: boolean; name: string; login_url: string; metadata_url: string };
}

export interface AuthMeResponse {
  authenticated: boolean;
  auth_enabled: boolean;
  auth_mode?: string;
  user: AuthUser | null;
}

export interface PersonalAccessToken {
  id: string;
  name: string;
  prefix: string;
  role: UserRole;
  created_at: string;
  expires_at?: string;
  last_used_at?: string;
}

export interface CreateTokenResponse {
  token: PersonalAccessToken;
  secret: string;
}

export interface OAuthConsentRequestInfo {
  request_id: string;
  client_id: string;
  client_name: string;
  scopes: string[];
  redirect_uri: string;
  state?: string;
  user?: AuthUser | null;
}

export interface BrandingConfig {
  company_name: string;
  tagline: string;
  logo_url: string;
  logo_dark_url: string;
  favicon_url: string;
  primary_domain: string;
  accent_color: string;
  support_url: string;
}

export const DEFAULT_BRANDING: BrandingConfig = {
  company_name: 'workerd-operator',
  tagline: 'Workers & Pages',
  logo_url: '',
  logo_dark_url: '',
  favicon_url: '',
  primary_domain: 'edge.workerd.local',
  accent_color: '#F6821F',
  support_url: '',
};
