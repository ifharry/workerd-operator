import { useState } from 'react';
import {
  Badge,
  Button,
  Empty,
  InlineCopyText,
  LayerCard,
  Surface,
  Table,
  Tabs,
  Text,
} from '@cloudflare/kumo';
import {
  ArrowUpRightIcon,
  BroadcastIcon,
  CpuIcon,
  CubeIcon,
  GlobeHemisphereWestIcon,
  HardDrivesIcon,
  PlusIcon,
  StackIcon,
  TerminalWindowIcon,
} from '@phosphor-icons/react';
import type {
  BrandingConfig,
  ClustersResponse,
  CustomBinding,
  HealthResponse,
  RpcStatusResponse,
  StorageBackendsResponse,
  WorkerSummary,
} from '../api/types';
import { getApiToken } from '../api/client';
import { formatUptime, shortVersion } from '../utils/format';
import { CopyButton } from './CopyButton';

interface OverviewPageProps {
  branding: BrandingConfig;
  health: HealthResponse | null;
  rpcStatus: RpcStatusResponse | null;
  storageBackends: StorageBackendsResponse | null;
  clustersData: ClustersResponse | null;
  workers: WorkerSummary[];
  bindings: CustomBinding[];
  onSelectWorker: (name: string) => void;
  onSelectCluster: (popId: string) => void;
  onOpenDeployDrawer: () => void;
  onNavigate: (page: 'workers' | 'bindings' | 'resources' | 'clusters') => void;
}

