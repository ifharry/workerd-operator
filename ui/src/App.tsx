import { useCallback, useEffect, useState } from 'react';
import {
  Badge,
  Banner,
  Button,
  Dialog,
  Text,
  Tooltip,
  useKumoToastManager,
} from '@cloudflare/kumo';
import {
  ArrowsClockwiseIcon,
  CrownIcon,
  CubeIcon,
  DatabaseIcon,
  FlaskIcon,
  GlobeHemisphereWestIcon,
  MoonIcon,
  PaintBrushIcon,
  PlusIcon,
  SignInIcon,
  SquaresFourIcon,
  StackIcon,
  SunIcon,
  UserCircleIcon,
  WarningIcon,
} from '@phosphor-icons/react';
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
  BrandingConfig,
  ClustersResponse,
  CreateBindingRequest,
  CreateWorkerRequest,
  CustomBinding,
  HealthResponse,
  PopStatusResponse,
  ReplicatedWorkerVersion,
  RpcStatusResponse,
  StorageBackendsResponse,
  WorkerSummary,
} from './api/types';
import { DEFAULT_BRANDING } from './api/types';
import { AuthSettingsModal } from './components/AuthSettingsModal';
import { BindingsPage } from './components/BindingsPage';
import { BrandLogo } from './components/BrandLogo';
import { BrandingSettingsDialog } from './components/BrandingSettingsDialog';
import { ClusterDetailPage } from './components/ClusterDetailPage';
import { ClustersPage } from './components/ClustersPage';
import { DeployWorkerDrawer } from './components/DeployWorkerDrawer';
import { LoginPage } from './components/LoginPage';
import { OAuthConsentPage } from './components/OAuthConsentPage';
import { OverviewPage } from './components/OverviewPage';
import { ResourcesPage } from './components/ResourcesPage';
import { WorkerDetailPage } from './components/WorkerDetailPage';
import { WorkersPage } from './components/WorkersPage';
import {
  applyBrandingToDocument,
  applyColorMode,
  getInitialColorMode,
} from './utils/theme';
import type { ColorMode } from './utils/theme';

type NavPage = 'overview' | 'workers' | 'resources' | 'bindings' | 'clusters';

function parseRoute(): {
  page: NavPage;
  worker?: string;
  cluster?: string;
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
  if (pathname.startsWith('/clusters/')) {
    const popId = decodeURIComponent(pathname.slice('/clusters/'.length));
    if (popId) return { page: 'clusters', cluster: popId };
  }
  if (pathname === '/clusters') {
    return { page: 'clusters' };
  }
  if (rawHash.startsWith('clusters/')) {
    const popId = decodeURIComponent(rawHash.slice('clusters/'.length));
    if (popId) return { page: 'clusters', cluster: popId };
  }
  if (rawHash === 'clusters' || rawHash === 'pops') return { page: 'clusters' };
  if (rawHash.startsWith('workers/')) {
    const name = decodeURIComponent(rawHash.slice('workers/'.length));
    if (name) return { page: 'workers', worker: name };
  }
  if (rawHash === 'workers') return { page: 'workers' };
  if (rawHash === 'resources' || rawHash.startsWith('resources?')) return { page: 'resources' };
  if (rawHash === 'bindings') return { page: 'bindings' };
  return { page: 'overview' };
}

