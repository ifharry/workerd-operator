import { useState } from 'react';
import { Clock, Database, Layers, Plus, Rocket, Trash2, X } from 'lucide-react';
import type { CreateWorkerRequest, CustomBinding, WorkerBinding } from '../api/types';
import { NATIVE_BINDING_CATALOG } from '../utils/format';
import { CodeEditor } from './CodeEditor';

interface DeployWorkerDrawerProps {
  open: boolean;
  availableBindings: CustomBinding[];
  onClose: () => void;
  onDeploy: (req: CreateWorkerRequest) => Promise<void>;
}

const TEMPLATES: Record<string, { label: string; code: string }> = {
  custom: {
    label: 'Hello + KV + Custom',
    code: `export default {
  async fetch(request, env, ctx) {
    const url = new URL(request.url);
    console.log(\`[worker] \${request.method} \${url.pathname}\`);

    if (url.pathname === "/health") {
      return Response.json({ ok: true });
    }

    const hits = env.STATE ? await env.STATE.incr("hits", 1) : 1;
    const echo = env.ECHO ? await env.ECHO.ping() : { skipped: true };

    return Response.json({
      greeting: env.GREETING || "Hello from workerd-operator!",
      path: url.pathname,
      hits,
      echo,
    });
  },
};`,
  },
  fullNative: {
    label: 'Full Native (KV/D1/R2)',
    code: `export default {
  async fetch(request, env) {
    const url = new URL(request.url);
    const kvVal = env.APP_KV ? await env.APP_KV.get("feature:banner") : null;
    const dbRes = env.ORDERS_DB
      ? await env.ORDERS_DB.prepare("SELECT id, customer, status FROM orders LIMIT 5").all()
      : { results: [] };
    return Response.json({ path: url.pathname, kvVal, orders: dbRes.results });
  },
  async scheduled(controller, env, ctx) {
    console.log("Cron fired:", controller.cron);
  },
};`,
  },
  minimal: {
    label: 'Minimal Fetch',
    code: `export default {
  async fetch(request, env) {
    return Response.json({
      ok: true,
      url: request.url,
      method: request.method,
      env: env.APP_ENV || "development",
    });
  },
};`,
  },
};

interface NativeBindingDraft {
  id: string;
  type: string;
  name: string;
  primary: string;
  secondary: string;
  extraJson: string;
}

interface AttachedCustomBinding {
  id: string;
  varName: string;
  bindingType: string;
  configText: string;
}

function defaultDraftForType(type: string): Omit<NativeBindingDraft, 'id'> {
  switch (type) {
    case 'plain_text':
      return { type, name: 'GREETING', primary: 'Hello from workerd-operator!', secondary: '', extraJson: '' };
    case 'json':
      return { type, name: 'APP_CONFIG', primary: '{"featureX":true}', secondary: '', extraJson: '' };
    case 'kv_namespace':
      return { type, name: 'APP_KV', primary: 'app-kv-prod', secondary: '', extraJson: '' };
    case 'durable_object_namespace':
      return { type, name: 'CHAT_ROOM', primary: 'ChatRoom', secondary: '', extraJson: '{"enableSql":true}' };
    case 'r2_bucket':
      return { type, name: 'MEDIA_BUCKET', primary: 'media-assets', secondary: '', extraJson: '' };
    case 'd1':
      return { type, name: 'ORDERS_DB', primary: 'd1-orders-prod', secondary: 'orders-db', extraJson: '' };
    case 'queue':
      return { type, name: 'EMAIL_QUEUE', primary: 'email-jobs', secondary: '', extraJson: '' };
    case 'service':
      return { type, name: 'AUTH_SVC', primary: 'edge-auth-gateway', secondary: 'default', extraJson: '{"tier":"edge"}' };
    case 'analytics_engine':
      return { type, name: 'METRICS', primary: 'edge_requests', secondary: '', extraJson: '' };
    case 'hyperdrive':
      return { type, name: 'PG_POOL', primary: 'hd-analytics-pg', secondary: '', extraJson: '{"database":"analytics","host":"pg.db.svc","port":5432}' };
    case 'ratelimit':
      return { type, name: 'API_LIMITER', primary: 'rl-api', secondary: '100/60', extraJson: '' };
    case 'assets':
      return { type, name: 'ASSETS', primary: '/etc/workerd/assets', secondary: '', extraJson: '' };
    case 'crypto_key':
      return { type, name: 'HMAC_KEY', primary: 'raw', secondary: 'sign,verify', extraJson: '{"name":"HMAC","hash":"SHA-256"}' };
    case 'wasm_module':
      return { type, name: 'WASM_MOD', primary: 'module.wasm', secondary: '', extraJson: '' };
    case 'data_blob':
      return { type, name: 'STATIC_BIN', primary: 'aGVsbG8=', secondary: '', extraJson: '' };
    case 'text_blob':
      return { type, name: 'STATIC_TXT', primary: 'hello text blob', secondary: '', extraJson: '' };
    default:
      return { type, name: 'VAR', primary: '', secondary: '', extraJson: '' };
  }
}

