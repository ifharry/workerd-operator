import { useCallback, useEffect, useMemo, useRef, useState } from 'react';
import {
  ArrowLeft,
  Code2,
  ExternalLink,
  KeyRound,
  Layers,
  Pause,
  Play,
  Plus,
  Radio,
  RefreshCw,
  Rocket,
  Send,
  Trash2,
} from 'lucide-react';
import { api, isDemoMode } from '../api/client';
import { mockApi } from '../api/mock';
import type {
  InvokeWorkerResponse,
  TraceItem,
  WorkerDetail,
} from '../api/types';
import {
  buildCurlCommand,
  formatRelativeTime,
  formatTimeHms,
  getBindingBadgeClass,
  isStandardBindingType,
  shortVersion,
  summarizeBindingConfig,
  tryFormatJson,
} from '../utils/format';
import { CodeEditor } from './CodeEditor';
import { CopyButton } from './CopyButton';
import { JsonView } from './JsonView';

interface WorkerDetailPageProps {
  workerName: string;
  initialTab?: 'invoke' | 'bindings' | 'logs' | 'code';
  onBack: () => void;
  onWorkerMutated: () => void;
  onTestBindingType: (bindingType: string) => void;
  onNotify: (type: 'success' | 'error' | 'info', title: string, detail?: string) => void;
}

interface HeaderRow {
  id: string;
  key: string;
  value: string;
}

