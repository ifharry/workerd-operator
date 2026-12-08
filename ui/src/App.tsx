import { useCallback, useEffect, useState } from 'react';
import {
  Activity,
  Boxes,
  CheckCircle2,
  Crown,
  Database,
  FlaskConical,
  Globe,
  Info,
  Layers,
  LayoutDashboard,
  LogIn,
  Plus,
  RefreshCw,
  User,
  X,
  XCircle,
  Zap,
} from 'lucide-react';
import {
  api,
  initDemoModeFromUrl,
  isDemoMode,
  setDemoMode,
} from './api/client';
import { mockApi } from './api/mock';
import type {
  AuthMeResponse,
  AuthProvidersResponse,
  AuthUser,
  CreateBindingRequest,
  CreateWorkerRequest,
  CustomBinding,
  HealthResponse,
  PopStatusResponse,
  ReplicatedWorkerVersion,
  RpcStatusResponse,
  StorageBackendsResponse,
  ToastMessage,
  WorkerSummary,
} from './api/types';
import { AuthSettingsModal } from './components/AuthSettingsModal';
import { BindingsPage } from './components/BindingsPage';
import { DeployWorkerDrawer } from './components/DeployWorkerDrawer';
import { LoginPage } from './components/LoginPage';
import { OAuthConsentPage } from './components/OAuthConsentPage';
import { OverviewPage } from './components/OverviewPage';
import { PopsPage } from './components/PopsPage';
import { ResourcesPage } from './components/ResourcesPage';
import { WorkerDetailPage } from './components/WorkerDetailPage';
import { WorkersPage } from './components/WorkersPage';

type NavPage = 'overview' | 'workers' | 'resources' | 'bindings' | 'pops';

