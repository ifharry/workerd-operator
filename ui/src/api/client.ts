import { OFFICIAL_BINDINGS_CATALOG } from './catalog';
import { grpcUnary, grpcWithFallback, GrpcWebError } from './grpcWebClient';
import { mockApi } from './mock';
import type {
  AnalyticsDataPoint,
  AuthMeResponse,
  AuthProvidersResponse,
  AuthUser,
  BindingCatalogEntry,
  BindingTestRequest,
  BindingTestResponse,
  BrandingConfig,
  ClusterDetailResponse,
  ClusterPopInfo,
  ClustersResponse,
  CreateBindingRequest,
  CreateTokenResponse,
  CreateWorkerRequest,
  CronTrigger,
  CustomBinding,
  CustomDomain,
  CustomRoute,
  D1DatabaseInfo,
  D1QueryResult,
  DurableObjectNamespaceInfo,
  HealthResponse,
  InvokeWorkerRequest,
  InvokeWorkerResponse,
  KvKeyEntry,
  KvNamespaceInfo,
  OAuthConsentRequestInfo,
  PersonalAccessToken,
  PopStatusResponse,
  QueueInfo,
  R2BackingConfig,
  R2BucketInfo,
  R2ObjectEntry,
  RegionLagEntry,
  ReplicatedWorkerVersion,
  RpcStatusResponse,
  ScaleEvent,
  SecretsStoreSecretInfo,
  StorageBackendsResponse,
  TraceItem,
  UserRole,
  VectorizeIndexInfo,
  WorkerBinding,
  WorkerDeployment,
  WorkerDetail,
  WorkerMetrics,
  WorkerScalingConfig,
  WorkerSettings,
  WorkerSummary,
  WorkflowSummaryInfo,
} from './types';
import { DEFAULT_BRANDING } from './types';

const TOKEN_STORAGE_KEY = 'workerd_operator_api_token';

let demoMode = false;

export function initDemoModeFromUrl(): boolean {
  if (typeof window === 'undefined') return false;
  const params = new URLSearchParams(window.location.search);
  const flag = params.get('demo');
  if (flag === '1' || flag === 'true') {
    demoMode = true;
  }
  return demoMode;
}

export function isDemoMode(): boolean {
  return demoMode;
}

export function setDemoMode(enabled: boolean): void {
  demoMode = enabled;
}

export function getApiToken(): string {
  try {
    return localStorage.getItem(TOKEN_STORAGE_KEY) || '';
  } catch {
    return '';
  }
}

export function setApiToken(token: string): void {
  try {
    if (token.trim()) {
      localStorage.setItem(TOKEN_STORAGE_KEY, token.trim());
    } else {
      localStorage.removeItem(TOKEN_STORAGE_KEY);
    }
  } catch {
    // ignore storage errors
  }
}

async function requestJson<T>(path: string, init: RequestInit = {}): Promise<T> {
  const headers = new Headers(init.headers);
  if (init.body && !headers.has('Content-Type')) {
    headers.set('Content-Type', 'application/json');
  }
  const token = getApiToken();
  if (token && !headers.has('Authorization')) {
    headers.set('Authorization', `Bearer ${token}`);
  }

  const res = await fetch(path, {
    credentials: 'include',
    ...init,
    headers,
  });
  const text = await res.text();
  let data: unknown = null;
  if (text) {
    try {
      data = JSON.parse(text);
    } catch {
      data = text;
    }
  }

  if (!res.ok) {
    let msg = `HTTP ${res.status} ${res.statusText}`;
    if (data && typeof data === 'object') {
      const obj = data as Record<string, unknown>;
      if (typeof obj.error === 'string') msg = obj.error;
      else if (
        obj.error &&
        typeof obj.error === 'object' &&
        typeof (obj.error as Record<string, unknown>).message === 'string'
      ) {
        msg = (obj.error as Record<string, unknown>).message as string;
      } else if (typeof obj.message === 'string') {
        msg = obj.message;
      }
    } else if (typeof data === 'string' && data.trim()) {
      msg = data.trim().slice(0, 200);
    }
    const err = new Error(msg) as Error & { status?: number };
    err.status = res.status;
    throw err;
  }

  return data as T;
}

/* ==================== Proto3 camelCase / snake_case Normalizers ==================== */

type AnyRec = Record<string, unknown>;

function str(r: AnyRec | undefined, ...keys: string[]): string {
  if (!r) return '';
  for (const k of keys) {
    const v = r[k];
    if (typeof v === 'string') return v;
  }
  return '';
}

function num(r: AnyRec | undefined, fallback: number, ...keys: string[]): number {
  if (!r) return fallback;
  for (const k of keys) {
    const v = r[k];
    if (typeof v === 'number' && !Number.isNaN(v)) return v;
    if (typeof v === 'string' && v.trim() !== '' && !Number.isNaN(Number(v))) return Number(v);
  }
  return fallback;
}

function bool(r: AnyRec | undefined, fallback: boolean, ...keys: string[]): boolean {
  if (!r) return fallback;
  for (const k of keys) {
    const v = r[k];
    if (typeof v === 'boolean') return v;
  }
  return fallback;
}

function arr<T = unknown>(r: AnyRec | undefined, ...keys: string[]): T[] {
  if (!r) return [];
  for (const k of keys) {
    const v = r[k];
    if (Array.isArray(v)) return v as T[];
  }
  return [];
}

function rec(r: AnyRec | undefined, ...keys: string[]): AnyRec | undefined {
  if (!r) return undefined;
  for (const k of keys) {
    const v = r[k];
    if (v && typeof v === 'object' && !Array.isArray(v)) return v as AnyRec;
  }
  return undefined;
}

function normalizeCustomDomain(raw: AnyRec, workerFallback = ''): CustomDomain {
  return {
    id: str(raw, 'id') || str(raw, 'hostname'),
    worker_name: str(raw, 'worker_name', 'workerName') || workerFallback,
    hostname: str(raw, 'hostname'),
    zone_name: str(raw, 'zone_name', 'zoneName'),
    tls_secret_ref: str(raw, 'tls_secret_ref', 'tlsSecretRef'),
    override_existing_dns: bool(raw, false, 'override_existing_dns', 'overrideExistingDns'),
    status: str(raw, 'status') || 'active',
    created_at: str(raw, 'created_at', 'createdAt') || new Date().toISOString(),
  };
}

function normalizeCustomRoute(raw: AnyRec, workerFallback = ''): CustomRoute {
  return {
    id: str(raw, 'id') || str(raw, 'pattern'),
    worker_name: str(raw, 'worker_name', 'workerName') || workerFallback,
    pattern: str(raw, 'pattern'),
    zone_name: str(raw, 'zone_name', 'zoneName'),
    priority: num(raw, 100, 'priority'),
    custom_domain: bool(raw, false, 'custom_domain', 'customDomain'),
    created_at: str(raw, 'created_at', 'createdAt') || new Date().toISOString(),
  };
}

function normalizeScaleEvent(raw: AnyRec): ScaleEvent {
  return {
    timestamp: str(raw, 'timestamp') || new Date().toISOString(),
    from_isolates: num(raw, 1, 'from_isolates', 'fromIsolates'),
    to_isolates: num(raw, 1, 'to_isolates', 'toIsolates'),
    reason: str(raw, 'reason'),
    in_flight_requests: num(raw, 0, 'in_flight_requests', 'inFlightRequests'),
    utilization_pct: num(raw, 0, 'utilization_pct', 'utilizationPct'),
  };
}

function normalizeBinding(raw: AnyRec): WorkerBinding {
  const cfgRaw = str(raw, 'config_json', 'configJson');
  let parsedCfg = rec(raw, 'config');
  if (!parsedCfg && cfgRaw) {
    try {
      parsedCfg = JSON.parse(cfgRaw) as AnyRec;
    } catch {
      parsedCfg = undefined;
    }
  }
  return {
    name: str(raw, 'name'),
    type: str(raw, 'type'),
    text: str(raw, 'text') || undefined,
    json: str(raw, 'json', 'json_value', 'jsonValue') || undefined,
    data: str(raw, 'data', 'data_b64', 'dataB64') || undefined,
    namespace_id: str(raw, 'namespace_id', 'namespaceId') || undefined,
    service: str(raw, 'service') || undefined,
    entrypoint: str(raw, 'entrypoint') || undefined,
    bucket_name: str(raw, 'bucket_name', 'bucketName') || undefined,
    database_id: str(raw, 'database_id', 'databaseId') || undefined,
    database_name: str(raw, 'database_name', 'databaseName') || undefined,
    class_name: str(raw, 'class_name', 'className') || undefined,
    script_name: str(raw, 'script_name', 'scriptName') || undefined,
    queue_name: str(raw, 'queue_name', 'queueName') || undefined,
    dataset: str(raw, 'dataset') || undefined,
    id: str(raw, 'id') || undefined,
    directory: str(raw, 'directory') || undefined,
    config: parsedCfg,
  };
}