function primaryPlaceholder(type: string): string {
  switch (type) {
    case 'plain_text': return 'String value';
    case 'json': return '{"key": "value"}';
    case 'kv_namespace': return 'Namespace ID (e.g. app-kv-prod)';
    case 'durable_object_namespace': return 'Class name (e.g. ChatRoom)';
    case 'r2_bucket': return 'Bucket name (e.g. media-assets)';
    case 'd1': return 'Database ID (e.g. d1-orders-prod)';
    case 'queue': return 'Queue name (e.g. email-jobs)';
    case 'service': return 'Target Worker name';
    case 'analytics_engine': return 'Dataset name (e.g. edge_requests)';
    case 'hyperdrive': return 'Hyperdrive ID';
    case 'ratelimit': return 'RateLimit namespace ID';
    case 'assets': return 'Assets directory';
    case 'crypto_key': return 'Key format (raw / jwk)';
    case 'wasm_module': return 'Module part name';
    case 'data_blob': return 'Base64 data';
    case 'text_blob': return 'Text content';
    default: return 'Value';
  }
}

function draftToWorkerBinding(d: NativeBindingDraft): WorkerBinding {
  const name = d.name.trim();
  const parsedExtra = (() => {
    if (!d.extraJson.trim()) return undefined;
    try {
      return JSON.parse(d.extraJson) as Record<string, unknown>;
    } catch {
      return undefined;
    }
  })();

  switch (d.type) {
    case 'plain_text':
      return { name, type: 'plain_text', text: d.primary };
    case 'text_blob':
      return { name, type: 'text_blob', text: d.primary };
    case 'json':
      return { name, type: 'json', json: d.primary || '{}' };
    case 'kv_namespace':
      return { name, type: 'kv_namespace', namespaceId: d.primary || 'default' };
    case 'durable_object_namespace':
      return {
        name,
        type: 'durable_object_namespace',
        className: d.primary || 'DurableObject',
        scriptName: d.secondary || undefined,
        enableSql: Boolean(parsedExtra?.enableSql),
      };
    case 'r2_bucket':
      return { name, type: 'r2_bucket', bucketName: d.primary || 'default', jurisdiction: d.secondary || undefined };
    case 'd1':
      return { name, type: 'd1', databaseId: d.primary || 'default', databaseName: d.secondary || d.primary || 'default' };
    case 'queue':
      return { name, type: 'queue', queueName: d.primary || 'default' };
    case 'service':
      return {
        name,
        type: 'service',
        service: d.primary || 'other-worker',
        entrypoint: d.secondary || undefined,
        props: parsedExtra,
      };
    case 'analytics_engine':
      return { name, type: 'analytics_engine', dataset: d.primary || 'default' };
    case 'hyperdrive':
      return { name, type: 'hyperdrive', id: d.primary || 'default', config: parsedExtra };
    case 'ratelimit': {
      const [lim, per] = (d.secondary || '100/60').split('/').map((n) => Number(n.trim()));
      return {
        name,
        type: 'ratelimit',
        namespaceId: d.primary || 'rl',
        simple: { limit: lim || 100, period: per || 60 },
      };
    }
    case 'assets':
      return { name, type: 'assets', directory: d.primary || '/etc/workerd/assets' };
    case 'crypto_key':
      return {
        name,
        type: 'crypto_key',
        cryptoKey: {
          format: d.primary || 'raw',
          usages: (d.secondary || 'sign').split(',').map((u) => u.trim()).filter(Boolean),
          algorithm: parsedExtra,
        },
      };
    case 'wasm_module':
      return { name, type: 'wasm_module', part: d.primary || 'module.wasm' };
    case 'data_blob':
      return { name, type: 'data_blob', data: d.primary };
    default:
      return { name, type: d.type, text: d.primary };
  }
}

