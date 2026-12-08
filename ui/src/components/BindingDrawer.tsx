import { useEffect, useMemo, useState } from 'react';
import { Code2, Layers, Save, Terminal, X } from 'lucide-react';
import type { CreateBindingRequest, CustomBinding, ProviderKind } from '../api/types';
import {
  generateWorkerUsageSnippet,
  generateWranglerBindingSnippet,
} from '../utils/format';
import { CodeEditor } from './CodeEditor';
import { CopyButton } from './CopyButton';

interface BindingDrawerProps {
  open: boolean;
  editing: CustomBinding | null;
  onClose: () => void;
  onSave: (req: CreateBindingRequest, isEdit: boolean) => Promise<void>;
}

const PROVIDER_PRESETS: Record<
  string,
  { methods: string[]; endpointPlaceholder: string; defaultConfig: string; description: string }
> = {
  echo: {
    methods: ['ping', 'echo', 'add', 'info'],
    endpointPlaceholder: '(built-in Erlang provider — no endpoint needed)',
    defaultConfig: '{\n  "label": "demo"\n}',
    description: 'Built-in Erlang/OTP echo & diagnostics provider',
  },
  kv: {
    methods: ['get', 'put', 'delete', 'incr', 'list'],
    endpointPlaceholder: '(built-in Erlang ETS table — no endpoint needed)',
    defaultConfig: '{\n  "prefix": "app:"\n}',
    description: 'Erlang ETS-backed low-latency key-value store with TTL',
  },
  pubsub: {
    methods: ['publish', 'history', 'topics'],
    endpointPlaceholder: '(built-in Erlang pg process group — no endpoint needed)',
    defaultConfig: '{}',
    description: 'Erlang pg pub/sub fan-out with topic history ring buffer',
  },
  redis: {
    methods: ['get', 'set', 'del', 'incr', 'expire', 'cmd'],
    endpointPlaceholder: 'redis://redis-master.cache.svc.cluster.local:6379',
    defaultConfig: '{\n  "keyPrefix": "cache:"\n}',
    description: 'RESP2 Redis client executed by supervised Erlang gen_tcp workers',
  },
  http_service: {
    methods: ['getQuote', 'call', 'health'],
    endpointPlaceholder: 'http://my-service.default.svc.cluster.local:8080/rpc',
    defaultConfig: '{\n  "mode": "rpc"\n}',
    description: 'HTTP JSON-RPC or raw REST bridge to an internal Kubernetes service',
  },
};

const SHIM_PLACEHOLDER = `// Optional custom workerd wrapped binding ES module (internal = true).
// Leave empty to use the built-in zero-boilerplate Proxy shim ("workerd-operator:rpc-binding").
export default function (innerEnv) {
  const meta = innerEnv.meta;
  return {
    async call(method, ...args) {
      const res = await innerEnv.rpc.fetch("http://erlang-rpc.internal/rpc/v1/binding/invoke", {
        method: "POST",
        headers: { "content-type": "application/json" },
        body: JSON.stringify({ ...meta, method, args }),
      });
      const data = await res.json();
      if (!data.ok) throw new Error(data.error?.message || "RPC error");
      return data.result;
    },
  };
}`;

