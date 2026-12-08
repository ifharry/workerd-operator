import { useEffect, useMemo, useState } from 'react';
import {
  CheckCircle2,
  Cpu,
  Edit3,
  Layers,
  Play,
  Plus,
  Search,
  Terminal,
  Trash2,
  XCircle,
} from 'lucide-react';
import { api } from '../api/client';
import type {
  BindingTestResponse,
  CreateBindingRequest,
  CustomBinding,
} from '../api/types';
import {
  generateWorkerUsageSnippet,
  generateWranglerBindingSnippet,
  getSampleArgsForMethod,
} from '../utils/format';
import { BindingDrawer } from './BindingDrawer';
import { CopyButton } from './CopyButton';
import { JsonView } from './JsonView';

interface BindingsPageProps {
  bindings: CustomBinding[];
  loading: boolean;
  preselectedBindingType?: string | null;
  onSaveBinding: (req: CreateBindingRequest, isEdit: boolean) => Promise<void>;
  onDeleteBinding: (name: string) => Promise<void>;
  onNotify: (type: 'success' | 'error' | 'info', title: string, detail?: string) => void;
}

interface RpcHistoryEntry {
  id: string;
  bindingType: string;
  method: string;
  ok: boolean;
  durationMs: number;
  timestamp: string;
}

function providerBadgeClass(kind: string): string {
  switch (kind) {
    case 'echo':
      return 'badge-blue';
    case 'kv':
      return 'badge-green';
    case 'pubsub':
      return 'badge-purple';
    case 'redis':
      return 'badge-red';
    case 'http_service':
      return 'badge-orange';
    default:
      return 'badge-slate';
  }
}