export function DeployWorkerDrawer({
  open,
  availableBindings,
  onClose,
  onDeploy,
}: DeployWorkerDrawerProps) {
  const [name, setName] = useState('my-edge-worker');
  const [mainModule, setMainModule] = useState('index.js');
  const [compatibilityDate, setCompatibilityDate] = useState('2026-10-01');
  const [replicas, setReplicas] = useState(1);
  const [cronsText, setCronsText] = useState('');
  const [code, setCode] = useState(TEMPLATES.custom.code);
  const [nativeBindingType, setNativeBindingType] = useState('kv_namespace');
  const [nativeDrafts, setNativeDrafts] = useState<NativeBindingDraft[]>([
    { id: 'nb-1', ...defaultDraftForType('plain_text') },
  ]);
  const [customBindings, setCustomBindings] = useState<AttachedCustomBinding[]>([]);
  const [submitting, setSubmitting] = useState(false);
  const [error, setError] = useState<string | null>(null);

  if (!open) return null;

  const addNativeBinding = (typeToAdd: string) => {
    setNativeDrafts((prev) => [
      ...prev,
      { id: `nb-${Date.now()}-${Math.random().toString(36).slice(2, 5)}`, ...defaultDraftForType(typeToAdd) },
    ]);
  };

  const addCustomBinding = (cb?: CustomBinding) => {
    const target = cb || availableBindings[0];
    const bindingType = target?.binding_type || 'custom_echo';
    const defaultVar = bindingType
      .replace(/^custom_/, '')
      .replace(/[^a-zA-Z0-9_]/g, '_')
      .toUpperCase();
    const defaultCfg = target?.default_config ? JSON.stringify(target.default_config) : '{}';
    setCustomBindings((prev) => [
      ...prev,
      {
        id: `cb-${Date.now()}-${Math.random().toString(36).slice(2, 6)}`,
        varName: defaultVar || 'CUSTOM',
        bindingType,
        configText: defaultCfg,
      },
    ]);
  };

  const handleSubmit = async (e: React.FormEvent) => {
    e.preventDefault();
    setError(null);
    const trimmedName = name.trim().toLowerCase();
    if (!/^[a-z0-9][a-z0-9-]{0,61}[a-z0-9]?$/.test(trimmedName)) {
      setError('Worker name must be lowercase alphanumeric and hyphens (DNS-safe).');
      return;
    }
    if (!code.trim()) {
      setError('Worker JavaScript code cannot be empty.');
      return;
    }

    const bindings: WorkerBinding[] = [];
    for (const draft of nativeDrafts) {
      if (!draft.name.trim()) continue;
      bindings.push(draftToWorkerBinding(draft));
    }

    for (const cb of customBindings) {
      if (!cb.varName.trim()) continue;
      let parsedCfg: Record<string, unknown> = {};
      if (cb.configText.trim()) {
        try {
          parsedCfg = JSON.parse(cb.configText);
        } catch {
          setError(`Invalid JSON config for custom binding "${cb.varName}"`);
          return;
        }
      }
      bindings.push({
        name: cb.varName.trim(),
        type: cb.bindingType,
        config: parsedCfg,
      });
    }

    const crons = cronsText
      .split(',')
      .map((c) => c.trim())
      .filter(Boolean);

    setSubmitting(true);
    try {
      await onDeploy({
        name: trimmedName,
        code,
        main_module: mainModule.trim() || 'index.js',
        format: 'esm',
        compatibility_date: compatibilityDate.trim() || '2026-10-01',
        replicas: Math.max(1, Number(replicas) || 1),
        bindings,
        crons: crons.length > 0 ? crons : undefined,
      });
      onClose();
    } catch (err) {
      setError(err instanceof Error ? err.message : 'Failed to deploy Worker');
    } finally {
      setSubmitting(false);
    }
  };

  const selectableNativeTypes = NATIVE_BINDING_CATALOG.filter((m) => m.type !== 'secret_text');

  return (
    <div className="overlay-backdrop" onClick={() => !submitting && onClose()}>
      <form className="drawer" onSubmit={handleSubmit} onClick={(e) => e.stopPropagation()}>
        <div className="drawer-header">
          <div>
            <h2 className="card-title">
              <Rocket size={17} color="#f6821f" />
              Deploy / Upload Worker
            </h2>
            <p className="card-subtitle">
              Deploy a Cloudflare Worker with all native bindings, Cron Triggers, &amp; Erlang Custom Bindings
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

          <div className="form-row-3">
            <div className="field">
              <label className="field-label">Worker Name</label>
              <input
                className="input mono"
                value={name}
                onChange={(e) => setName(e.target.value)}
                placeholder="hello-worker"
                required
              />
            </div>
            <div className="field">
              <label className="field-label">Main Module</label>
              <input
                className="input mono"
                value={mainModule}
                onChange={(e) => setMainModule(e.target.value)}
                placeholder="index.js"
              />
            </div>
            <div className="form-row" style={{ gap: 8 }}>
              <div className="field">
                <label className="field-label">Compat Date</label>
                <input
                  className="input mono"
                  value={compatibilityDate}
                  onChange={(e) => setCompatibilityDate(e.target.value)}
                  placeholder="2026-10-01"
                />
              </div>
              <div className="field">
                <label className="field-label">Replicas</label>
                <input
                  type="number"
                  min={1}
                  max={20}
                  className="input mono"
                  value={replicas}
                  onChange={(e) => setReplicas(Number(e.target.value))}
                />
              </div>
            </div>
          </div>

          {/* Starter Templates & Code Editor */}
          <div className="field">
            <div className="field-label">
              <span>Worker ES Module Source</span>
              <div className="flex-row" style={{ gap: 6 }}>
                {Object.entries(TEMPLATES).map(([k, tpl]) => (
                  <button
                    key={k}
                    type="button"
                    className="btn btn-xs"
                    onClick={() => setCode(tpl.code)}
                  >
                    {tpl.label}
                  </button>
                ))}
              </div>
            </div>
            <CodeEditor
              value={code}
              onChange={setCode}
              minRows={11}
              allowFileUpload
              onFileLoaded={(filename) => {
                setMainModule(filename);
                if (name === 'my-edge-worker') {
                  const base = filename
                    .replace(/\.[^.]+$/, '')
                    .toLowerCase()
                    .replace(/[^a-z0-9-]+/g, '-');
                  if (base) setName(base);
                }
              }}
            />
          </div>

          {/* All Native Cloudflare Bindings */}
          <div className="field">
            <div className="field-label" style={{ flexWrap: 'wrap' }}>
              <span className="flex-row">
                <Database size={13} color="#38bdf8" />
                Native Cloudflare Bindings (KV, DO, R2, D1, Queue, Service, RateLimit, Assets, ...)
              </span>
              <div className="flex-row" style={{ gap: 6 }}>
                <select
                  className="select mono"
                  style={{ width: 195, padding: '3px 8px', fontSize: 11.5 }}
                  value={nativeBindingType}
                  onChange={(e) => setNativeBindingType(e.target.value)}
                >
                  {selectableNativeTypes.map((m) => (
                    <option key={m.type} value={m.type}>
                      {m.label} ({m.type})
                    </option>
                  ))}
                </select>
                <button
                  type="button"
                  className="btn btn-xs"
                  onClick={() => addNativeBinding(nativeBindingType)}
                >
                  <Plus size={12} /> Add
                </button>
              </div>
            </div>

            {nativeDrafts.length === 0 ? (
              <div className="text-xs text-muted">No native bindings added yet.</div>
            ) : (
              <div style={{ display: 'flex', flexDirection: 'column', gap: 8 }}>
                {nativeDrafts.map((row) => {
                  const needsSecondary = ['durable_object_namespace', 'd1', 'service', 'ratelimit', 'r2_bucket', 'crypto_key'].includes(row.type);
                  const needsExtra = ['service', 'hyperdrive', 'durable_object_namespace', 'crypto_key'].includes(row.type);
                  return (
                    <div
                      key={row.id}
                      style={{
                        background: 'var(--bg-input)',
                        border: '1px solid var(--border-subtle)',
                        borderRadius: 8,
                        padding: 9,
                        display: 'flex',
                        flexDirection: 'column',
                        gap: 6,
                      }}
                    >
                      <div className="flex-row">
                        <span className="badge badge-blue mono" style={{ flexShrink: 0 }}>
                          {row.type}
                        </span>
                        <input
                          className="input mono"
                          style={{ flex: 0.7 }}
                          placeholder="ENV_NAME"
                          value={row.name}
                          onChange={(e) =>
                            setNativeDrafts((prev) =>
                              prev.map((r) => (r.id === row.id ? { ...r, name: e.target.value } : r))
                            )
                          }
                        />
                        <input
                          className="input mono"
                          style={{ flex: 1.2 }}
                          placeholder={primaryPlaceholder(row.type)}
                          value={row.primary}
                          onChange={(e) =>
                            setNativeDrafts((prev) =>
                              prev.map((r) => (r.id === row.id ? { ...r, primary: e.target.value } : r))
                            )
                          }
                        />
                        <button
                          type="button"
                          className="btn btn-xs btn-ghost"
                          onClick={() => setNativeDrafts((prev) => prev.filter((r) => r.id !== row.id))}
                        >
                          <Trash2 size={13} />
                        </button>
                      </div>
                      {(needsSecondary || needsExtra) && (
                        <div className="form-row" style={{ gap: 6 }}>
                          {needsSecondary && (
                            <input
                              className="input mono"
                              style={{ fontSize: 11.5, padding: '5px 9px' }}
                              placeholder={
                                row.type === 'service'
                                  ? 'Entrypoint (optional)'
                                  : row.type === 'ratelimit'
                                    ? 'limit/period (e.g. 100/60)'
                                    : row.type === 'd1'
                                      ? 'Database name'
                                      : row.type === 'durable_object_namespace'
                                        ? 'Target script (optional)'
                                        : 'Secondary option'
                              }
                              value={row.secondary}
                              onChange={(e) =>
                                setNativeDrafts((prev) =>
                                  prev.map((r) =>
                                    r.id === row.id ? { ...r, secondary: e.target.value } : r
                                  )
                                )
                              }
                            />
                          )}
                          {needsExtra && (
                            <input
                              className="input mono"
                              style={{ fontSize: 11.5, padding: '5px 9px' }}
                              placeholder={
                                row.type === 'service'
                                  ? 'Props JSON (e.g. {"tier":"pro"})'
                                  : 'Extra JSON config'
                              }
                              value={row.extraJson}
                              onChange={(e) =>
                                setNativeDrafts((prev) =>
                                  prev.map((r) =>
                                    r.id === row.id ? { ...r, extraJson: e.target.value } : r
                                  )
                                )
                              }
                            />
                          )}
                        </div>
                      )}
                    </div>
                  );
                })}
              </div>
            )}
          </div>

          {/* Cron Triggers */}
          <div className="field">
            <label className="field-label">
              <span className="flex-row">
                <Clock size={13} color="#f59e0b" />
                Cron Triggers (optional, comma-separated 5-field expressions)
              </span>
            </label>
            <input
              className="input mono"
              value={cronsText}
              onChange={(e) => setCronsText(e.target.value)}
              placeholder="*/5 * * * *, 0 * * * *"
            />
          </div>

          {/* Attach Custom Bindings */}
          <div className="field">
            <div className="field-label">
              <span className="flex-row">
                <Layers size={13} color="#a78bfa" />
                Attach Registered Custom Bindings (Erlang RPC)
              </span>
              <button type="button" className="btn btn-xs" onClick={() => addCustomBinding()}>
                <Plus size={12} /> Attach Binding
              </button>
            </div>

            {availableBindings.length > 0 && (
              <div className="flex-wrap" style={{ marginBottom: 6 }}>
                <span className="text-xs text-muted" style={{ alignSelf: 'center' }}>
                  Quick add:
                </span>
                {availableBindings.map((b) => (
                  <button
                    key={b.name}
                    type="button"
                    className="method-chip"
                    onClick={() => addCustomBinding(b)}
                  >
                    + {b.binding_type} ({b.provider_kind})
                  </button>
                ))}
              </div>
            )}

            {customBindings.length === 0 ? (
              <div className="text-xs text-muted">
                No Custom Bindings attached yet. Click any binding chip above to expose it on{' '}
                <code className="mono">env.&lt;NAME&gt;</code>.
              </div>
            ) : (
              <div style={{ display: 'flex', flexDirection: 'column', gap: 10 }}>
                {customBindings.map((cb) => (
                  <div
                    key={cb.id}
                    style={{
                      background: 'var(--bg-input)',
                      border: '1px solid var(--border-subtle)',
                      borderRadius: 8,
                      padding: 10,
                      display: 'flex',
                      flexDirection: 'column',
                      gap: 8,
                    }}
                  >
                    <div className="flex-row">
                      <input
                        className="input mono"
                        style={{ flex: 0.9 }}
                        placeholder="env var (e.g. ECHO)"
                        value={cb.varName}
                        onChange={(e) =>
                          setCustomBindings((prev) =>
                            prev.map((x) => (x.id === cb.id ? { ...x, varName: e.target.value } : x))
                          )
                        }
                      />
                      <select
                        className="select mono"
                        style={{ flex: 1.1 }}
                        value={cb.bindingType}
                        onChange={(e) =>
                          setCustomBindings((prev) =>
                            prev.map((x) =>
                              x.id === cb.id ? { ...x, bindingType: e.target.value } : x
                            )
                          )
                        }
                      >
                        {availableBindings.map((ab) => (
                          <option key={ab.name} value={ab.binding_type}>
                            {ab.binding_type} ({ab.provider_kind})
                          </option>
                        ))}
                        {!availableBindings.some((ab) => ab.binding_type === cb.bindingType) && (
                          <option value={cb.bindingType}>{cb.bindingType}</option>
                        )}
                      </select>
                      <button
                        type="button"
                        className="btn btn-xs btn-ghost"
                        onClick={() =>
                          setCustomBindings((prev) => prev.filter((x) => x.id !== cb.id))
                        }
                      >
                        <Trash2 size={13} />
                      </button>
                    </div>
                    <input
                      className="input mono"
                      placeholder='Config JSON, e.g. {"prefix": "demo:"}'
                      value={cb.configText}
                      onChange={(e) =>
                        setCustomBindings((prev) =>
                          prev.map((x) =>
                            x.id === cb.id ? { ...x, configText: e.target.value } : x
                          )
                        )
                      }
                    />
                  </div>
                ))}
              </div>
            )}
          </div>
        </div>

        <div className="drawer-footer">
          <button type="button" className="btn" disabled={submitting} onClick={onClose}>
            Cancel
          </button>
          <button type="submit" className="btn btn-primary" disabled={submitting}>
            <Rocket size={14} />
            {submitting ? 'Deploying...' : 'Deploy Worker'}
          </button>
        </div>
      </form>
    </div>
  );
}