export function App() {
  const toastManager = useKumoToastManager();
  const [demo, setDemo] = useState<boolean>(() => initDemoModeFromUrl());
  const initialDemoSnap = demo ? mockApi.getInitialSnapshot() : null;
  const initialRoute = parseRoute();

  const [colorMode, setColorMode] = useState<ColorMode>(() => getInitialColorMode());
  const [branding, setBranding] = useState<BrandingConfig>(
    () => initialDemoSnap?.branding ?? { ...DEFAULT_BRANDING }
  );
  const [brandingDialogOpen, setBrandingDialogOpen] = useState(false);

  const [page, setPage] = useState<NavPage>(initialRoute.page);
  const [selectedWorker, setSelectedWorker] = useState<string | null>(initialRoute.worker ?? null);
  const [selectedCluster, setSelectedCluster] = useState<string | null>(initialRoute.cluster ?? null);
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
  const [clustersData, setClustersData] = useState<ClustersResponse | null>(
    () => initialDemoSnap?.clusters ?? null
  );

  // Auth state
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

  const notify = useCallback(
    (type: 'success' | 'error' | 'info', title: string, detail?: string) => {
      toastManager.add({
        title,
        description: detail,
        variant: type === 'error' ? 'error' : type === 'success' ? 'success' : 'info',
      });
    },
    [toastManager]
  );

  // Sync Kumo color mode to <html data-mode="...">
  useEffect(() => {
    applyColorMode(colorMode);
  }, [colorMode]);

  // Sync branding title, accent, and favicon
  useEffect(() => {
    applyBrandingToDocument(branding);
  }, [branding]);

  // Fetch public branding on boot (even when unauthenticated)
  const refreshBranding = useCallback(async () => {
    try {
      const b = await api.getBranding();
      setBranding(b);
    } catch {
      // keep defaults
    }
  }, []);

  const refreshAuth = useCallback(async () => {
    try {
      const [providers, me] = await Promise.all([
        api.getAuthProviders().catch(() => null),
        api.getAuthMe().catch(() => null),
      ]);
      if (providers) setAuthProviders(providers);
      if (me) setAuthMe(me);
    } catch {
      // ignore if backend does not support auth endpoints
    }
  }, []);

  const refreshAll = useCallback(
    async (silent = false) => {
      if (!silent) setLoading(true);
      setApiError(null);
      try {
        await Promise.all([refreshBranding(), refreshAuth()]);
        const [h, rpc, wks, bds, pop, vers, sBackends, clus] = await Promise.all([
          api.getHealth(),
          api.getRpcStatus().catch(() => null),
          api.listWorkers(),
          api.listBindings(),
          api.getPopStatus().catch(() => null),
          api.getPopVersions().catch(() => []),
          api.getStorageBackends().catch(() => null),
          api.getClusters().catch(() => null),
        ]);
        setHealth(h);
        setRpcStatus(rpc);
        setWorkers(wks);
        setBindings(bds);
        setPopStatus(pop);
        setReplicatedVersions(vers);
        setStorageBackends(sBackends);
        setClustersData(clus);
      } catch (err) {
        const msg = err instanceof Error ? err.message : 'Unable to reach workerd-api';
        setApiError(msg);
      } finally {
        setLoading(false);
      }
    },
    [refreshAuth, refreshBranding]
  );

  useEffect(() => {
    void refreshAll();
  }, [refreshAll, demo]);

  // Keep hash synchronized with navigation
  useEffect(() => {
    if (oauthRequestId || loginModalOpen) return;
    const target =
      page === 'workers' && selectedWorker
        ? `#workers/${encodeURIComponent(selectedWorker)}`
        : page === 'clusters' && selectedCluster
          ? `#clusters/${encodeURIComponent(selectedCluster)}`
          : `#${page}`;
    if (window.location.hash !== target) {
      window.history.replaceState(
        null,
        '',
        `${window.location.pathname}${window.location.search}${target}`
      );
    }
  }, [page, selectedWorker, selectedCluster, oauthRequestId, loginModalOpen]);

  useEffect(() => {
    const onHashChange = () => {
      const next = parseRoute();
      setOauthRequestId(next.oauthRequestId ?? null);
      setLoginModalOpen(Boolean(next.loginView));
      setPage(next.page);
      setSelectedWorker(next.worker ?? null);
      setSelectedCluster(next.cluster ?? null);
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
      next ? 'Demo mode enabled' : 'Connected to live API',
      next
        ? 'Using realistic East & West Coast Anycast multi-POP, SSO, and native resource data.'
        : 'Fetching live data from /api/v1/*.'
    );
  };

  const handleSaveBranding = async (cfg: BrandingConfig) => {
    const saved = await api.updateBranding(cfg);
    setBranding(saved);
    notify('success', 'Branding updated', `Now showing ${saved.company_name}.`);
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
    setSelectedCluster(null);
    setPage('workers');
  };

  const handleSelectCluster = (popId: string) => {
    setSelectedCluster(popId);
    setSelectedWorker(null);
    setPage('clusters');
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

  // Dedicated full-screen Wrangler OAuth Consent view
  if (oauthRequestId) {
    return (
      <OAuthConsentPage
        branding={branding}
        colorMode={colorMode}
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

  // Full-screen Login Gate when auth_mode === 'required'
  const authRequired =
    (authProviders?.auth_mode === 'required' || authMe?.auth_mode === 'required') &&
    authMe !== null &&
    !authMe.authenticated;

  if (authRequired) {
    return (
      <LoginPage
        branding={branding}
        colorMode={colorMode}
        providers={authProviders}
        required
        nextUrl={window.location.pathname + window.location.search + window.location.hash}
        onSuccess={handleUserLoggedIn}
      />
    );
  }

  // Dedicated full-screen Login preview (#login)
  const isFullScreenLogin = loginModalOpen && window.location.hash === '#login';
  if (isFullScreenLogin) {
    return (
      <LoginPage
        branding={branding}
        colorMode={colorMode}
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
  const popId = popStatus?.pop_id || health?.pop?.pop_id || clustersData?.primary_ingress_pop;
  const isGlobalLeader = Boolean(popStatus?.is_global_leader ?? health?.pop?.is_global_leader);
  const popCount = clustersData?.clusters?.length ?? 1 + (popStatus?.peers?.length ?? 0);

  const pageTitle =
    page === 'overview'
      ? 'Cluster overview'
      : page === 'resources'
        ? 'Native resources explorer'
        : page === 'bindings'
          ? 'Custom bindings & Erlang RPC'
          : page === 'clusters'
            ? selectedCluster
              ? `Clusters / ${selectedCluster}`
              : 'Clusters & region lag'
            : selectedWorker
              ? `Workers / ${selectedWorker}`
              : 'Workers';

  const navItems: Array<{
    section: 'Control plane' | 'Global edge';
    id: NavPage;
    label: string;
    icon: React.ReactNode;
    count?: number;
  }> = [
    { section: 'Control plane', id: 'overview', label: 'Overview', icon: <SquaresFourIcon size={17} /> },
    { section: 'Control plane', id: 'workers', label: 'Workers', icon: <CubeIcon size={17} />, count: workers.length },
    { section: 'Control plane', id: 'resources', label: 'Native resources', icon: <DatabaseIcon size={17} /> },
    { section: 'Control plane', id: 'bindings', label: 'Custom bindings', icon: <StackIcon size={17} />, count: bindings.length },
    {
      section: 'Global edge',
      id: 'clusters',
      label: 'Clusters & region lag',
      icon: <GlobeHemisphereWestIcon size={17} />,
      count: popCount,
    },
  ];

  return (
    <div className="flex min-h-screen bg-kumo-canvas text-kumo-default">
      {/* Sidebar */}
      <aside className="sticky top-0 flex h-screen w-64 shrink-0 flex-col border-r border-kumo-line bg-kumo-base">
        {/* White-Label Brand Header */}
        <div className="flex h-14 items-center justify-between gap-2 border-b border-kumo-line px-4">
          <BrandLogo branding={branding} colorMode={colorMode} size="md" showText showTagline />
        </div>

        {/* Navigation */}
        <nav className="flex flex-1 flex-col gap-5 overflow-y-auto px-3 py-4">
          {(['Control plane', 'Global edge'] as const).map((section) => (
            <div key={section} className="grid gap-1">
              <div className="px-2.5 pb-1 text-xs font-medium text-kumo-subtle">{section}</div>
              {navItems
                .filter((item) => item.section === section)
                .map((item) => {
                  const active = page === item.id;
                  return (
                    <button
                      key={item.id}
                      type="button"
                      onClick={() => {
                        setPage(item.id);
                        setSelectedWorker(null);
                        setSelectedCluster(null);
                        if (item.id === 'bindings') setPreselectedBindingType(null);
                      }}
                      className={`flex w-full cursor-pointer items-center justify-between gap-2 rounded-lg px-2.5 py-2 text-sm ${
                        active
                          ? 'bg-kumo-tint font-medium text-kumo-strong'
                          : 'text-kumo-subtle hover:bg-kumo-tint hover:text-kumo-default'
                      }`}
                    >
                      <span className="flex items-center gap-2.5 min-w-0">
                        <span className={active ? 'text-kumo-brand' : 'text-kumo-subtle'}>
                          {item.icon}
                        </span>
                        <span className="truncate">{item.label}</span>
                      </span>
                      {item.count != null && (
                        <Badge variant={active ? 'orange' : 'secondary'} className="font-mono text-[11px]">
                          {item.count}
                        </Badge>
                      )}
                    </button>
                  );
                })}
            </div>
          ))}
        </nav>

        {/* Sidebar Cluster Status & Branding Footer */}
        <div className="grid gap-2.5 border-t border-kumo-line bg-kumo-elevated px-3.5 py-3">
          <div className="grid gap-1.5 text-xs">
            <div className="flex items-center justify-between">
              <span className="text-kumo-subtle">Cluster</span>
              <span className="inline-flex items-center gap-1.5 font-mono text-kumo-default">
                <span
                  className={`h-2 w-2 rounded-full ${
                    health?.status === 'ok' ? 'bg-kumo-success' : 'bg-kumo-warning'
                  }`}
                />
                {health?.backend === 'k8s'
                  ? 'Kubernetes'
                  : health?.backend === 'memory'
                    ? 'Local'
                    : 'Offline'}
              </span>
            </div>
            <div className="flex items-center justify-between">
              <span className="text-kumo-subtle">Erlang RPC</span>
              <span className="inline-flex items-center gap-1.5 font-mono text-kumo-default">
                <span
                  className={`h-2 w-2 rounded-full ${
                    rpcOnline ? 'bg-kumo-success status-pulse' : 'bg-kumo-danger'
                  }`}
                />
                {rpcOnline
                  ? `OTP ${rpcStatus?.status?.otp_release || health?.rpc?.otp_release || '29'}`
                  : 'Down'}
              </span>
            </div>
            {popId && (
              <div className="flex items-center justify-between">
                <span className="text-kumo-subtle">POP</span>
                <span className="inline-flex items-center gap-1 font-mono text-kumo-default">
                  {isGlobalLeader && <CrownIcon size={12} weight="fill" className="text-kumo-warning" />}
                  {popId}
                </span>
              </div>
            )}
          </div>

          <Button
            size="xs"
            variant="outline"
            className="w-full"
            icon={<PaintBrushIcon size={13} />}
            onClick={() => setBrandingDialogOpen(true)}
          >
            Branding settings
          </Button>
        </div>
      </aside>

      {/* Main Content Area */}
      <div className="flex min-w-0 flex-1 flex-col">
        {/* Sticky Top Bar (with border-b border-kumo-line per kumo-design sticky-borders) */}
        <header className="sticky top-0 z-20 flex h-14 items-center justify-between gap-3 border-b border-kumo-line bg-kumo-base px-6">
          <div className="flex min-w-0 items-center gap-2.5">
            <Text as="h1" variant="heading" truncate>
              {pageTitle}
            </Text>
            {popId && (
              <button
                type="button"
                onClick={() => {
                  setPage('clusters');
                  setSelectedCluster(null);
                  setSelectedWorker(null);
                }}
                className="cursor-pointer"
                title="View Clusters & Region Lag"
              >
                <Badge variant={isGlobalLeader ? 'warning' : 'blue'} className="font-mono text-xs">
                  <span className="inline-flex items-center gap-1">
                    {isGlobalLeader ? <CrownIcon size={11} weight="fill" /> : <GlobeHemisphereWestIcon size={11} />}
                    {popId} · {isGlobalLeader ? 'Leader' : 'Follower'}
                  </span>
                </Badge>
              </button>
            )}
            {demo && (
              <Badge variant="orange">
                <span className="inline-flex items-center gap-1">
                  <FlaskIcon size={11} /> Demo
                </span>
              </Badge>
            )}
          </div>

          <div className="flex shrink-0 items-center gap-2">
            <Tooltip
              content={colorMode === 'dark' ? 'Switch to light mode' : 'Switch to dark mode'}
              render={
                <Button
                  size="sm"
                  variant="ghost"
                  shape="square"
                  aria-label="Toggle color mode"
                  icon={colorMode === 'dark' ? <SunIcon size={16} /> : <MoonIcon size={16} />}
                  onClick={() => setColorMode((m) => (m === 'dark' ? 'light' : 'dark'))}
                />
              }
            />

            <Tooltip
              content="Customize company logo & branding"
              render={
                <Button
                  size="sm"
                  variant="ghost"
                  shape="square"
                  aria-label="Branding settings"
                  icon={<PaintBrushIcon size={16} />}
                  onClick={() => setBrandingDialogOpen(true)}
                />
              }
            />

            <Button
              size="sm"
              variant={demo ? 'outline' : 'secondary'}
              icon={<FlaskIcon size={14} />}
              onClick={handleToggleDemo}
            >
              {demo ? 'Exit demo' : 'Demo data'}
            </Button>

            {currentUser ? (
              <Button
                size="sm"
                variant="secondary"
                icon={<UserCircleIcon size={15} className="text-kumo-info" />}
                onClick={() => setAuthModalOpen(true)}
              >
                <span>{currentUser.username}</span>
                <Badge variant="orange" className="ml-1 font-mono text-[10px]">
                  {currentUser.role}
                </Badge>
              </Button>
            ) : (
              <Button
                size="sm"
                variant="secondary"
                icon={<SignInIcon size={14} />}
                onClick={() => setLoginModalOpen(true)}
              >
                Sign in
              </Button>
            )}

            <Tooltip
              content="Refresh cluster state"
              render={
                <Button
                  size="sm"
                  variant="secondary"
                  shape="square"
                  aria-label="Refresh cluster state"
                  icon={<ArrowsClockwiseIcon size={15} />}
                  onClick={() => void refreshAll()}
                />
              }
            />

            <Button
              size="sm"
              variant="primary"
              icon={<PlusIcon size={14} />}
              onClick={() => setDeployOpen(true)}
            >
              Deploy Worker
            </Button>
          </div>
        </header>

        {/* Page Body */}
        <main className="mx-auto w-full max-w-[1440px] flex-1 px-6 py-6">
          <div className="grid gap-6">
            {apiError && !demo && (
              <Banner
                variant="alert"
                icon={<WarningIcon size={18} weight="fill" />}
                title="Unable to reach workerd-api"
                description={
                  <span>
                    Could not fetch <span className="font-mono text-[0.9em]">/api/v1/health</span> ({apiError}). Make sure{' '}
                    <span className="font-mono text-[0.9em]">workerd-api</span> is running on{' '}
                    <span className="font-mono text-[0.9em]">:8787</span>, or switch to Demo Mode to explore the UI.
                  </span>
                }
                action={
                  <Banner.Action onClick={handleToggleDemo}>
                    Enable demo mode
                  </Banner.Action>
                }
              />
            )}

            {page === 'overview' && (
              <OverviewPage
                branding={branding}
                health={health}
                rpcStatus={rpcStatus}
                storageBackends={storageBackends}
                clustersData={clustersData}
                workers={workers}
                bindings={bindings}
                onSelectWorker={(name) => handleSelectWorker(name, 'invoke')}
                onSelectCluster={handleSelectCluster}
                onOpenDeployDrawer={() => setDeployOpen(true)}
                onNavigate={(target) => {
                  setPage(target);
                  setSelectedWorker(null);
                  setSelectedCluster(null);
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

            {page === 'clusters' && !selectedCluster && (
              <ClustersPage
                clustersData={clustersData}
                popStatus={popStatus}
                loading={loading}
                onSelectCluster={handleSelectCluster}
                onRefresh={() => refreshAll(true)}
                onNotify={notify}
              />
            )}

            {page === 'clusters' && selectedCluster && (
              <ClusterDetailPage
                popId={selectedCluster}
                replicatedVersions={replicatedVersions}
                onBack={() => setSelectedCluster(null)}
                onSelectCluster={handleSelectCluster}
                onSelectWorker={(name) => handleSelectWorker(name, 'invoke')}
                onRefresh={() => refreshAll(true)}
                onNotify={notify}
              />
            )}
          </div>
        </main>
      </div>

      {/* Always-mounted Dialogs (kumo-design dialog-rendering rule) */}
      <DeployWorkerDrawer
        open={deployOpen}
        availableBindings={bindings}
        onClose={() => setDeployOpen(false)}
        onDeploy={handleDeployWorker}
      />

      <BrandingSettingsDialog
        open={brandingDialogOpen}
        branding={branding}
        colorMode={colorMode}
        onOpenChange={setBrandingDialogOpen}
        onSave={handleSaveBranding}
      />

      <Dialog.Root
        open={loginModalOpen && !isFullScreenLogin}
        onOpenChange={(next) => !next && setLoginModalOpen(false)}
      >
        <Dialog size="base" className="p-0 overflow-hidden bg-transparent shadow-none ring-0">
          <LoginPage
            branding={branding}
            colorMode={colorMode}
            providers={authProviders}
            onSuccess={handleUserLoggedIn}
            onCancel={() => setLoginModalOpen(false)}
          />
        </Dialog>
      </Dialog.Root>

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
    </div>
  );
}

export default App;
