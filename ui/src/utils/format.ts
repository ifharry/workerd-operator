import type { CustomBinding, WorkerBinding } from '../api/types';

export function formatRelativeTime(iso: string | number | undefined): string {
  if (!iso) return '—';
  const ts = typeof iso === 'number' ? iso : Date.parse(iso);
  if (Number.isNaN(ts)) return String(iso);
  const diffSec = Math.max(0, Math.floor((Date.now() - ts) / 1000));
  if (diffSec < 5) return 'just now';
  if (diffSec < 60) return `${diffSec}s ago`;
  const diffMin = Math.floor(diffSec / 60);
  if (diffMin < 60) return `${diffMin}m ago`;
  const diffHr = Math.floor(diffMin / 60);
  if (diffHr < 24) return `${diffHr}h ago`;
  const diffDays = Math.floor(diffHr / 24);
  return `${diffDays}d ago`;
}

export function formatUptime(ms: number | undefined): string {
  if (!ms || ms < 0) return '—';
  const totalSec = Math.floor(ms / 1000);
  const days = Math.floor(totalSec / 86400);
  const hours = Math.floor((totalSec % 86400) / 3600);
  const mins = Math.floor((totalSec % 3600) / 60);
  const secs = totalSec % 60;
  if (days > 0) return `${days}d ${hours}h ${mins}m`;
  if (hours > 0) return `${hours}h ${mins}m ${secs}s`;
  if (mins > 0) return `${mins}m ${secs}s`;
  return `${secs}s`;
}

export function shortVersion(versionId: string | undefined): string {
  if (!versionId) return '—';
  return versionId.length > 10 ? versionId.slice(0, 8) : versionId;
}

export function isStandardBindingType(type: string): boolean {
  return [
    'plain_text',
    'secret_text',
    'json',
    'kv_namespace',
    'service',
    'queue',
    'r2_bucket',
    'durable_object_namespace',
  ].includes(type);
}

export function copyToClipboard(text: string): Promise<boolean> {
  if (navigator.clipboard && navigator.clipboard.writeText) {
    return navigator.clipboard
      .writeText(text)
      .then(() => true)
      .catch(() => fallbackCopy(text));
  }
  return Promise.resolve(fallbackCopy(text));
}

function fallbackCopy(text: string): boolean {
  try {
    const textarea = document.createElement('textarea');
    textarea.value = text;
    textarea.style.position = 'fixed';
    textarea.style.opacity = '0';
    document.body.appendChild(textarea);
    textarea.select();
    const ok = document.execCommand('copy');
    document.body.removeChild(textarea);
    return ok;
  } catch {
    return false;
  }
}

export function toTomlValue(value: unknown): string {
  if (typeof value === 'string') return JSON.stringify(value);
  if (typeof value === 'number' || typeof value === 'boolean') return String(value);
  if (Array.isArray(value)) return `[${value.map(toTomlValue).join(', ')}]`;
  if (value && typeof value === 'object') {
    const entries = Object.entries(value as Record<string, unknown>)
      .map(([k, v]) => `${k} = ${toTomlValue(v)}`)
      .join(', ');
    return `{ ${entries} }`;
  }
  return '""';
}

export function generateWranglerBindingSnippet(
  binding: Pick<CustomBinding, 'binding_type' | 'provider_kind' | 'default_config' | 'methods'>,
  varName?: string
): string {
  const safeVar =
    varName ||
    binding.binding_type
      .replace(/^custom_/, '')
      .replace(/[^a-zA-Z0-9_]/g, '_')
      .toUpperCase() ||
    'CUSTOM_BINDING';

  const lines: string[] = [
    '[[unsafe.bindings]]',
    `name = "${safeVar}"`,
    `type = "${binding.binding_type || 'custom_binding'}"`,
  ];

  const cfg = binding.default_config ?? {};
  const entries = Object.entries(cfg);
  if (entries.length > 0) {
    for (const [k, v] of entries) {
      if (k === 'name' || k === 'type') continue;
      lines.push(`${k} = ${toTomlValue(v)}`);
    }
  } else if (binding.provider_kind === 'kv') {
    lines.push('prefix = "app:"');
  } else if (binding.provider_kind === 'echo') {
    lines.push('label = "my-worker"');
  } else if (binding.provider_kind === 'redis') {
    lines.push('keyPrefix = "cache:"');
  } else if (binding.provider_kind === 'http_service') {
    lines.push('mode = "rpc"');
  }

  return lines.join('\n');
}