export function BindingDrawer({ open, editing, onClose, onSave }: BindingDrawerProps) {
  const [name, setName] = useState('');
  const [bindingType, setBindingType] = useState('custom_service');
  const [providerKind, setProviderKind] = useState<ProviderKind>('http_service');
  const [customProvider, setCustomProvider] = useState('');
  const [description, setDescription] = useState('');
  const [endpoint, setEndpoint] = useState('');
  const [timeoutMs, setTimeoutMs] = useState(5000);
  const [methodsText, setMethodsText] = useState('ping, call');
  const [headersJson, setHeadersJson] = useState('{}');
  const [defaultConfigJson, setDefaultConfigJson] = useState('{\n  "mode": "rpc"\n}');
  const [showShim, setShowShim] = useState(false);
  const [clientShim, setClientShim] = useState('');
  const [snippetVarName, setSnippetVarName] = useState('');
  const [submitting, setSubmitting] = useState(false);
  const [error, setError] = useState<string | null>(null);

  useEffect(() => {
    if (!open) return;
    setError(null);
    if (editing) {
      setName(editing.name);
      setBindingType(editing.binding_type);
      const isKnown = ['echo', 'kv', 'pubsub', 'redis', 'http_service'].includes(
        editing.provider_kind
      );
      setProviderKind(isKnown ? editing.provider_kind : 'custom');
      setCustomProvider(isKnown ? '' : editing.provider_kind);
      setDescription(editing.description || '');
      setEndpoint(editing.endpoint || '');
      setTimeoutMs(editing.timeout_ms || 5000);
      setMethodsText((editing.methods ?? []).join(', '));
      setHeadersJson(JSON.stringify(editing.headers ?? {}, null, 2));
      setDefaultConfigJson(JSON.stringify(editing.default_config ?? {}, null, 2));
      setClientShim(editing.client_shim || '');
      setShowShim(Boolean(editing.client_shim));
      setSnippetVarName('');
    } else {
      setName('custom-payments');
      setBindingType('custom_payments');
      setProviderKind('http_service');
      setCustomProvider('');
      setDescription('Internal Kubernetes microservice exposed via Erlang RPC');
      setEndpoint('http://payments.default.svc.cluster.local:8080/rpc');
      setTimeoutMs(5000);
      setMethodsText('getQuote, charge, refund');
      setHeadersJson('{\n  "X-Caller": "workerd-operator"\n}');
      setDefaultConfigJson('{\n  "mode": "rpc"\n}');
      setClientShim('');
      setShowShim(false);
      setSnippetVarName('PAYMENTS');
    }
  }, [open, editing]);

  const effectiveProvider =
    providerKind === 'custom' ? customProvider.trim() || 'custom' : providerKind;

  const parsedDefaultConfig = useMemo(() => {
    try {
      const obj = JSON.parse(defaultConfigJson || '{}');
      return obj && typeof obj === 'object' ? (obj as Record<string, unknown>) : {};
    } catch {
      return {};
    }
  }, [defaultConfigJson]);

  const parsedMethods = useMemo(
    () =>
      methodsText
        .split(',')
        .map((m) => m.trim())
        .filter(Boolean),
    [methodsText]
  );

  const wranglerSnippet = useMemo(
    () =>
      generateWranglerBindingSnippet(
        {
          binding_type: bindingType.trim() || 'custom_binding',
          provider_kind: effectiveProvider,
          default_config: parsedDefaultConfig,
          methods: parsedMethods,
        },
        snippetVarName.trim() || undefined
      ),
    [bindingType, effectiveProvider, parsedDefaultConfig, parsedMethods, snippetVarName]
  );

  const usageSnippet = useMemo(
    () =>
      generateWorkerUsageSnippet(
        {
          binding_type: bindingType.trim() || 'custom_binding',
          provider_kind: effectiveProvider,
          methods: parsedMethods,
        },
        snippetVarName.trim() || undefined
      ),
    [bindingType, effectiveProvider, parsedMethods, snippetVarName]
  );

  if (!open) return null;

  const handleProviderSelect = (kind: string) => {
    setProviderKind(kind);
    const preset = PROVIDER_PRESETS[kind];
    if (preset && !editing) {
      setMethodsText(preset.methods.join(', '));
      setDefaultConfigJson(preset.defaultConfig);
      if (!description || Object.values(PROVIDER_PRESETS).some((p) => p.description === description)) {
        setDescription(preset.description);
      }
      if (kind === 'echo' || kind === 'kv' || kind === 'pubsub') {
        setEndpoint('');
      }
    }
  };

  const handleSubmit = async (e: React.FormEvent) => {
    e.preventDefault();
    setError(null);

    const trimmedName = name.trim().toLowerCase();
    const trimmedType = bindingType.trim();
    if (!/^[a-z0-9][a-z0-9-]{0,61}[a-z0-9]?$/.test(trimmedName)) {
      setError('CRD resource name must be lowercase alphanumeric and hyphens.');
      return;
    }
    if (!trimmedType) {
      setError('Binding type (used in wrangler.toml `type = ...`) is required.');
      return;
    }

    let parsedHeaders: Record<string, string> = {};
    if (headersJson.trim()) {
      try {
        parsedHeaders = JSON.parse(headersJson);
      } catch {
        setError('Headers must be a valid JSON object.');
        return;
      }
    }

    let parsedCfg: Record<string, unknown> = {};
    if (defaultConfigJson.trim()) {
      try {
        parsedCfg = JSON.parse(defaultConfigJson);
      } catch {
        setError('Default config must be a valid JSON object.');
        return;
      }
    }

    setSubmitting(true);
    try {
      await onSave(
        {
          name: trimmedName,
          binding_type: trimmedType,
          description: description.trim(),
          provider_kind: effectiveProvider,
          endpoint: endpoint.trim(),
          headers: parsedHeaders,
          timeout_ms: Math.max(250, Number(timeoutMs) || 5000),
          default_config: parsedCfg,
          methods: parsedMethods,
          client_shim: clientShim.trim() || undefined,
        },
        Boolean(editing)
      );
      onClose();
    } catch (err) {
      setError(err instanceof Error ? err.message : 'Failed to save CustomBinding');
    } finally {
      setSubmitting(false);
    }
  };

  const presetInfo = PROVIDER_PRESETS[providerKind];

  return (
    <div className="overlay-backdrop" onClick={() => !submitting && onClose()}>
      <form className="drawer" onSubmit={handleSubmit} onClick={(e) => e.stopPropagation()}>
        <div className="drawer-header">
          <div>
            <h2 className="card-title">
              <Layers size={17} color="#a78bfa" />
              {editing ? `Edit CustomBinding: ${editing.name}` : 'Create Custom Binding'}
            </h2>
            <p className="card-subtitle">
              Registers a <code className="mono">CustomBinding</code> CRD and syncs the provider into Erlang/OTP RPC
            </p>
          </div>
          <button type="button" className="btn btn-ghost btn-sm" onClick={onClose}>
            <X size={16} />
          </button>
        </div>

        <div className="drawer-body">
          {error && (
            <div
              className="banner-warn"
              style={{
                background: 'var(--rose-soft)',
                borderColor: 'rgba(244,63,94,0.35)',
                color: '#fda4af',
              }}
            >
              <span>{error}</span>
            </div>
          )}

          <div className="form-row">
            <div className="field">
              <label className="field-label">Resource Name (K8s CRD)</label>
              <input
                className="input mono"
                value={name}
                disabled={Boolean(editing)}
                onChange={(e) => setName(e.target.value)}
                placeholder="custom-redis"
                required
              />
            </div>
            <div className="field">
              <label className="field-label">Binding Type (wrangler.toml)</label>
              <input
                className="input mono"
                value={bindingType}
                onChange={(e) => setBindingType(e.target.value)}
                placeholder="custom_redis"
                required
              />
            </div>
          </div>

          <div className="form-row">
            <div className="field">
              <label className="field-label">Provider Kind</label>
              <select
                className="select mono"
                value={providerKind}
                onChange={(e) => handleProviderSelect(e.target.value)}
              >
                <option value="echo">echo — Built-in Erlang Echo</option>
                <option value="kv">kv — Built-in Erlang ETS KV</option>
                <option value="pubsub">pubsub — Built-in Erlang pg Pub/Sub</option>
                <option value="redis">redis — RESP2 Redis Client</option>
                <option value="http_service">http_service — HTTP / Webhook RPC</option>
                <option value="custom">custom — Custom Provider Kind</option>
              </select>
            </div>

            {providerKind === 'custom' ? (
              <div className="field">
                <label className="field-label">Custom Provider Name</label>
                <input
                  className="input mono"
                  value={customProvider}
                  onChange={(e) => setCustomProvider(e.target.value)}
                  placeholder="postgres_rpc"
                  required
                />
              </div>
            ) : (
              <div className="field">
                <label className="field-label">Timeout (ms)</label>
                <input
                  type="number"
                  min={250}
                  max={60000}
                  className="input mono"
                  value={timeoutMs}
                  onChange={(e) => setTimeoutMs(Number(e.target.value))}
                />
              </div>
            )}
          </div>

          <div className="field">
            <label className="field-label">Description</label>
            <input
              className="input"
              value={description}
              onChange={(e) => setDescription(e.target.value)}
              placeholder="What capability does this custom binding expose to Workers?"
            />
          </div>

          <div className="form-row">
            <div className="field">
              <label className="field-label">
                Backend Endpoint {providerKind === 'redis' || providerKind === 'http_service' ? '(required)' : '(optional)'}
              </label>
              <input
                className="input mono"
                value={endpoint}
                onChange={(e) => setEndpoint(e.target.value)}
                placeholder={presetInfo?.endpointPlaceholder || 'http://service:8080/rpc'}
              />
            </div>
            <div className="field">
              <label className="field-label">Exposed Methods (comma-separated)</label>
              <input
                className="input mono"
                value={methodsText}
                onChange={(e) => setMethodsText(e.target.value)}
                placeholder="get, set, del, incr"
              />
            </div>
          </div>

          <div className="form-row">
            <div className="field">
              <label className="field-label">Default Config JSON (merged under worker config)</label>
              <textarea
                className="textarea mono"
                rows={4}
                value={defaultConfigJson}
                onChange={(e) => setDefaultConfigJson(e.target.value)}
              />
            </div>
            <div className="field">
              <label className="field-label">HTTP Headers JSON (for http_service)</label>
              <textarea
                className="textarea mono"
                rows={4}
                value={headersJson}
                onChange={(e) => setHeadersJson(e.target.value)}
              />
            </div>
          </div>

          {/* Optional JS Wrapper Shim */}
          <div className="field">
            <div className="field-label">
              <span className="flex-row">
                <Code2 size={13} color="#38bdf8" />
                Optional JS Wrapper Shim (<code className="mono">clientShim</code>)
              </span>
              <button
                type="button"
                className="btn btn-xs"
                onClick={() => setShowShim((s) => !s)}
              >
                {showShim ? 'Hide Editor' : 'Customize JS Shim'}
              </button>
            </div>
            {showShim && (
              <CodeEditor
                value={clientShim}
                onChange={setClientShim}
                minRows={8}
                placeholder={SHIM_PLACEHOLDER}
              />
            )}
          </div>

          {/* Live Auto-Generated wrangler.toml Snippet */}
          <div
            style={{
              background: 'var(--bg-input)',
              border: '1px solid var(--accent-border)',
              borderRadius: 12,
              padding: 14,
              display: 'flex',
              flexDirection: 'column',
              gap: 10,
            }}
          >
            <div className="flex-between" style={{ flexWrap: 'wrap' }}>
              <div className="flex-row">
                <Terminal size={14} color="#f6821f" />
                <span style={{ fontWeight: 600, fontSize: 13 }}>
                  Auto-Generated <code className="mono">wrangler.toml</code> Snippet
                </span>
              </div>
              <div className="flex-row">
                <input
                  className="input mono"
                  style={{ width: 140, padding: '4px 8px', fontSize: 11.5 }}
                  placeholder="env var name"
                  value={snippetVarName}
                  onChange={(e) => setSnippetVarName(e.target.value)}
                />
                <CopyButton text={wranglerSnippet} label="Copy TOML" size="xs" />
              </div>
            </div>

            <div className="code-block">
              <pre>{wranglerSnippet}</pre>
            </div>

            <div className="code-block">
              <div className="code-block-header">
                <span>Worker JS usage preview</span>
                <CopyButton text={usageSnippet} />
              </div>
              <pre>{usageSnippet}</pre>
            </div>
          </div>
        </div>

        <div className="drawer-footer">
          <button type="button" className="btn" disabled={submitting} onClick={onClose}>
            Cancel
          </button>
          <button type="submit" className="btn btn-primary" disabled={submitting}>
            <Save size={14} />
            {submitting ? 'Saving...' : editing ? 'Update Binding' : 'Create Custom Binding'}
          </button>
        </div>
      </form>
    </div>
  );
}
