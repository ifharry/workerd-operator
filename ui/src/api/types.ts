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

export interface CryptoKeyConfig {
  format?: string;
  keyData?: string;
  algorithm?: Record<string, unknown> | string;
  extractable?: boolean;
  usages?: string[];
}

export interface WorkerBinding {
  name: string;
  type: string;
  text?: string;
  json?: string;
  data?: string;
  part?: string;
  namespaceId?: string;
  namespace_id?: string;
  service?: string;
  entrypoint?: string;
  props?: Record<string, unknown>;
  className?: string;
  class_name?: string;
  scriptName?: string;
  script_name?: string;
  uniqueKey?: string;
  enableSql?: boolean;
  bucketName?: string;
  bucket_name?: string;
  jurisdiction?: string;
  databaseId?: string;
  database_id?: string;
  databaseName?: string;
  database_name?: string;
  queueName?: string;
  queue_name?: string;
  deliveryDelay?: number;
  dataset?: string;
  id?: string;
  simple?: {
    limit: number;
    period: number;
  };
  directory?: string;
  cryptoKey?: CryptoKeyConfig;
  config?: Record<string, unknown>;
}

export interface WorkerModule {
  name: string;
  type: 'esm' | 'cjs' | 'text' | 'data' | 'wasm' | 'json' | string;
  content: string;
}

export interface WorkerVersion {
  id: string;
  number?: number;
  created_on?: string;
  origin_pop?: string;
  metadata?: Record<string, unknown>;
}

export interface WorkerDeployment {
  id: string;
  created_on?: string;
  source?: string;
  versions?: Array<{ version_id: string; percentage: number }>;
}

export interface WorkerSummary {
  name: string;
  namespace: string;
  format: 'esm' | 'sw' | string;
  main_module: string;
  compatibility_date: string;
  compatibility_flags?: string[];
  phase: 'Ready' | 'Deploying' | 'Pending' | 'Failed' | string;
  replicas: number;
  ready_replicas: number;
  active_version_id: string;
  service_url: string;
  public_url: string;
  bindings: WorkerBinding[];
  secret_names: string[];
  crons?: string[];
  origin_pop?: string;
  updated_at: string;
  message?: string;
}

export interface WorkerDetail extends WorkerSummary {
  modules: WorkerModule[];
  versions?: WorkerVersion[];
  deployments?: WorkerDeployment[];
}

export interface CreateWorkerRequest {
  name: string;
  code: string;
  main_module?: string;
  format?: 'esm' | 'sw';
  compatibility_date?: string;
  compatibility_flags?: string[];
  bindings?: WorkerBinding[];
  crons?: string[];
  replicas?: number;
  modules?: WorkerModule[];
}

export interface InvokeWorkerRequest {
  method: string;
  path: string;
  headers: Record<string, string>;
  body: string;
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
  phase?: string;
  message?: string;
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
  error?: {
    code?: string;
    message?: string;
  } | string;
  duration_ms: number;
}

/* ========================= Phase 4: Auth, SSO & OAuth ========================= */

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
  oidc: {
    enabled: boolean;
    name: string;
    login_url: string;
  };
  saml: {
    enabled: boolean;
    name: string;
    login_url: string;
    metadata_url: string;
  };
  wrangler_oauth?: {
    auth_url: string;
    token_url: string;
    revoke_url: string;
  };
}

export interface AuthMeResponse {
  authenticated: boolean;
  auth_enabled: boolean;
  auth_mode?: 'disabled' | 'optional' | 'required' | string;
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

/* ========================= Phase 4: Native Resources ========================= */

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

export interface StorageBackendsResponse {
  kv: string;
  r2: string;
  r2_require_backing_bucket?: boolean;
  d1: string;
  do: string;
  queues: string;
  kv_redis_url?: string;
  d1_data_dir?: string;
  r2_data_dir?: string;
}

export interface R2ObjectEntry {
  key: string;
  size: number;
  etag?: string;
  content_type?: string;
  uploaded?: string;
  body?: string;
}

export interface D1DatabaseInfo {
  uuid: string;
  name: string;
  version?: string;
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
  backend?: 'in-memory' | 'sqlite' | 'rpc' | string;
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

/* ========================= Phase 4: Multi-POP Federation ========================= */

export interface PopPeerInfo {
  id: string;
  region: string;
  endpoint: string;
  priority: number;
  status: 'healthy' | 'degraded' | 'unreachable' | string;
  latency_ms?: number;
  last_seen_ms?: number;
  is_global_leader?: boolean;
  kv_digest?: string;
  kv_lag_ms?: number;
  replicated_versions?: number;
}

export interface PopKvStats {
  entries: number;
  tombstones: number;
  sync_count: number;
  digest?: string;
  last_sync_ms?: number;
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
  peers: PopPeerInfo[];
  kv_stats: PopKvStats;
  version_count: number;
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

/* ========================= Phase 5: White-Label Branding ========================= */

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
  tagline: 'Edge Workers Control Plane',
  logo_url: '',
  logo_dark_url: '',
  favicon_url: '',
  primary_domain: 'edge.workerd.local',
  accent_color: '#f6821f',
  support_url: '',
};

/* ========================= Phase 5: Multi-Region Clusters & Lag ========================= */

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
  kv_pending_keys?: number;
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
  api_url?: string;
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

export interface ClusterDetailResponse {
  cluster: ClusterPopInfo;
  anycast?: AnycastSummary;
  lag_from_pop: RegionLagEntry[];
  lag_to_pop: RegionLagEntry[];
  versions?: ReplicatedWorkerVersion[];
}

export interface ToastMessage {
  id: string;
  type: 'success' | 'error' | 'info';
  title: string;
  detail?: string;
}
