import { mockApi } from './mock';
import type {
  AnalyticsDataPoint,
  AuthMeResponse,
  AuthProvidersResponse,
  AuthUser,
  BindingTestRequest,
  BindingTestResponse,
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
  ReplicatedWorkerVersion,
  RpcStatusResponse,
  StorageBackendsResponse,
  TraceItem,
  UserRole,
  WorkerDetail,
  WorkerSummary,
} from './types';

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
};
