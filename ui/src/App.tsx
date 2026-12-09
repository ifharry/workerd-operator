import { useCallback, useEffect, useState } from 'react';
import {
  Box,
  Cable,
  ChevronRight,
  Database,
  Globe,
  LogIn,
  LogOut,
  Moon,
  Palette,
  Settings,
  Sun,
  User,
} from 'lucide-react';
import { OFFICIAL_BINDINGS_CATALOG } from '@/api/catalog';
import { api, initDemoModeFromUrl, isDemoMode, setDemoMode } from '@/api/client';
import { mockApi } from '@/api/mock';
import type {
  AuthMeResponse,
  AuthProvidersResponse,
  AuthUser,
  BindingCatalogEntry,
  BrandingConfig,
  ClustersResponse,
  CreateWorkerRequest,
  CustomBinding,
  WorkerSummary,
} from '@/api/types';
import { DEFAULT_BRANDING } from '@/api/types';
import { AuthSettingsModal } from '@/components/AuthSettingsModal';
import { BindingsPage } from '@/components/BindingsPage';
import { BindingsResourcesPage } from '@/components/BindingsResourcesPage';
import { BrandLogo } from '@/components/BrandLogo';
import { BrandingSettingsDialog } from '@/components/BrandingSettingsDialog';
import { ClusterDetailPage } from '@/components/ClusterDetailPage';
import { ClustersPage } from '@/components/ClustersPage';
import { DeployWorkerDrawer } from '@/components/DeployWorkerDrawer';
import { LoginPage } from '@/components/LoginPage';
import { OAuthConsentPage } from '@/components/OAuthConsentPage';
import { StatusDot } from '@/components/StatusDot';
import { WorkerDetailPage, type WorkerTabId } from '@/components/WorkerDetailPage';
import { WorkersPage } from '@/components/WorkersPage';
import { Badge } from '@/components/ui/badge';
import { Button } from '@/components/ui/button';
import {
  DropdownMenu,
  DropdownMenuContent,
  DropdownMenuItem,
  DropdownMenuLabel,
  DropdownMenuSeparator,
  DropdownMenuTrigger,
} from '@/components/ui/dropdown-menu';
import { ToastViewport, type ToastItem } from '@/components/ui/toast';
import { cn } from '@/lib/utils';
import {
  applyBrandingToDocument,
  applyColorMode,
  getInitialColorMode,
  type ColorMode,
} from '@/utils/theme';

type NavPage = 'workers' | 'bindings' | 'clusters' | 'custom-bindings';

interface ParsedRoute {
  page: NavPage;
  worker?: string;
  workerTab?: WorkerTabId;
  cluster?: string;
  bindingsTab?: string;
  oauthRequestId?: string;
  loginView?: boolean;
}