function normalizeWorkerSummary(raw: AnyRec): WorkerSummary {
  const name = str(raw, 'name');
  const settingsRaw = rec(raw, 'settings');
  const scalingRaw = rec(raw, 'scaling');
  const scalingStatusRaw = rec(raw, 'scaling_status', 'scalingStatus');
  const replicas = num(raw, 1, 'replicas');
  const readyReplicas = num(raw, replicas, 'ready_replicas', 'readyReplicas');
  const compatDate =
    str(settingsRaw, 'compatibility_date', 'compatibilityDate') ||
    str(raw, 'compatibility_date', 'compatibilityDate') ||
    '2026-10-01';
  const compatFlags =
    arr<string>(settingsRaw, 'compatibility_flags', 'compatibilityFlags').length > 0
      ? arr<string>(settingsRaw, 'compatibility_flags', 'compatibilityFlags')
      : arr<string>(raw, 'compatibility_flags', 'compatibilityFlags');

  const settings: WorkerSettings = {
    compatibility_date: compatDate,
    compatibility_flags: compatFlags,
    placement: str(settingsRaw, 'placement') || str(raw, 'placement') || 'off',
    usage_model: str(settingsRaw, 'usage_model', 'usageModel') || str(raw, 'usage_model', 'usageModel') || 'standard',
    logpush: bool(settingsRaw, false, 'logpush'),
    tail_enabled: bool(settingsRaw, true, 'tail_enabled', 'tailEnabled'),
    tail_consumers: arr<string>(settingsRaw, 'tail_consumers', 'tailConsumers'),
    subdomain_enabled: bool(settingsRaw, true, 'subdomain_enabled', 'subdomainEnabled'),
  };

  const scaling: WorkerScalingConfig = {
    min_isolates: num(scalingRaw, Math.max(1, replicas), 'min_isolates', 'minIsolates'),
    max_isolates: num(scalingRaw, Math.max(10, replicas), 'max_isolates', 'maxIsolates'),
    max_requests_per_isolate: num(scalingRaw, 50, 'max_requests_per_isolate', 'maxRequestsPerIsolate'),
    scale_up_threshold_pct: num(scalingRaw, 75, 'scale_up_threshold_pct', 'scaleUpThresholdPct'),
    scale_down_cooldown_seconds: num(scalingRaw, 60, 'scale_down_cooldown_seconds', 'scaleDownCooldownSeconds'),
    target_concurrency: num(scalingRaw, 38, 'target_concurrency', 'targetConcurrency'),
  };

  const scalingStatus = {
    active_isolates: num(scalingStatusRaw, readyReplicas || 1, 'active_isolates', 'activeIsolates'),
    desired_isolates: num(scalingStatusRaw, replicas || 1, 'desired_isolates', 'desiredIsolates'),
    in_flight_requests: num(scalingStatusRaw, 0, 'in_flight_requests', 'inFlightRequests'),
    total_requests: num(scalingStatusRaw, num(raw, 0, 'requests_24h', 'requests24h'), 'total_requests', 'totalRequests'),
    utilization_pct: num(scalingStatusRaw, 0, 'utilization_pct', 'utilizationPct'),
    last_scale_time: str(scalingStatusRaw, 'last_scale_time', 'lastScaleTime') || undefined,
    scale_events: arr<AnyRec>(scalingStatusRaw, 'scale_events', 'scaleEvents').map(normalizeScaleEvent),
  };

  return {
    name,
    namespace: str(raw, 'namespace') || 'default',
    format: str(raw, 'format') || 'esm',
    main_module: str(raw, 'main_module', 'mainModule') || 'index.js',
    compatibility_date: compatDate,
    compatibility_flags: compatFlags,
    phase: str(raw, 'phase') || 'Ready',
    replicas,
    ready_replicas: readyReplicas,
    active_version_id: str(raw, 'active_version_id', 'activeVersionId'),
    service_url: str(raw, 'service_url', 'serviceUrl'),
    public_url: str(raw, 'public_url', 'publicUrl') || `http://${name}.edge.workerd.local`,
    settings,
    scaling,
    scaling_status: scalingStatus,
    bindings: arr<AnyRec>(raw, 'bindings').map(normalizeBinding),
    secret_names: arr<string>(raw, 'secret_names', 'secretNames'),
    custom_domains: arr<AnyRec>(raw, 'custom_domains', 'customDomains').map((d) =>
      normalizeCustomDomain(d, name)
    ),
    routes: arr<AnyRec>(raw, 'routes').map((rt) => normalizeCustomRoute(rt, name)),
    crons: arr<string>(raw, 'crons'),
    queue_consumers: arr<string>(raw, 'queue_consumers', 'queueConsumers'),
    origin_pop: str(raw, 'origin_pop', 'originPop') || undefined,
    requests_24h: num(raw, scalingStatus.total_requests, 'requests_24h', 'requests24h'),
    errors_24h: num(raw, 0, 'errors_24h', 'errors24h'),
    updated_at: str(raw, 'updated_at', 'updatedAt') || new Date().toISOString(),
    created_at: str(raw, 'created_at', 'createdAt') || undefined,
  };
}

function normalizeDeployment(raw: AnyRec, idx: number): WorkerDeployment {
  const versionId = str(raw, 'version_id', 'versionId', 'id') || `ver-${idx + 1}`;
  return {
    id: str(raw, 'id') || versionId,
    version_id: versionId,
    version_number: num(raw, idx + 1, 'version_number', 'versionNumber', 'number'),
    author: str(raw, 'author') || 'wrangler',
    source: str(raw, 'source') || 'dashboard',
    message: str(raw, 'message') || 'Worker deployment',
    origin_pop: str(raw, 'origin_pop', 'originPop') || 'pop-us-east',
    compatibility_date: str(raw, 'compatibility_date', 'compatibilityDate') || undefined,
    percentage: num(raw, bool(raw, idx === 0, 'active') ? 100 : 0, 'percentage'),
    active: bool(raw, idx === 0, 'active'),
    created_at: str(raw, 'created_at', 'createdAt', 'created_on') || new Date().toISOString(),
  };
}

function normalizeWorkerDetail(raw: AnyRec): WorkerDetail {
  // Proto3 WorkerDetail has { summary, modules, deployments }; REST WorkerDetail is flat
  const summaryRec = rec(raw, 'summary') ?? raw;
  const summary = normalizeWorkerSummary(summaryRec);
  const modules = arr<AnyRec>(raw, 'modules').map((m) => ({
    name: str(m, 'name') || 'index.js',
    type: str(m, 'type') || 'esm',
    content: str(m, 'content'),
  }));
  const rawDeps = arr<AnyRec>(raw, 'deployments');
  const rawVers = arr<AnyRec>(raw, 'versions');
  const deployments =
    rawDeps.length > 0
      ? rawDeps.map((d, i) => normalizeDeployment(d, i))
      : rawVers.length > 0
        ? rawVers.map((v, i) =>
            normalizeDeployment(
              {
                ...v,
                version_id: str(v, 'id'),
                active: str(v, 'id') === summary.active_version_id || i === 0,
              },
              i
            )
          )
        : [
            {
              id: summary.active_version_id || 'v1',
              version_id: summary.active_version_id || 'v1',
              version_number: 1,
              author: 'operator',
              source: 'deploy',
              message: 'Current active deployment',
              origin_pop: summary.origin_pop || 'pop-us-east',
              compatibility_date: summary.compatibility_date,
              percentage: 100,
              active: true,
              created_at: summary.updated_at,
            },
          ];

  return {
    ...summary,
    modules:
      modules.length > 0
        ? modules
        : [{ name: summary.main_module || 'index.js', type: 'esm', content: '// Worker source' }],
    deployments,
  };
}

function normalizeBindingCatalogEntry(raw: AnyRec): BindingCatalogEntry {
  const key = str(raw, 'key');
  const fallback = OFFICIAL_BINDINGS_CATALOG.find((b) => b.key === key);
  return {
    key,
    name: str(raw, 'name') || fallback?.name || key,
    category: str(raw, 'category') || fallback?.category || 'Compute',
    description: str(raw, 'description') || fallback?.description || '',
    wrangler_types:
      arr<string>(raw, 'wrangler_types', 'wranglerTypes').length > 0
        ? arr<string>(raw, 'wrangler_types', 'wranglerTypes')
        : fallback?.wrangler_types ?? [key],
    toml_block: str(raw, 'toml_block', 'tomlBlock') || fallback?.toml_block || `[${key}]`,
    helm_flag: str(raw, 'helm_flag', 'helmFlag') || fallback?.helm_flag || `bindings.${key}.enabled`,
    enabled: bool(raw, fallback?.enabled ?? true, 'enabled'),
    backend: str(raw, 'backend') || fallback?.backend || 'erlang-rpc',
    worker_count: num(raw, fallback?.worker_count ?? 0, 'worker_count', 'workerCount', 'usage_count'),
    resource_count: num(raw, fallback?.resource_count ?? 0, 'resource_count', 'resourceCount'),
    docs_url: str(raw, 'docs_url', 'docsUrl') || fallback?.docs_url || '',
    methods:
      arr<string>(raw, 'methods').length > 0
        ? arr<string>(raw, 'methods')
        : fallback?.methods ?? [],
    requires_downstream: bool(
      raw,
      fallback?.requires_downstream ?? false,
      'requires_downstream',
      'requiresDownstream'
    ),
    downstream_configured: bool(
      raw,
      fallback?.downstream_configured ?? true,
      'downstream_configured',
      'downstreamConfigured'
    ),
    downstream_provider:
      str(raw, 'downstream_provider', 'downstreamProvider') || fallback?.downstream_provider || '',
    downstream_hint:
      str(raw, 'downstream_hint', 'downstreamHint') || fallback?.downstream_hint || '',
  };
}

function extractBackendName(v: unknown): string {
  if (typeof v === 'string') return v;
  if (v && typeof v === 'object') {
    const obj = v as AnyRec;
    if (typeof obj.backend === 'string') return obj.backend;
    if (typeof obj.provider === 'string') return obj.provider;
    if (typeof obj.type === 'string') return obj.type;
  }
  return v == null ? '' : String(v);
}

function normalizeStorageBackendsMap(raw: unknown): Record<string, string> {
  if (!raw || typeof raw !== 'object') return {};
  const obj = raw as AnyRec;
  const src = (obj.backends && typeof obj.backends === 'object' ? obj.backends : obj) as AnyRec;
  const out: Record<string, string> = {};
  for (const [k, v] of Object.entries(src)) {
    if (k === 'r2_require_backing_bucket' || typeof v === 'boolean') continue;
    const label = extractBackendName(v);
    if (label) out[k] = label;
  }
  return out;
}

