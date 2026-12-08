import { mockApi } from './mock';
import type {
  BindingTestRequest,
  BindingTestResponse,
  CreateBindingRequest,
  CreateWorkerRequest,
  CustomBinding,
  HealthResponse,
  InvokeWorkerRequest,
  InvokeWorkerResponse,
  RpcStatusResponse,
  TraceItem,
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

  const res = await fetch(path, { ...init, headers });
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
      else if (obj.error && typeof obj.error === 'object' && typeof (obj.error as Record<string, unknown>).message === 'string') {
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
        if ((err as Error & { status?: number }).status !== 404 && (err as Error & { status?: number }).status !== 405) {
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
};
