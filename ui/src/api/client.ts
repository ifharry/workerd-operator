import { mockApi } from './mock';
import type {
  AnalyticsDataPoint,
  AuthMeResponse,
  AuthProvidersResponse,
  AuthUser,
  BindingTestRequest,
  BindingTestResponse,
  BrandingConfig,
  ClusterDetailResponse,
  ClusterPopInfo,
  ClustersResponse,
  CreateBindingRequest,
  CreateTokenResponse,
  CreateWorkerRequest,
  CustomBinding,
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
  StorageBackendsResponse,
  TraceItem,
  UserRole,
  WorkerDetail,
  WorkerSummary,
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
    credentials: 'same-origin',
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

function extractBackendName(v: unknown): string {
  if (typeof v === 'string') return v;
  if (v && typeof v === 'object') {
    const obj = v as Record<string, unknown>;
    if (typeof obj.backend === 'string') return obj.backend;
    if (typeof obj.provider === 'string') return obj.provider;
    if (typeof obj.type === 'string') return obj.type;
  }
  return v == null ? '' : String(v);
}

function normalizeStorageBackendsMap(raw: unknown): Record<string, string> {
  if (!raw || typeof raw !== 'object') return {};
  const obj = raw as Record<string, unknown>;
  const src =
    obj.backends && typeof obj.backends === 'object'
      ? (obj.backends as Record<string, unknown>)
      : obj;
  const out: Record<string, string> = {};
  for (const [k, v] of Object.entries(src)) {
    if (k === 'r2_require_backing_bucket' || typeof v === 'boolean') continue;
    const label = extractBackendName(v);
    if (label) out[k] = label;
  }
  return out;
}

function normalizeClusterPop(raw: ClusterPopInfo): ClusterPopInfo {
  return {
    ...raw,
    anycast_ips: Array.isArray(raw.anycast_ips) ? raw.anycast_ips.map(String) : [],
    erlang_nodes: Array.isArray(raw.erlang_nodes) ? raw.erlang_nodes.map(String) : [],
    peers: Array.isArray(raw.peers) ? raw.peers : [],
    storage_backends: normalizeStorageBackendsMap(raw.storage_backends),
    active_workers: Number(raw.active_workers) || 0,
    replicated_versions: Number(raw.replicated_versions) || 0,
    kv_keys: Number(raw.kv_keys) || 0,
    lag_behind_leader_ms: Number(raw.lag_behind_leader_ms) || 0,
    kv_lag_ms: Number(raw.kv_lag_ms) || 0,
    version_lag_ms: Number(raw.version_lag_ms) || 0,
    global_term: Number(raw.global_term) || 0,
  };
}

export const api = {
  async getHealth(): Promise<HealthResponse> {
    if (demoMode) return mockApi.getHealth();
    return requestJson<HealthResponse>('/api/v1/health');
  },

  async getRpcStatus(): Promise<RpcStatusResponse> {
    if (demoMode) return mockApi.getRpcStatus();
    return requestJson<RpcStatusResponse>('/api/v1/rpc/status');
  },

  async listWorkers(): Promise<WorkerSummary[]> {
    if (demoMode) return mockApi.listWorkers();
    const res = await requestJson<{ workers: WorkerSummary[] }>('/api/v1/workers');
    return res.workers ?? [];
  },

  async getWorker(name: string): Promise<WorkerDetail> {
    if (demoMode) return mockApi.getWorker(name);
    const res = await requestJson<{ worker: WorkerDetail }>(
      `/api/v1/workers/${encodeURIComponent(name)}`
    );
    return res.worker;
  },

  async saveWorker(req: CreateWorkerRequest): Promise<WorkerDetail> {
    if (demoMode) return mockApi.saveWorker(req);
    const res = await requestJson<{ worker: WorkerDetail }>('/api/v1/workers', {
      method: 'POST',
      body: JSON.stringify(req),
    });
    return res.worker;
  },

  async deleteWorker(name: string): Promise<void> {
    if (demoMode) return mockApi.deleteWorker(name);
    await requestJson(`/api/v1/workers/${encodeURIComponent(name)}`, {
      method: 'DELETE',
    });
  },

  async invokeWorker(name: string, req: InvokeWorkerRequest): Promise<InvokeWorkerResponse> {
    if (demoMode) return mockApi.invokeWorker(name, req);
    return requestJson<InvokeWorkerResponse>(
      `/api/v1/workers/${encodeURIComponent(name)}/invoke`,
      {
        method: 'POST',
        body: JSON.stringify(req),
      }
    );
  },

  async listSecrets(name: string): Promise<string[]> {
    if (demoMode) return mockApi.listSecrets(name);
    const res = await requestJson<{ secrets: string[] }>(
      `/api/v1/workers/${encodeURIComponent(name)}/secrets`
    );
    return res.secrets ?? [];
  },

  async putSecret(name: string, key: string, value: string): Promise<void> {
    if (demoMode) return mockApi.putSecret(name, key, value);
    await requestJson(
      `/api/v1/workers/${encodeURIComponent(name)}/secrets/${encodeURIComponent(key)}`,
      {
        method: 'PUT',
        body: JSON.stringify({ value }),
      }
    );
  },

  async deleteSecret(name: string, key: string): Promise<void> {
    if (demoMode) return mockApi.deleteSecret(name, key);
    await requestJson(
      `/api/v1/workers/${encodeURIComponent(name)}/secrets/${encodeURIComponent(key)}`,
      {
        method: 'DELETE',
      }
    );
  },

  async getLogs(name: string): Promise<TraceItem[]> {
    if (demoMode) return mockApi.getLogs(name);
    const res = await requestJson<{ events: TraceItem[] }>(
      `/api/v1/workers/${encodeURIComponent(name)}/logs`
    );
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
        const parsed = JSON.parse(raw) as TraceItem;
        onEvent(parsed);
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
    es.addEventListener('tail', (ev) => {
      handleData((ev as MessageEvent<string>).data);
    });
    es.onmessage = (ev) => {
      handleData(ev.data);
    };

    return () => {
      es.close();
    };
  },

  async listBindings(): Promise<CustomBinding[]> {
    if (demoMode) return mockApi.listBindings();
    const res = await requestJson<{ bindings: CustomBinding[] }>('/api/v1/bindings');
    return res.bindings ?? [];
  },

  async saveBinding(req: CreateBindingRequest, isEdit = false): Promise<CustomBinding> {
    if (demoMode) return mockApi.saveBinding(req);
    if (isEdit) {
      try {
        const res = await requestJson<{ binding: CustomBinding }>(
          `/api/v1/bindings/${encodeURIComponent(req.name)}`,
          {
            method: 'PUT',
            body: JSON.stringify(req),
          }
        );
        return res.binding;
      } catch (err) {
        if (
          (err as Error & { status?: number }).status !== 404 &&
          (err as Error & { status?: number }).status !== 405
        ) {
          throw err;
        }
      }
    }
    const res = await requestJson<{ binding: CustomBinding }>('/api/v1/bindings', {
      method: 'POST',
      body: JSON.stringify(req),
    });
    return res.binding;
  },

  async deleteBinding(name: string): Promise<void> {
    if (demoMode) return mockApi.deleteBinding(name);
    await requestJson(`/api/v1/bindings/${encodeURIComponent(name)}`, {
      method: 'DELETE',
    });
  },

  async testBinding(
    bindingTypeOrName: string,
    req: BindingTestRequest
  ): Promise<BindingTestResponse> {
    if (demoMode) return mockApi.testBinding(bindingTypeOrName, req);
    try {
      return await requestJson<BindingTestResponse>(
        `/api/v1/bindings/${encodeURIComponent(bindingTypeOrName)}/test`,
        {
          method: 'POST',
          body: JSON.stringify(req),
        }
      );
    } catch (err) {
      if ((err as Error & { status?: number }).status === 404) {
        return requestJson<BindingTestResponse>(
          `/api/v1/bindings/${encodeURIComponent(bindingTypeOrName)}/invoke`,
          {
            method: 'POST',
            body: JSON.stringify(req),
          }
        );
      }
      throw err;
    }
  },

  /* ==================== Phase 4: Auth, SSO & Wrangler OAuth ==================== */
  async getAuthProviders(): Promise<AuthProvidersResponse> {
    if (demoMode) return mockApi.getAuthProviders();
    return requestJson<AuthProvidersResponse>('/api/v1/auth/providers');
  },

  async getAuthMe(): Promise<AuthMeResponse> {
    if (demoMode) return mockApi.getAuthMe();
    return requestJson<AuthMeResponse>('/api/v1/auth/me');
  },

  async login(username: string, password: string): Promise<AuthUser> {
    if (demoMode) return mockApi.login(username, password);
    const res = await requestJson<{ user: AuthUser }>('/api/v1/auth/login', {
      method: 'POST',
      body: JSON.stringify({ username, password }),
    });
    return res.user;
  },

  async logout(): Promise<void> {
    if (demoMode) return mockApi.logout();
    await requestJson('/api/v1/auth/logout', { method: 'POST' });
  },

  async listUsers(): Promise<AuthUser[]> {
    if (demoMode) return mockApi.listUsers();
    const res = await requestJson<{ users: AuthUser[] }>('/api/v1/auth/users');
    return res.users ?? [];
  },

  async createUser(req: {
    username: string;
    email: string;
    display_name: string;
    password: string;
    role: UserRole;
  }): Promise<AuthUser> {
    if (demoMode) return mockApi.createUser(req);
    const res = await requestJson<{ user: AuthUser }>('/api/v1/auth/users', {
      method: 'POST',
      body: JSON.stringify(req),
    });
    return res.user;
  },

  async updateUser(
    id: string,
    patch: { role?: UserRole; display_name?: string; password?: string }
  ): Promise<AuthUser> {
    if (demoMode) return mockApi.updateUser(id, patch);
    const res = await requestJson<{ user: AuthUser }>(
      `/api/v1/auth/users/${encodeURIComponent(id)}`,
      {
        method: 'PATCH',
        body: JSON.stringify(patch),
      }
    );
    return res.user;
  },

  async deleteUser(id: string): Promise<void> {
    if (demoMode) return mockApi.deleteUser(id);
    await requestJson(`/api/v1/auth/users/${encodeURIComponent(id)}`, { method: 'DELETE' });
  },

  async listTokens(): Promise<PersonalAccessToken[]> {
    if (demoMode) return mockApi.listTokens();
    const res = await requestJson<{ tokens: PersonalAccessToken[] }>('/api/v1/auth/tokens');
    return res.tokens ?? [];
  },

  async createToken(name: string, expiresInDays = 90): Promise<CreateTokenResponse> {
    if (demoMode) return mockApi.createToken(name, expiresInDays);
    return requestJson<CreateTokenResponse>('/api/v1/auth/tokens', {
      method: 'POST',
      body: JSON.stringify({ name, expires_in_days: expiresInDays }),
    });
  },

  async deleteToken(id: string): Promise<void> {
    if (demoMode) return mockApi.deleteToken(id);
    await requestJson(`/api/v1/auth/tokens/${encodeURIComponent(id)}`, { method: 'DELETE' });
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

  /* ==================== Phase 4: Native Resources Explorer ==================== */
  async listKvNamespaces(): Promise<KvNamespaceInfo[]> {
    if (demoMode) return mockApi.listKvNamespaces();
    const res = await requestJson<{ namespaces?: KvNamespaceInfo[] }>('/api/v1/resources/kv');
    return res.namespaces ?? [];
  },

  async listKvKeys(nsId: string): Promise<KvKeyEntry[]> {
    if (demoMode) return mockApi.listKvKeys(nsId);
    const res = await requestJson<{ keys?: KvKeyEntry[] }>(
      `/api/v1/resources/kv/${encodeURIComponent(nsId)}/keys`
    );
    return res.keys ?? [];
  },

  async getKvValue(nsId: string, key: string): Promise<KvKeyEntry> {
    if (demoMode) {
      const list = await mockApi.listKvKeys(nsId);
      return list.find((k) => k.name === key) ?? { name: key, value: '' };
    }
    return requestJson<KvKeyEntry>(
      `/api/v1/resources/kv/${encodeURIComponent(nsId)}/values/${encodeURIComponent(key)}`
    );
  },

  async putKvValue(nsId: string, key: string, value: string, ttlSec?: number): Promise<void> {
    if (demoMode) return mockApi.putKvValue(nsId, key, value, ttlSec);
    await requestJson(
      `/api/v1/resources/kv/${encodeURIComponent(nsId)}/values/${encodeURIComponent(key)}`,
      {
        method: 'PUT',
        body: JSON.stringify({ value, expiration_ttl: ttlSec }),
      }
    );
  },

  async deleteKvValue(nsId: string, key: string): Promise<void> {
    if (demoMode) return mockApi.deleteKvValue(nsId, key);
    await requestJson(
      `/api/v1/resources/kv/${encodeURIComponent(nsId)}/values/${encodeURIComponent(key)}`,
      { method: 'DELETE' }
    );
  },

  async getStorageBackends(): Promise<StorageBackendsResponse> {
    if (demoMode) return mockApi.getStorageBackends();
    const raw = await requestJson<Record<string, unknown>>('/api/v1/storage/backends');
    const src = (
      raw.backends && typeof raw.backends === 'object'
        ? raw.backends
        : raw.storage_backends && typeof raw.storage_backends === 'object'
          ? raw.storage_backends
          : raw
    ) as Record<string, unknown>;
    const pick = (k: string, fallback: string) => {
      const v = src[k];
      if (typeof v === 'string') return v;
      if (v && typeof v === 'object' && typeof (v as Record<string, unknown>).backend === 'string') {
        return (v as Record<string, unknown>).backend as string;
      }
      return fallback;
    };
    const r2Obj = src.r2 && typeof src.r2 === 'object' ? (src.r2 as Record<string, unknown>) : null;
    return {
      kv: pick('kv', 'ets'),
      r2: pick('r2', 's3'),
      r2_require_backing_bucket:
        typeof raw.r2_require_backing_bucket === 'boolean'
          ? raw.r2_require_backing_bucket
          : typeof src.r2_require_backing_bucket === 'boolean'
            ? (src.r2_require_backing_bucket as boolean)
            : typeof r2Obj?.require_backing_bucket === 'boolean'
              ? (r2Obj.require_backing_bucket as boolean)
              : undefined,
      d1: pick('d1', 'sqlite'),
      do: pick('do', pick('durable_objects', 'ets')),
      queues: pick('queues', pick('queue', 'ets')),
    };
  },

  async getR2Backing(bucket: string): Promise<R2BackingConfig | null> {
    if (demoMode) return mockApi.getR2Backing(bucket);
    try {
      const res = await requestJson<{ backing?: R2BackingConfig | null } | R2BackingConfig>(
        `/api/v1/resources/r2/${encodeURIComponent(bucket)}/backing`
      );
      if ('backing' in res) return res.backing ?? null;
      return 'provider' in res && res.provider ? res : null;
    } catch {
      return null;
    }
  },

  async configureR2Backing(bucket: string, cfg: R2BackingConfig): Promise<R2BackingConfig> {
    if (demoMode) return mockApi.configureR2Backing(bucket, cfg);
    const res = await requestJson<{ backing?: R2BackingConfig } | R2BackingConfig>(
      `/api/v1/resources/r2/${encodeURIComponent(bucket)}/backing`,
      {
        method: 'POST',
        body: JSON.stringify(cfg),
      }
    );
    return 'backing' in res && res.backing ? res.backing : (res as R2BackingConfig);
  },

  async listR2Buckets(): Promise<R2BucketInfo[]> {
    if (demoMode) return mockApi.listR2Buckets();
    const res = await requestJson<{ buckets?: R2BucketInfo[] }>('/api/v1/resources/r2');
    return res.buckets ?? [];
  },

  async listR2Objects(bucket: string): Promise<R2ObjectEntry[]> {
    if (demoMode) return mockApi.listR2Objects(bucket);
    const res = await requestJson<{ objects?: R2ObjectEntry[] }>(
      `/api/v1/resources/r2/${encodeURIComponent(bucket)}/objects`
    );
    return res.objects ?? [];
  },

  async getR2Object(bucket: string, key: string): Promise<R2ObjectEntry> {
    if (demoMode) {
      const list = await mockApi.listR2Objects(bucket);
      return list.find((o) => o.key === key) ?? { key, size: 0, body: '' };
    }
    return requestJson<R2ObjectEntry>(
      `/api/v1/resources/r2/${encodeURIComponent(bucket)}/objects/${encodeURIComponent(key)}`
    );
  },

  async putR2Object(
    bucket: string,
    key: string,
    body: string,
    contentType = 'text/plain'
  ): Promise<void> {
    if (demoMode) return mockApi.putR2Object(bucket, key, body, contentType);
    await requestJson(
      `/api/v1/resources/r2/${encodeURIComponent(bucket)}/objects/${encodeURIComponent(key)}`,
      {
        method: 'PUT',
        body: JSON.stringify({ body, content_type: contentType }),
      }
    );
  },

  async deleteR2Object(bucket: string, key: string): Promise<void> {
    if (demoMode) return mockApi.deleteR2Object(bucket, key);
    await requestJson(
      `/api/v1/resources/r2/${encodeURIComponent(bucket)}/objects/${encodeURIComponent(key)}`,
      { method: 'DELETE' }
    );
  },

  async listD1Databases(): Promise<D1DatabaseInfo[]> {
    if (demoMode) return mockApi.listD1Databases();
    const res = await requestJson<{ databases?: D1DatabaseInfo[] }>('/api/v1/resources/d1');
    return res.databases ?? [];
  },

  async queryD1(dbId: string, sql: string, params: unknown[] = []): Promise<D1QueryResult> {
    if (demoMode) return mockApi.queryD1(dbId, sql);
    return requestJson<D1QueryResult>(
      `/api/v1/resources/d1/${encodeURIComponent(dbId)}/query`,
      {
        method: 'POST',
        body: JSON.stringify({ sql, params }),
      }
    );
  },

  async listDoNamespaces(): Promise<DurableObjectNamespaceInfo[]> {
    if (demoMode) return mockApi.listDoNamespaces();
    const res = await requestJson<{ namespaces?: DurableObjectNamespaceInfo[] }>(
      '/api/v1/resources/do'
    );
    return res.namespaces ?? [];
  },

  async listQueues(): Promise<QueueInfo[]> {
    if (demoMode) return mockApi.listQueues();
    const res = await requestJson<{ queues?: QueueInfo[] }>('/api/v1/resources/queues');
    return res.queues ?? [];
  },

  async enqueueMessage(queueName: string, body: unknown): Promise<void> {
    if (demoMode) return mockApi.enqueueMessage(queueName, body);
    await requestJson(
      `/api/v1/resources/queues/${encodeURIComponent(queueName)}/messages`,
      {
        method: 'POST',
        body: JSON.stringify({ body }),
      }
    );
  },

  async listAnalyticsDatasets(): Promise<string[]> {
    if (demoMode) return mockApi.listAnalyticsDatasets();
    try {
      const res = await requestJson<{ datasets?: string[] }>('/api/v1/resources/analytics');
      return res.datasets ?? ['edge_requests'];
    } catch {
      return ['edge_requests'];
    }
  },

  async queryAnalytics(dataset: string): Promise<AnalyticsDataPoint[]> {
    if (demoMode) return mockApi.queryAnalytics(dataset);
    const res = await requestJson<{ datapoints?: AnalyticsDataPoint[]; events?: AnalyticsDataPoint[] }>(
      `/api/v1/resources/analytics/${encodeURIComponent(dataset)}`
    );
    return res.datapoints ?? res.events ?? [];
  },

  /* ==================== Phase 4: Multi-POP Federation ==================== */
  async getPopStatus(): Promise<PopStatusResponse> {
    if (demoMode) return mockApi.getPopStatus();
    return requestJson<PopStatusResponse>('/api/v1/pop/status');
  },

  async getPopVersions(): Promise<ReplicatedWorkerVersion[]> {
    if (demoMode) return mockApi.getPopVersions();
    const res = await requestJson<{ versions?: ReplicatedWorkerVersion[] }>(
      '/api/v1/pop/versions'
    );
    return res.versions ?? [];
  },

  async addPopPeer(peer: {
    id: string;
    region: string;
    endpoint: string;
    priority: number;
  }): Promise<void> {
    if (demoMode) return mockApi.addPopPeer(peer);
    await requestJson('/api/v1/pop/peers', {
      method: 'POST',
      body: JSON.stringify(peer),
    });
  },

  async deletePopPeer(id: string): Promise<void> {
    if (demoMode) return mockApi.deletePopPeer(id);
    await requestJson(`/api/v1/pop/peers/${encodeURIComponent(id)}`, { method: 'DELETE' });
  },

  async triggerPopSync(): Promise<{ synced_peers?: number; entries_applied?: number; ok?: boolean }> {
    if (demoMode) return mockApi.triggerPopSync();
    return requestJson('/api/v1/pop/sync', { method: 'POST' });
  },

  async triggerPopFailover(): Promise<PopStatusResponse> {
    if (demoMode) return mockApi.triggerPopFailover();
    return requestJson<PopStatusResponse>('/api/v1/pop/failover', { method: 'POST' });
  },

  /* ==================== Phase 5: White-Label Branding ==================== */
  async getBranding(): Promise<BrandingConfig> {
    if (demoMode) return mockApi.getBranding();
    try {
      const raw = await requestJson<Record<string, unknown>>('/api/v1/branding');
      const src = (
        raw && typeof raw.branding === 'object' && raw.branding !== null
          ? raw.branding
          : raw
      ) as Partial<BrandingConfig>;
      return {
        company_name: src.company_name || DEFAULT_BRANDING.company_name,
        tagline: src.tagline || DEFAULT_BRANDING.tagline,
        logo_url: src.logo_url || '',
        logo_dark_url: src.logo_dark_url || '',
        favicon_url: src.favicon_url || '',
        primary_domain: src.primary_domain || DEFAULT_BRANDING.primary_domain,
        accent_color: src.accent_color || DEFAULT_BRANDING.accent_color,
        support_url: src.support_url || '',
      };
    } catch {
      return { ...DEFAULT_BRANDING };
    }
  },

  async updateBranding(cfg: BrandingConfig): Promise<BrandingConfig> {
    if (demoMode) return mockApi.updateBranding(cfg);
    const raw = await requestJson<Record<string, unknown>>('/api/v1/branding', {
      method: 'PUT',
      body: JSON.stringify(cfg),
    });
    const src = (
      raw && typeof raw.branding === 'object' && raw.branding !== null
        ? raw.branding
        : raw
    ) as Partial<BrandingConfig>;
    return {
      ...DEFAULT_BRANDING,
      ...cfg,
      ...src,
    };
  },

  /* ==================== Phase 5: Multi-Region Clusters & Lag ==================== */
  async getClusters(): Promise<ClustersResponse> {
    if (demoMode) return mockApi.getClusters();
    try {
      const res = await requestJson<ClustersResponse>('/api/v1/clusters');
      if (res && Array.isArray(res.clusters) && res.clusters.length > 0) {
        return {
          ...res,
          clusters: res.clusters.map(normalizeClusterPop),
          lag_matrix: Array.isArray(res.lag_matrix) ? res.lag_matrix : [],
        };
      }
    } catch {
      // Fall back gracefully to /api/v1/pop/status on older API servers
    }

    const [pop, backends, workers] = await Promise.all([
      api.getPopStatus(),
      api.getStorageBackends().catch(() => null),
      api.listWorkers().catch(() => []),
    ]);

    const storageMap: Record<string, string> = backends
      ? {
          kv: backends.kv,
          r2: backends.r2,
          d1: backends.d1,
          do: backends.do,
          queues: backends.queues,
        }
      : { kv: 'ets', r2: 'filesystem', d1: 'sqlite', do: 'ets', queues: 'ets' };

    const localPop: ClusterPopInfo = {
      pop_id: pop.pop_id,
      name: pop.pop_id,
      region: pop.region,
      coast: pop.region.includes('west') ? 'west' : pop.region.includes('east') ? 'east' : '',
      role: pop.is_global_leader ? 'primary_ingress' : 'edge',
      status: 'healthy',
      public_url: pop.public_url,
      anycast_ips: ['198.51.100.10'],
      is_global_leader: pop.is_global_leader,
      global_leader_pop: pop.global_leader_pop,
      global_term: pop.global_term,
      intra_pop_leader: pop.local_leader,
      is_local_leader: pop.is_local_leader,
      local_term: pop.local_term,
      lease_expires_at_ms: pop.lease_expires_at_ms,
      erlang_nodes: pop.local_leader ? [pop.local_leader] : [],
      workerd_healthy: true,
      active_workers: workers.length,
      replicated_versions: pop.version_count,
      kv_keys: pop.kv_stats?.entries ?? 0,
      storage_backends: storageMap,
      lag_behind_leader_ms: 0,
      kv_lag_ms: 0,
      version_lag_ms: 0,
      peers: (pop.peers ?? []).map((p) => ({
        pop_id: p.id,
        region: p.region,
        url: p.endpoint,
        status: p.status,
        rtt_ms: p.latency_ms ?? 0,
        kv_lag_ms: p.kv_lag_ms ?? p.latency_ms ?? 0,
        hlc_drift_ms: 0,
        version_lag_ms: p.latency_ms ?? 0,
        version_parity: (p.replicated_versions ?? pop.version_count) === pop.version_count,
        last_sync_ms: p.last_seen_ms,
      })),
    };

    const peerClusters: ClusterPopInfo[] = (pop.peers ?? []).map((p) => ({
      pop_id: p.id,
      name: p.id,
      region: p.region,
      coast: p.region.includes('west') ? 'west' : p.region.includes('east') ? 'east' : '',
      role: p.is_global_leader ? 'primary_ingress' : 'edge',
      status: p.status,
      public_url: p.endpoint,
      anycast_ips: ['198.51.100.10'],
      is_global_leader: Boolean(p.is_global_leader),
      global_leader_pop: pop.global_leader_pop,
      global_term: pop.global_term,
      erlang_nodes: [],
      workerd_healthy: p.status === 'healthy',
      active_workers: workers.length,
      replicated_versions: p.replicated_versions ?? pop.version_count,
      kv_keys: pop.kv_stats?.entries ?? 0,
      storage_backends: storageMap,
      lag_behind_leader_ms: p.kv_lag_ms ?? p.latency_ms ?? 0,
      kv_lag_ms: p.kv_lag_ms ?? p.latency_ms ?? 0,
      version_lag_ms: p.latency_ms ?? 0,
      peers: [],
    }));

    const lagMatrix: RegionLagEntry[] = (pop.peers ?? []).map((p) => ({
      from_pop: pop.pop_id,
      from_region: pop.region,
      to_pop: p.id,
      to_region: p.region,
      rtt_ms: p.latency_ms ?? 0,
      kv_lag_ms: p.kv_lag_ms ?? p.latency_ms ?? 0,
      version_lag_ms: p.latency_ms ?? 0,
      hlc_drift_ms: 0,
      version_parity: (p.replicated_versions ?? pop.version_count) === pop.version_count,
      status: p.status,
    }));

    const clusters = [localPop, ...peerClusters];
    const healthyCount = clusters.filter((c) => c.status === 'healthy').length;

    return {
      primary_ingress_pop: pop.global_leader_pop || pop.pop_id,
      single_domain: 'edge.workerd.local',
      anycast: {
        enabled: true,
        vips: ['198.51.100.10', '203.0.113.10'],
        single_domain: 'edge.workerd.local',
        primary_ingress_pop: pop.global_leader_pop || pop.pop_id,
        healthy_pops: healthyCount,
        total_pops: clusters.length,
        routing_policy: 'geo-nearest + automatic failover',
      },
      clusters,
      lag_matrix: lagMatrix,
      measured_at_ms: Date.now(),
    };
  },

  async getClusterDetail(popId: string): Promise<ClusterDetailResponse> {
    if (demoMode) return mockApi.getClusterDetail(popId);
    try {
      const res = await requestJson<
        (ClusterDetailResponse & {
          lag_matrix?: RegionLagEntry[];
          outbound_lag?: RegionLagEntry[];
          inbound_lag?: RegionLagEntry[];
        }) | ClusterPopInfo
      >(`/api/v1/clusters/${encodeURIComponent(popId)}`);
      if (res && 'cluster' in res && res.cluster) {
        const cluster = normalizeClusterPop(res.cluster);
        const derivedFromPeers: RegionLagEntry[] = (cluster.peers ?? []).map((p) => ({
          from_pop: cluster.pop_id,
          from_region: cluster.region,
          to_pop: p.pop_id,
          to_region: p.region,
          rtt_ms: Number(p.rtt_ms) || 0,
          kv_lag_ms: Number(p.kv_lag_ms) || 0,
          version_lag_ms: Number(p.version_lag_ms) || 0,
          hlc_drift_ms: Number(p.hlc_drift_ms) || 0,
          version_parity: Boolean(p.version_parity ?? true),
          missing_versions: Number(p.missing_versions) || 0,
          status: p.status || 'healthy',
        }));
        const lagFrom =
          Array.isArray(res.lag_from_pop) && res.lag_from_pop.length > 0
            ? res.lag_from_pop
            : Array.isArray(res.outbound_lag) && res.outbound_lag.length > 0
              ? res.outbound_lag
              : Array.isArray(res.lag_matrix) && res.lag_matrix.length > 0
                ? res.lag_matrix.filter((e) => e.from_pop === cluster.pop_id)
                : derivedFromPeers;
        const lagTo =
          Array.isArray(res.lag_to_pop) && res.lag_to_pop.length > 0
            ? res.lag_to_pop
            : Array.isArray(res.inbound_lag) && res.inbound_lag.length > 0
              ? res.inbound_lag
              : Array.isArray(res.lag_matrix)
                ? res.lag_matrix.filter((e) => e.to_pop === cluster.pop_id)
                : [];
        return {
          ...res,
          cluster,
          lag_from_pop: lagFrom,
          lag_to_pop: lagTo,
        };
      }
      if (res && 'pop_id' in res) {
        const all = await api.getClusters();
        const cluster = normalizeClusterPop(res);
        return {
          cluster,
          anycast: all.anycast,
          lag_from_pop: all.lag_matrix.filter((e) => e.from_pop === popId),
          lag_to_pop: all.lag_matrix.filter((e) => e.to_pop === popId),
        };
      }
    } catch {
      // Fallback to getClusters()
    }
    const all = await api.getClusters();
    const found = all.clusters.find((c) => c.pop_id === popId);
    if (!found) {
      throw new Error(`Cluster POP "${popId}" not found`);
    }
    const versions = await api.getPopVersions().catch(() => []);
    return {
      cluster: found,
      anycast: all.anycast,
      lag_from_pop: all.lag_matrix.filter((e) => e.from_pop === popId),
      lag_to_pop: all.lag_matrix.filter((e) => e.to_pop === popId),
      versions,
    };
  },
};