function parseRoute(): {
  page: NavPage;
  worker?: string;
  oauthRequestId?: string;
  loginView?: boolean;
} {
  if (typeof window === 'undefined') return { page: 'overview' };
  const pathname = window.location.pathname;
  const search = new URLSearchParams(window.location.search);
  const rawHash = window.location.hash.replace(/^#\/?/, '');

  if (pathname === '/oauth/consent' || rawHash.startsWith('oauth/consent')) {
    const hashQuery = rawHash.includes('?') ? new URLSearchParams(rawHash.split('?')[1]) : null;
    const reqId = search.get('request_id') || hashQuery?.get('request_id') || 'demo-req-wrangler';
    return { page: 'overview', oauthRequestId: reqId };
  }
  if (pathname === '/login' || rawHash === 'login') {
    return { page: 'overview', loginView: true };
  }
  if (rawHash.startsWith('workers/')) {
    const name = decodeURIComponent(rawHash.slice('workers/'.length));
    if (name) return { page: 'workers', worker: name };
  }
  if (rawHash === 'workers') return { page: 'workers' };
  if (rawHash === 'resources' || rawHash.startsWith('resources?')) return { page: 'resources' };
  if (rawHash === 'bindings') return { page: 'bindings' };
  if (rawHash === 'pops') return { page: 'pops' };
  return { page: 'overview' };
}

export function App() {
  const [demo, setDemo] = useState<boolean>(() => initDemoModeFromUrl());
  const initialDemoSnap = demo ? mockApi.getInitialSnapshot() : null;
  const initialRoute = parseRoute();

  const [page, setPage] = useState<NavPage>(initialRoute.page);
  const [selectedWorker, setSelectedWorker] = useState<string | null>(initialRoute.worker ?? null);
  const [oauthRequestId, setOauthRequestId] = useState<string | null>(initialRoute.oauthRequestId ?? null);
  const [loginModalOpen, setLoginModalOpen] = useState<boolean>(Boolean(initialRoute.loginView));
  const [workerTab, setWorkerTab] = useState<'invoke' | 'bindings' | 'logs' | 'code'>('invoke');
  const [preselectedBindingType, setPreselectedBindingType] = useState<string | null>(null);

  const [health, setHealth] = useState<HealthResponse | null>(() => initialDemoSnap?.health ?? null);
  const [rpcStatus, setRpcStatus] = useState<RpcStatusResponse | null>(() => initialDemoSnap?.rpcStatus ?? null);
  const [workers, setWorkers] = useState<WorkerSummary[]>(() => initialDemoSnap?.workers ?? []);
  const [bindings, setBindings] = useState<CustomBinding[]>(() => initialDemoSnap?.bindings ?? []);
  const [popStatus, setPopStatus] = useState<PopStatusResponse | null>(() => initialDemoSnap?.popStatus ?? null);
  const [replicatedVersions, setReplicatedVersions] = useState<ReplicatedWorkerVersion[]>(
    () => initialDemoSnap?.replicatedVersions ?? []
  );
  const [storageBackends, setStorageBackends] = useState<StorageBackendsResponse | null>(
    () => initialDemoSnap?.storageBackends ?? null
  );

  // Phase 4 Auth state
  const [authProviders, setAuthProviders] = useState<AuthProvidersResponse | null>(
    () => initialDemoSnap?.authProviders ?? null
  );
  const [authMe, setAuthMe] = useState<AuthMeResponse | null>(
    () => initialDemoSnap?.authMe ?? null
  );
  const [authModalOpen, setAuthModalOpen] = useState(false);

  const [loading, setLoading] = useState(() => !initialDemoSnap);
  const [apiError, setApiError] = useState<string | null>(null);
  const [deployOpen, setDeployOpen] = useState(false);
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

  const refreshAuth = useCallback(async () => {
    try {
      const [providers, me] = await Promise.all([
        api.getAuthProviders().catch(() => null),
        api.getAuthMe().catch(() => null),
      ]);
      if (providers) setAuthProviders(providers);
      if (me) setAuthMe(me);
    } catch {
      // ignore if backend does not support auth endpoints yet
    }
  }, []);

  const refreshAll = useCallback(
    async (silent = false) => {
      if (!silent) setLoading(true);
      setApiError(null);
      try {
        await refreshAuth();
        const [h, rpc, wks, bds, pop, vers, sBackends] = await Promise.all([
          api.getHealth(),
          api.getRpcStatus().catch(() => null),
          api.listWorkers(),
          api.listBindings(),
          api.getPopStatus().catch(() => null),
          api.getPopVersions().catch(() => []),
          api.getStorageBackends().catch(() => null),
        ]);
        setHealth(h);
        setRpcStatus(rpc);
        setWorkers(wks);
        setBindings(bds);
        setPopStatus(pop);
        setReplicatedVersions(vers);
        setStorageBackends(sBackends);
      } catch (err) {
        const msg = err instanceof Error ? err.message : 'Unable to reach workerd-api';
        setApiError(msg);
      } finally {
        setLoading(false);
      }
    },
    [refreshAuth]
  );

  useEffect(() => {
    void refreshAll();
  }, [refreshAll, demo]);

  // Keep hash synchronized with navigation (unless on /oauth/consent or /login)
  useEffect(() => {
    if (oauthRequestId || loginModalOpen) return;
    const target =
      page === 'workers' && selectedWorker
        ? `#workers/${encodeURIComponent(selectedWorker)}`
        : `#${page}`;
    if (window.location.hash !== target) {
      window.history.replaceState(
        null,
        '',
        `${window.location.pathname}${window.location.search}${target}`
      );
    }
  }, [page, selectedWorker, oauthRequestId, loginModalOpen]);

  useEffect(() => {
    const onHashChange = () => {
      const next = parseRoute();
      setOauthRequestId(next.oauthRequestId ?? null);
      setLoginModalOpen(Boolean(next.loginView));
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
      next
        ? 'Using realistic in-browser 3-POP cluster, SSO & native resource data.'
        : 'Fetching live data from /api/v1/*.'
    );
  };

  const handleUserLoggedIn = (user: AuthUser) => {
    setAuthMe({
      authenticated: true,
      auth_enabled: Boolean(authProviders?.auth_enabled),
      auth_mode: authProviders?.auth_mode,
      user,
    });
    setLoginModalOpen(false);
    notify('success', `Signed in as ${user.display_name || user.username}`, `Role: ${user.role}`);
    void refreshAll(true);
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
    notify(
      'success',
      `Worker "${saved.name}" deployed`,
      `Endpoint: ${saved.public_url || `/w/${saved.name}`}`
    );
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

  // Dedicated full-screen Wrangler OAuth Consent view (/oauth/consent?request_id=...)
  if (oauthRequestId) {
    return (
      <OAuthConsentPage
        requestId={oauthRequestId}
        providers={authProviders}
        currentUser={authMe?.user ?? null}
        onUserLoggedIn={handleUserLoggedIn}
        onExitDemo={() => {
          setOauthRequestId(null);
          window.history.replaceState(null, '', `${window.location.pathname}${window.location.search}#overview`);
        }}
      />
    );
  }

  // Automatic full-screen Login Gate when auth_mode === 'required' and unauthenticated
  const authRequired =
    (authProviders?.auth_mode === 'required' || authMe?.auth_mode === 'required') &&
    authMe !== null &&
    !authMe.authenticated;

  if (authRequired) {
    return (
      <LoginPage
        providers={authProviders}
        required
        nextUrl={window.location.pathname + window.location.search + window.location.hash}
        onSuccess={handleUserLoggedIn}
      />
    );
  }

  // Dedicated full-screen Login preview when navigated to #login
  if (loginModalOpen && window.location.hash === '#login') {
    return (
      <LoginPage
        providers={authProviders}
        required
        nextUrl="/"
        onSuccess={(u) => {
          handleUserLoggedIn(u);
          window.history.replaceState(null, '', `${window.location.pathname}${window.location.search}#overview`);
        }}
        onCancel={() => {
          setLoginModalOpen(false);
          window.history.replaceState(null, '', `${window.location.pathname}${window.location.search}#overview`);
        }}
      />
    );
  }

  const rpcOnline = Boolean(rpcStatus?.connected ?? health?.rpc?.connected);
  const currentUser = authMe?.user ?? null;
  const popId = popStatus?.pop_id || health?.pop?.pop_id;
  const isGlobalLeader = Boolean(popStatus?.is_global_leader ?? health?.pop?.is_global_leader);

  const pageTitle =
    page === 'overview'
      ? 'Cluster Overview'
      : page === 'resources'
        ? 'Native Resources Explorer'
        : page === 'bindings'
          ? 'Custom Bindings & Erlang RPC'
          : page === 'pops'
            ? 'POPs & Global Federation'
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
            className={`nav-item ${page === 'resources' ? 'active' : ''}`}
            onClick={() => {
              setPage('resources');
              setSelectedWorker(null);
            }}
          >
            <Database size={16} />
            <span className="nav-label">Native Resources</span>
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

          <div className="nav-section-label">Global Edge</div>

          <button
            type="button"
            className={`nav-item ${page === 'pops' ? 'active' : ''}`}
            onClick={() => {
              setPage('pops');
              setSelectedWorker(null);
            }}
          >
            <Globe size={16} />
            <span className="nav-label">POPs &amp; Federation</span>
            <span className="nav-badge">{1 + (popStatus?.peers?.length ?? 0)}</span>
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
                  {rpcOnline
                    ? `OTP ${rpcStatus?.status?.otp_release || health?.rpc?.otp_release || '29'}`
                    : 'Down'}
                </span>
              </span>
            </div>
            {popId && (
              <div className="status-mini-row">
                <span className="text-muted">POP</span>
                <span className="flex-row" style={{ gap: 4 }}>
                  {isGlobalLeader && <Crown size={11} color="#f59e0b" />}
                  <span className="mono" style={{ fontSize: 11.5 }}>
                    {popId}
                  </span>
                </span>
              </div>
            )}
          </div>
        </div>
      </aside>

      {/* Main Content */}
      <div className="main-area">
        <header className="topbar">
          <div className="topbar-left">
            <h1 className="topbar-title">{pageTitle}</h1>
            {popId && (
              <button
                type="button"
                className={`badge mono ${isGlobalLeader ? 'badge-amber' : 'badge-blue'}`}
                style={{ cursor: 'pointer' }}
                title="View Multi-POP Federation & Leader Election"
                onClick={() => {
                  setPage('pops');
                  setSelectedWorker(null);
                }}
              >
                {isGlobalLeader ? <Crown size={11} /> : <Globe size={11} />}
                {popId} • {isGlobalLeader ? 'Leader' : 'Follower'}
              </button>
            )}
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

            {currentUser ? (
              <button
                type="button"
                className="btn btn-sm"
                onClick={() => setAuthModalOpen(true)}
                title="Account, Personal API Tokens & SSO Settings"
              >
                <User size={13} color="#38bdf8" />
                <span>{currentUser.username}</span>
                <span className="badge badge-orange mono" style={{ padding: '0 6px', fontSize: 10 }}>
                  {currentUser.role}
                </span>
              </button>
            ) : (
              <button
                type="button"
                className="btn btn-sm"
                onClick={() => setLoginModalOpen(true)}
              >
                <LogIn size={13} /> Sign In
              </button>
            )}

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
                  Unable to reach <code className="mono">/api/v1/health</code> ({apiError}). Make
                  sure <code className="mono">workerd-api</code> is running on{' '}
                  <code className="mono">:8787</code>, or switch to Demo Mode to explore the UI.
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
              storageBackends={storageBackends}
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

          {page === 'resources' && (
            <ResourcesPage storageBackends={storageBackends} onNotify={notify} />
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

          {page === 'pops' && (
            <PopsPage
              popStatus={popStatus}
              replicatedVersions={replicatedVersions}
              onRefresh={() => refreshAll(true)}
              onSelectWorker={(name) => handleSelectWorker(name, 'invoke')}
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

      {/* Optional Login Modal */}
      {loginModalOpen && (
        <div className="modal-center" onClick={() => setLoginModalOpen(false)}>
          <div onClick={(e) => e.stopPropagation()}>
            <LoginPage
              providers={authProviders}
              onSuccess={handleUserLoggedIn}
              onCancel={() => setLoginModalOpen(false)}
            />
          </div>
        </div>
      )}

      {/* User Profile, PATs & Local Users Admin Modal */}
      <AuthSettingsModal
        open={authModalOpen}
        user={currentUser}
        providers={authProviders}
        onClose={() => setAuthModalOpen(false)}
        onLoggedOut={() => {
          setAuthMe((prev) => (prev ? { ...prev, authenticated: false, user: null } : null));
          void refreshAll(true);
        }}
        onOpenLogin={() => setLoginModalOpen(true)}
        onNotify={notify}
      />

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