function normalizeClusterPop(raw: AnyRec): ClusterPopInfo {
  const popId = str(raw, 'pop_id', 'popId');
  return {
    pop_id: popId,
    name: str(raw, 'name') || popId,
    region: str(raw, 'region'),
    coast: str(raw, 'coast') || (str(raw, 'region').includes('west') ? 'west' : 'east'),
    role: str(raw, 'role') || (bool(raw, false, 'is_global_leader', 'isGlobalLeader') ? 'primary_ingress' : 'edge'),
    status: str(raw, 'status') || 'healthy',
    public_url: str(raw, 'public_url', 'publicUrl') || undefined,
    anycast_ips: arr<string>(raw, 'anycast_ips', 'anycastIps').map(String),
    is_global_leader: bool(raw, false, 'is_global_leader', 'isGlobalLeader'),
    global_leader_pop: str(raw, 'global_leader_pop', 'globalLeaderPop') || undefined,
    global_term: num(raw, 1, 'global_term', 'globalTerm'),
    intra_pop_leader: str(raw, 'intra_pop_leader', 'intraPopLeader') || undefined,
    is_local_leader: bool(raw, true, 'is_local_leader', 'isLocalLeader'),
    local_term: num(raw, 1, 'local_term', 'localTerm'),
    lease_expires_at_ms: num(raw, 0, 'lease_expires_at_ms', 'leaseExpiresAtMs') || undefined,
    erlang_nodes: arr<string>(raw, 'erlang_nodes', 'erlangNodes').map(String),
    workerd_healthy: bool(raw, true, 'workerd_healthy', 'workerdHealthy'),
    active_workers: num(raw, 0, 'active_workers', 'activeWorkers', 'worker_count', 'workerCount'),
    replicated_versions: num(raw, 0, 'replicated_versions', 'replicatedVersions'),
    kv_keys: num(raw, 0, 'kv_keys', 'kvKeys'),
    storage_backends: normalizeStorageBackendsMap(raw.storage_backends ?? raw.storageBackends),
    lag_behind_leader_ms: num(raw, 0, 'lag_behind_leader_ms', 'lagBehindLeaderMs', 'rtt_ms', 'rttMs'),
    kv_lag_ms: num(raw, 0, 'kv_lag_ms', 'kvLagMs'),
    version_lag_ms: num(raw, 0, 'version_lag_ms', 'versionLagMs'),
    hlc_drift_ms: num(raw, 0, 'hlc_drift_ms', 'hlcDriftMs'),
    peers: arr<AnyRec>(raw, 'peers').map((p) => ({
      pop_id: str(p, 'pop_id', 'popId'),
      region: str(p, 'region'),
      url: str(p, 'url') || undefined,
      status: str(p, 'status') || 'healthy',
      rtt_ms: num(p, 0, 'rtt_ms', 'rttMs'),
      kv_lag_ms: num(p, 0, 'kv_lag_ms', 'kvLagMs'),
      hlc_drift_ms: num(p, 0, 'hlc_drift_ms', 'hlcDriftMs'),
      version_lag_ms: num(p, 0, 'version_lag_ms', 'versionLagMs'),
      version_parity: bool(p, true, 'version_parity', 'versionParity'),
      missing_versions: num(p, 0, 'missing_versions', 'missingVersions'),
      last_sync_ms: num(p, 0, 'last_sync_ms', 'lastSyncMs') || undefined,
    })),
  };
}

function normalizeBranding(raw: AnyRec): BrandingConfig {
  const src = rec(raw, 'branding') ?? raw;
  return {
    company_name: str(src, 'company_name', 'companyName') || DEFAULT_BRANDING.company_name,
    tagline: str(src, 'tagline') || DEFAULT_BRANDING.tagline,
    logo_url: str(src, 'logo_url', 'logoUrl'),
    logo_dark_url: str(src, 'logo_dark_url', 'logoDarkUrl'),
    favicon_url: str(src, 'favicon_url', 'faviconUrl'),
    primary_domain: str(src, 'primary_domain', 'primaryDomain') || DEFAULT_BRANDING.primary_domain,
    accent_color: str(src, 'accent_color', 'accentColor') || DEFAULT_BRANDING.accent_color,
    support_url: str(src, 'support_url', 'supportUrl'),
  };
}

/* ==================== Unified API (gRPC-Web Primary + REST Fallback) ==================== */