export function OverviewPage({
  branding,
  health,
  rpcStatus,
  storageBackends,
  clustersData,
  workers,
  bindings,
  onSelectWorker,
  onSelectCluster,
  onOpenDeployDrawer,
  onNavigate,
}: OverviewPageProps) {
  const [quickstartTab, setQuickstartTab] = useState<'login' | 'token' | 'toml'>('login');

  const origin = typeof window !== 'undefined' ? window.location.origin : 'http://localhost:8787';
  const apiBaseUrl = health?.wrangler?.api_base_url || `${origin}/client/v4`;
  const authUrl = health?.wrangler?.auth_url || `${origin}/oauth2/auth`;
  const tokenUrl = health?.wrangler?.token_url || `${origin}/oauth2/token`;
  const revokeUrl = health?.wrangler?.revoke_url || `${origin}/oauth2/revoke`;
  const accountId = health?.wrangler?.account_id || 'default';
  const token = getApiToken() || 'dev-token';

  const clusterMode =
    health?.backend === 'k8s'
      ? 'Kubernetes'
      : health?.backend === 'memory'
        ? 'Local (Memory)'
        : health?.backend || 'Unknown';

  const readyWorkers = workers.filter((w) => w.phase === 'Ready').length;
  const builtinBindings = bindings.filter((b) => b.builtin).length;
  const crdBindings = bindings.length - builtinBindings;

  const rpcConnected = Boolean(rpcStatus?.connected ?? health?.rpc?.connected);
  const rpcInfo = rpcStatus?.status;
  const rpcNode = rpcInfo?.node || health?.rpc?.node || 'workerd_rpc@local';
  const otpRelease = rpcInfo?.otp_release || health?.rpc?.otp_release || '29';
  const connectedNodes = rpcInfo?.connected_nodes?.length ? rpcInfo.connected_nodes : [rpcNode];
  const etsRoutes = rpcStatus?.routes ?? [];

  const anycast = clustersData?.anycast;
  const clusters = clustersData?.clusters ?? [];
  const eastWestLag = clustersData?.lag_matrix?.find(
    (e) =>
      (e.from_pop.includes('east') && e.to_pop.includes('west')) ||
      (e.from_region.includes('east') && e.to_region.includes('west'))
  );
  const singleDomain =
    anycast?.single_domain ||
    clustersData?.single_domain ||
    branding.primary_domain ||
    'edge.workerd.local';

  const loginSnippet = `# Tokenless OAuth 2.0 + PKCE login (recommended)
export CLOUDFLARE_API_BASE_URL="${apiBaseUrl}"
export WRANGLER_AUTH_URL="${authUrl}"
export WRANGLER_TOKEN_URL="${tokenUrl}"
export WRANGLER_REVOKE_URL="${revokeUrl}"
export WRANGLER_SEND_METRICS=false

# Opens browser consent screen (Local / Okta OIDC / SAML)
npx wrangler login
npx wrangler whoami
npx wrangler deploy`;

  const tokenSnippet = `# CI / automation auth using Static or Personal API Token
export CLOUDFLARE_API_BASE_URL="${apiBaseUrl}"
export CLOUDFLARE_API_TOKEN="${token}"
export CLOUDFLARE_ACCOUNT_ID="${accountId}"
export WRANGLER_SEND_METRICS=false

npx wrangler whoami
npx wrangler deploy
npx wrangler tail`;

  const tomlSnippet = `name = "hello-custom-binding"
main = "src/index.js"
compatibility_date = "2026-10-01"

[[kv_namespaces]]
binding = "APP_KV"
id = "app-kv-prod"

[[d1_databases]]
binding = "ORDERS_DB"
database_name = "orders-db"
database_id = "d1-orders-prod"

[[unsafe.bindings]]
name = "ECHO"
type = "custom_echo"`;

  const activeSnippet =
    quickstartTab === 'login'
      ? loginSnippet
      : quickstartTab === 'token'
        ? tokenSnippet
        : tomlSnippet;

  return (
    <div className="grid gap-6">
      {/* Top KPI Cards */}
      <div className="grid gap-4 sm:grid-cols-2 lg:grid-cols-4">
        <Surface className="grid gap-3 rounded-xl px-5 py-4 ring ring-kumo-line">
          <div className="flex items-center justify-between gap-2">
            <Text variant="secondary" size="sm">
              Cluster runtime
            </Text>
            <HardDrivesIcon size={17} className="text-kumo-brand" />
          </div>
          <Text as="p" variant="heading" size="lg">
            {clusterMode}
          </Text>
          <div className="flex flex-wrap items-center gap-2">
            <Badge variant={health?.status === 'ok' ? 'success' : 'warning'}>
              {health?.status === 'ok' ? 'Control plane healthy' : 'Checking'}
            </Badge>
            {health?.wrangler?.subdomain && (
              <span className="font-mono text-xs text-kumo-subtle">{health.wrangler.subdomain}</span>
            )}
          </div>
        </Surface>

        <Surface className="grid gap-3 rounded-xl px-5 py-4 ring ring-kumo-line">
          <div className="flex items-center justify-between gap-2">
            <Text variant="secondary" size="sm">
              Erlang/OTP RPC hub
            </Text>
            <CpuIcon size={17} className="text-kumo-info" />
          </div>
          <Text as="p" variant="heading" size="lg">
            {rpcConnected ? `OTP ${otpRelease}` : 'Offline'}
          </Text>
          <div className="flex flex-wrap items-center gap-2">
            <Badge variant={rpcConnected ? 'info' : 'error'}>
              {rpcConnected
                ? `${connectedNodes.length} node${connectedNodes.length > 1 ? 's' : ''} online`
                : 'Disconnected'}
            </Badge>
            {rpcInfo?.uptime_ms && (
              <span className="font-mono text-xs text-kumo-subtle">
                up {formatUptime(rpcInfo.uptime_ms)}
              </span>
            )}
          </div>
        </Surface>

        <button
          type="button"
          onClick={() => onNavigate('workers')}
          className="grid gap-3 rounded-xl bg-kumo-base px-5 py-4 text-left ring ring-kumo-line hover:bg-kumo-elevated cursor-pointer"
        >
          <div className="flex items-center justify-between gap-2">
            <Text variant="secondary" size="sm">
              Deployed Workers
            </Text>
            <CubeIcon size={17} className="text-kumo-success" />
          </div>
          <Text as="p" variant="heading" size="lg">
            {workers.length}
          </Text>
          <div className="flex flex-wrap items-center gap-2">
            <Badge variant="success">{readyWorkers} ready</Badge>
            <span className="font-mono text-xs text-kumo-subtle">
              {rpcInfo?.active_routes ?? etsRoutes.length} ETS routes
            </span>
          </div>
        </button>

        <button
          type="button"
          onClick={() => onNavigate('bindings')}
          className="grid gap-3 rounded-xl bg-kumo-base px-5 py-4 text-left ring ring-kumo-line hover:bg-kumo-elevated cursor-pointer"
        >
          <div className="flex items-center justify-between gap-2">
            <Text variant="secondary" size="sm">
              Custom Bindings
            </Text>
            <StackIcon size={17} className="text-kumo-subtle" />
          </div>
          <Text as="p" variant="heading" size="lg">
            {bindings.length}
          </Text>
          <div className="flex flex-wrap items-center gap-2">
            <Badge variant="purple">{crdBindings} CRD</Badge>
            <Badge variant="secondary">{builtinBindings} built-in</Badge>
          </div>
        </button>
      </div>

      {/* East / West Coast Anycast Status Summary */}
      <LayerCard>
        <LayerCard.Secondary className="flex flex-wrap items-center justify-between gap-3 px-5 py-3.5">
          <div className="flex flex-wrap items-center gap-2">
            <span className="h-lh flex items-center text-kumo-brand">
              <BroadcastIcon size={17} weight="fill" />
            </span>
            <Text as="h2" variant="heading">
              East &amp; West Coast Anycast edge summary
            </Text>
            <Badge variant="success">
              {anycast?.healthy_pops ?? clusters.length}/{anycast?.total_pops ?? Math.max(1, clusters.length)} POPs healthy
            </Badge>
          </div>
          <Button
            size="sm"
            variant="secondary"
            icon={<GlobeHemisphereWestIcon size={14} />}
            onClick={() => onNavigate('clusters')}
          >
            Open clusters &amp; region lag
          </Button>
        </LayerCard.Secondary>

        <LayerCard.Primary className="grid gap-4 px-5 py-4 lg:grid-cols-4">
          <div className="grid gap-1 rounded-lg border border-kumo-line bg-kumo-elevated px-4 py-3">
            <Text variant="secondary" size="xs">
              Single global domain
            </Text>
            <InlineCopyText value={singleDomain} className="font-mono text-[0.9em] font-medium text-kumo-strong">
              {singleDomain}
            </InlineCopyText>
            <span className="font-mono text-xs text-kumo-subtle">
              VIPs: {(anycast?.vips ?? ['198.51.100.10', '203.0.113.10']).join(', ')}
            </span>
          </div>

          <div className="grid gap-1 rounded-lg border border-kumo-line bg-kumo-elevated px-4 py-3">
            <Text variant="secondary" size="xs">
              Primary ingress &amp; failover
            </Text>
            <div className="flex flex-wrap items-center gap-1.5">
              <Badge variant="orange" className="font-mono text-xs">
                {anycast?.primary_ingress_pop || 'pop-us-east'}
              </Badge>
              <Badge variant="secondary">Main Ingress</Badge>
            </div>
            <Text variant="secondary" size="xs">
              {eastWestLag
                ? `East <-> West RTT ${eastWestLag.rtt_ms} ms · KV lag ${eastWestLag.kv_lag_ms} ms`
                : 'Multi-POP CRDT replication active'}
            </Text>
          </div>

          <div className="grid gap-2 sm:grid-cols-2 lg:col-span-2">
            {(clusters.length > 0 ? clusters.slice(0, 2) : []).map((c) => (
              <button
                key={c.pop_id}
                type="button"
                onClick={() => onSelectCluster(c.pop_id)}
                className="flex items-center justify-between gap-2 rounded-lg border border-kumo-line bg-kumo-base px-4 py-3 text-left hover:bg-kumo-tint cursor-pointer"
              >
                <div className="grid gap-0.5 min-w-0">
                  <div className="flex items-center gap-1.5">
                    <span
                      className={`h-2 w-2 rounded-full ${
                        c.status === 'healthy' ? 'bg-kumo-success' : 'bg-kumo-danger'
                      }`}
                    />
                    <span className="truncate font-medium text-kumo-strong">{c.name || c.pop_id}</span>
                  </div>
                  <span className="font-mono text-xs text-kumo-subtle">
                    {c.pop_id} · {c.region}
                  </span>
                </div>
                <div className="flex flex-col items-end gap-1 shrink-0">
                  <Badge variant={c.role === 'primary_ingress' ? 'orange' : 'blue'}>
                    {c.role === 'primary_ingress' ? 'Ingress' : 'Edge'}
                  </Badge>
                  <span className="font-mono text-xs text-kumo-subtle">
                    {c.is_global_leader ? 'Leader' : `${c.lag_behind_leader_ms} ms lag`}
                  </span>
                </div>
              </button>
            ))}
          </div>
        </LayerCard.Primary>
      </LayerCard>

      {/* Main Split: Erlang RPC Topology + Wrangler Quickstart */}
      <div className="grid gap-6 xl:grid-cols-12">
        {/* Erlang/OTP RPC Topology & Active Storage Backends */}
        <div className="min-w-0 xl:col-span-6">
          <LayerCard>
            <LayerCard.Secondary className="flex flex-wrap items-center justify-between gap-3 px-5 py-4">
              <div className="grid gap-0.5">
                <Text as="h2" variant="heading">
                  Erlang/OTP RPC node topology
                </Text>
                <Text variant="secondary" size="sm">
                  Fault-isolated TCP :9090 control-plane and HTTP :8081 workerd binding bridge.
                </Text>
              </div>
              <Badge variant={rpcConnected ? 'success' : 'error'}>
                {rpcConnected ? 'Connected' : 'Unreachable'}
              </Badge>
            </LayerCard.Secondary>

            <LayerCard.Primary className="grid gap-5 px-5 py-4">
              {/* 3-tier Architecture Strip */}
              <div className="grid gap-3 sm:grid-cols-3">
                <div className="grid gap-1 rounded-lg border border-kumo-line bg-kumo-elevated px-3.5 py-3">
                  <div className="flex items-center justify-between gap-2">
                    <Text size="sm" bold>
                      workerd-api
                    </Text>
                    <Badge variant="orange" className="font-mono text-[11px]">
                      Go :8787
                    </Badge>
                  </div>
                  <span className="font-mono text-xs text-kumo-subtle">/client/v4 · /api/v1 · /w/*</span>
                  <Text variant="secondary" size="xs">
                    Wrangler v4 &amp; Edge Gateway
                  </Text>
                </div>

                <div className="grid gap-1 rounded-lg border border-kumo-info bg-kumo-info-tint px-3.5 py-3">
                  <div className="flex items-center justify-between gap-2">
                    <Text size="sm" bold>
                      workerd-rpc
                    </Text>
                    <Badge variant="blue" className="font-mono text-[11px]">
                      OTP {otpRelease}
                    </Badge>
                  </div>
                  <span className="truncate font-mono text-xs text-kumo-default" title={rpcNode}>
                    {rpcNode}
                  </span>
                  <Text variant="secondary" size="xs">
                    TCP :9090 JSON-RPC · HTTP :8081
                  </Text>
                </div>

                <div className="grid gap-1 rounded-lg border border-kumo-line bg-kumo-elevated px-3.5 py-3">
                  <div className="flex items-center justify-between gap-2">
                    <Text size="sm" bold>
                      workerd pods
                    </Text>
                    <Badge variant="success" className="font-mono text-[11px]">
                      {readyWorkers}/{workers.length} ready
                    </Badge>
                  </div>
                  <span className="font-mono text-xs text-kumo-subtle">cloudflare/workerd :8080</span>
                  <Text variant="secondary" size="xs">
                    Wrapped bindings &amp; Tail logs
                  </Text>
                </div>
              </div>

              {/* Metrics Bar */}
              <div className="grid grid-cols-2 gap-3 sm:grid-cols-4">
                <div className="grid gap-0.5 rounded-lg border border-kumo-hairline bg-kumo-elevated px-3.5 py-2.5">
                  <Text variant="secondary" size="xs">
                    Erlang processes
                  </Text>
                  <span className="font-mono text-base font-semibold text-kumo-strong">
                    {rpcInfo?.processes ?? health?.rpc?.processes ?? '—'}
                  </span>
                </div>
                <div className="grid gap-0.5 rounded-lg border border-kumo-hairline bg-kumo-elevated px-3.5 py-2.5">
                  <Text variant="secondary" size="xs">
                    ETS Worker routes
                  </Text>
                  <span className="font-mono text-base font-semibold text-kumo-strong">
                    {rpcInfo?.active_routes ?? etsRoutes.length}
                  </span>
                </div>
                <div className="grid gap-0.5 rounded-lg border border-kumo-hairline bg-kumo-elevated px-3.5 py-2.5">
                  <Text variant="secondary" size="xs">
                    Registered bindings
                  </Text>
                  <span className="font-mono text-base font-semibold text-kumo-strong">
                    {rpcInfo?.registered_bindings ?? bindings.length}
                  </span>
                </div>
                <div className="grid gap-0.5 rounded-lg border border-kumo-hairline bg-kumo-elevated px-3.5 py-2.5">
                  <Text variant="secondary" size="xs">
                    Tail subscribers
                  </Text>
                  <span className="font-mono text-base font-semibold text-kumo-strong">
                    {rpcInfo?.tail_subscribers ?? 0}
                  </span>
                </div>
              </div>

              {/* Active Storage Backends */}
              {storageBackends && (
                <div className="grid gap-2">
                  <div className="flex items-center justify-between gap-2">
                    <Text variant="secondary" size="xs">
                      Active storage backends
                    </Text>
                    <Button
                      size="xs"
                      variant="ghost"
                      icon={<ArrowUpRightIcon size={12} />}
                      onClick={() => onNavigate('resources')}
                    >
                      Configure R2 / Explorer
                    </Button>
                  </div>
                  <div className="flex flex-wrap gap-1.5">
                    <Badge variant="green" className="font-mono text-xs">
                      KV: {storageBackends.kv}
                    </Badge>
                    <Badge variant="blue" className="font-mono text-xs">
                      R2: {storageBackends.r2}
                    </Badge>
                    <Badge variant="purple" className="font-mono text-xs">
                      D1: {storageBackends.d1}
                    </Badge>
                    <Badge variant="orange" className="font-mono text-xs">
                      DO: {storageBackends.do}
                    </Badge>
                    <Badge variant="secondary" className="font-mono text-xs">
                      Queues: {storageBackends.queues}
                    </Badge>
                  </div>
                </div>
              )}

              {/* Connected Erlang Nodes */}
              {connectedNodes.length > 0 && (
                <div className="grid gap-2">
                  <Text variant="secondary" size="xs">
                    Connected Erlang/OTP nodes
                  </Text>
                  <div className="flex flex-wrap gap-1.5">
                    {connectedNodes.map((node) => (
                      <Badge key={node} variant="outline" className="font-mono text-xs">
                        <span className="inline-flex items-center gap-1.5">
                          <span className="h-1.5 w-1.5 rounded-full bg-kumo-success" />
                          {node}
                        </span>
                      </Badge>
                    ))}
                  </div>
                </div>
              )}

              {/* ETS Active Routes Table */}
              <div className="grid gap-2">
                <div className="flex items-center justify-between gap-2">
                  <Text as="h3" size="sm" bold>
                    ETS active Worker routes ({etsRoutes.length})
                  </Text>
                  <Button size="xs" variant="ghost" onClick={() => onNavigate('workers')}>
                    Manage Workers
                  </Button>
                </div>

                {etsRoutes.length === 0 ? (
                  <Empty
                    size="sm"
                    title="No active ETS routes yet"
                    description="Deploy your first Worker to register an edge route."
                    contents={
                      <Button size="sm" variant="primary" icon={<PlusIcon size={14} />} onClick={onOpenDeployDrawer}>
                        Deploy Worker
                      </Button>
                    }
                  />
                ) : (
                  <div className="overflow-x-auto rounded-lg border border-kumo-line">
                    <Table>
                      <Table.Header>
                        <Table.Row>
                          <Table.Head>Worker</Table.Head>
                          <Table.Head>Upstream service</Table.Head>
                          <Table.Head>Version</Table.Head>
                          <Table.Head>State</Table.Head>
                        </Table.Row>
                      </Table.Header>
                      <Table.Body>
                        {etsRoutes.map((route) => (
                          <Table.Row
                            key={`${route.namespace}/${route.worker}`}
                            className="cursor-pointer hover:bg-kumo-tint"
                            onClick={() => onSelectWorker(route.worker)}
                          >
                            <Table.Cell>
                              <div className="font-medium text-kumo-strong">{route.worker}</div>
                              <div className="font-mono text-xs text-kumo-subtle">
                                {route.namespace || 'default'}
                              </div>
                            </Table.Cell>
                            <Table.Cell className="max-w-[200px] truncate font-mono text-xs text-kumo-subtle">
                              {route.service_url}
                            </Table.Cell>
                            <Table.Cell className="font-mono text-xs text-kumo-subtle">
                              {shortVersion(route.version_id)}
                            </Table.Cell>
                            <Table.Cell>
                              <Badge variant={route.ready ? 'success' : 'warning'}>
                                {route.ready ? 'Ready' : 'Syncing'}
                              </Badge>
                            </Table.Cell>
                          </Table.Row>
                        ))}
                      </Table.Body>
                    </Table>
                  </div>
                )}
              </div>
            </LayerCard.Primary>
          </LayerCard>
        </div>

        {/* Wrangler CLI Quickstart */}
        <div className="min-w-0 xl:col-span-6">
          <LayerCard>
            <LayerCard.Secondary className="flex items-center justify-between gap-3 px-5 py-4">
              <div className="grid min-w-0 gap-0.5">
                <div className="flex items-center gap-2">
                  <span className="h-lh flex items-center text-kumo-brand">
                    <TerminalWindowIcon size={17} />
                  </span>
                  <Text as="h2" variant="heading">
                    Wrangler CLI quickstart
                  </Text>
                </div>
                <Text variant="secondary" size="sm">
                  Tokenless OAuth 2.0 + PKCE login pointed directly at this cluster.
                </Text>
              </div>
              <div className="shrink-0">
                <CopyButton text={activeSnippet} label="Copy" size="sm" />
              </div>
            </LayerCard.Secondary>

            <LayerCard.Primary className="grid gap-4 px-5 py-4">
              <Tabs
                variant="segmented"
                size="sm"
                value={quickstartTab}
                onValueChange={(v) => setQuickstartTab(v as 'login' | 'token' | 'toml')}
                tabs={[
                  { value: 'login', label: 'wrangler login' },
                  { value: 'token', label: 'API token / CI' },
                  { value: 'toml', label: 'wrangler.toml' },
                ]}
              />

              <div className="overflow-hidden rounded-lg border border-kumo-line bg-kumo-recessed">
                <div className="flex items-center justify-between border-b border-kumo-line bg-kumo-elevated px-3.5 py-2">
                  <span className="font-mono text-xs text-kumo-subtle">
                    {quickstartTab === 'login'
                      ? 'wrangler login (tokenless OAuth2 + PKCE)'
                      : quickstartTab === 'token'
                        ? 'wrangler v4 api token'
                        : 'wrangler.toml'}
                  </span>
                  <CopyButton text={activeSnippet} />
                </div>
                <pre className="m-0 overflow-x-auto px-3.5 py-3 font-mono text-xs leading-relaxed text-kumo-default">
                  {activeSnippet}
                </pre>
              </div>

              <div className="grid gap-2 rounded-lg border border-kumo-line bg-kumo-elevated px-4 py-3">
                <Text size="xs" bold>
                  Detected cluster endpoints
                </Text>
                <div className="flex items-center justify-between gap-2 text-xs">
                  <span className="text-kumo-subtle">API base URL</span>
                  <span className="truncate font-mono text-kumo-default">{apiBaseUrl}</span>
                </div>
                <div className="flex items-center justify-between gap-2 text-xs">
                  <span className="text-kumo-subtle">Account ID</span>
                  <span className="font-mono text-kumo-default">{accountId}</span>
                </div>
                <div className="flex items-center justify-between gap-2 text-xs">
                  <span className="text-kumo-subtle">Path gateway</span>
                  <span className="font-mono text-kumo-default">{origin}/w/&lt;worker&gt;</span>
                </div>
                <div className="flex items-center justify-between gap-2 text-xs">
                  <span className="text-kumo-subtle">Anycast domain</span>
                  <span className="font-mono text-kumo-default">*.{singleDomain}</span>
                </div>
              </div>

              <div className="flex flex-wrap items-center justify-between gap-2 pt-1">
                <Text variant="secondary" size="xs">
                  Prefer deploying directly from the browser?
                </Text>
                <Button size="sm" variant="primary" icon={<PlusIcon size={14} />} onClick={onOpenDeployDrawer}>
                  Upload Worker
                </Button>
              </div>
            </LayerCard.Primary>
          </LayerCard>
        </div>
      </div>

      {/* Active Workers Snapshot */}
      {workers.length > 0 && (
        <LayerCard>
          <LayerCard.Secondary className="flex items-center justify-between gap-3 px-5 py-3.5">
            <Text as="h2" variant="heading">
              Active Workers snapshot
            </Text>
            <Button size="sm" variant="secondary" onClick={() => onNavigate('workers')}>
              View all Workers
            </Button>
          </LayerCard.Secondary>
          <LayerCard.Primary className="overflow-x-auto px-0 py-0">
            <Table>
              <Table.Header>
                <Table.Row>
                  <Table.Head>Worker</Table.Head>
                  <Table.Head>Status</Table.Head>
                  <Table.Head>Bindings</Table.Head>
                  <Table.Head>Endpoint</Table.Head>
                  <Table.Head className="text-right">Action</Table.Head>
                </Table.Row>
              </Table.Header>
              <Table.Body>
                {workers.slice(0, 5).map((w) => (
                  <Table.Row
                    key={w.name}
                    className="cursor-pointer hover:bg-kumo-tint"
                    onClick={() => onSelectWorker(w.name)}
                  >
                    <Table.Cell>
                      <div className="flex items-center gap-2">
                        <span className="font-medium text-kumo-strong">{w.name}</span>
                        <Badge variant="secondary" className="font-mono text-[11px]">
                          {w.format || 'esm'}
                        </Badge>
                      </div>
                    </Table.Cell>
                    <Table.Cell>
                      <Badge
                        variant={
                          w.phase === 'Ready' ? 'success' : w.phase === 'Failed' ? 'error' : 'warning'
                        }
                      >
                        {w.phase} ({w.ready_replicas}/{w.replicas})
                      </Badge>
                    </Table.Cell>
                    <Table.Cell>
                      <div className="flex flex-wrap gap-1">
                        {(w.bindings ?? []).slice(0, 4).map((b) => (
                          <Badge
                            key={`${b.name}-${b.type}`}
                            variant={b.type.startsWith('custom_') ? 'purple' : 'secondary'}
                            className="font-mono text-[11px]"
                          >
                            {b.name}
                          </Badge>
                        ))}
                        {(w.bindings?.length ?? 0) > 4 && (
                          <Badge variant="secondary">+{(w.bindings?.length ?? 0) - 4}</Badge>
                        )}
                      </div>
                    </Table.Cell>
                    <Table.Cell onClick={(e) => e.stopPropagation()}>
                      <a
                        href={w.public_url || `/w/${w.name}`}
                        target="_blank"
                        rel="noreferrer"
                        className="inline-flex items-center gap-1 font-mono text-xs text-kumo-link hover:underline"
                      >
                        /w/{w.name}
                        <ArrowUpRightIcon size={12} />
                      </a>
                    </Table.Cell>
                    <Table.Cell className="text-right" onClick={(e) => e.stopPropagation()}>
                      <Button size="xs" variant="secondary" onClick={() => onSelectWorker(w.name)}>
                        Inspect
                      </Button>
                    </Table.Cell>
                  </Table.Row>
                ))}
              </Table.Body>
            </Table>
          </LayerCard.Primary>
        </LayerCard>
      )}
    </div>
  );
}
