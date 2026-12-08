import { useCallback, useEffect, useState } from 'react';
import {
  Activity,
  Boxes,
  CheckCircle2,
  FlaskConical,
  Info,
  KeyRound,
  Layers,
  LayoutDashboard,
  Plus,
  RefreshCw,
  X,
  XCircle,
  Zap,
} from 'lucide-react';
import {
  api,
  getApiToken,
  initDemoModeFromUrl,
  isDemoMode,
  setApiToken,
  setDemoMode,
} from './api/client';
import { mockApi } from './api/mock';
import type {
  CreateBindingRequest,
  CreateWorkerRequest,
  CustomBinding,
  HealthResponse,
  RpcStatusResponse,
  ToastMessage,
  WorkerSummary,
} from './api/types';
import { BindingsPage } from './components/BindingsPage';
import { DeployWorkerDrawer } from './components/DeployWorkerDrawer';
import { OverviewPage } from './components/OverviewPage';
import { WorkerDetailPage } from './components/WorkerDetailPage';
import { WorkersPage } from './components/WorkersPage';

type NavPage = 'overview' | 'workers' | 'bindings';

function parseHashRoute(): { page: NavPage; worker?: string } {
  if (typeof window === 'undefined') return { page: 'overview' };
  const raw = window.location.hash.replace(/^#\/?/, '');
  if (raw.startsWith('workers/')) {
    const name = decodeURIComponent(raw.slice('workers/'.length));
    if (name) return { page: 'workers', worker: name };
  }
  if (raw === 'workers') return { page: 'workers' };
  if (raw === 'bindings') return { page: 'bindings' };
  return { page: 'overview' };
}

export function App() {
  const [demo, setDemo] = useState<boolean>(() => initDemoModeFromUrl());
  const initialDemoSnap = demo ? mockApi.getInitialSnapshot() : null;
  const initialRoute = parseHashRoute();
  const [page, setPage] = useState<NavPage>(initialRoute.page);
  const [selectedWorker, setSelectedWorker] = useState<string | null>(initialRoute.worker ?? null);
  const [workerTab, setWorkerTab] = useState<'invoke' | 'bindings' | 'logs' | 'code'>('invoke');
  const [preselectedBindingType, setPreselectedBindingType] = useState<string | null>(null);

  const [health, setHealth] = useState<HealthResponse | null>(() => initialDemoSnap?.health ?? null);
  const [rpcStatus, setRpcStatus] = useState<RpcStatusResponse | null>(() => initialDemoSnap?.rpcStatus ?? null);
  const [workers, setWorkers] = useState<WorkerSummary[]>(() => initialDemoSnap?.workers ?? []);
  const [bindings, setBindings] = useState<CustomBinding[]>(() => initialDemoSnap?.bindings ?? []);
  const [loading, setLoading] = useState(() => !initialDemoSnap);
  const [apiError, setApiError] = useState<string | null>(null);

  const [deployOpen, setDeployOpen] = useState(false);
  const [tokenModalOpen, setTokenModalOpen] = useState(false);
  const [tokenDraft, setTokenDraft] = useState(() => getApiToken());
  const [toasts, setToasts] = useState<ToastMessage[]>([]);

  const notify = useCallback(
    (type: ToastMessage['type'], title: string, detail?: string) => {
      const id = `${Date.now()}-${Math.random().toString(36).slice(2, 6)}`;
      setToasts((prev) => [...prev.slice(-3), { id, type, title, detail }]);
      window.setTimeout(() => {
        setToasts((prev) => prev.filter((t) => t.id !== id));
      }, 4200);
    },
    []
  );

  const refreshAll = useCallback(async (silent = false) => {
    if (!silent) setLoading(true);
    setApiError(null);
    try {
      const [h, rpc, wks, bds] = await Promise.all([
        api.getHealth(),
        api.getRpcStatus().catch(() => null),
        api.listWorkers(),
        api.listBindings(),
      ]);
      setHealth(h);
      setRpcStatus(rpc);
      setWorkers(wks);
      setBindings(bds);
    } catch (err) {
      const msg = err instanceof Error ? err.message : 'Unable to reach workerd-api';
      setApiError(msg);
    } finally {
      setLoading(false);
    }
  }, []);

  useEffect(() => {
    void refreshAll();
  }, [refreshAll, demo]);

  // Keep hash synchronized with navigation
  useEffect(() => {
    const target =
      page === 'workers' && selectedWorker
        ? `#workers/${encodeURIComponent(selectedWorker)}`
        : `#${page}`;
    if (window.location.hash !== target) {
      window.history.replaceState(null, '', `${window.location.pathname}${window.location.search}${target}`);
    }
  }, [page, selectedWorker]);

  useEffect(() => {
    const onHashChange = () => {
      const next = parseHashRoute();
      setPage(next.page);
      setSelectedWorker(next.worker ?? null);
    };
    window.addEventListener('hashchange', onHashChange);
    return () => window.removeEventListener('hashchange', onHashChange);
  }, []);

  const handleToggleDemo = () => {
    const next = !isDemoMode();
    setDemoMode(next);
    setDemo(next);
    notify(
      'info',
      next ? 'Demo Mode enabled' : 'Connected to Live API',
      next ? 'Using realistic in-browser mock cluster data.' : 'Fetching live data from /api/v1/*.'
    );
  };

  const handleSelectWorker = (
    name: string,
    tab: 'invoke' | 'bindings' | 'logs' | 'code' = 'invoke'
  ) => {
    setWorkerTab(tab);
    setSelectedWorker(name);
    setPage('workers');
  };

  const handleDeployWorker = async (req: CreateWorkerRequest) => {
    const saved = await api.saveWorker(req);
    notify('success', `Worker "${saved.name}" deployed`, `Endpoint: ${saved.public_url || `/w/${saved.name}`}`);
    await refreshAll(true);
    handleSelectWorker(saved.name, 'invoke');
  };

  const handleDeleteWorker = async (name: string) => {
    await api.deleteWorker(name);
    notify('info', `Worker "${name}" deleted`);
    if (selectedWorker === name) setSelectedWorker(null);
    await refreshAll(true);
  };

  const handleSaveBinding = async (req: CreateBindingRequest, isEdit: boolean) => {
    const saved = await api.saveBinding(req, isEdit);
    notify(
      'success',
      isEdit ? `Updated "${saved.name}"` : `Created CustomBinding "${saved.name}"`,
      `Type "${saved.binding_type}" synced to Erlang RPC.`
    );
    await refreshAll(true);
  };

  const handleDeleteBinding = async (name: string) => {
    await api.deleteBinding(name);
    notify('info', `CustomBinding "${name}" deleted`);
    await refreshAll(true);
  };

  const rpcOnline = Boolean(rpcStatus?.connected ?? health?.rpc?.connected);

  const pageTitle =
    page === 'overview'
      ? 'Cluster Overview'
      : page === 'bindings'
        ? 'Custom Bindings & Erlang RPC'
        : selectedWorker
          ? `Workers / ${selectedWorker}`
          : 'Workers';

  return (
    <div className="app-shell">
      {/* Sidebar */}
      <aside className="sidebar">
        <div className="sidebar-brand">
          <div className="brand-mark">
            <Zap size={19} strokeWidth={2.4} />
          </div>
          <div className="brand-text">
            <div className="brand-title">workerd-operator</div>
            <div className="brand-subtitle">k8s • erlang • workerd</div>
          </div>
        </div>

        <nav className="sidebar-nav">
          <div className="nav-section-label">Control Plane</div>

          <button
            type="button"
            className={`nav-item ${page === 'overview' ? 'active' : ''}`}
            onClick={() => {
              setPage('overview');
              setSelectedWorker(null);
            }}
          >
            <LayoutDashboard size={16} />
            <span className="nav-label">Overview</span>
          </button>

          <button
            type="button"
            className={`nav-item ${page === 'workers' ? 'active' : ''}`}
            onClick={() => {
              setPage('workers');
              setSelectedWorker(null);
            }}
          >
            <Boxes size={16} />
            <span className="nav-label">Workers</span>
            <span className="nav-badge">{workers.length}</span>
          </button>

          <button
            type="button"
            className={`nav-item ${page === 'bindings' ? 'active' : ''}`}
            onClick={() => {
              setPage('bindings');
              setSelectedWorker(null);
              setPreselectedBindingType(null);
            }}
          >
            <Layers size={16} />
            <span className="nav-label">Custom Bindings</span>
            <span className="nav-badge">{bindings.length}</span>
          </button>
        </nav>

        <div className="sidebar-footer">
          <div className="status-mini">
            <div className="status-mini-row">
              <span className="text-muted">Cluster</span>
              <span className="flex-row" style={{ gap: 5 }}>
                <span className={`dot ${health?.status === 'ok' ? 'dot-green' : 'dot-amber'}`} />
                <span className="mono" style={{ fontSize: 11.5 }}>
                  {health?.backend === 'k8s'
                    ? 'Kubernetes'
                    : health?.backend === 'memory'
                      ? 'Local'
                      : 'Offline'}
                </span>
              </span>
            </div>
            <div className="status-mini-row">
              <span className="text-muted">Erlang RPC</span>
              <span className="flex-row" style={{ gap: 5 }}>
                <span className={`dot ${rpcOnline ? 'dot-green dot-pulse' : 'dot-red'}`} />
                <span className="mono" style={{ fontSize: 11.5 }}>
                  {rpcOnline ? `OTP ${rpcStatus?.status?.otp_release || health?.rpc?.otp_release || '29'}` : 'Down'}
                </span>
              </span>
            </div>
          </div>
        </div>
      </aside>

      {/* Main Content */}
      <div className="main-area">
        <header className="topbar">
          <div className="topbar-left">
            <h1 className="topbar-title">{pageTitle}</h1>
            {demo && (
              <span className="badge badge-orange">
                <FlaskConical size={12} /> Demo Mode
              </span>
            )}
          </div>

          <div className="topbar-actions">
            <button
              type="button"
              className={`btn btn-sm ${demo ? 'badge-orange' : ''}`}
              onClick={handleToggleDemo}
              title="Toggle in-browser realistic mock data"
            >
              <FlaskConical size={13} />
              {demo ? 'Exit Demo' : 'Demo Data'}
            </button>

            <button
              type="button"
              className="btn btn-sm"
              onClick={() => {
                setTokenDraft(getApiToken());
                setTokenModalOpen(true);
              }}
              title="Configure optional API Bearer token"
            >
              <KeyRound size={13} />
              {getApiToken() ? 'Token Set' : 'Auth'}
            </button>

            <button
              type="button"
              className="btn btn-sm"
              onClick={() => void refreshAll()}
              title="Refresh cluster state"
            >
              <RefreshCw size={13} />
            </button>

            <button
              type="button"
              className="btn btn-primary btn-sm"
              onClick={() => setDeployOpen(true)}
            >
              <Plus size={14} /> Deploy Worker
            </button>
          </div>
        </header>

        <main className="page-content">
          {apiError && !demo && (
            <div className="banner-warn">
              <div className="flex-row">
                <Activity size={16} />
                <span>
                  Unable to reach <code className="mono">/api/v1/health</code> ({apiError}). Make sure{' '}
                  <code className="mono">workerd-api</code> is running on <code className="mono">:8787</code>, or switch to Demo Mode to explore the UI.
                </span>
              </div>
              <button type="button" className="btn btn-sm btn-primary" onClick={handleToggleDemo}>
                <FlaskConical size={13} /> Enable Demo Mode
              </button>
            </div>
          )}

          {page === 'overview' && (
            <OverviewPage
              health={health}
              rpcStatus={rpcStatus}
              workers={workers}
              bindings={bindings}
              onSelectWorker={(name) => handleSelectWorker(name, 'invoke')}
              onOpenDeployDrawer={() => setDeployOpen(true)}
              onNavigate={(target) => {
                setPage(target);
                setSelectedWorker(null);
              }}
            />
          )}

          {page === 'workers' && !selectedWorker && (
            <WorkersPage
              workers={workers}
              loading={loading}
              onSelectWorker={handleSelectWorker}
              onOpenDeployDrawer={() => setDeployOpen(true)}
              onDeleteWorker={handleDeleteWorker}
            />
          )}

          {page === 'workers' && selectedWorker && (
            <WorkerDetailPage
              workerName={selectedWorker}
              initialTab={workerTab}
              onBack={() => setSelectedWorker(null)}
              onWorkerMutated={() => void refreshAll(true)}
              onTestBindingType={(bindingType) => {
                setPreselectedBindingType(bindingType);
                setSelectedWorker(null);
                setPage('bindings');
              }}
              onNotify={notify}
            />
          )}

          {page === 'bindings' && (
            <BindingsPage
              bindings={bindings}
              loading={loading}
              preselectedBindingType={preselectedBindingType}
              onSaveBinding={handleSaveBinding}
              onDeleteBinding={handleDeleteBinding}
              onNotify={notify}
            />
          )}
        </main>
      </div>

      {/* Deploy / Upload Worker Drawer */}
      <DeployWorkerDrawer
        open={deployOpen}
        availableBindings={bindings}
        onClose={() => setDeployOpen(false)}
        onDeploy={handleDeployWorker}
      />

      {/* API Token Modal */}
      {tokenModalOpen && (
        <div className="modal-center" onClick={() => setTokenModalOpen(false)}>
          <div className="modal-box" onClick={(e) => e.stopPropagation()}>
            <div className="card-header">
              <h3 className="card-title">
                <KeyRound size={15} color="#f6821f" />
                API Authentication Token
              </h3>
              <button
                type="button"
                className="btn btn-xs btn-ghost"
                onClick={() => setTokenModalOpen(false)}
              >
                <X size={14} />
              </button>
            </div>
            <form
              className="card-body"
              style={{ display: 'flex', flexDirection: 'column', gap: 14 }}
              onSubmit={(e) => {
                e.preventDefault();
                setApiToken(tokenDraft);
                setTokenModalOpen(false);
                notify('success', tokenDraft.trim() ? 'API token saved' : 'API token cleared');
                void refreshAll(true);
              }}
            >
              <p className="text-sm text-secondary" style={{ margin: 0 }}>
                Optional Bearer token sent in <code className="mono">Authorization: Bearer ...</code> to{' '}
                <code className="mono">/api/v1/*</code> and populated in the Wrangler Quickstart snippet.
              </p>
              <div className="field">
                <label className="field-label">Bearer Token</label>
                <input
                  type="password"
                  className="input mono"
                  value={tokenDraft}
                  onChange={(e) => setTokenDraft(e.target.value)}
                  placeholder="dev-token"
                />
              </div>
              <div className="flex-row" style={{ justifyContent: 'flex-end' }}>
                <button
                  type="button"
                  className="btn"
                  onClick={() => {
                    setTokenDraft('');
                    setApiToken('');
                    setTokenModalOpen(false);
                    notify('info', 'API token cleared');
                  }}
                >
                  Clear
                </button>
                <button type="submit" className="btn btn-primary">
                  Save Token
                </button>
              </div>
            </form>
          </div>
        </div>
      )}

      {/* Toasts */}
      {toasts.length > 0 && (
        <div className="toast-stack">
          {toasts.map((t) => (
            <div key={t.id} className={`toast ${t.type}`}>
              {t.type === 'success' ? (
                <CheckCircle2 size={16} color="#10b981" style={{ flexShrink: 0, marginTop: 2 }} />
              ) : t.type === 'error' ? (
                <XCircle size={16} color="#f43f5e" style={{ flexShrink: 0, marginTop: 2 }} />
              ) : (
                <Info size={16} color="#38bdf8" style={{ flexShrink: 0, marginTop: 2 }} />
              )}
              <div style={{ flex: 1, minWidth: 0 }}>
                <div style={{ fontWeight: 600, fontSize: 13 }}>{t.title}</div>
                {t.detail && <div className="text-xs text-secondary">{t.detail}</div>}
              </div>
              <button
                type="button"
                className="btn btn-xs btn-ghost"
                onClick={() => setToasts((prev) => prev.filter((x) => x.id !== t.id))}
              >
                <X size={12} />
              </button>
            </div>
          ))}
        </div>
      )}
    </div>
  );
}

export default App;