export function generateWorkerUsageSnippet(
  binding: Pick<CustomBinding, 'binding_type' | 'provider_kind' | 'methods'>,
  varName?: string
): string {
  const safeVar =
    varName ||
    binding.binding_type
      .replace(/^custom_/, '')
      .replace(/[^a-zA-Z0-9_]/g, '_')
      .toUpperCase() ||
    'CUSTOM_BINDING';

  const firstMethod = binding.methods?.[0] || 'ping';
  const sampleArgs = getSampleArgsForMethod(binding.provider_kind, firstMethod);
  const argsList = sampleArgs.map((a) => JSON.stringify(a)).join(', ');

  return `// Inside your Worker fetch(request, env) handler:\nconst result = await env.${safeVar}.${firstMethod}(${argsList});`;
}

export function getSampleArgsForMethod(providerKind: string, method: string): unknown[] {
  const m = method.toLowerCase();
  if (m === 'ping' || m === 'info' || m === 'topics') return [];
  if (m === 'echo') return ['hello from workerd-operator', { source: 'web-ui' }];
  if (m === 'add') return [19, 23];
  if (m === 'get' || m === 'delete' || m === 'del') return ['demo:counter'];
  if (m === 'put' || m === 'set') return ['demo:greeting', 'hello-k8s', { ttl: 300 }];
  if (m === 'incr') return ['demo:hits', 1];
  if (m === 'list') return ['demo:'];
  if (m === 'publish') return ['orders.created', { orderId: 'ord_9021', total: 49.99 }];
  if (m === 'history') return ['orders.created', 10];
  if (m === 'expire') return ['demo:greeting', 120];
  if (m === 'cmd') return ['PING'];
  if (providerKind === 'http_service') return [{ path: '/health', query: { check: '1' } }];
  return ['arg1'];
}

export function buildCurlCommand(
  publicUrl: string,
  method: string,
  path: string,
  headers: Record<string, string>,
  body: string
): string {
  const cleanBase = publicUrl.replace(/\/$/, '');
  const cleanPath = path.startsWith('/') ? path : `/${path}`;
  const fullUrl = `${cleanBase}${cleanPath}`;
  const parts = [`curl -i -X ${method.toUpperCase()}`];
  for (const [k, v] of Object.entries(headers)) {
    if (k.trim()) {
      parts.push(`-H ${JSON.stringify(`${k.trim()}: ${v}`)}`);
    }
  }
  if (body.trim() && method !== 'GET' && method !== 'HEAD') {
    parts.push(`-d ${JSON.stringify(body)}`);
  }
  parts.push(JSON.stringify(fullUrl));
  return parts.join(' \\\n  ');
}

export function summarizeBindingConfig(b: WorkerBinding): string {
  if (b.type === 'plain_text') return b.text ?? '';
  if (b.type === 'secret_text') return '•••••••• (K8s Secret)';
  if (b.type === 'json') return b.json ?? '{}';
  if (b.type === 'kv_namespace') return `ns: ${b.namespaceId || b.namespace_id || 'default'}`;
  if (b.type === 'service') return `${b.service || 'worker'}${b.entrypoint ? `:${b.entrypoint}` : ''}`;
  if (b.type === 'queue') return `queue: ${b.queue_name || 'default'}`;
  if (b.config && Object.keys(b.config).length > 0) {
    return JSON.stringify(b.config);
  }
  return 'default config';
}

export function tryFormatJson(input: string): { formatted: string; isJson: boolean } {
  try {
    const parsed = JSON.parse(input);
    return { formatted: JSON.stringify(parsed, null, 2), isJson: true };
  } catch {
    return { formatted: input, isJson: false };
  }
}

export function formatTimeHms(ts: number | undefined): string {
  if (!ts) return '--:--:--';
  const d = new Date(ts);
  return d.toLocaleTimeString('en-US', {
    hour12: false,
    hour: '2-digit',
    minute: '2-digit',
    second: '2-digit',
  });
}