function parseRoute(): ParsedRoute {
  if (typeof window === 'undefined') return { page: 'workers' };
  const pathname = window.location.pathname;
  const search = new URLSearchParams(window.location.search);
  const rawHash = window.location.hash.replace(/^#\/?/, '');

  if (pathname === '/oauth/consent' || rawHash.startsWith('oauth/consent')) {
    const hashQuery = rawHash.includes('?') ? new URLSearchParams(rawHash.split('?')[1]) : null;
    const reqId = search.get('request_id') || hashQuery?.get('request_id') || 'demo-req-wrangler';
    return { page: 'workers', oauthRequestId: reqId };
  }
  if (pathname === '/login' || rawHash === 'login') {
    return { page: 'workers', loginView: true };
  }
  const routeStr = rawHash || pathname.replace(/^\/+/, '');
  const [cleanPath, queryStr] = routeStr.split('?');
  const qParams = new URLSearchParams(queryStr || '');

  if (cleanPath.startsWith('clusters/')) {
    const popId = decodeURIComponent(cleanPath.slice('clusters/'.length));
    if (popId) return { page: 'clusters', cluster: popId };
  }
  if (cleanPath === 'clusters' || cleanPath === 'pops') return { page: 'clusters' };
  if (cleanPath === 'custom-bindings') return { page: 'custom-bindings' };
  if (cleanPath === 'bindings' || cleanPath === 'resources') {
    return { page: 'bindings', bindingsTab: qParams.get('tab') || (cleanPath === 'resources' ? 'kv' : 'catalog') };
  }
  if (cleanPath.startsWith('workers/')) {
    const parts = cleanPath.slice('workers/'.length).split('/');
    const name = decodeURIComponent(parts[0] || '');
    const tab = parts[1] as WorkerTabId | undefined;
    if (name) {
      return {
        page: 'workers',
        worker: name,
        workerTab: ['metrics', 'deployments', 'triggers', 'settings', 'code'].includes(tab || '')
          ? tab
          : 'metrics',
      };
    }
  }
  return { page: 'workers' };
}

export function App() {
  const [demo, setDemo] = useState<boolean>(() => initDemoModeFromUrl());
  const snap = demo ? mockApi.getInitialSnapshot() : null;
  const initialRoute = parseRoute();

  const [colorMode, setColorMode] = useState<ColorMode>(() => getInitialColorMode());
  const [branding, setBranding] = useState<BrandingConfig>(
    () => snap?.branding ?? { ...DEFAULT_BRANDING }
  );

  const [page, setPage] = useState<NavPage>(initialRoute.page);
  const [selectedWorker, setSelectedWorker] = useState<string | null>(initialRoute.worker ?? null);
  const [workerTab, setWorkerTab] = useState<WorkerTabId>(initialRoute.workerTab ?? 'metrics');
  const [selectedCluster, setSelectedCluster] = useState<string | null>(initialRoute.cluster ?? null);
  const [bindingsTab, setBindingsTab] = useState<string>(initialRoute.bindingsTab ?? 'catalog');
  const [oauthRequestId, setOauthRequestId] = useState<string | null>(
    initialRoute.oauthRequestId ?? null
  );
  const [loginOpen, setLoginOpen] = useState<boolean>(Boolean(initialRoute.loginView));

  const [workers, setWorkers] = useState<WorkerSummary[]>(() => snap?.workers ?? []);
  const [catalog, setCatalog] = useState<BindingCatalogEntry[]>(
    () => snap?.catalog ?? OFFICIAL_BINDINGS_CATALOG
  );
  const [customBindings, setCustomBindings] = useState<CustomBinding[]>(() => snap?.bindings ?? []);
  const [clustersData, setClustersData] = useState<ClustersResponse | null>(
    () => snap?.clusters ?? null
  );
  const [authProviders, setAuthProviders] = useState<AuthProvidersResponse | null>(
    () => snap?.authProviders ?? null
  );
  const [authMe, setAuthMe] = useState<AuthMeResponse | null>(() => snap?.authMe ?? null);

  const [loading, setLoading] = useState(() => !snap);
  const [deployOpen, setDeployOpen] = useState(false);
  const [brandingOpen, setBrandingOpen] = useState(false);
  const [authModalOpen, setAuthModalOpen] = useState(false);
  const [toasts, setToasts] = useState<ToastItem[]>([]);

  const notify = useCallback(
    (type: 'success' | 'error' | 'info', title: string, detail?: string) => {
      const id = `${Date.now()}-${Math.random().toString(36).slice(2, 6)}`;
      setToasts((prev) => [...prev.slice(-3), { id, type, title, detail }]);
      window.setTimeout(() => {
        setToasts((prev) => prev.filter((t) => t.id !== id));
      }, 4500);
    },
    []
  );

  useEffect(() => {
    applyColorMode(colorMode);
  }, [colorMode]);

  useEffect(() => {
    applyBrandingToDocument(branding);
  }, [branding]);

  const refreshAll = useCallback(async (silent = false) => {
    if (!silent) setLoading(true);
    try {
      const [b, providers, me, wks, cat, cbs, clus] = await Promise.all([
        api.getBranding().catch(() => ({ ...DEFAULT_BRANDING })),
        api.getAuthProviders().catch(() => null),
        api.getAuthMe().catch(() => null),
        api.listWorkers().catch(() => []),
        api.listBindingCatalog().catch(() => OFFICIAL_BINDINGS_CATALOG),
        api.listCustomBindings().catch(() => []),
        api.getClusters().catch(() => null),
      ]);
      setBranding(b);
      if (providers) setAuthProviders(providers);
      if (me) setAuthMe(me);
      setWorkers(wks);
      setCatalog(cat);
      setCustomBindings(cbs);
      setClustersData(clus);
    } finally {
      setLoading(false);
    }
  }, []);

  useEffect(() => {
    void refreshAll();
  }, [refreshAll, demo]);

  // Sync URL hash
  useEffect(() => {
    if (oauthRequestId || loginOpen) return;
    let target = `#${page}`;
    if (page === 'workers' && selectedWorker) {
      target = `#workers/${encodeURIComponent(selectedWorker)}/${workerTab}`;
    } else if (page === 'clusters' && selectedCluster) {
      target = `#clusters/${encodeURIComponent(selectedCluster)}`;
    }
    if (window.location.hash !== target) {
      window.history.replaceState(
        null,
        '',
        `${window.location.pathname}${window.location.search}${target}`
      );
    }
  }, [page, selectedWorker, workerTab, selectedCluster, oauthRequestId, loginOpen]);

  useEffect(() => {
    const onHashChange = () => {
      const next = parseRoute();
      setOauthRequestId(next.oauthRequestId ?? null);
      setLoginOpen(Boolean(next.loginView));
      setPage(next.page);
      setSelectedWorker(next.worker ?? null);
      if (next.workerTab) setWorkerTab(next.workerTab);
      setSelectedCluster(next.cluster ?? null);
      if (next.bindingsTab) setBindingsTab(next.bindingsTab);
    };
    window.addEventListener('hashchange', onHashChange);
    return () => window.removeEventListener('hashchange', onHashChange);
  }, []);

  const handleDeployWorker = async (req: CreateWorkerRequest) => {
    const created = await api.saveWorker(req);
    await refreshAll(true);
    setPage('workers');
    setSelectedWorker(created.name);
    setWorkerTab('metrics');
    notify('success', 'Worker deployed', `${created.name} is ready.`);
  };

  const handleDeleteWorkerFromList = async (name: string) => {
    try {
      await api.deleteWorker(name);
      await refreshAll(true);
      notify('success', 'Worker deleted', name);
    } catch (err) {
      notify('error', 'Delete failed', err instanceof Error ? err.message : undefined);
    }
  };

  const handleSaveBranding = async (cfg: BrandingConfig) => {
    const saved = await api.updateBranding(cfg);
    setBranding(saved);
    notify('success', 'Branding saved', `Now showing ${saved.company_name}`);
  };

  const handleToggleDemo = () => {
    const next = !isDemoMode();
    setDemoMode(next);
    setDemo(next);
    notify(
      'info',
      next ? 'Demo mode enabled' : 'Connected to live control plane',
      next ? 'Displaying simulated multi-POP Workers & 26-binding catalog.' : 'Talking real gRPC-Web to /grpc/workerd.v1.*'
    );
  };

  if (oauthRequestId) {
    return (
      <OAuthConsentPage
        requestId={oauthRequestId}
        branding={branding}
        colorMode={colorMode}
        onDone={() => {
          setOauthRequestId(null);
          setPage('workers');
        }}
      />
    );
  }

  if (loginOpen || (authProviders?.auth_mode === 'required' && authMe && !authMe.authenticated)) {
    return (
      <LoginPage
        branding={branding}
        colorMode={colorMode}
        providers={authProviders}
        onSuccess={(user: AuthUser) => {
          setAuthMe({ authenticated: true, auth_enabled: true, user });
          setLoginOpen(false);
          void refreshAll(true);
        }}
        onCancel={authProviders?.auth_mode === 'required' ? undefined : () => setLoginOpen(false)}
      />
    );
  }

  const primaryDomain =
    branding.primary_domain || clustersData?.single_domain || 'edge.workerd.local';
  const leaderPop = clustersData?.primary_ingress_pop || 'pop-us-east';
  const healthyPops = clustersData?.anycast.healthy_pops ?? 1;
  const totalPops = clustersData?.anycast.total_pops ?? 1;

  const navigate = (nextPage: NavPage) => {
    setPage(nextPage);
    setSelectedWorker(null);
    setSelectedCluster(null);
  };

  const navGroups = [
    {
      label: 'Compute',
      items: [{ id: 'workers' as const, label: 'Workers', icon: Box }],
    },
    {
      label: 'Storage & Bindings',
      items: [{ id: 'bindings' as const, label: 'Bindings & Resources', icon: Database }],
    },
    {
      label: 'Network',
      items: [{ id: 'clusters' as const, label: 'Clusters & Lag', icon: Globe }],
    },
    {
      label: 'Platform',
      items: [{ id: 'custom-bindings' as const, label: 'Custom Bindings', icon: Cable }],
    },
  ];

  // Build crisp text-only breadcrumb segments
  const breadcrumbs: Array<{ label: string; onClick?: () => void }> = [];
  if (page === 'workers') {
    breadcrumbs.push({
      label: 'Workers',
      onClick: selectedWorker ? () => setSelectedWorker(null) : undefined,
    });
    if (selectedWorker) {
      breadcrumbs.push({ label: selectedWorker });
      const tabLabels: Record<WorkerTabId, string> = {
        metrics: 'Metrics',
        deployments: 'Deployments',
        triggers: 'Triggers',
        settings: 'Settings',
        code: 'Code & Playground',
      };
      breadcrumbs.push({ label: tabLabels[workerTab] });
    }
  } else if (page === 'bindings') {
    breadcrumbs.push({ label: 'Bindings & Resources' });
  } else if (page === 'clusters') {
    breadcrumbs.push({
      label: 'Clusters & Lag',
      onClick: selectedCluster ? () => setSelectedCluster(null) : undefined,
    });
    if (selectedCluster) breadcrumbs.push({ label: selectedCluster });
  } else if (page === 'custom-bindings') {
    breadcrumbs.push({ label: 'Custom Bindings' });
  }

  return (
    <div className="flex min-h-screen bg-background text-foreground">
      {/* Crisp 220px Left Sidebar */}
      <aside className="sticky top-0 flex h-screen w-[220px] shrink-0 flex-col border-r border-sidebar-border bg-sidebar">
        <div className="flex h-12 items-center gap-2.5 border-b border-sidebar-border px-4">
          <BrandLogo branding={branding} colorMode={colorMode} size={22} />
          <span className="truncate text-sm font-semibold tracking-tight text-sidebar-foreground">
            {branding.company_name}
          </span>
        </div>

        <nav className="flex-1 overflow-y-auto px-2.5 py-4 space-y-5">
          {navGroups.map((group) => (
            <div key={group.label} className="space-y-1">
              <div className="px-2.5 text-[11px] font-medium text-muted-foreground">
                {group.label}
              </div>
              {group.items.map((item) => {
                const Icon = item.icon;
                const active = page === item.id;
                return (
                  <button
                    key={item.id}
                    type="button"
                    onClick={() => navigate(item.id)}
                    className={cn(
                      'relative flex w-full items-center gap-2.5 rounded-md px-2.5 py-1.5 text-sm transition-colors cursor-pointer',
                      active
                        ? 'bg-sidebar-accent font-medium text-sidebar-accent-foreground before:absolute before:left-0 before:top-1.5 before:bottom-1.5 before:w-0.5 before:rounded-full before:bg-primary'
                        : 'text-muted-foreground hover:bg-sidebar-accent/60 hover:text-sidebar-foreground'
                    )}
                  >
                    <Icon className="h-4 w-4 shrink-0" strokeWidth={1.6} />
                    <span className="truncate">{item.label}</span>
                  </button>
                );
              })}
            </div>
          ))}
        </nav>

        <div className="border-t border-sidebar-border p-2.5 space-y-1">
          <button
            type="button"
            onClick={() => setBrandingOpen(true)}
            className="flex w-full items-center gap-2.5 rounded-md px-2.5 py-1.5 text-sm text-muted-foreground hover:bg-sidebar-accent/60 hover:text-sidebar-foreground transition-colors cursor-pointer"
          >
            <Settings className="h-4 w-4 shrink-0" strokeWidth={1.6} />
            <span>Settings / Branding</span>
          </button>
        </div>
      </aside>

      {/* Main Column */}
      <div className="flex min-w-0 flex-1 flex-col">
        {/* Minimalist 48px Top Breadcrumb Bar */}
        <header className="sticky top-0 z-20 flex h-12 items-center justify-between border-b border-border bg-background px-6">
          <nav aria-label="Breadcrumb" className="flex items-center gap-1.5 text-sm min-w-0">
            {breadcrumbs.map((b, idx) => (
              <span key={idx} className="flex items-center gap-1.5 min-w-0">
                {idx > 0 && <ChevronRight className="h-3.5 w-3.5 text-muted-foreground/60 shrink-0" />}
                {b.onClick ? (
                  <button
                    type="button"
                    onClick={b.onClick}
                    className="text-muted-foreground hover:text-foreground transition-colors cursor-pointer truncate"
                  >
                    {b.label}
                  </button>
                ) : (
                  <span
                    className={cn(
                      'truncate',
                      idx === breadcrumbs.length - 1
                        ? 'font-medium text-foreground'
                        : 'text-muted-foreground'
                    )}
                  >
                    {b.label}
                  </span>
                )}
              </span>
            ))}
          </nav>

          <div className="flex items-center gap-2 shrink-0">
            {demo && (
              <Badge variant="outline" className="text-[11px] font-normal">
                Demo data
              </Badge>
            )}

            <button
              type="button"
              onClick={() => navigate('clusters')}
              className="inline-flex h-8 items-center gap-2 rounded-md border border-border bg-background px-2.5 text-xs text-muted-foreground hover:bg-accent hover:text-foreground transition-colors cursor-pointer"
              title="View Clusters & Inter-Region Lag"
            >
              <StatusDot
                status={healthyPops === totalPops ? 'healthy' : 'degraded'}
                label={leaderPop}
                className="font-mono text-[11px]"
              />
              <span className="hidden sm:inline text-muted-foreground">
                · {healthyPops}/{totalPops} POPs
              </span>
            </button>

            <Button
              variant="ghost"
              size="icon"
              onClick={() => setColorMode((m) => (m === 'dark' ? 'light' : 'dark'))}
              title={colorMode === 'dark' ? 'Switch to light mode' : 'Switch to dark mode'}
            >
              {colorMode === 'dark' ? (
                <Sun className="h-4 w-4" strokeWidth={1.6} />
              ) : (
                <Moon className="h-4 w-4" strokeWidth={1.6} />
              )}
              <span className="sr-only">Toggle theme</span>
            </Button>

            <DropdownMenu>
              <DropdownMenuTrigger asChild>
                <Button variant="ghost" size="icon" title="Account & preferences">
                  <User className="h-4 w-4" strokeWidth={1.6} />
                  <span className="sr-only">User menu</span>
                </Button>
              </DropdownMenuTrigger>
              <DropdownMenuContent align="end" className="w-52">
                <DropdownMenuLabel>
                  {authMe?.user ? authMe.user.display_name || authMe.user.username : 'Operator session'}
                </DropdownMenuLabel>
                <DropdownMenuSeparator />
                <DropdownMenuItem onClick={() => setAuthModalOpen(true)}>
                  <User className="h-3.5 w-3.5 text-muted-foreground" />
                  Account, PATs &amp; Users
                </DropdownMenuItem>
                <DropdownMenuItem onClick={() => setBrandingOpen(true)}>
                  <Palette className="h-3.5 w-3.5 text-muted-foreground" />
                  Branding Settings
                </DropdownMenuItem>
                <DropdownMenuItem onClick={handleToggleDemo}>
                  <Database className="h-3.5 w-3.5 text-muted-foreground" />
                  {demo ? 'Switch to Live API' : 'Enable Demo Mode'}
                </DropdownMenuItem>
                <DropdownMenuSeparator />
                {authMe?.authenticated ? (
                  <DropdownMenuItem
                    onClick={async () => {
                      await api.logout().catch(() => {});
                      setAuthMe({ authenticated: false, auth_enabled: Boolean(authMe.auth_enabled), user: null });
                      setLoginOpen(true);
                    }}
                  >
                    <LogOut className="h-3.5 w-3.5 text-muted-foreground" />
                    Sign out
                  </DropdownMenuItem>
                ) : (
                  <DropdownMenuItem onClick={() => setLoginOpen(true)}>
                    <LogIn className="h-3.5 w-3.5 text-muted-foreground" />
                    Sign in
                  </DropdownMenuItem>
                )}
              </DropdownMenuContent>
            </DropdownMenu>
          </div>
        </header>

        {/* Page Content */}
        <main className="mx-auto w-full max-w-6xl flex-1 px-6 py-6">
          {page === 'workers' && !selectedWorker && (
            <WorkersPage
              workers={workers}
              loading={loading}
              primaryDomain={primaryDomain}
              onSelectWorker={(name, tab) => {
                setSelectedWorker(name);
                setWorkerTab((tab as WorkerTabId) || 'metrics');
              }}
              onCreateWorker={() => setDeployOpen(true)}
              onDeleteWorker={handleDeleteWorkerFromList}
            />
          )}

          {page === 'workers' && selectedWorker && (
            <WorkerDetailPage
              workerName={selectedWorker}
              initialTab={workerTab}
              primaryDomain={primaryDomain}
              catalog={catalog}
              customBindings={customBindings}
              onTabChange={setWorkerTab}
              onBack={() => setSelectedWorker(null)}
              onWorkersChanged={() => void refreshAll(true)}
              notify={notify}
            />
          )}

          {page === 'bindings' && (
            <BindingsResourcesPage
              catalog={catalog}
              initialTab={bindingsTab}
              notify={notify}
            />
          )}

          {page === 'clusters' && !selectedCluster && (
            <ClustersPage
              clustersData={clustersData}
              onSelectCluster={(popId) => setSelectedCluster(popId)}
              onRefresh={() => refreshAll(true)}
              notify={notify}
            />
          )}

          {page === 'clusters' && selectedCluster && (
            <ClusterDetailPage
              popId={selectedCluster}
              onBack={() => setSelectedCluster(null)}
              onClustersChanged={() => refreshAll(true)}
              notify={notify}
            />
          )}

          {page === 'custom-bindings' && (
            <BindingsPage
              bindings={customBindings}
              onReload={() => refreshAll(true)}
              notify={notify}
            />
          )}
        </main>
      </div>

      {/* Global Overlays */}
      <DeployWorkerDrawer
        open={deployOpen}
        onOpenChange={setDeployOpen}
        onDeploy={handleDeployWorker}
      />

      <BrandingSettingsDialog
        open={brandingOpen}
        onOpenChange={setBrandingOpen}
        branding={branding}
        colorMode={colorMode}
        onSave={handleSaveBranding}
      />

      <AuthSettingsModal
        open={authModalOpen}
        onOpenChange={setAuthModalOpen}
        authMe={authMe}
        providers={authProviders}
        notify={notify}
      />

      <ToastViewport
        toasts={toasts}
        onDismiss={(id) => setToasts((prev) => prev.filter((t) => t.id !== id))}
      />
    </div>
  );
}