export function WorkerDetailPage({
  workerName,
  initialTab = 'invoke',
  onBack,
  onWorkerMutated,
  onTestBindingType,
  onNotify,
}: WorkerDetailPageProps) {
  const initialDemoWorker = isDemoMode() ? mockApi.getWorkerSync(workerName) : null;
  const [tab, setTab] = useState<'invoke' | 'bindings' | 'logs' | 'code'>(initialTab);
  const [worker, setWorker] = useState<WorkerDetail | null>(initialDemoWorker);
  const [loading, setLoading] = useState(!initialDemoWorker);
  const [loadError, setLoadError] = useState<string | null>(null);

  // Invoke Playground state
  const [method, setMethod] = useState('GET');
  const [path, setPath] = useState('/');
  const [reqSubTab, setReqSubTab] = useState<'headers' | 'body' | 'curl'>('headers');
  const [headers, setHeaders] = useState<HeaderRow[]>([
    { id: 'h1', key: 'Accept', value: 'application/json' },
  ]);
  const [reqBody, setReqBody] = useState('{\n  "hello": "workerd-operator"\n}');
  const [invoking, setInvoking] = useState(false);
  const [invokeRes, setInvokeRes] = useState<InvokeWorkerResponse | null>(null);
  const [responseView, setResponseView] = useState<'pretty' | 'raw'>('pretty');
  const [showResHeaders, setShowResHeaders] = useState(false);

  // Secrets state
  const [secrets, setSecrets] = useState<string[]>(() => initialDemoWorker?.secret_names ?? []);
  const [secretKey, setSecretKey] = useState('');
  const [secretVal, setSecretVal] = useState('');
  const [savingSecret, setSavingSecret] = useState(false);

  // Live Logs state
  const [logs, setLogs] = useState<TraceItem[]>([]);
  const [logsPaused, setLogsPaused] = useState(false);
  const [sseState, setSseState] = useState<'connecting' | 'open' | 'error'>('connecting');
  const [logLevelFilter, setLogLevelFilter] = useState<'all' | 'log' | 'info' | 'warn' | 'error'>('all');
  const [logSearch, setLogSearch] = useState('');
  const pausedRef = useRef(false);
  pausedRef.current = logsPaused;

  // Code Editor state
  const [selectedModuleIdx, setSelectedModuleIdx] = useState(0);
  const [editedCode, setEditedCode] = useState(() => initialDemoWorker?.modules?.[0]?.content ?? '');
  const [codeDirty, setCodeDirty] = useState(false);
  const [redeploying, setRedeploying] = useState(false);

  useEffect(() => {
    setTab(initialTab);
  }, [initialTab, workerName]);

  const fetchDetail = useCallback(async () => {
    setLoading(true);
    setLoadError(null);
    try {
      const [detail, secList] = await Promise.all([
        api.getWorker(workerName),
        api.listSecrets(workerName).catch(() => []),
      ]);
      setWorker(detail);
      setSecrets(secList.length > 0 ? secList : detail.secret_names ?? []);
      const firstMod = detail.modules?.[0];
      if (firstMod) {
        setEditedCode(firstMod.content ?? '');
        setSelectedModuleIdx(0);
        setCodeDirty(false);
      }
    } catch (err) {
      setLoadError(err instanceof Error ? err.message : 'Failed to load Worker');
    } finally {
      setLoading(false);
    }
  }, [workerName]);

  useEffect(() => {
    void fetchDetail();
  }, [fetchDetail]);

  // Live SSE logs subscription when Logs tab is active
  useEffect(() => {
    if (tab !== 'logs') return;
    let active = true;
    setSseState('connecting');

    api
      .getLogs(workerName)
      .then((history) => {
        if (active) setLogs(history);
      })
      .catch(() => {
        // ignore initial history error if stream connects
      });

    const unsub = api.subscribeLogs(
      workerName,
      (item) => {
        if (!active || pausedRef.current) return;
        setLogs((prev) => [...prev.slice(-199), item]);
      },
      (status) => {
        if (active) setSseState(status);
      }
    );

    return () => {
      active = false;
      unsub();
    };
  }, [tab, workerName]);

  const headersRecord = useMemo(() => {
    const map: Record<string, string> = {};
    for (const h of headers) {
      if (h.key.trim()) map[h.key.trim()] = h.value;
    }
    return map;
  }, [headers]);

  const curlCmd = useMemo(() => {
    const base =
      worker?.public_url ||
      `${typeof window !== 'undefined' ? window.location.origin : 'http://localhost:8787'}/w/${workerName}`;
    return buildCurlCommand(base, method, path, headersRecord, reqBody);
  }, [worker?.public_url, workerName, method, path, headersRecord, reqBody]);

  const handleInvoke = async (e?: React.FormEvent) => {
    e?.preventDefault();
    setInvoking(true);
    try {
      const res = await api.invokeWorker(workerName, {
        method,
        path: path.startsWith('/') ? path : `/${path}`,
        headers: headersRecord,
        body: method === 'GET' || method === 'HEAD' ? '' : reqBody,
      });
      setInvokeRes(res);
    } catch (err) {
      onNotify('error', 'Invoke failed', err instanceof Error ? err.message : String(err));
    } finally {
      setInvoking(false);
    }
  };

  const handleAddSecret = async (e: React.FormEvent) => {
    e.preventDefault();
    const k = secretKey.trim();
    if (!k || !secretVal) return;
    setSavingSecret(true);
    try {
      await api.putSecret(workerName, k, secretVal);
      setSecretKey('');
      setSecretVal('');
      const updated = await api.listSecrets(workerName);
      setSecrets(updated);
      onNotify('success', `Secret "${k}" saved`, 'Worker Kubernetes Secret updated.');
      onWorkerMutated();
      void fetchDetail();
    } catch (err) {
      onNotify('error', 'Failed to save secret', err instanceof Error ? err.message : String(err));
    } finally {
      setSavingSecret(false);
    }
  };

  const handleDeleteSecret = async (key: string) => {
    try {
      await api.deleteSecret(workerName, key);
      setSecrets((prev) => prev.filter((s) => s !== key));
      onNotify('info', `Secret "${key}" deleted`);
      onWorkerMutated();
      void fetchDetail();
    } catch (err) {
      onNotify('error', 'Failed to delete secret', err instanceof Error ? err.message : String(err));
    }
  };

  const handleRedeployCode = async () => {
    if (!worker) return;
    setRedeploying(true);
    try {
      const currentMod = worker.modules?.[selectedModuleIdx];
      const modName = currentMod?.name || worker.main_module || 'index.js';
      const updatedModules =
        worker.modules && worker.modules.length > 0
          ? worker.modules.map((m, idx) =>
              idx === selectedModuleIdx ? { ...m, content: editedCode } : m
            )
          : [{ name: modName, type: worker.format || 'esm', content: editedCode }];

      const saved = await api.saveWorker({
        name: worker.name,
        code: modName === worker.main_module ? editedCode : updatedModules[0].content,
        main_module: worker.main_module || modName,
        format: worker.format === 'sw' ? 'sw' : 'esm',
        compatibility_date: worker.compatibility_date,
        compatibility_flags: worker.compatibility_flags,
        bindings: worker.bindings,
        replicas: worker.replicas,
        modules: updatedModules,
      });
      setWorker(saved);
      setCodeDirty(false);
      onNotify('success', `Redeployed "${worker.name}"`, `Version ${shortVersion(saved.active_version_id)}`);
      onWorkerMutated();
    } catch (err) {
      onNotify('error', 'Redeploy failed', err instanceof Error ? err.message : String(err));
    } finally {
      setRedeploying(false);
    }
  };

  const filteredLogs = useMemo(() => {
    const q = logSearch.trim().toLowerCase();
    return logs.filter((item) => {
      const hasException = (item.exceptions?.length ?? 0) > 0 || item.outcome === 'exception';
      const itemLogs = item.logs ?? [];
      if (logLevelFilter !== 'all') {
        if (logLevelFilter === 'error') {
          if (!hasException && !itemLogs.some((l) => l.level === 'error')) return false;
        } else if (!itemLogs.some((l) => l.level === logLevelFilter)) {
          return false;
        }
      }
      if (!q) return true;
      const serialized = JSON.stringify(item).toLowerCase();
      return serialized.includes(q);
    });
  }, [logs, logLevelFilter, logSearch]);

  if (loading && !worker) {
    return (
      <div className="card">
        <div className="empty-state">Loading Worker `{workerName}`...</div>
      </div>
    );
  }

  if (loadError || !worker) {
    return (
      <div className="card">
        <div className="empty-state">
          <div style={{ fontWeight: 600, color: '#fda4af' }}>
            {loadError || `Worker "${workerName}" not found`}
          </div>
          <button type="button" className="btn" onClick={onBack}>
            <ArrowLeft size={14} /> Back to Workers
          </button>
        </div>
      </div>
    );
  }

  const publicUrl = worker.public_url || `/w/${worker.name}`;
  const formattedBody = invokeRes ? tryFormatJson(invokeRes.body) : null;
  const statusColorClass =
    invokeRes && invokeRes.status >= 200 && invokeRes.status < 300
      ? 'badge-green'
      : invokeRes && invokeRes.status >= 300 && invokeRes.status < 400
        ? 'badge-amber'
        : 'badge-red';

  const standardBindings = (worker.bindings ?? []).filter((b) => isStandardBindingType(b.type));
  const customBindings = (worker.bindings ?? []).filter((b) => !isStandardBindingType(b.type));

  return (
    <>
      {/* Worker Detail Header */}
      <div className="card">
        <div className="card-body" style={{ display: 'flex', flexDirection: 'column', gap: 14 }}>
          <div className="flex-between" style={{ flexWrap: 'wrap' }}>
            <div className="flex-row" style={{ gap: 12, flexWrap: 'wrap' }}>
              <button type="button" className="btn btn-sm" onClick={onBack}>
                <ArrowLeft size={14} /> Workers
              </button>
              <div>
                <div className="flex-row" style={{ gap: 8 }}>
                  <h2 style={{ margin: 0, fontSize: 18, fontWeight: 700 }}>{worker.name}</h2>
                  <span
                    className={`badge ${
                      worker.phase === 'Ready'
                        ? 'badge-green'
                        : worker.phase === 'Failed'
                          ? 'badge-red'
                          : 'badge-amber'
                    }`}
                  >
                    <span
                      className={`dot ${
                        worker.phase === 'Ready'
                          ? 'dot-green'
                          : worker.phase === 'Failed'
                            ? 'dot-red'
                            : 'dot-amber dot-pulse'
                      }`}
                    />
                    {worker.phase} ({worker.ready_replicas}/{worker.replicas})
                  </span>
                  <span className="badge badge-slate mono">{(worker.format || 'esm').toUpperCase()}</span>
                  {worker.origin_pop && (
                    <span className="badge badge-blue mono">origin: {worker.origin_pop}</span>
                  )}
                </div>
                <div className="flex-row text-xs text-muted mono" style={{ marginTop: 4, gap: 12, flexWrap: 'wrap' }}>
                  <span>ns: {worker.namespace || 'default'}</span>
                  <span>version: {shortVersion(worker.active_version_id)}</span>
                  <span>compat: {worker.compatibility_date}</span>
                  {worker.crons && worker.crons.length > 0 && (
                    <span>crons: {worker.crons.join(', ')}</span>
                  )}
                  <span>updated {formatRelativeTime(worker.updated_at)}</span>
                </div>
              </div>
            </div>

            <div className="flex-row" style={{ flexWrap: 'wrap' }}>
              <a
                href={publicUrl}
                target="_blank"
                rel="noreferrer"
                className="btn btn-sm mono"
              >
                {publicUrl.replace(/^https?:\/\/[^/]+/, '') || `/w/${worker.name}`}
                <ExternalLink size={13} />
              </a>
              <CopyButton text={publicUrl} label="Copy URL" size="sm" />
              <button type="button" className="btn btn-sm" onClick={() => void fetchDetail()}>
                <RefreshCw size={13} />
              </button>
            </div>
          </div>

          <div className="tabs-bar">
            <button
              type="button"
              className={`tab-btn ${tab === 'invoke' ? 'active' : ''}`}
              onClick={() => setTab('invoke')}
            >
              <Play size={14} /> Invoke Playground
            </button>
            <button
              type="button"
              className={`tab-btn ${tab === 'bindings' ? 'active' : ''}`}
              onClick={() => setTab('bindings')}
            >
              <KeyRound size={14} /> Bindings &amp; Secrets
              <span className="badge badge-slate">
                {(worker.bindings?.length ?? 0) + secrets.length}
              </span>
            </button>
            <button
              type="button"
              className={`tab-btn ${tab === 'logs' ? 'active' : ''}`}
              onClick={() => setTab('logs')}
            >
              <Radio size={14} /> Live Logs
              {tab === 'logs' && sseState === 'open' && !logsPaused && (
                <span className="dot dot-green dot-pulse" />
              )}
            </button>
            <button
              type="button"
              className={`tab-btn ${tab === 'code' ? 'active' : ''}`}
              onClick={() => setTab('code')}
            >
              <Code2 size={14} /> Code
              {codeDirty && <span className="dot dot-amber" />}
            </button>
          </div>
        </div>
      </div>

      {/* TAB 1: INVOKE PLAYGROUND */}
      {tab === 'invoke' && (
        <div className="grid-2">
          {/* Request Builder */}
          <form className="card" onSubmit={handleInvoke}>
            <div className="card-header">
              <h3 className="card-title">HTTP Request Builder</h3>
              <span className="text-xs text-muted mono">POST /api/v1/workers/{worker.name}/invoke</span>
            </div>
            <div className="card-body" style={{ display: 'flex', flexDirection: 'column', gap: 14 }}>
              <div className="flex-row">
                <select
                  className="select mono"
                  style={{ width: 112, flexShrink: 0, fontWeight: 600 }}
                  value={method}
                  onChange={(e) => setMethod(e.target.value)}
                >
                  {['GET', 'POST', 'PUT', 'PATCH', 'DELETE'].map((m) => (
                    <option key={m} value={m}>
                      {m}
                    </option>
                  ))}
                </select>
                <input
                  className="input mono"
                  value={path}
                  onChange={(e) => setPath(e.target.value)}
                  placeholder="/path?query=1"
                />
                <button type="submit" className="btn btn-primary" disabled={invoking}>
                  <Send size={14} />
                  {invoking ? 'Sending...' : 'Send Request'}
                </button>
              </div>

              <div className="flex-row" style={{ gap: 6 }}>
                <span className="text-xs text-muted">Quick paths:</span>
                {['/', '/health', '/echo'].map((p) => (
                  <button
                    key={p}
                    type="button"
                    className="method-chip"
                    onClick={() => setPath(p)}
                  >
                    {p}
                  </button>
                ))}
              </div>

              <div className="pill-tabs" style={{ alignSelf: 'flex-start' }}>
                <button
                  type="button"
                  className={`pill-tab ${reqSubTab === 'headers' ? 'active' : ''}`}
                  onClick={() => setReqSubTab('headers')}
                >
                  Headers ({headers.filter((h) => h.key.trim()).length})
                </button>
                <button
                  type="button"
                  className={`pill-tab ${reqSubTab === 'body' ? 'active' : ''}`}
                  onClick={() => setReqSubTab('body')}
                >
                  Body
                </button>
                <button
                  type="button"
                  className={`pill-tab ${reqSubTab === 'curl' ? 'active' : ''}`}
                  onClick={() => setReqSubTab('curl')}
                >
                  cURL
                </button>
              </div>

              {reqSubTab === 'headers' && (
                <div style={{ display: 'flex', flexDirection: 'column', gap: 8 }}>
                  {headers.map((h) => (
                    <div key={h.id} className="flex-row">
                      <input
                        className="input mono"
                        placeholder="Header-Name"
                        value={h.key}
                        onChange={(e) =>
                          setHeaders((prev) =>
                            prev.map((x) => (x.id === h.id ? { ...x, key: e.target.value } : x))
                          )
                        }
                      />
                      <input
                        className="input mono"
                        placeholder="value"
                        value={h.value}
                        onChange={(e) =>
                          setHeaders((prev) =>
                            prev.map((x) => (x.id === h.id ? { ...x, value: e.target.value } : x))
                          )
                        }
                      />
                      <button
                        type="button"
                        className="btn btn-xs btn-ghost"
                        onClick={() => setHeaders((prev) => prev.filter((x) => x.id !== h.id))}
                      >
                        <Trash2 size={13} />
                      </button>
                    </div>
                  ))}
                  <div>
                    <button
                      type="button"
                      className="btn btn-xs"
                      onClick={() =>
                        setHeaders((prev) => [
                          ...prev,
                          { id: `h-${Date.now()}`, key: '', value: '' },
                        ])
                      }
                    >
                      <Plus size={12} /> Add Header
                    </button>
                  </div>
                </div>
              )}

              {reqSubTab === 'body' && (
                <div className="field">
                  <div className="field-label">
                    <span>Request Payload ({method === 'GET' ? 'ignored on GET' : 'UTF-8 / JSON'})</span>
                    <button
                      type="button"
                      className="btn btn-xs"
                      onClick={() => {
                        const fmt = tryFormatJson(reqBody);
                        if (fmt.isJson) setReqBody(fmt.formatted);
                      }}
                    >
                      Format JSON
                    </button>
                  </div>
                  <textarea
                    className="textarea mono"
                    rows={8}
                    value={reqBody}
                    onChange={(e) => setReqBody(e.target.value)}
                    placeholder='{"key": "value"}'
                  />
                </div>
              )}

              {reqSubTab === 'curl' && (
                <div className="code-block">
                  <div className="code-block-header">
                    <span>curl command</span>
                    <CopyButton text={curlCmd} />
                  </div>
                  <pre>{curlCmd}</pre>
                </div>
              )}
            </div>
          </form>

          {/* Response Inspector */}
          <div className="card">
            <div className="card-header">
              <h3 className="card-title">Response</h3>
              {invokeRes && (
                <div className="flex-row">
                  <span className={`badge mono ${statusColorClass}`}>
                    HTTP {invokeRes.status}
                  </span>
                  <span className="badge badge-blue mono">{invokeRes.duration_ms} ms</span>
                  <span className="badge badge-slate mono">
                    {new Blob([invokeRes.body ?? '']).size} B
                  </span>
                </div>
              )}
            </div>

            <div className="card-body" style={{ display: 'flex', flexDirection: 'column', gap: 12 }}>
              {!invokeRes ? (
                <div className="empty-state" style={{ padding: '48px 16px' }}>
                  <Play size={24} color="#f6821f" />
                  <div className="text-sm">
                    Hit <strong>Send Request</strong> to invoke <code className="mono">{worker.name}</code> through the Edge Gateway.
                  </div>
                </div>
              ) : (
                <>
                  <div className="flex-between">
                    <div className="pill-tabs">
                      <button
                        type="button"
                        className={`pill-tab ${responseView === 'pretty' ? 'active' : ''}`}
                        onClick={() => setResponseView('pretty')}
                      >
                        {formattedBody?.isJson ? 'Pretty JSON' : 'Formatted'}
                      </button>
                      <button
                        type="button"
                        className={`pill-tab ${responseView === 'raw' ? 'active' : ''}`}
                        onClick={() => setResponseView('raw')}
                      >
                        Raw
                      </button>
                    </div>
                    <div className="flex-row">
                      <button
                        type="button"
                        className="btn btn-xs"
                        onClick={() => setShowResHeaders((s) => !s)}
                      >
                        Headers ({Object.keys(invokeRes.headers ?? {}).length})
                      </button>
                      <CopyButton text={invokeRes.body ?? ''} label="Copy Body" />
                    </div>
                  </div>

                  {showResHeaders && (
                    <div
                      className="table-wrap"
                      style={{ border: '1px solid var(--border-subtle)', borderRadius: 8 }}
                    >
                      <table className="data-table">
                        <tbody>
                          {Object.entries(invokeRes.headers ?? {}).map(([k, v]) => (
                            <tr key={k}>
                              <td className="mono text-xs" style={{ color: '#7dd3fc', padding: '6px 12px' }}>
                                {k}
                              </td>
                              <td className="mono text-xs text-secondary" style={{ padding: '6px 12px' }}>
                                {v}
                              </td>
                            </tr>
                          ))}
                        </tbody>
                      </table>
                    </div>
                  )}

                  {responseView === 'pretty' && formattedBody?.isJson ? (
                    <JsonView value={invokeRes.body} maxHeight={380} />
                  ) : (
                    <div className="code-block">
                      <pre style={{ maxHeight: 380, overflow: 'auto' }}>
                        {invokeRes.body || '(empty response body)'}
                      </pre>
                    </div>
                  )}
                </>
              )}
            </div>
          </div>
        </div>
      )}

      {/* TAB 2: BINDINGS & SECRETS */}
      {tab === 'bindings' && (
        <div className="grid-2">
          {/* Bindings Inspector */}
          <div className="card">
            <div className="card-header">
              <div>
                <h3 className="card-title">
                  <Layers size={15} color="#a78bfa" />
                  Attached Bindings ({worker.bindings?.length ?? 0})
                </h3>
                <p className="card-subtitle">
                  Standard Cloudflare bindings &amp; Erlang RPC wrapped custom bindings
                </p>
              </div>
            </div>
            <div className="card-body" style={{ display: 'flex', flexDirection: 'column', gap: 16 }}>
              <div>
                <div className="text-xs text-muted" style={{ fontWeight: 600, textTransform: 'uppercase', marginBottom: 8 }}>
                  Custom Bindings ({customBindings.length})
                </div>
                {customBindings.length === 0 ? (
                  <div className="text-xs text-muted">No custom bindings attached to this Worker.</div>
                ) : (
                  <div style={{ display: 'flex', flexDirection: 'column', gap: 8 }}>
                    {customBindings.map((b) => (
                      <div key={`${b.name}-${b.type}`} className="binding-card">
                        <div className="flex-between">
                          <div className="flex-row">
                            <span className="mono" style={{ fontWeight: 600 }}>
                              env.{b.name}
                            </span>
                            <span className="badge badge-purple mono">{b.type}</span>
                          </div>
                          <button
                            type="button"
                            className="btn btn-xs"
                            onClick={() => onTestBindingType(b.type)}
                          >
                            Test RPC
                          </button>
                        </div>
                        <div className="mono text-xs text-secondary">
                          {summarizeBindingConfig(b)}
                        </div>
                      </div>
                    ))}
                  </div>
                )}
              </div>

              <div>
                <div className="text-xs text-muted" style={{ fontWeight: 600, textTransform: 'uppercase', marginBottom: 8 }}>
                  Native Cloudflare Bindings ({standardBindings.length})
                </div>
                {standardBindings.length === 0 ? (
                  <div className="text-xs text-muted">No native bindings configured.</div>
                ) : (
                  <div className="table-wrap" style={{ border: '1px solid var(--border-subtle)', borderRadius: 8 }}>
                    <table className="data-table">
                      <thead>
                        <tr>
                          <th>Name</th>
                          <th>Type</th>
                          <th>Target / Config</th>
                        </tr>
                      </thead>
                      <tbody>
                        {standardBindings.map((b) => (
                          <tr key={`${b.name}-${b.type}`}>
                            <td className="mono" style={{ fontWeight: 600 }}>{b.name}</td>
                            <td>
                              <span className={`badge mono ${getBindingBadgeClass(b.type)}`}>
                                {b.type}
                              </span>
                            </td>
                            <td className="mono text-xs text-secondary">{summarizeBindingConfig(b)}</td>
                          </tr>
                        ))}
                      </tbody>
                    </table>
                  </div>
                )}

                {worker.crons && worker.crons.length > 0 && (
                  <div style={{ marginTop: 14 }}>
                    <div className="text-xs text-muted" style={{ fontWeight: 600, textTransform: 'uppercase', marginBottom: 6 }}>
                      Cron Triggers ({worker.crons.length})
                    </div>
                    <div className="flex-wrap">
                      {worker.crons.map((c) => (
                        <span key={c} className="badge badge-amber mono">
                          {c}
                        </span>
                      ))}
                    </div>
                  </div>
                )}
              </div>
            </div>
          </div>

          {/* Secrets Manager + Versions */}
          <div style={{ display: 'flex', flexDirection: 'column', gap: 18 }}>
            <div className="card">
              <div className="card-header">
                <div>
                  <h3 className="card-title">
                    <KeyRound size={15} color="#f59e0b" />
                    Worker Secrets ({secrets.length})
                  </h3>
                  <p className="card-subtitle">
                    Stored encrypted in Kubernetes Secret <code className="mono">worker-secrets-{worker.name}</code>
                  </p>
                </div>
              </div>
              <div className="card-body" style={{ display: 'flex', flexDirection: 'column', gap: 14 }}>
                <form onSubmit={handleAddSecret} style={{ display: 'flex', flexDirection: 'column', gap: 10 }}>
                  <div className="form-row">
                    <div className="field">
                      <label className="field-label">Secret Key</label>
                      <input
                        className="input mono"
                        placeholder="API_SECRET"
                        value={secretKey}
                        onChange={(e) => setSecretKey(e.target.value)}
                        required
                      />
                    </div>
                    <div className="field">
                      <label className="field-label">Secret Value</label>
                      <input
                        type="password"
                        className="input mono"
                        placeholder="••••••••••••"
                        value={secretVal}
                        onChange={(e) => setSecretVal(e.target.value)}
                        required
                      />
                    </div>
                  </div>
                  <div style={{ display: 'flex', justifyContent: 'flex-end' }}>
                    <button type="submit" className="btn btn-primary btn-sm" disabled={savingSecret}>
                      <Plus size={13} />
                      {savingSecret ? 'Saving...' : 'Add / Update Secret'}
                    </button>
                  </div>
                </form>

                {secrets.length === 0 ? (
                  <div className="text-xs text-muted">No secrets stored for this Worker yet.</div>
                ) : (
                  <div className="table-wrap" style={{ border: '1px solid var(--border-subtle)', borderRadius: 8 }}>
                    <table className="data-table">
                      <thead>
                        <tr>
                          <th>Key</th>
                          <th>Value</th>
                          <th style={{ textAlign: 'right' }}>Action</th>
                        </tr>
                      </thead>
                      <tbody>
                        {secrets.map((key) => (
                          <tr key={key}>
                            <td className="mono" style={{ fontWeight: 600 }}>{key}</td>
                            <td className="mono text-xs text-muted">••••••••••••</td>
                            <td style={{ textAlign: 'right' }}>
                              <button
                                type="button"
                                className="btn btn-xs btn-danger"
                                onClick={() => void handleDeleteSecret(key)}
                              >
                                <Trash2 size={12} /> Delete
                              </button>
                            </td>
                          </tr>
                        ))}
                      </tbody>
                    </table>
                  </div>
                )}
              </div>
            </div>

            {worker.deployments && worker.deployments.length > 0 && (
              <div className="card">
                <div className="card-header">
                  <h3 className="card-title">Recent Deployments</h3>
                </div>
                <div className="table-wrap">
                  <table className="data-table">
                    <thead>
                      <tr>
                        <th>Deployment ID</th>
                        <th>Source</th>
                        <th>Version</th>
                        <th>Deployed</th>
                      </tr>
                    </thead>
                    <tbody>
                      {worker.deployments.slice(0, 6).map((d) => (
                        <tr key={d.id}>
                          <td className="mono text-xs">{shortVersion(d.id)}</td>
                          <td>
                            <span className="badge badge-slate mono">{d.source || 'wrangler'}</span>
                          </td>
                          <td className="mono text-xs text-secondary">
                            {shortVersion(d.versions?.[0]?.version_id)}
                          </td>
                          <td className="text-xs text-muted">{formatRelativeTime(d.created_on)}</td>
                        </tr>
                      ))}
                    </tbody>
                  </table>
                </div>
              </div>
            )}
          </div>
        </div>
      )}

      {/* TAB 3: LIVE LOGS (SSE) */}
      {tab === 'logs' && (
        <div className="card">
          <div className="card-header" style={{ flexWrap: 'wrap' }}>
            <div className="flex-row">
              <h3 className="card-title">
                <Radio size={15} color="#10b981" />
                Live Tail Logs
              </h3>
              <span
                className={`badge ${
                  logsPaused
                    ? 'badge-amber'
                    : sseState === 'open'
                      ? 'badge-green'
                      : 'badge-red'
                }`}
              >
                <span
                  className={`dot ${
                    logsPaused
                      ? 'dot-amber'
                      : sseState === 'open'
                        ? 'dot-green dot-pulse'
                        : 'dot-red'
                  }`}
                />
                {logsPaused ? 'Paused' : sseState === 'open' ? 'Streaming SSE' : 'Reconnecting...'}
              </span>
              <span className="text-xs text-muted mono">{filteredLogs.length} events</span>
            </div>

            <div className="flex-row" style={{ flexWrap: 'wrap' }}>
              <input
                className="input"
                style={{ width: 180 }}
                placeholder="Search logs..."
                value={logSearch}
                onChange={(e) => setLogSearch(e.target.value)}
              />
              <div className="pill-tabs">
                {(['all', 'log', 'info', 'warn', 'error'] as const).map((lvl) => (
                  <button
                    key={lvl}
                    type="button"
                    className={`pill-tab ${logLevelFilter === lvl ? 'active' : ''}`}
                    onClick={() => setLogLevelFilter(lvl)}
                  >
                    {lvl.toUpperCase()}
                  </button>
                ))}
              </div>
              <button
                type="button"
                className="btn btn-sm"
                onClick={() => setLogsPaused((p) => !p)}
              >
                {logsPaused ? <Play size={13} /> : <Pause size={13} />}
                {logsPaused ? 'Resume' : 'Pause'}
              </button>
              <button
                type="button"
                className="btn btn-sm"
                onClick={() => setLogs([])}
              >
                Clear
              </button>
            </div>
          </div>

          <div className="card-body">
            <div className="logs-terminal">
              {filteredLogs.length === 0 ? (
                <div className="empty-state" style={{ padding: '44px 16px' }}>
                  <Radio size={22} color="#64748b" />
                  <span className="text-sm">
                    Listening on <code className="mono">/api/v1/workers/{worker.name}/logs/stream</code>...
                  </span>
                  <span className="text-xs text-muted">
                    Send a request in the Invoke Playground or via curl to see real-time trace events appear.
                  </span>
                </div>
              ) : (
                filteredLogs.map((item, idx) => {
                  const req = item.event?.request;
                  const resStatus = item.event?.response?.status;
                  const isErr = item.outcome === 'exception' || (item.exceptions?.length ?? 0) > 0;
                  return (
                    <div key={`${item.eventTimestamp ?? idx}-${idx}`} className="log-row">
                      <div className="log-row-head">
                        <span className="log-time">{formatTimeHms(item.eventTimestamp)}</span>
                        <span className={`badge ${isErr ? 'badge-red' : 'badge-green'}`}>
                          {item.outcome || 'ok'}
                        </span>
                        {req?.method && (
                          <span className="badge badge-blue mono">{req.method}</span>
                        )}
                        {resStatus && (
                          <span className={`badge mono ${resStatus < 400 ? 'badge-green' : 'badge-red'}`}>
                            {resStatus}
                          </span>
                        )}
                        {req?.url && (
                          <span className="text-xs text-secondary" style={{ wordBreak: 'break-all' }}>
                            {req.url}
                          </span>
                        )}
                      </div>

                      {(item.logs ?? []).map((entry, lIdx) => {
                        const lvlClass =
                          entry.level === 'error'
                            ? 'badge-red'
                            : entry.level === 'warn'
                              ? 'badge-amber'
                              : entry.level === 'info'
                                ? 'badge-blue'
                                : 'badge-slate';
                        const rendered = (entry.message ?? [])
                          .map((m) => (typeof m === 'string' ? m : JSON.stringify(m)))
                          .join(' ');
                        return (
                          <div key={lIdx} className="flex-row log-msg" style={{ alignItems: 'flex-start' }}>
                            <span className={`badge ${lvlClass}`} style={{ fontSize: 10, padding: '1px 6px' }}>
                              {(entry.level || 'log').toUpperCase()}
                            </span>
                            <span>{rendered}</span>
                          </div>
                        );
                      })}

                      {(item.exceptions ?? []).map((ex, eIdx) => (
                        <div key={eIdx} className="flex-row log-msg" style={{ color: '#fda4af' }}>
                          <span className="badge badge-red" style={{ fontSize: 10, padding: '1px 6px' }}>
                            EXCEPTION
                          </span>
                          <span>
                            {ex.name}: {ex.message}
                          </span>
                        </div>
                      ))}
                    </div>
                  );
                })
              )}
            </div>
          </div>
        </div>
      )}

      {/* TAB 4: CODE EDITOR & REDEPLOY */}
      {tab === 'code' && (
        <div className="card">
          <div className="card-header" style={{ flexWrap: 'wrap' }}>
            <div className="flex-row">
              <h3 className="card-title">
                <Code2 size={15} color="#f6821f" />
                Worker Modules
              </h3>
              <div className="pill-tabs">
                {(worker.modules && worker.modules.length > 0
                  ? worker.modules
                  : [{ name: worker.main_module || 'index.js', type: 'esm', content: editedCode }]
                ).map((m, idx) => (
                  <button
                    key={m.name}
                    type="button"
                    className={`pill-tab mono ${selectedModuleIdx === idx ? 'active' : ''}`}
                    onClick={() => {
                      setSelectedModuleIdx(idx);
                      setEditedCode(m.content ?? '');
                      setCodeDirty(false);
                    }}
                  >
                    {m.name}
                  </button>
                ))}
              </div>
              {codeDirty && <span className="badge badge-amber">Unsaved changes</span>}
            </div>

            <div className="flex-row">
              <CopyButton text={editedCode} label="Copy Code" size="sm" />
              <button
                type="button"
                className="btn btn-primary btn-sm"
                disabled={redeploying || !codeDirty}
                onClick={() => void handleRedeployCode()}
              >
                <Rocket size={13} />
                {redeploying ? 'Redeploying...' : 'Save & Redeploy'}
              </button>
            </div>
          </div>

          <div className="card-body">
            <CodeEditor
              value={editedCode}
              onChange={(next) => {
                setEditedCode(next);
                setCodeDirty(true);
              }}
              minRows={18}
              allowFileUpload
              onFileLoaded={(_filename, content) => {
                setEditedCode(content);
                setCodeDirty(true);
              }}
            />
          </div>
        </div>
      )}
    </>
  );
}