export function BindingsPage({
  bindings,
  loading,
  preselectedBindingType,
  onSaveBinding,
  onDeleteBinding,
  onNotify,
}: BindingsPageProps) {
  const [search, setSearch] = useState('');
  const [drawerOpen, setDrawerOpen] = useState(false);
  const [editingBinding, setEditingBinding] = useState<CustomBinding | null>(null);
  const [snippetModal, setSnippetModal] = useState<CustomBinding | null>(null);
  const [confirmDelete, setConfirmDelete] = useState<string | null>(null);

  // Interactive Erlang RPC Tester state
  const [selectedType, setSelectedType] = useState<string>('');
  const [rpcMethod, setRpcMethod] = useState('ping');
  const [rpcArgsJson, setRpcArgsJson] = useState('[]');
  const [rpcConfigJson, setRpcConfigJson] = useState('{}');
  const [testing, setTesting] = useState(false);
  const [testResult, setTestResult] = useState<BindingTestResponse | null>(null);
  const [testError, setTestError] = useState<string | null>(null);
  const [history, setHistory] = useState<RpcHistoryEntry[]>([]);

  const selectedBinding = useMemo(
    () =>
      bindings.find((b) => b.binding_type === selectedType || b.name === selectedType) ??
      bindings[0] ??
      null,
    [bindings, selectedType]
  );

  // Sync selection on initial load or when jumped from Worker Detail
  useEffect(() => {
    if (preselectedBindingType && bindings.some((b) => b.binding_type === preselectedBindingType)) {
      selectForTester(bindings.find((b) => b.binding_type === preselectedBindingType)!);
      return;
    }
    if (!selectedType && bindings.length > 0) {
      selectForTester(bindings[0]);
    }
  }, [bindings, preselectedBindingType]);

  function selectForTester(b: CustomBinding, methodOverride?: string) {
    setSelectedType(b.binding_type);
    const m = methodOverride || b.methods?.[0] || 'ping';
    setRpcMethod(m);
    const sampleArgs = getSampleArgsForMethod(b.provider_kind, m);
    setRpcArgsJson(JSON.stringify(sampleArgs, null, 2));
    setRpcConfigJson(JSON.stringify(b.default_config ?? {}, null, 2));
    setTestError(null);
  }

  const filtered = useMemo(() => {
    const q = search.trim().toLowerCase();
    if (!q) return bindings;
    return bindings.filter(
      (b) =>
        b.name.toLowerCase().includes(q) ||
        b.binding_type.toLowerCase().includes(q) ||
        b.provider_kind.toLowerCase().includes(q) ||
        (b.description || '').toLowerCase().includes(q)
    );
  }, [bindings, search]);

  const handleInvokeRpc = async (e: React.FormEvent) => {
    e.preventDefault();
    if (!selectedBinding) return;
    setTestError(null);

    let args: unknown[];
    try {
      const parsed = JSON.parse(rpcArgsJson || '[]');
      if (!Array.isArray(parsed)) {
        setTestError('Arguments must be a JSON array, e.g. ["hello", 42]');
        return;
      }
      args = parsed;
    } catch {
      setTestError('Invalid JSON in Args array.');
      return;
    }

    let config: Record<string, unknown> = {};
    if (rpcConfigJson.trim()) {
      try {
        config = JSON.parse(rpcConfigJson);
      } catch {
        setTestError('Invalid JSON in Binding Config object.');
        return;
      }
    }

    setTesting(true);
    try {
      const res = await api.testBinding(selectedBinding.binding_type, {
        method: rpcMethod.trim(),
        args,
        config,
        worker: 'web-ui-tester',
        binding_name: selectedBinding.binding_type.replace(/^custom_/, '').toUpperCase(),
      });
      setTestResult(res);
      setHistory((prev) => [
        {
          id: `${Date.now()}`,
          bindingType: selectedBinding.binding_type,
          method: rpcMethod.trim(),
          ok: res.ok,
          durationMs: res.duration_ms,
          timestamp: new Date().toLocaleTimeString('en-US', { hour12: false }),
        },
        ...prev.slice(0, 6),
      ]);
    } catch (err) {
      const msg = err instanceof Error ? err.message : String(err);
      setTestError(msg);
      onNotify('error', 'Erlang RPC call failed', msg);
    } finally {
      setTesting(false);
    }
  };

  return (
    <>
      <div className="grid-sidebar-split">
        {/* LEFT: Custom Bindings Registry */}
        <div className="card">
          <div className="card-header" style={{ flexWrap: 'wrap' }}>
            <div>
              <h2 className="card-title">
                <Layers size={16} color="#a78bfa" />
                Custom Bindings Registry ({bindings.length})
              </h2>
              <p className="card-subtitle">
                Kubernetes <code className="mono">CustomBinding</code> CRDs &amp; built-in Erlang/OTP providers
              </p>
            </div>
            <div className="flex-row" style={{ flexWrap: 'wrap' }}>
              <div style={{ position: 'relative', minWidth: 190 }}>
                <Search
                  size={14}
                  style={{
                    position: 'absolute',
                    left: 10,
                    top: '50%',
                    transform: 'translateY(-50%)',
                    color: 'var(--text-muted)',
                  }}
                />
                <input
                  className="input"
                  style={{ paddingLeft: 32 }}
                  placeholder="Filter bindings..."
                  value={search}
                  onChange={(e) => setSearch(e.target.value)}
                />
              </div>
              <button
                type="button"
                className="btn btn-primary"
                onClick={() => {
                  setEditingBinding(null);
                  setDrawerOpen(true);
                }}
              >
                <Plus size={15} /> Create Binding
              </button>
            </div>
          </div>

          <div className="card-body" style={{ display: 'flex', flexDirection: 'column', gap: 12 }}>
            {loading && bindings.length === 0 ? (
              <div className="empty-state">Loading Custom Bindings...</div>
            ) : filtered.length === 0 ? (
              <div className="empty-state">
                <Layers size={26} color="#64748b" />
                <div>No Custom Bindings match your filter.</div>
              </div>
            ) : (
              filtered.map((b) => {
                const isSelected = selectedBinding?.binding_type === b.binding_type;
                return (
                  <div
                    key={`${b.namespace}/${b.name}/${b.binding_type}`}
                    className={`binding-card ${isSelected ? 'selected' : ''}`}
                  >
                    <div className="flex-between" style={{ flexWrap: 'wrap' }}>
                      <div className="flex-row" style={{ flexWrap: 'wrap' }}>
                        <span style={{ fontWeight: 700, fontSize: 14.5 }}>{b.name}</span>
                        <span className="badge badge-purple mono">{b.binding_type}</span>
                        <span className={`badge mono ${providerBadgeClass(b.provider_kind)}`}>
                          {b.provider_kind}
                        </span>
                        {b.builtin ? (
                          <span className="badge badge-slate">Built-in</span>
                        ) : (
                          <span className="badge badge-orange">CRD</span>
                        )}
                      </div>
                      <span className={`badge ${b.registered ? 'badge-green' : 'badge-amber'}`}>
                        <span className={`dot ${b.registered ? 'dot-green' : 'dot-amber'}`} />
                        {b.registered ? 'Registered' : 'Pending'}
                      </span>
                    </div>

                    {b.description && (
                      <div className="text-sm text-secondary">{b.description}</div>
                    )}

                    <div className="flex-between text-xs text-muted mono" style={{ flexWrap: 'wrap' }}>
                      <span>ns: {b.namespace || 'workerd-system'}</span>
                      <span>
                        endpoint:{' '}
                        <strong style={{ color: 'var(--text-secondary)', fontWeight: 500 }}>
                          {b.endpoint || 'erlang-rpc internal'}
                        </strong>
                      </span>
                    </div>

                    {b.methods && b.methods.length > 0 && (
                      <div className="flex-wrap" style={{ alignItems: 'center' }}>
                        <span className="text-xs text-muted">Methods:</span>
                        {b.methods.map((m) => (
                          <button
                            key={m}
                            type="button"
                            className={`method-chip ${
                              isSelected && rpcMethod === m ? 'active' : ''
                            }`}
                            title={`Test ${b.binding_type}.${m}() in Erlang RPC Tester`}
                            onClick={() => selectForTester(b, m)}
                          >
                            {m}()
                          </button>
                        ))}
                      </div>
                    )}

                    <div
                      className="flex-between"
                      style={{
                        borderTop: '1px solid var(--border-subtle)',
                        paddingTop: 10,
                        marginTop: 2,
                        flexWrap: 'wrap',
                      }}
                    >
                      <div className="flex-row">
                        <button
                          type="button"
                          className="btn btn-xs"
                          onClick={() => selectForTester(b)}
                        >
                          <Play size={12} color="#f6821f" /> Test RPC
                        </button>
                        <button
                          type="button"
                          className="btn btn-xs"
                          onClick={() => setSnippetModal(b)}
                        >
                          <Terminal size={12} color="#38bdf8" /> wrangler.toml
                        </button>
                      </div>

                      {!b.builtin && (
                        <div className="flex-row">
                          <button
                            type="button"
                            className="btn btn-xs"
                            onClick={() => {
                              setEditingBinding(b);
                              setDrawerOpen(true);
                            }}
                          >
                            <Edit3 size={12} /> Edit
                          </button>
                          <button
                            type="button"
                            className="btn btn-xs btn-danger"
                            onClick={() => setConfirmDelete(b.name)}
                          >
                            <Trash2 size={12} />
                          </button>
                        </div>
                      )}
                    </div>
                  </div>
                );
              })
            )}
          </div>
        </div>

        {/* RIGHT: Interactive Erlang RPC Tester */}
        <div className="card" style={{ position: 'sticky', top: 76 }}>
          <div className="card-header">
            <div>
              <h2 className="card-title">
                <Cpu size={16} color="#38bdf8" />
                Interactive Erlang RPC Tester
              </h2>
              <p className="card-subtitle">
                Execute <code className="mono">binding.invoke</code> directly against <code className="mono">workerd-rpc</code>
              </p>
            </div>
            {testResult && (
              <span className="badge badge-blue mono">{testResult.duration_ms} ms</span>
            )}
          </div>

          <form
            className="card-body"
            onSubmit={handleInvokeRpc}
            style={{ display: 'flex', flexDirection: 'column', gap: 14 }}
          >
            <div className="field">
              <label className="field-label">Custom Binding</label>
              <select
                className="select mono"
                value={selectedBinding?.binding_type || ''}
                onChange={(e) => {
                  const found = bindings.find((b) => b.binding_type === e.target.value);
                  if (found) selectForTester(found);
                }}
              >
                {bindings.map((b) => (
                  <option key={b.name} value={b.binding_type}>
                    {b.binding_type} ({b.provider_kind}) — {b.name}
                  </option>
                ))}
              </select>
            </div>

            {selectedBinding && selectedBinding.methods?.length > 0 && (
              <div className="flex-wrap">
                {selectedBinding.methods.map((m) => (
                  <button
                    key={m}
                    type="button"
                    className={`method-chip ${rpcMethod === m ? 'active' : ''}`}
                    onClick={() => {
                      setRpcMethod(m);
                      setRpcArgsJson(
                        JSON.stringify(
                          getSampleArgsForMethod(selectedBinding.provider_kind, m),
                          null,
                          2
                        )
                      );
                    }}
                  >
                    {m}
                  </button>
                ))}
              </div>
            )}

            <div className="field">
              <label className="field-label">Method Name</label>
              <input
                className="input mono"
                value={rpcMethod}
                onChange={(e) => setRpcMethod(e.target.value)}
                placeholder="echo"
                required
              />
            </div>

            <div className="field">
              <label className="field-label">
                <span>Arguments (JSON Array)</span>
                <span className="mono text-xs text-muted">args: [...]</span>
              </label>
              <textarea
                className="textarea mono"
                rows={4}
                value={rpcArgsJson}
                onChange={(e) => setRpcArgsJson(e.target.value)}
                placeholder='["hello", {"count": 1}]'
              />
            </div>

            <div className="field">
              <label className="field-label">
                <span>Per-Call Config Override (JSON Object)</span>
              </label>
              <textarea
                className="textarea mono"
                rows={2}
                value={rpcConfigJson}
                onChange={(e) => setRpcConfigJson(e.target.value)}
                placeholder='{"prefix": "demo:"}'
              />
            </div>

            {testError && (
              <div
                className="banner-warn"
                style={{
                  background: 'var(--rose-soft)',
                  borderColor: 'rgba(244,63,94,0.35)',
                  color: '#fda4af',
                }}
              >
                <span>{testError}</span>
              </div>
            )}

            <button
              type="submit"
              className="btn btn-primary"
              disabled={testing || !selectedBinding}
            >
              <Play size={14} />
              {testing ? 'Invoking Erlang RPC...' : 'Invoke Erlang RPC'}
            </button>

            {testResult && (
              <div style={{ display: 'flex', flexDirection: 'column', gap: 10 }}>
                <div className="flex-between">
                  <div className="flex-row">
                    {testResult.ok ? (
                      <span className="badge badge-green">
                        <CheckCircle2 size={12} /> ok: true
                      </span>
                    ) : (
                      <span className="badge badge-red">
                        <XCircle size={12} /> ok: false
                      </span>
                    )}
                    <span className="badge badge-blue mono">
                      RPC RTT: {testResult.duration_ms} ms
                    </span>
                  </div>
                </div>
                <JsonView
                  title={testResult.ok ? 'Erlang RPC Result' : 'Erlang RPC Error'}
                  value={testResult.ok ? testResult.result : testResult.error ?? testResult}
                  maxHeight={260}
                />
              </div>
            )}

            {history.length > 0 && (
              <div style={{ borderTop: '1px solid var(--border-subtle)', paddingTop: 12 }}>
                <div className="text-xs text-muted" style={{ marginBottom: 6 }}>
                  Recent RPC Invocations
                </div>
                <div style={{ display: 'flex', flexDirection: 'column', gap: 5 }}>
                  {history.map((h) => (
                    <div
                      key={h.id}
                      className="flex-between text-xs mono"
                      style={{
                        background: 'var(--bg-input)',
                        padding: '5px 9px',
                        borderRadius: 6,
                      }}
                    >
                      <span>
                        <span style={{ color: h.ok ? '#6ee7b7' : '#fda4af' }}>
                          {h.ok ? 'OK' : 'ERR'}
                        </span>{' '}
                        {h.bindingType}.{h.method}()
                      </span>
                      <span className="text-muted">
                        {h.durationMs}ms • {h.timestamp}
                      </span>
                    </div>
                  ))}
                </div>
              </div>
            )}
          </form>
        </div>
      </div>

      {/* Create / Edit Binding Drawer */}
      <BindingDrawer
        open={drawerOpen}
        editing={editingBinding}
        onClose={() => setDrawerOpen(false)}
        onSave={onSaveBinding}
      />

      {/* Wrangler Snippet Modal */}
      {snippetModal && (
        <div className="modal-center" onClick={() => setSnippetModal(null)}>
          <div
            className="modal-box"
            style={{ width: 'min(620px, 95vw)' }}
            onClick={(e) => e.stopPropagation()}
          >
            <div className="card-header">
              <div>
                <h3 className="card-title">
                  <Terminal size={15} color="#f6821f" />
                  Bind <code className="mono">{snippetModal.binding_type}</code> in Wrangler
                </h3>
                <p className="card-subtitle">
                  Add this block to <code className="mono">wrangler.toml</code> and deploy with <code className="mono">wrangler deploy</code>
                </p>
              </div>
              <button type="button" className="btn btn-xs" onClick={() => setSnippetModal(null)}>
                Close
              </button>
            </div>
            <div className="card-body" style={{ display: 'flex', flexDirection: 'column', gap: 12 }}>
              <div className="code-block">
                <div className="code-block-header">
                  <span>wrangler.toml</span>
                  <CopyButton text={generateWranglerBindingSnippet(snippetModal)} />
                </div>
                <pre>{generateWranglerBindingSnippet(snippetModal)}</pre>
              </div>
              <div className="code-block">
                <div className="code-block-header">
                  <span>Worker ES Module Usage</span>
                  <CopyButton text={generateWorkerUsageSnippet(snippetModal)} />
                </div>
                <pre>{generateWorkerUsageSnippet(snippetModal)}</pre>
              </div>
            </div>
          </div>
        </div>
      )}

      {/* Delete Confirmation Modal */}
      {confirmDelete && (
        <div className="modal-center" onClick={() => setConfirmDelete(null)}>
          <div className="modal-box" onClick={(e) => e.stopPropagation()}>
            <div className="card-header">
              <h3 className="card-title">Delete Custom Binding</h3>
            </div>
            <div className="card-body">
              <p style={{ marginTop: 0 }}>
                Delete <code className="mono">CustomBinding</code>{' '}
                <code className="badge badge-purple mono">{confirmDelete}</code>? It will be
                unregistered from the Erlang RPC hub.
              </p>
              <div className="flex-row" style={{ justifyContent: 'flex-end', marginTop: 18 }}>
                <button
                  type="button"
                  className="btn"
                  onClick={() => setConfirmDelete(null)}
                >
                  Cancel
                </button>
                <button
                  type="button"
                  className="btn btn-danger"
                  onClick={async () => {
                    await onDeleteBinding(confirmDelete);
                    setConfirmDelete(null);
                  }}
                >
                  <Trash2 size={14} /> Delete Binding
                </button>
              </div>
            </div>
          </div>
        </div>
      )}
    </>
  );
}