export const api = {
  async getHealth(): Promise<HealthResponse> {
    if (demoMode) return mockApi.getHealth();
    return requestJson<HealthResponse>('/api/v1/health');
  },

  async getRpcStatus(): Promise<RpcStatusResponse> {
    if (demoMode) return mockApi.getRpcStatus();
    return requestJson<RpcStatusResponse>('/api/v1/rpc/status');
  },

  /* ---------- WorkerService (gRPC-Web) ---------- */

  async listWorkers(search = ''): Promise<WorkerSummary[]> {
    if (demoMode) return mockApi.listWorkers(search);
    return grpcWithFallback(
      'WorkerService',
      'ListWorkers',
      { search },
      (res: AnyRec) => arr<AnyRec>(res, 'workers').map(normalizeWorkerSummary),
      async () => {
        const res = await requestJson<{ workers: AnyRec[] }>('/api/v1/workers');
        const all = (res.workers ?? []).map(normalizeWorkerSummary);
        if (!search.trim()) return all;
        const q = search.toLowerCase();
        return all.filter((w) => w.name.toLowerCase().includes(q));
      }
    );
  },

  async getWorker(name: string): Promise<WorkerDetail> {
    if (demoMode) return mockApi.getWorker(name);
    return grpcWithFallback(
      'WorkerService',
      'GetWorker',
      { name },
      (res: AnyRec) => normalizeWorkerDetail(rec(res, 'worker') ?? res),
      async () => {
        const res = await requestJson<{ worker: AnyRec }>(
          `/api/v1/workers/${encodeURIComponent(name)}`
        );
        return normalizeWorkerDetail(res.worker ?? (res as unknown as AnyRec));
      }
    );
  },

  async saveWorker(req: CreateWorkerRequest): Promise<WorkerDetail> {
    if (demoMode) return mockApi.saveWorker(req);
    return grpcWithFallback(
      'WorkerService',
      'DeployWorker',
      {
        name: req.name,
        code: req.code,
        mainModule: req.main_module || 'index.js',
        format: req.format || 'esm',
        modules: req.modules,
        settings: {
          compatibilityDate: req.compatibility_date || '2026-10-01',
          compatibilityFlags: req.compatibility_flags || [],
          placement: req.placement || 'off',
          usageModel: req.usage_model || 'standard',
          subdomainEnabled: true,
        },
        scaling: req.scaling
          ? {
              minIsolates: req.scaling.min_isolates,
              maxIsolates: req.scaling.max_isolates,
              maxRequestsPerIsolate: req.scaling.max_requests_per_isolate,
              scaleUpThresholdPct: req.scaling.scale_up_threshold_pct,
              scaleDownCooldownSeconds: req.scaling.scale_down_cooldown_seconds,
              targetConcurrency: req.scaling.target_concurrency,
            }
          : undefined,
        bindings: req.bindings,
        crons: req.crons,
        message: req.message || 'Deployed from Dashboard',
      },
      (res: AnyRec) => normalizeWorkerDetail(rec(res, 'worker') ?? res),
      async () => {
        const res = await requestJson<{ worker: AnyRec }>('/api/v1/workers', {
          method: 'POST',
          body: JSON.stringify(req),
        });
        return normalizeWorkerDetail(res.worker);
      }
    );
  },

  async deleteWorker(name: string): Promise<void> {
    if (demoMode) return mockApi.deleteWorker(name);
    await grpcWithFallback(
      'WorkerService',
      'DeleteWorker',
      { name },
      () => undefined,
      async () => {
        await requestJson(`/api/v1/workers/${encodeURIComponent(name)}`, { method: 'DELETE' });
      }
    );
  },

  async updateWorkerSettings(name: string, settings: WorkerSettings): Promise<WorkerSummary> {
    if (demoMode) return mockApi.updateWorkerSettings(name, settings);
    return grpcWithFallback(
      'WorkerService',
      'UpdateWorkerSettings',
      {
        name,
        settings: {
          compatibilityDate: settings.compatibility_date,
          compatibilityFlags: settings.compatibility_flags,
          placement: settings.placement,
          usageModel: settings.usage_model,
          logpush: settings.logpush,
          tailEnabled: settings.tail_enabled,
          tailConsumers: settings.tail_consumers,
          subdomainEnabled: settings.subdomain_enabled,
        },
      },
      (res: AnyRec) => normalizeWorkerSummary(rec(res, 'worker') ?? res),
      async () => {
        const res = await requestJson<{ worker: AnyRec }>(
          `/api/v1/workers/${encodeURIComponent(name)}/settings`,
          { method: 'PUT', body: JSON.stringify(settings) }
        );
        return normalizeWorkerSummary(res.worker ?? (res as unknown as AnyRec));
      }
    );
  },

  async updateWorkerScaling(
    name: string,
    scaling: WorkerScalingConfig
  ): Promise<WorkerScalingConfig> {
    if (demoMode) return mockApi.updateWorkerScaling(name, scaling);
    return grpcWithFallback(
      'WorkerService',
      'UpdateWorkerScaling',
      {
        name,
        scaling: {
          minIsolates: scaling.min_isolates,
          maxIsolates: scaling.max_isolates,
          maxRequestsPerIsolate: scaling.max_requests_per_isolate,
          scaleUpThresholdPct: scaling.scale_up_threshold_pct,
          scaleDownCooldownSeconds: scaling.scale_down_cooldown_seconds,
          targetConcurrency: scaling.target_concurrency,
        },
      },
      (res: AnyRec) => {
        const sc = rec(res, 'scaling') ?? res;
        return {
          min_isolates: num(sc, scaling.min_isolates, 'min_isolates', 'minIsolates'),
          max_isolates: num(sc, scaling.max_isolates, 'max_isolates', 'maxIsolates'),
          max_requests_per_isolate: num(
            sc,
            scaling.max_requests_per_isolate,
            'max_requests_per_isolate',
            'maxRequestsPerIsolate'
          ),
          scale_up_threshold_pct: num(
            sc,
            scaling.scale_up_threshold_pct,
            'scale_up_threshold_pct',
            'scaleUpThresholdPct'
          ),
          scale_down_cooldown_seconds: num(
            sc,
            scaling.scale_down_cooldown_seconds,
            'scale_down_cooldown_seconds',
            'scaleDownCooldownSeconds'
          ),
          target_concurrency: num(sc, scaling.target_concurrency, 'target_concurrency', 'targetConcurrency'),
        };
      },
      async () => {
        await requestJson(`/api/v1/workers/${encodeURIComponent(name)}/scaling`, {
          method: 'PUT',
          body: JSON.stringify(scaling),
        });
        return scaling;
      }
    );
  },

  async listDeployments(workerName: string): Promise<WorkerDeployment[]> {
    if (demoMode) return mockApi.listDeployments(workerName);
    return grpcWithFallback(
      'WorkerService',
      'ListDeployments',
      { workerName, limit: 25 },
      (res: AnyRec) => arr<AnyRec>(res, 'deployments').map((d, i) => normalizeDeployment(d, i)),
      async () => {
        const w = await api.getWorker(workerName);
        return w.deployments;
      }
    );
  },

  async rollbackDeployment(workerName: string, versionId: string): Promise<WorkerDetail> {
    if (demoMode) return mockApi.rollbackDeployment(workerName, versionId);
    return grpcWithFallback(
      'WorkerService',
      'RollbackDeployment',
      { workerName, versionId, message: `Rollback to ${versionId}` },
      (res: AnyRec) => normalizeWorkerDetail(rec(res, 'worker') ?? res),
      async () => {
        const res = await requestJson<{ worker: AnyRec }>(
          `/api/v1/workers/${encodeURIComponent(workerName)}/rollback`,
          { method: 'POST', body: JSON.stringify({ version_id: versionId }) }
        );
        return normalizeWorkerDetail(res.worker);
      }
    );
  },

  async getWorkerMetrics(name: string, window: '5m' | '1h' | '24h' = '1h'): Promise<WorkerMetrics> {
    if (demoMode) return mockApi.getWorkerMetrics(name, window);
    return grpcWithFallback(
      'WorkerService',
      'GetWorkerMetrics',
      { name, window },
      (res: AnyRec) => ({
        worker_name: str(res, 'worker_name', 'workerName') || name,
        requests: num(res, 0, 'requests'),
        errors: num(res, 0, 'errors'),
        error_rate_pct: num(res, 0, 'error_rate_pct', 'errorRatePct'),
        p50_ms: num(res, 0, 'p50_ms', 'p50Ms'),
        p95_ms: num(res, 0, 'p95_ms', 'p95Ms'),
        p99_ms: num(res, 0, 'p99_ms', 'p99Ms'),
        active_isolates: num(res, 1, 'active_isolates', 'activeIsolates'),
        desired_isolates: num(res, 1, 'desired_isolates', 'desiredIsolates'),
        in_flight_requests: num(res, 0, 'in_flight_requests', 'inFlightRequests'),
        max_requests_per_isolate: num(res, 50, 'max_requests_per_isolate', 'maxRequestsPerIsolate'),
        utilization_pct: num(res, 0, 'utilization_pct', 'utilizationPct'),
        scale_events: arr<AnyRec>(res, 'scale_events', 'scaleEvents').map(normalizeScaleEvent),
        series: arr<AnyRec>(res, 'series').map((p) => ({
          timestamp: str(p, 'timestamp'),
          requests: num(p, 0, 'requests'),
          errors: num(p, 0, 'errors'),
          p50_ms: num(p, 0, 'p50_ms', 'p50Ms'),
          p95_ms: num(p, 0, 'p95_ms', 'p95Ms'),
          p99_ms: num(p, 0, 'p99_ms', 'p99Ms'),
          active_isolates: num(p, 1, 'active_isolates', 'activeIsolates'),
          in_flight_requests: num(p, 0, 'in_flight_requests', 'inFlightRequests'),
        })),
      }),
      async () => {
        try {
          return await requestJson<WorkerMetrics>(
            `/api/v1/workers/${encodeURIComponent(name)}/metrics?window=${window}`
          );
        } catch {
          return mockApi.getWorkerMetrics(name, window);
        }
      }
    );
  },

  async invokeWorker(name: string, req: InvokeWorkerRequest): Promise<InvokeWorkerResponse> {
    if (demoMode) return mockApi.invokeWorker(name, req);
    return grpcWithFallback(
      'WorkerService',
      'InvokeWorker',
      {
        name,
        method: req.method,
        path: req.path,
        headers: req.headers,
        body: req.body,
        hostOverride: req.host_override || '',
      },
      (res: AnyRec) => ({
        status: num(res, 200, 'status'),
        headers: (rec(res, 'headers') as Record<string, string>) ?? {},
        body: str(res, 'body'),
        duration_ms: num(res, 0, 'duration_ms', 'durationMs'),
      }),
      async () => {
        const headers = { ...req.headers };
        if (req.host_override) headers['X-Workerd-Host-Override'] = req.host_override;
        return requestJson<InvokeWorkerResponse>(
          `/api/v1/workers/${encodeURIComponent(name)}/invoke`,
          { method: 'POST', body: JSON.stringify({ ...req, headers }) }
        );
      }
    );
  },

  async listSecrets(name: string): Promise<string[]> {
    if (demoMode) return mockApi.listSecrets(name);
    return grpcWithFallback(
      'WorkerService',
      'ListWorkerSecrets',
      { workerName: name },
      (res: AnyRec) => arr<string>(res, 'secret_names', 'secretNames'),
      async () => {
        const res = await requestJson<{ secrets: string[] }>(
          `/api/v1/workers/${encodeURIComponent(name)}/secrets`
        );
        return res.secrets ?? [];
      }
    );
  },

  async putSecret(name: string, key: string, value: string): Promise<void> {
    if (demoMode) return mockApi.putSecret(name, key, value);
    await grpcWithFallback(
      'WorkerService',
      'UpsertWorkerSecret',
      { workerName: name, key, value },
      () => undefined,
      async () => {
        await requestJson(
          `/api/v1/workers/${encodeURIComponent(name)}/secrets/${encodeURIComponent(key)}`,
          { method: 'PUT', body: JSON.stringify({ value }) }
        );
      }
    );
  },

  async deleteSecret(name: string, key: string): Promise<void> {
    if (demoMode) return mockApi.deleteSecret(name, key);
    await grpcWithFallback(
      'WorkerService',
      'DeleteWorkerSecret',
      { workerName: name, key },
      () => undefined,
      async () => {
        await requestJson(
          `/api/v1/workers/${encodeURIComponent(name)}/secrets/${encodeURIComponent(key)}`,
          { method: 'DELETE' }
        );
      }
    );
  },

  async getLogs(name: string): Promise<TraceItem[]> {
    if (demoMode) return mockApi.getLogs(name);
    const res = await requestJson<{ events: TraceItem[] }>(
      `/api/v1/workers/${encodeURIComponent(name)}/logs`
    ).catch(() => ({ events: [] }));
    return res.events ?? [];
  },

  subscribeLogs(
    name: string,
    onEvent: (item: TraceItem) => void,
    onStatus?: (status: 'open' | 'error') => void
  ): () => void {
    if (demoMode) {
      onStatus?.('open');
      return mockApi.subscribeLogs(name, onEvent);
    }
    const url = `/api/v1/workers/${encodeURIComponent(name)}/logs/stream`;
    const es = new EventSource(url);
    const handleData = (raw: string) => {
      if (!raw) return;
      try {
        onEvent(JSON.parse(raw) as TraceItem);
      } catch {
        onEvent({
          scriptName: name,
          outcome: 'ok',
          eventTimestamp: Date.now(),
          logs: [{ level: 'log', message: [raw], timestamp: Date.now() }],
        });
      }
    };
    es.onopen = () => onStatus?.('open');
    es.onerror = () => onStatus?.('error');
    es.addEventListener('tail', (ev) => handleData((ev as MessageEvent<string>).data));
    es.onmessage = (ev) => handleData(ev.data);
    return () => es.close();
  },

  /* ---------- TriggerService (gRPC-Web) ---------- */

  async listCustomDomains(workerName: string): Promise<CustomDomain[]> {
    if (demoMode) return mockApi.listCustomDomains(workerName);
    return grpcWithFallback(
      'TriggerService',
      'ListCustomDomains',
      { workerName },
      (res: AnyRec) => arr<AnyRec>(res, 'domains').map((d) => normalizeCustomDomain(d, workerName)),
      async () => {
        try {
          const res = await requestJson<{ domains: AnyRec[] }>(
            `/api/v1/workers/${encodeURIComponent(workerName)}/domains`
          );
          return (res.domains ?? []).map((d) => normalizeCustomDomain(d, workerName));
        } catch {
          return [];
        }
      }
    );
  },

  async addCustomDomain(
    workerName: string,
    input: { hostname: string; zone_name: string; tls_secret_ref?: string; override_existing_dns?: boolean }
  ): Promise<CustomDomain> {
    if (demoMode) return mockApi.addCustomDomain(workerName, input);
    return grpcWithFallback(
      'TriggerService',
      'AddCustomDomain',
      {
        workerName,
        hostname: input.hostname,
        zoneName: input.zone_name,
        tlsSecretRef: input.tls_secret_ref || '',
        overrideExistingDns: Boolean(input.override_existing_dns),
      },
      (res: AnyRec) => normalizeCustomDomain(rec(res, 'domain') ?? res, workerName),
      async () => {
        const res = await requestJson<{ domain: AnyRec }>(
          `/api/v1/workers/${encodeURIComponent(workerName)}/domains`,
          { method: 'POST', body: JSON.stringify(input) }
        );
        return normalizeCustomDomain(res.domain ?? (res as unknown as AnyRec), workerName);
      }
    );
  },

  async deleteCustomDomain(workerName: string, hostname: string): Promise<void> {
    if (demoMode) return mockApi.deleteCustomDomain(workerName, hostname);
    await grpcWithFallback(
      'TriggerService',
      'DeleteCustomDomain',
      { workerName, hostname },
      () => undefined,
      async () => {
        await requestJson(
          `/api/v1/workers/${encodeURIComponent(workerName)}/domains/${encodeURIComponent(hostname)}`,
          { method: 'DELETE' }
        );
      }
    );
  },

  async listCustomRoutes(workerName: string): Promise<CustomRoute[]> {
    if (demoMode) return mockApi.listCustomRoutes(workerName);
    return grpcWithFallback(
      'TriggerService',
      'ListCustomRoutes',
      { workerName },
      (res: AnyRec) => arr<AnyRec>(res, 'routes').map((r) => normalizeCustomRoute(r, workerName)),
      async () => {
        try {
          const res = await requestJson<{ routes: AnyRec[] }>(
            `/api/v1/workers/${encodeURIComponent(workerName)}/routes`
          );
          return (res.routes ?? []).map((r) => normalizeCustomRoute(r, workerName));
        } catch {
          return [];
        }
      }
    );
  },

  async addCustomRoute(
    workerName: string,
    input: { pattern: string; zone_name: string; priority: number }
  ): Promise<CustomRoute> {
    if (demoMode) return mockApi.addCustomRoute(workerName, input);
    return grpcWithFallback(
      'TriggerService',
      'AddCustomRoute',
      {
        workerName,
        pattern: input.pattern,
        zoneName: input.zone_name,
        priority: input.priority,
      },
      (res: AnyRec) => normalizeCustomRoute(rec(res, 'route') ?? res, workerName),
      async () => {
        const res = await requestJson<{ route: AnyRec }>(
          `/api/v1/workers/${encodeURIComponent(workerName)}/routes`,
          { method: 'POST', body: JSON.stringify(input) }
        );
        return normalizeCustomRoute(res.route ?? (res as unknown as AnyRec), workerName);
      }
    );
  },

  async deleteCustomRoute(workerName: string, id: string, pattern: string): Promise<void> {
    if (demoMode) return mockApi.deleteCustomRoute(workerName, id, pattern);
    await grpcWithFallback(
      'TriggerService',
      'DeleteCustomRoute',
      { workerName, id, pattern },
      () => undefined,
      async () => {
        await requestJson(
          `/api/v1/workers/${encodeURIComponent(workerName)}/routes/${encodeURIComponent(id)}`,
          { method: 'DELETE' }
        );
      }
    );
  },

  async updateCronTriggers(workerName: string, crons: string[]): Promise<CronTrigger[]> {
    if (demoMode) return mockApi.updateCronTriggers(workerName, crons);
    return grpcWithFallback(
      'TriggerService',
      'UpdateCronTriggers',
      { workerName, crons },
      (res: AnyRec) =>
        arr<AnyRec>(res, 'triggers').map((t) => ({
          worker_name: str(t, 'worker_name', 'workerName') || workerName,
          cron: str(t, 'cron'),
          next_run_at: str(t, 'next_run_at', 'nextRunAt') || undefined,
          last_run_at: str(t, 'last_run_at', 'lastRunAt') || undefined,
          last_status: str(t, 'last_status', 'lastStatus') || undefined,
        })),
      async () => {
        const w = await api.getWorker(workerName);
        await api.saveWorker({
          name: w.name,
          code: w.modules[0]?.content ?? '',
          modules: w.modules,
          bindings: w.bindings,
          crons,
        });
        return crons.map((c) => ({ worker_name: workerName, cron: c }));
      }
    );
  },

  async triggerCronNow(
    workerName: string,
    cron: string
  ): Promise<{ triggered: boolean; status_code: number; duration_ms: number; response_body: string }> {
    if (demoMode) return mockApi.triggerCronNow(workerName, cron);
    return grpcWithFallback(
      'TriggerService',
      'TriggerCronNow',
      { workerName, cron },
      (res: AnyRec) => ({
        triggered: bool(res, true, 'triggered'),
        status_code: num(res, 200, 'status_code', 'statusCode'),
        duration_ms: num(res, 12, 'duration_ms', 'durationMs'),
        response_body: str(res, 'response_body', 'responseBody'),
      }),
      async () => {
        const r = await api.invokeWorker(workerName, {
          method: 'POST',
          path: '/__scheduled',
          headers: { 'X-Workerd-Cron': cron },
          body: JSON.stringify({ cron }),
        });
        return {
          triggered: r.status < 500,
          status_code: r.status,
          duration_ms: r.duration_ms,
          response_body: r.body,
        };
      }
    );
  },

  /* ---------- BindingService (gRPC-Web) ---------- */

  async listBindingCatalog(): Promise<BindingCatalogEntry[]> {
    if (demoMode) return mockApi.listBindingCatalog();
    return grpcWithFallback(
      'BindingService',
      'ListBindingCatalog',
      {},
      (res: AnyRec) => {
        const rows = arr<AnyRec>(res, 'bindings').map(normalizeBindingCatalogEntry);
        if (rows.length === 0) return OFFICIAL_BINDINGS_CATALOG;
        const byKey = new Map(rows.map((r) => [r.key, r]));
        return OFFICIAL_BINDINGS_CATALOG.map((base) => byKey.get(base.key) ?? base);
      },
      async () => {
        try {
          const res = await requestJson<{ bindings: AnyRec[] }>('/api/v1/bindings/catalog');
          const rows = (res.bindings ?? []).map(normalizeBindingCatalogEntry);
          if (rows.length === 0) return OFFICIAL_BINDINGS_CATALOG;
          const byKey = new Map(rows.map((r) => [r.key, r]));
          return OFFICIAL_BINDINGS_CATALOG.map((base) => byKey.get(base.key) ?? base);
        } catch {
          return OFFICIAL_BINDINGS_CATALOG;
        }
      }
    );
  },

  async updateWorkerBindings(
    workerName: string,
    bindings: WorkerBinding[]
  ): Promise<WorkerBinding[]> {
    if (demoMode) return mockApi.updateWorkerBindings(workerName, bindings);
    return grpcWithFallback(
      'BindingService',
      'UpdateWorkerBindings',
      {
        workerName,
        bindings: bindings.map((b) => ({
          name: b.name,
          type: b.type,
          text: b.text,
          jsonValue: b.json,
          dataB64: b.data,
          namespaceId: b.namespace_id,
          service: b.service,
          entrypoint: b.entrypoint,
          bucketName: b.bucket_name,
          databaseId: b.database_id,
          databaseName: b.database_name,
          className: b.class_name,
          scriptName: b.script_name,
          queueName: b.queue_name,
          dataset: b.dataset,
          id: b.id,
          directory: b.directory,
          configJson: b.config ? JSON.stringify(b.config) : undefined,
        })),
      },
      (res: AnyRec) => arr<AnyRec>(res, 'bindings').map(normalizeBinding),
      async () => {
        const w = await api.getWorker(workerName);
        const saved = await api.saveWorker({
          name: w.name,
          code: w.modules[0]?.content ?? '',
          modules: w.modules,
          bindings,
          crons: w.crons,
        });
        return saved.bindings;
      }
    );
  },

  async listCustomBindings(): Promise<CustomBinding[]> {
    if (demoMode) return mockApi.listBindings();
    return grpcWithFallback(
      'BindingService',
      'ListCustomBindings',
      {},
      (res: AnyRec) =>
        arr<AnyRec>(res, 'bindings').map((b) => ({
          name: str(b, 'name'),
          namespace: str(b, 'namespace') || 'default',
          binding_type: str(b, 'binding_type', 'bindingType'),
          description: str(b, 'description'),
          provider_kind: str(b, 'provider_kind', 'providerKind') || 'echo',
          endpoint: str(b, 'endpoint') || undefined,
          timeout_ms: num(b, 5000, 'timeout_ms', 'timeoutMs'),
          methods: arr<string>(b, 'methods'),
          client_shim: str(b, 'client_shim', 'clientShim') || undefined,
          registered: bool(b, true, 'registered'),
          builtin: bool(b, false, 'builtin'),
        })),
      async () => {
        const res = await requestJson<{ bindings: CustomBinding[] }>('/api/v1/bindings');
        return res.bindings ?? [];
      }
    );
  },

  async saveCustomBinding(req: CreateBindingRequest, isEdit = false): Promise<CustomBinding> {
    if (demoMode) return mockApi.saveBinding(req);
    return grpcWithFallback(
      'BindingService',
      'UpsertCustomBinding',
      {
        binding: {
          name: req.name,
          bindingType: req.binding_type,
          description: req.description,
          providerKind: req.provider_kind,
          endpoint: req.endpoint || '',
          headers: req.headers || {},
          timeoutMs: req.timeout_ms || 5000,
          defaultConfigJson: req.default_config ? JSON.stringify(req.default_config) : '',
          methods: req.methods || [],
          clientShim: req.client_shim || '',
        },
      },
      (res: AnyRec) => {
        const b = rec(res, 'binding') ?? res;
        return {
          name: str(b, 'name') || req.name,
          namespace: str(b, 'namespace') || 'default',
          binding_type: str(b, 'binding_type', 'bindingType') || req.binding_type,
          description: str(b, 'description') || req.description,
          provider_kind: str(b, 'provider_kind', 'providerKind') || req.provider_kind,
          endpoint: str(b, 'endpoint') || req.endpoint,
          timeout_ms: num(b, req.timeout_ms ?? 5000, 'timeout_ms', 'timeoutMs'),
          methods: arr<string>(b, 'methods').length ? arr<string>(b, 'methods') : req.methods ?? [],
          registered: bool(b, true, 'registered'),
          builtin: bool(b, false, 'builtin'),
        };
      },
      async () => {
        const path = isEdit ? `/api/v1/bindings/${encodeURIComponent(req.name)}` : '/api/v1/bindings';
        const res = await requestJson<{ binding: CustomBinding }>(path, {
          method: isEdit ? 'PUT' : 'POST',
          body: JSON.stringify(req),
        });
        return res.binding;
      }
    );
  },

  async deleteCustomBinding(name: string): Promise<void> {
    if (demoMode) return mockApi.deleteBinding(name);
    await grpcWithFallback(
      'BindingService',
      'DeleteCustomBinding',
      { name },
      () => undefined,
      async () => {
        await requestJson(`/api/v1/bindings/${encodeURIComponent(name)}`, { method: 'DELETE' });
      }
    );
  },

  async testCustomBinding(
    bindingType: string,
    req: BindingTestRequest
  ): Promise<BindingTestResponse> {
    if (demoMode) return mockApi.testBinding(bindingType, req);
    return grpcWithFallback(
      'BindingService',
      'TestCustomBinding',
      {
        bindingType,
        method: req.method,
        argsJson: JSON.stringify(req.args ?? []),
        configJson: JSON.stringify(req.config ?? {}),
      },
      (res: AnyRec) => {
        let parsedResult: unknown = undefined;
        const rj = str(res, 'result_json', 'resultJson');
        if (rj) {
          try {
            parsedResult = JSON.parse(rj);
          } catch {
            parsedResult = rj;
          }
        }
        return {
          ok: bool(res, true, 'ok'),
          result: parsedResult,
          error: str(res, 'error_message', 'errorMessage')
            ? {
                code: str(res, 'error_code', 'errorCode'),
                message: str(res, 'error_message', 'errorMessage'),
              }
            : undefined,
          duration_ms: num(res, 0, 'duration_ms', 'durationMs'),
        };
      },
      async () =>
        requestJson<BindingTestResponse>(
          `/api/v1/bindings/${encodeURIComponent(bindingType)}/test`,
          { method: 'POST', body: JSON.stringify(req) }
        )
    );
  },

  /* ---------- ResourceService (gRPC-Web) ---------- */

  async getStorageBackends(): Promise<StorageBackendsResponse> {
    if (demoMode) return mockApi.getStorageBackends();
    const raw = await requestJson<AnyRec>('/api/v1/storage/backends').catch(() => ({} as AnyRec));
    const src = (rec(raw, 'backends', 'storage_backends') ?? raw) as AnyRec;
    const pick = (k: string, fallback: string) => extractBackendName(src[k]) || fallback;
    return {
      kv: pick('kv', 'ets'),
      r2: pick('r2', 's3'),
      r2_require_backing_bucket: bool(raw, false, 'r2_require_backing_bucket'),
      d1: pick('d1', 'sqlite'),
      do: pick('do', pick('durable_objects', 'ets')),
      queues: pick('queues', pick('queue', 'ets')),
    };
  },

  async listKvNamespaces(): Promise<KvNamespaceInfo[]> {
    if (demoMode) return mockApi.listKvNamespaces();
    return grpcWithFallback(
      'ResourceService',
      'ListKVNamespaces',
      {},
      (res: AnyRec) =>
        arr<AnyRec>(res, 'namespaces').map((n) => ({
          id: str(n, 'id'),
          title: str(n, 'title') || str(n, 'id'),
          key_count: num(n, 0, 'key_count', 'keyCount'),
        })),
      async () => {
        const res = await requestJson<{ namespaces?: KvNamespaceInfo[] }>('/api/v1/resources/kv');
        return res.namespaces ?? [];
      }
    );
  },

  async listKvKeys(nsId: string): Promise<KvKeyEntry[]> {
    if (demoMode) return mockApi.listKvKeys(nsId);
    return grpcWithFallback(
      'ResourceService',
      'ListKVKeys',
      { namespaceId: nsId, limit: 200 },
      (res: AnyRec) =>
        arr<AnyRec>(res, 'keys').map((k) => ({
          name: str(k, 'name'),
          expiration: num(k, 0, 'expiration') || undefined,
        })),
      async () => {
        const res = await requestJson<{ keys?: KvKeyEntry[] }>(
          `/api/v1/resources/kv/${encodeURIComponent(nsId)}/keys`
        );
        return res.keys ?? [];
      }
    );
  },

  async getKvValue(nsId: string, key: string): Promise<KvKeyEntry> {
    if (demoMode) return mockApi.getKvValue(nsId, key);
    return grpcWithFallback(
      'ResourceService',
      'GetKVValue',
      { namespaceId: nsId, key },
      (res: AnyRec) => ({
        name: key,
        value: str(res, 'value'),
        expiration: num(res, 0, 'expiration') || undefined,
      }),
      async () =>
        requestJson<KvKeyEntry>(
          `/api/v1/resources/kv/${encodeURIComponent(nsId)}/values/${encodeURIComponent(key)}`
        )
    );
  },

  async putKvValue(nsId: string, key: string, value: string, ttlSec?: number): Promise<void> {
    if (demoMode) return mockApi.putKvValue(nsId, key, value, ttlSec);
    await grpcWithFallback(
      'ResourceService',
      'PutKVValue',
      { namespaceId: nsId, key, value, expirationTtl: ttlSec ?? 0 },
      () => undefined,
      async () => {
        await requestJson(
          `/api/v1/resources/kv/${encodeURIComponent(nsId)}/values/${encodeURIComponent(key)}`,
          { method: 'PUT', body: JSON.stringify({ value, expiration_ttl: ttlSec }) }
        );
      }
    );
  },

  async deleteKvValue(nsId: string, key: string): Promise<void> {
    if (demoMode) return mockApi.deleteKvValue(nsId, key);
    await grpcWithFallback(
      'ResourceService',
      'DeleteKVValue',
      { namespaceId: nsId, key },
      () => undefined,
      async () => {
        await requestJson(
          `/api/v1/resources/kv/${encodeURIComponent(nsId)}/values/${encodeURIComponent(key)}`,
          { method: 'DELETE' }
        );
      }
    );
  },

  async listR2Buckets(): Promise<R2BucketInfo[]> {
    if (demoMode) return mockApi.listR2Buckets();
    return grpcWithFallback(
      'ResourceService',
      'ListR2Buckets',
      {},
      (res: AnyRec) =>
        arr<AnyRec>(res, 'buckets').map((b) => ({
          name: str(b, 'name'),
          object_count: num(b, 0, 'object_count', 'objectCount'),
          creation_date: str(b, 'created_at', 'createdAt', 'creation_date') || undefined,
          backing: str(b, 'provider')
            ? {
                configured: true,
                provider: str(b, 'provider'),
                backing_bucket: str(b, 'backing_bucket', 'backingBucket'),
                endpoint: str(b, 'endpoint'),
                region: str(b, 'region'),
              }
            : null,
        })),
      async () => {
        const res = await requestJson<{ buckets?: R2BucketInfo[] }>('/api/v1/resources/r2');
        return res.buckets ?? [];
      }
    );
  },

  async configureR2Backing(bucket: string, cfg: R2BackingConfig): Promise<R2BackingConfig> {
    if (demoMode) return mockApi.configureR2Backing(bucket, cfg);
    return grpcWithFallback(
      'ResourceService',
      'ConfigureR2Backing',
      {
        backing: {
          bucket,
          provider: cfg.provider,
          endpoint: cfg.endpoint || '',
          region: cfg.region || 'us-east-1',
          backingBucket: cfg.backing_bucket || '',
          prefix: cfg.prefix || '',
          accessKeyId: cfg.access_key_id || '',
          secretAccessKey: cfg.secret_access_key || '',
          path: cfg.path || '',
        },
      },
      () => ({ ...cfg, configured: true }),
      async () => {
        await requestJson(`/api/v1/resources/r2/${encodeURIComponent(bucket)}/backing`, {
          method: 'POST',
          body: JSON.stringify(cfg),
        });
        return { ...cfg, configured: true };
      }
    );
  },

  async listR2Objects(bucket: string): Promise<R2ObjectEntry[]> {
    if (demoMode) return mockApi.listR2Objects(bucket);
    return grpcWithFallback(
      'ResourceService',
      'ListR2Objects',
      { bucket, limit: 200 },
      (res: AnyRec) =>
        arr<AnyRec>(res, 'objects').map((o) => ({
          key: str(o, 'key'),
          size: num(o, 0, 'size'),
          etag: str(o, 'etag') || undefined,
          content_type: str(o, 'content_type', 'contentType') || undefined,
          uploaded: str(o, 'uploaded_at', 'uploadedAt', 'uploaded') || undefined,
        })),
      async () => {
        const res = await requestJson<{ objects?: R2ObjectEntry[] }>(
          `/api/v1/resources/r2/${encodeURIComponent(bucket)}/objects`
        );
        return res.objects ?? [];
      }
    );
  },

  async putR2Object(bucket: string, key: string, body: string, contentType = 'text/plain'): Promise<void> {
    if (demoMode) return mockApi.putR2Object(bucket, key, body, contentType);
    await grpcWithFallback(
      'ResourceService',
      'PutR2Object',
      { bucket, key, bodyText: body, contentType },
      () => undefined,
      async () => {
        await requestJson(
          `/api/v1/resources/r2/${encodeURIComponent(bucket)}/objects/${encodeURIComponent(key)}`,
          { method: 'PUT', body: JSON.stringify({ body, content_type: contentType }) }
        );
      }
    );
  },

  async deleteR2Object(bucket: string, key: string): Promise<void> {
    if (demoMode) return mockApi.deleteR2Object(bucket, key);
    await grpcWithFallback(
      'ResourceService',
      'DeleteR2Object',
      { bucket, key },
      () => undefined,
      async () => {
        await requestJson(
          `/api/v1/resources/r2/${encodeURIComponent(bucket)}/objects/${encodeURIComponent(key)}`,
          { method: 'DELETE' }
        );
      }
    );
  },

  async listD1Databases(): Promise<D1DatabaseInfo[]> {
    if (demoMode) return mockApi.listD1Databases();
    return grpcWithFallback(
      'ResourceService',
      'ListD1Databases',
      {},
      (res: AnyRec) =>
        arr<AnyRec>(res, 'databases').map((d) => ({
          uuid: str(d, 'uuid'),
          name: str(d, 'name'),
          backend: str(d, 'backend') || 'sqlite',
        })),
      async () => {
        const res = await requestJson<{ databases?: D1DatabaseInfo[] }>('/api/v1/resources/d1');
        return res.databases ?? [];
      }
    );
  },

  async queryD1(dbId: string, sql: string): Promise<D1QueryResult> {
    if (demoMode) return mockApi.queryD1(dbId, sql);
    return grpcWithFallback(
      'ResourceService',
      'QueryD1',
      { databaseId: dbId, sql, paramsJson: '[]' },
      (res: AnyRec) => {
        let results: Record<string, unknown>[] = [];
        try {
          const rj = str(res, 'results_json', 'resultsJson');
          if (rj) results = JSON.parse(rj) as Record<string, unknown>[];
        } catch {
          results = [];
        }
        let meta: D1QueryResult['meta'];
        try {
          const mj = str(res, 'meta_json', 'metaJson');
          if (mj) meta = JSON.parse(mj) as D1QueryResult['meta'];
        } catch {
          meta = undefined;
        }
        return {
          success: bool(res, true, 'success'),
          results,
          meta,
          error: str(res, 'error') || undefined,
        };
      },
      async () =>
        requestJson<D1QueryResult>(`/api/v1/resources/d1/${encodeURIComponent(dbId)}/query`, {
          method: 'POST',
          body: JSON.stringify({ sql, params: [] }),
        })
    );
  },

  async listDoNamespaces(): Promise<DurableObjectNamespaceInfo[]> {
    if (demoMode) return mockApi.listDoNamespaces();
    return grpcWithFallback(
      'ResourceService',
      'ListDurableObjectNamespaces',
      {},
      (res: AnyRec) =>
        arr<AnyRec>(res, 'namespaces').map((n) => ({
          id: str(n, 'id') || str(n, 'name'),
          name: str(n, 'name'),
          class_name: str(n, 'class_name', 'className'),
          script_name: str(n, 'script', 'script_name', 'scriptName'),
          active_objects: num(n, 0, 'instance_count', 'instanceCount', 'active_objects'),
        })),
      async () => {
        const res = await requestJson<{ namespaces?: DurableObjectNamespaceInfo[] }>(
          '/api/v1/resources/do'
        );
        return res.namespaces ?? [];
      }
    );
  },

  async listQueues(): Promise<QueueInfo[]> {
    if (demoMode) return mockApi.listQueues();
    return grpcWithFallback(
      'ResourceService',
      'ListQueues',
      {},
      (res: AnyRec) =>
        arr<AnyRec>(res, 'queues').map((q) => ({
          name: str(q, 'name'),
          depth: num(q, 0, 'pending_messages', 'pendingMessages', 'depth'),
          delivered: num(q, 0, 'delivered_messages', 'deliveredMessages', 'delivered'),
          dead_letter: num(q, 0, 'dead_letter_messages', 'deadLetterMessages', 'dead_letter'),
          consumers: arr<string>(q, 'consumers'),
        })),
      async () => {
        const res = await requestJson<{ queues?: QueueInfo[] }>('/api/v1/resources/queues');
        return res.queues ?? [];
      }
    );
  },

  async enqueueMessage(queueName: string, body: unknown): Promise<void> {
    if (demoMode) return mockApi.enqueueMessage(queueName, body);
    await grpcWithFallback(
      'ResourceService',
      'SendQueueMessage',
      { queue: queueName, bodyJson: JSON.stringify(body), delaySeconds: 0 },
      () => undefined,
      async () => {
        await requestJson(`/api/v1/resources/queues/${encodeURIComponent(queueName)}/messages`, {
          method: 'POST',
          body: JSON.stringify({ body }),
        });
      }
    );
  },

  async listAnalyticsDatasets(): Promise<string[]> {
    if (demoMode) return mockApi.listAnalyticsDatasets();
    return grpcWithFallback(
      'ResourceService',
      'ListAnalyticsDatasets',
      {},
      (res: AnyRec) => arr<AnyRec>(res, 'datasets').map((d) => str(d, 'name')),
      async () => {
        const res = await requestJson<{ datasets?: string[] }>('/api/v1/resources/analytics').catch(
          () => ({ datasets: ['edge_requests'] })
        );
        return res.datasets ?? ['edge_requests'];
      }
    );
  },

  async queryAnalytics(dataset: string): Promise<AnalyticsDataPoint[]> {
    if (demoMode) return mockApi.queryAnalytics(dataset);
    return grpcWithFallback(
      'ResourceService',
      'QueryAnalytics',
      { dataset, limit: 100 },
      (res: AnyRec) => {
        const pj = str(res, 'points_json', 'pointsJson');
        if (!pj) return [];
        try {
          return JSON.parse(pj) as AnalyticsDataPoint[];
        } catch {
          return [];
        }
      },
      async () => {
        const res = await requestJson<{ datapoints?: AnalyticsDataPoint[]; events?: AnalyticsDataPoint[] }>(
          `/api/v1/resources/analytics/${encodeURIComponent(dataset)}`
        );
        return res.datapoints ?? res.events ?? [];
      }
    );
  },

  async listVectorizeIndexes(): Promise<VectorizeIndexInfo[]> {
    if (demoMode) return mockApi.listVectorizeIndexes();
    return grpcWithFallback(
      'ResourceService',
      'ListVectorizeIndexes',
      {},
      (res: AnyRec) =>
        arr<AnyRec>(res, 'indexes').map((i) => ({
          name: str(i, 'name'),
          dimensions: num(i, 384, 'dimensions'),
          metric: str(i, 'metric') || 'cosine',
          vector_count: num(i, 0, 'vector_count', 'vectorCount'),
        })),
      async () => mockApi.listVectorizeIndexes()
    );
  },

  async listWorkflows(): Promise<WorkflowSummaryInfo[]> {
    if (demoMode) return mockApi.listWorkflows();
    return grpcWithFallback(
      'ResourceService',
      'ListWorkflows',
      {},
      (res: AnyRec) =>
        arr<AnyRec>(res, 'workflows').map((w) => ({
          name: str(w, 'name'),
          class_name: str(w, 'class_name', 'className'),
          script_name: str(w, 'script_name', 'scriptName'),
          instance_count: num(w, 0, 'instance_count', 'instanceCount'),
        })),
      async () => mockApi.listWorkflows()
    );
  },

  async listSecretsStore(): Promise<SecretsStoreSecretInfo[]> {
    if (demoMode) return mockApi.listSecretsStore();
    return grpcWithFallback(
      'ResourceService',
      'ListSecretsStoreSecrets',
      { storeId: 'default' },
      (res: AnyRec) =>
        arr<AnyRec>(res, 'secrets').map((s) => ({
          store_id: str(s, 'store_id', 'storeId') || 'default',
          name: str(s, 'name'),
          updated_at: str(s, 'updated_at', 'updatedAt') || new Date().toISOString(),
        })),
      async () => mockApi.listSecretsStore()
    );
  },

  async invokeNativeBinding(
    bindingKey: string,
    op: string,
    payload: Record<string, unknown>
  ): Promise<{ ok: boolean; result: unknown; error?: string; duration_ms: number }> {
    if (demoMode) return mockApi.invokeNativeBinding(bindingKey, op, payload);
    try {
      const res = await grpcUnary<AnyRec, AnyRec>('ResourceService', 'InvokeNativeBinding', {
        bindingKey,
        op,
        payloadJson: JSON.stringify(payload),
      });
      let parsed: unknown = null;
      const rj = str(res, 'result_json', 'resultJson');
      if (rj) {
        try {
          parsed = JSON.parse(rj);
        } catch {
          parsed = rj;
        }
      }
      return {
        ok: bool(res, true, 'ok'),
        result: parsed,
        error: str(res, 'error_message', 'errorMessage') || undefined,
        duration_ms: num(res, 0, 'duration_ms', 'durationMs'),
      };
    } catch (err) {
      if (err instanceof GrpcWebError && err.isUnavailableOrUnimplemented) {
        return mockApi.invokeNativeBinding(bindingKey, op, payload);
      }
      throw err;
    }
  },

  /* ---------- ClusterService (gRPC-Web) ---------- */

  async getClusters(): Promise<ClustersResponse> {
    if (demoMode) return mockApi.getClusters();
    try {
      const res = await requestJson<ClustersResponse>('/api/v1/clusters');
      if (res && Array.isArray(res.clusters) && res.clusters.length > 0) {
        return {
          ...res,
          clusters: res.clusters.map((c) => normalizeClusterPop(c as unknown as AnyRec)),
          lag_matrix: Array.isArray(res.lag_matrix) ? res.lag_matrix : [],
        };
      }
    } catch {
      // Try gRPC-Web ClusterService
    }
    return grpcWithFallback(
      'ClusterService',
      'GetClusters',
      {},
      (res: AnyRec) => {
        const clusters = arr<AnyRec>(res, 'clusters').map(normalizeClusterPop);
        const leader = str(res, 'global_leader_pop', 'globalLeaderPop') || clusters[0]?.pop_id || 'pop-us-east';
        return {
          primary_ingress_pop: leader,
          single_domain: 'edge.workerd.local',
          anycast: {
            enabled: true,
            vips: ['198.51.100.10', '203.0.113.10'],
            single_domain: 'edge.workerd.local',
            primary_ingress_pop: leader,
            healthy_pops: clusters.filter((c) => c.status === 'healthy').length,
            total_pops: clusters.length,
          },
          clusters,
          lag_matrix: [],
        };
      },
      () => mockApi.getClusters()
    );
  },

  async getClusterDetail(popId: string): Promise<ClusterDetailResponse> {
    if (demoMode) return mockApi.getClusterDetail(popId);
    try {
      const res = await requestJson<AnyRec>(`/api/v1/clusters/${encodeURIComponent(popId)}`);
      if (res && rec(res, 'cluster')) {
        const cluster = normalizeClusterPop(rec(res, 'cluster')!);
        const lagFrom = arr<RegionLagEntry>(res, 'lag_from_pop', 'outbound_lag');
        const lagTo = arr<RegionLagEntry>(res, 'lag_to_pop', 'inbound_lag');
        return {
          cluster,
          anycast: rec(res, 'anycast') as unknown as ClustersResponse['anycast'],
          lag_from_pop: lagFrom,
          lag_to_pop: lagTo,
          versions: arr<ReplicatedWorkerVersion>(res, 'versions'),
        };
      }
    } catch {
      // Fallback below
    }
    const all = await api.getClusters();
    const found = all.clusters.find((c) => c.pop_id === popId);
    if (!found) throw new Error(`Cluster POP "${popId}" not found`);
    return {
      cluster: found,
      anycast: all.anycast,
      lag_from_pop: all.lag_matrix.filter((e) => e.from_pop === popId),
      lag_to_pop: all.lag_matrix.filter((e) => e.to_pop === popId),
      versions: await api.getPopVersions().catch(() => []),
    };
  },

  async getPopStatus(): Promise<PopStatusResponse> {
    if (demoMode) return mockApi.getPopStatus();
    return requestJson<PopStatusResponse>('/api/v1/pop/status');
  },

  async getPopVersions(): Promise<ReplicatedWorkerVersion[]> {
    if (demoMode) return mockApi.getPopVersions();
    const res = await requestJson<{ versions?: ReplicatedWorkerVersion[] }>('/api/v1/pop/versions');
    return res.versions ?? [];
  },

  async triggerPopSync(targetPopId = ''): Promise<{ ok: boolean; entries_applied?: number }> {
    if (demoMode) return mockApi.triggerPopSync();
    return grpcWithFallback(
      'ClusterService',
      'TriggerSync',
      { targetPopId },
      (res: AnyRec) => ({
        ok: bool(res, true, 'ok'),
        entries_applied: num(res, 0, 'kv_entries_synced', 'kvEntriesSynced'),
      }),
      async () => requestJson('/api/v1/pop/sync', { method: 'POST' })
    );
  },

  async triggerPopFailover(targetPopId = ''): Promise<void> {
    if (demoMode) {
      await mockApi.triggerPopFailover();
      return;
    }
    await grpcWithFallback(
      'ClusterService',
      'TriggerFailover',
      { targetPopId },
      () => undefined,
      async () => {
        await requestJson('/api/v1/pop/failover', { method: 'POST' });
      }
    );
  },

  /* ---------- PlatformService (gRPC-Web) ---------- */

  async getBranding(): Promise<BrandingConfig> {
    if (demoMode) return mockApi.getBranding();
    return grpcWithFallback(
      'PlatformService',
      'GetBranding',
      {},
      (res: AnyRec) => normalizeBranding(res),
      async () => {
        try {
          const raw = await requestJson<AnyRec>('/api/v1/branding');
          return normalizeBranding(raw);
        } catch {
          return { ...DEFAULT_BRANDING };
        }
      }
    );
  },

  async updateBranding(cfg: BrandingConfig): Promise<BrandingConfig> {
    if (demoMode) return mockApi.updateBranding(cfg);
    return grpcWithFallback(
      'PlatformService',
      'UpdateBranding',
      {
        branding: {
          companyName: cfg.company_name,
          tagline: cfg.tagline,
          logoUrl: cfg.logo_url,
          logoDarkUrl: cfg.logo_dark_url,
          faviconUrl: cfg.favicon_url,
          primaryDomain: cfg.primary_domain,
          accentColor: cfg.accent_color,
          supportUrl: cfg.support_url,
        },
      },
      (res: AnyRec) => normalizeBranding(res),
      async () => {
        const raw = await requestJson<AnyRec>('/api/v1/branding', {
          method: 'PUT',
          body: JSON.stringify(cfg),
        });
        return normalizeBranding(raw);
      }
    );
  },

  async getAuthProviders(): Promise<AuthProvidersResponse> {
    if (demoMode) return mockApi.getAuthProviders();
    return grpcWithFallback(
      'PlatformService',
      'GetAuthProviders',
      {},
      (res: AnyRec) => {
        const oidc = rec(res, 'oidc');
        const saml = rec(res, 'saml');
        return {
          auth_enabled: bool(res, false, 'auth_enabled', 'authEnabled'),
          auth_mode: str(res, 'auth_mode', 'authMode') || 'optional',
          local: bool(res, true, 'local'),
          oidc: {
            enabled: bool(oidc, false, 'enabled'),
            name: str(oidc, 'name') || 'Okta OIDC',
            login_url: str(oidc, 'login_url', 'loginUrl') || '/auth/oidc/login',
          },
          saml: {
            enabled: bool(saml, false, 'enabled'),
            name: str(saml, 'name') || 'SAML 2.0 SSO',
            login_url: str(saml, 'login_url', 'loginUrl') || '/auth/saml/login',
            metadata_url: str(saml, 'metadata_url', 'metadataUrl') || '/auth/saml/metadata',
          },
        };
      },
      async () => requestJson<AuthProvidersResponse>('/api/v1/auth/providers')
    );
  },

  async getAuthMe(): Promise<AuthMeResponse> {
    if (demoMode) return mockApi.getAuthMe();
    return grpcWithFallback(
      'PlatformService',
      'GetCurrentUser',
      {},
      (res: AnyRec) => {
        const u = rec(res, 'user');
        return {
          authenticated: bool(res, false, 'authenticated'),
          auth_enabled: bool(res, false, 'auth_enabled', 'authEnabled'),
          user: u
            ? {
                id: str(u, 'id'),
                username: str(u, 'username'),
                email: str(u, 'email'),
                display_name: str(u, 'display_name', 'displayName') || str(u, 'username'),
                role: str(u, 'role') || 'developer',
                provider: str(u, 'provider') || 'local',
                groups: arr<string>(u, 'groups'),
                created_at: str(u, 'created_at', 'createdAt') || undefined,
              }
            : null,
        };
      },
      async () => requestJson<AuthMeResponse>('/api/v1/auth/me')
    );
  },

  async login(username: string, password: string): Promise<AuthUser> {
    if (demoMode) return mockApi.login(username, password);
    return grpcWithFallback(
      'PlatformService',
      'Login',
      { username, password },
      (res: AnyRec) => {
        const u = rec(res, 'user') ?? res;
        return {
          id: str(u, 'id'),
          username: str(u, 'username'),
          email: str(u, 'email'),
          display_name: str(u, 'display_name', 'displayName') || username,
          role: str(u, 'role') || 'admin',
          provider: str(u, 'provider') || 'local',
        };
      },
      async () => {
        const res = await requestJson<{ user: AuthUser }>('/api/v1/auth/login', {
          method: 'POST',
          body: JSON.stringify({ username, password }),
        });
        return res.user;
      }
    );
  },

  async logout(): Promise<void> {
    if (demoMode) return mockApi.logout();
    await grpcWithFallback(
      'PlatformService',
      'Logout',
      {},
      () => undefined,
      async () => {
        await requestJson('/api/v1/auth/logout', { method: 'POST' });
      }
    );
  },

  async listUsers(): Promise<AuthUser[]> {
    if (demoMode) return mockApi.listUsers();
    return grpcWithFallback(
      'PlatformService',
      'ListUsers',
      {},
      (res: AnyRec) =>
        arr<AnyRec>(res, 'users').map((u) => ({
          id: str(u, 'id'),
          username: str(u, 'username'),
          email: str(u, 'email'),
          display_name: str(u, 'display_name', 'displayName') || str(u, 'username'),
          role: str(u, 'role') || 'developer',
          provider: str(u, 'provider') || 'local',
          created_at: str(u, 'created_at', 'createdAt') || undefined,
        })),
      async () => {
        const res = await requestJson<{ users: AuthUser[] }>('/api/v1/auth/users');
        return res.users ?? [];
      }
    );
  },

  async createUser(req: {
    username: string;
    email: string;
    display_name: string;
    password: string;
    role: UserRole;
  }): Promise<AuthUser> {
    if (demoMode) return mockApi.createUser(req);
    return grpcWithFallback(
      'PlatformService',
      'CreateUser',
      {
        username: req.username,
        email: req.email,
        displayName: req.display_name,
        password: req.password,
        role: req.role,
      },
      (res: AnyRec) => {
        const u = rec(res, 'user') ?? res;
        return {
          id: str(u, 'id'),
          username: str(u, 'username') || req.username,
          email: str(u, 'email') || req.email,
          display_name: str(u, 'display_name', 'displayName') || req.display_name,
          role: str(u, 'role') || req.role,
          provider: 'local',
        };
      },
      async () => {
        const res = await requestJson<{ user: AuthUser }>('/api/v1/auth/users', {
          method: 'POST',
          body: JSON.stringify(req),
        });
        return res.user;
      }
    );
  },

  async deleteUser(id: string): Promise<void> {
    if (demoMode) return mockApi.deleteUser(id);
    await grpcWithFallback(
      'PlatformService',
      'DeleteUser',
      { id },
      () => undefined,
      async () => {
        await requestJson(`/api/v1/auth/users/${encodeURIComponent(id)}`, { method: 'DELETE' });
      }
    );
  },

  async listTokens(): Promise<PersonalAccessToken[]> {
    if (demoMode) return mockApi.listTokens();
    return grpcWithFallback(
      'PlatformService',
      'ListTokens',
      {},
      (res: AnyRec) =>
        arr<AnyRec>(res, 'tokens').map((t) => ({
          id: str(t, 'id'),
          name: str(t, 'name'),
          prefix: str(t, 'prefix'),
          role: str(t, 'role') || 'developer',
          created_at: str(t, 'created_at', 'createdAt'),
          expires_at: str(t, 'expires_at', 'expiresAt') || undefined,
          last_used_at: str(t, 'last_used_at', 'lastUsedAt') || undefined,
        })),
      async () => {
        const res = await requestJson<{ tokens: PersonalAccessToken[] }>('/api/v1/auth/tokens');
        return res.tokens ?? [];
      }
    );
  },

  async createToken(name: string, expiresInDays = 90): Promise<CreateTokenResponse> {
    if (demoMode) return mockApi.createToken(name, expiresInDays);
    return grpcWithFallback(
      'PlatformService',
      'CreateToken',
      { name, expiresInDays },
      (res: AnyRec) => {
        const t = rec(res, 'token') ?? {};
        return {
          token: {
            id: str(t, 'id'),
            name: str(t, 'name') || name,
            prefix: str(t, 'prefix'),
            role: str(t, 'role') || 'developer',
            created_at: str(t, 'created_at', 'createdAt') || new Date().toISOString(),
            expires_at: str(t, 'expires_at', 'expiresAt') || undefined,
          },
          secret: str(res, 'secret'),
        };
      },
      async () =>
        requestJson<CreateTokenResponse>('/api/v1/auth/tokens', {
          method: 'POST',
          body: JSON.stringify({ name, expires_in_days: expiresInDays }),
        })
    );
  },

  async deleteToken(id: string): Promise<void> {
    if (demoMode) return mockApi.deleteToken(id);
    await grpcWithFallback(
      'PlatformService',
      'DeleteToken',
      { id },
      () => undefined,
      async () => {
        await requestJson(`/api/v1/auth/tokens/${encodeURIComponent(id)}`, { method: 'DELETE' });
      }
    );
  },

  async getOAuthConsent(requestId: string): Promise<OAuthConsentRequestInfo> {
    if (demoMode) return mockApi.getOAuthConsent(requestId);
    return requestJson<OAuthConsentRequestInfo>(
      `/oauth2/consent?request_id=${encodeURIComponent(requestId)}`
    );
  },

  async submitOAuthConsent(
    requestId: string,
    action: 'approve' | 'deny'
  ): Promise<{ redirect_url: string }> {
    if (demoMode) return mockApi.submitOAuthConsent(requestId, action);
    return requestJson<{ redirect_url: string }>('/oauth2/consent', {
      method: 'POST',
      body: JSON.stringify({ request_id: requestId, action }),
    });
  },
};
