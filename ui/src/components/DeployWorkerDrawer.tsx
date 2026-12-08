import { useState } from 'react';
import { Layers, Plus, Rocket, Trash2, X } from 'lucide-react';
import type { CreateWorkerRequest, CustomBinding, WorkerBinding } from '../api/types';
import { CodeEditor } from './CodeEditor';

interface DeployWorkerDrawerProps {
  open: boolean;
  availableBindings: CustomBinding[];
  onClose: () => void;
  onDeploy: (req: CreateWorkerRequest) => Promise<void>;
}

const TEMPLATES: Record<string, { label: string; code: string }> = {
  custom: {
    label: 'Hello + Custom Bindings',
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
  router: {
    label: 'JSON REST API',
    code: `export default {
  async fetch(request, env) {
    const url = new URL(request.url);
    if (request.method === "POST" && url.pathname === "/echo") {
      const body = await request.json().catch(() => ({}));
      return Response.json({ echoed: body, timestamp: Date.now() }, { status: 201 });
    }
    return Response.json({
      service: "edge-api",
      routes: ["GET /", "POST /echo"],
    });
  },
};`,
  },
};

interface PlainVarRow {
  id: string;
  name: string;
  value: string;
}

interface AttachedCustomBinding {
  id: string;
  varName: string;
  bindingType: string;
  configText: string;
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
  const [code, setCode] = useState(TEMPLATES.custom.code);
  const [plainVars, setPlainVars] = useState<PlainVarRow[]>([
    { id: 'v1', name: 'GREETING', value: 'Hello from workerd-operator!' },
  ]);
  const [customBindings, setCustomBindings] = useState<AttachedCustomBinding[]>([]);
  const [submitting, setSubmitting] = useState(false);
  const [error, setError] = useState<string | null>(null);

  if (!open) return null;

  const addVar = () => {
    setPlainVars((prev) => [...prev, { id: `v-${Date.now()}`, name: '', value: '' }]);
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
    for (const row of plainVars) {
      if (row.name.trim()) {
        bindings.push({
          name: row.name.trim(),
          type: 'plain_text',
          text: row.value,
        });
      }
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
      });
      onClose();
    } catch (err) {
      setError(err instanceof Error ? err.message : 'Failed to deploy Worker');
    } finally {
      setSubmitting(false);
    }
  };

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
              Create or update a Cloudflare Worker directly on your Kubernetes cluster
            </p>
          </div>
          <button type="button" className="btn btn-ghost btn-sm" onClick={onClose}>
            <X size={16} />
          </button>
        </div>

        <div className="drawer-body">
          {error && (
            <div className="banner-warn" style={{ background: 'var(--rose-soft)', borderColor: 'rgba(244,63,94,0.35)', color: '#fda4af' }}>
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
              minRows={13}
              allowFileUpload
              onFileLoaded={(filename) => {
                setMainModule(filename);
                if (name === 'my-edge-worker') {
                  const base = filename.replace(/\.[^.]+$/, '').toLowerCase().replace(/[^a-z0-9-]+/g, '-');
                  if (base) setName(base);
                }
              }}
            />
          </div>

          {/* Plain Text Environment Variables */}
          <div className="field">
            <div className="field-label">
              <span>Plain Text Environment Variables (<code className="mono">plain_text</code>)</span>
              <button type="button" className="btn btn-xs" onClick={addVar}>
                <Plus size={12} /> Add Var
              </button>
            </div>
            {plainVars.length === 0 ? (
              <div className="text-xs text-muted">No plain text variables configured.</div>
            ) : (
              <div style={{ display: 'flex', flexDirection: 'column', gap: 8 }}>
                {plainVars.map((row) => (
                  <div key={row.id} className="flex-row">
                    <input
                      className="input mono"
                      style={{ flex: 0.9 }}
                      placeholder="VAR_NAME"
                      value={row.name}
                      onChange={(e) =>
                        setPlainVars((prev) =>
                          prev.map((r) => (r.id === row.id ? { ...r, name: e.target.value } : r))
                        )
                      }
                    />
                    <input
                      className="input"
                      style={{ flex: 1.4 }}
                      placeholder="value"
                      value={row.value}
                      onChange={(e) =>
                        setPlainVars((prev) =>
                          prev.map((r) => (r.id === row.id ? { ...r, value: e.target.value } : r))
                        )
                      }
                    />
                    <button
                      type="button"
                      className="btn btn-xs btn-ghost"
                      onClick={() => setPlainVars((prev) => prev.filter((r) => r.id !== row.id))}
                    >
                      <Trash2 size={13} />
                    </button>
                  </div>
                ))}
              </div>
            )}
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
                No Custom Bindings attached yet. Click any binding chip above to expose it on <code className="mono">env.&lt;NAME&gt;</code>.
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
