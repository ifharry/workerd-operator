import { useState } from 'react';
import {
  Activity,
  ArrowUpRight,
  Boxes,
  Cpu,
  ExternalLink,
  Layers,
  Network,
  Plus,
  Server,
  Terminal,
} from 'lucide-react';
import type {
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
  health: HealthResponse | null;
  rpcStatus: RpcStatusResponse | null;
  storageBackends: StorageBackendsResponse | null;
  workers: WorkerSummary[];
  bindings: CustomBinding[];
  onSelectWorker: (name: string) => void;
  onOpenDeployDrawer: () => void;
  onNavigate: (page: 'workers' | 'bindings' | 'resources') => void;
}

export function OverviewPage({
  health,
  rpcStatus,
  storageBackends,
  workers,
  bindings,
  onSelectWorker,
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
    <>
      {/* Live Status KPI Cards */}
      <div className="kpi-grid">
        <div className="kpi-card" style={{ '--kpi-accent': '#f6821f' } as React.CSSProperties}>
          <div className="kpi-top">
            <span>Cluster Mode</span>
            <div className="kpi-icon">
              <Server size={16} />
            </div>
          </div>
          <div className="kpi-value">{clusterMode}</div>
          <div className="kpi-meta">
            <span className={`badge ${health?.status === 'ok' ? 'badge-green' : 'badge-amber'}`}>
              <span className={`dot ${health?.status === 'ok' ? 'dot-green' : 'dot-amber'}`} />
              {health?.status === 'ok' ? 'Control Plane Healthy' : 'Checking...'}
            </span>
            {health?.wrangler?.subdomain && (
              <span className="mono text-xs text-muted">{health.wrangler.subdomain}</span>
            )}
          </div>
        </div>

        <div className="kpi-card" style={{ '--kpi-accent': '#38bdf8' } as React.CSSProperties}>
          <div className="kpi-top">
            <span>Erlang/OTP RPC Hub</span>
            <div className="kpi-icon">
              <Network size={16} />
            </div>
          </div>
          <div className="kpi-value">{rpcConnected ? `OTP ${otpRelease}` : 'Offline'}</div>
          <div className="kpi-meta">
            <span className={`badge ${rpcConnected ? 'badge-blue' : 'badge-red'}`}>
              <span className={`dot ${rpcConnected ? 'dot-green dot-pulse' : 'dot-red'}`} />
              {rpcConnected ? `${connectedNodes.length} node${connectedNodes.length > 1 ? 's' : ''} online` : 'Disconnected'}
            </span>
            {rpcInfo?.uptime_ms && (
              <span className="mono text-xs text-muted">up {formatUptime(rpcInfo.uptime_ms)}</span>
            )}
          </div>
        </div>

        <div
          className="kpi-card"
          style={{ '--kpi-accent': '#10b981', cursor: 'pointer' } as React.CSSProperties}
          onClick={() => onNavigate('workers')}
        >
          <div className="kpi-top">
            <span>Deployed Workers</span>
            <div className="kpi-icon">
              <Boxes size={16} />
            </div>
          </div>
          <div className="kpi-value">{workers.length}</div>
          <div className="kpi-meta">
            <span className="badge badge-green">{readyWorkers} Ready</span>
            <span className="text-xs text-muted mono">
              {rpcInfo?.active_routes ?? etsRoutes.length} ETS routes
            </span>
          </div>
        </div>

        <div
          className="kpi-card"
          style={{ '--kpi-accent': '#a78bfa', cursor: 'pointer' } as React.CSSProperties}
          onClick={() => onNavigate('bindings')}
        >
          <div className="kpi-top">
            <span>Custom Bindings</span>
            <div className="kpi-icon">
              <Layers size={16} />
            </div>
          </div>
          <div className="kpi-value">{bindings.length}</div>
          <div className="kpi-meta">
            <span className="badge badge-purple">{crdBindings} CRD</span>
            <span className="badge badge-slate">{builtinBindings} Built-in</span>
          </div>
        </div>
      </div>

      {/* Main Split: Erlang RPC Topology + Wrangler Quickstart */}
      <div className="grid-sidebar-split">
        {/* Erlang RPC Node Topology & ETS Routes */}
        <div className="card">
          <div className="card-header">
            <div>
              <h2 className="card-title">
                <Cpu size={16} color="#38bdf8" />
                Erlang/OTP RPC Node Topology
              </h2>
              <p className="card-subtitle">
                Fault-isolated TCP :9090 control-plane &amp; HTTP :8081 workerd binding bridge
              </p>
            </div>
            <span className={`badge ${rpcConnected ? 'badge-green' : 'badge-red'}`}>
              <span className={`dot ${rpcConnected ? 'dot-green dot-pulse' : 'dot-red'}`} />
              {rpcConnected ? 'Connected' : 'Unreachable'}
            </span>
          </div>

          <div className="card-body">
            <div className="topology-strip">
              <div className="topo-node">
                <div className="topo-node-title">
                  <span>workerd-api</span>
                  <span className="badge badge-orange">Go :8787</span>
                </div>
                <div className="topo-node-sub">/client/v4 • /api/v1 • /w/*</div>
                <div className="text-xs text-muted">Wrangler v4 + Edge Gateway</div>
              </div>

              <div className="topo-node highlight">
                <div className="topo-node-title">
                  <span>workerd-rpc</span>
                  <span className="badge badge-blue">OTP {otpRelease}</span>
                </div>
                <div className="topo-node-sub" title={rpcNode}>
                  {rpcNode}
                </div>
                <div className="text-xs text-muted">
                  TCP :9090 JSON-RPC • HTTP :8081
                </div>
              </div>

              <div className="topo-node">
                <div className="topo-node-title">
                  <span>workerd Pods</span>
                  <span className="badge badge-green">{readyWorkers}/{workers.length} Ready</span>
                </div>
                <div className="topo-node-sub">cloudflare/workerd :8080</div>
                <div className="text-xs text-muted">Wrapped proxy bindings + Tail</div>
              </div>
            </div>

            <div className="metrics-bar">
              <div className="metric-cell">
                <span className="metric-label">Erlang Processes</span>
                <span className="metric-val">{rpcInfo?.processes ?? health?.rpc?.processes ?? '—'}</span>
              </div>
              <div className="metric-cell">
                <span className="metric-label">ETS Worker Routes</span>
                <span className="metric-val">{rpcInfo?.active_routes ?? etsRoutes.length}</span>
              </div>
              <div className="metric-cell">
                <span className="metric-label">Registered Bindings</span>
                <span className="metric-val">{rpcInfo?.registered_bindings ?? bindings.length}</span>
              </div>
              <div className="metric-cell">
                <span className="metric-label">Live Tail Subscribers</span>
                <span className="metric-val">{rpcInfo?.tail_subscribers ?? 0}</span>
              </div>
            </div>

            {storageBackends && (
              <div style={{ marginBottom: 14 }}>
                <div className="flex-between" style={{ marginBottom: 6 }}>
                  <span className="text-xs text-muted">Active Storage Backends</span>
                  <button
                    type="button"
                    className="btn btn-xs btn-ghost"
                    onClick={() => onNavigate('resources')}
                  >
                    Configure R2 / Explorer <ArrowUpRight size={12} />
                  </button>
                </div>
                <div className="flex-wrap">
                  <span className="badge badge-green mono">KV: {storageBackends.kv}</span>
                  <span className="badge badge-blue mono">R2: {storageBackends.r2}</span>
                  <span className="badge badge-purple mono">D1: {storageBackends.d1}</span>
                  <span className="badge badge-orange mono">DO: {storageBackends.do}</span>
                  <span className="badge badge-slate mono">Queues: {storageBackends.queues}</span>
                </div>
              </div>
            )}

            {connectedNodes.length > 0 && (
              <div style={{ marginBottom: 14 }}>
                <div className="text-xs text-muted" style={{ marginBottom: 6 }}>
                  Connected Erlang Nodes
                </div>
                <div className="flex-wrap">
                  {connectedNodes.map((node) => (
                    <span key={node} className="badge badge-slate mono">
                      <span className="dot dot-green" />
                      {node}
                    </span>
                  ))}
                </div>
              </div>
            )}

            <div className="flex-between" style={{ marginBottom: 8 }}>
              <span className="text-xs text-muted" style={{ fontWeight: 600, textTransform: 'uppercase', letterSpacing: '0.05em' }}>
                ETS Active Worker Routes ({etsRoutes.length})
              </span>
              <button type="button" className="btn btn-xs btn-ghost" onClick={() => onNavigate('workers')}>
                Manage Workers <ArrowUpRight size={13} />
              </button>
            </div>

            {etsRoutes.length === 0 ? (
              <div className="empty-state" style={{ padding: '22px 16px' }}>
                <Activity size={20} />
                <span className="text-sm">No active ETS routes yet. Deploy your first Worker to register a route.</span>
                <button type="button" className="btn btn-primary btn-sm" onClick={onOpenDeployDrawer}>
                  <Plus size={14} /> Deploy Worker
                </button>
              </div>
            ) : (
              <div className="table-wrap" style={{ border: '1px solid var(--border-subtle)', borderRadius: 10 }}>
                <table className="data-table">
                  <thead>
                    <tr>
                      <th>Worker</th>
                      <th>Upstream Service</th>
                      <th>Version</th>
                      <th>State</th>
                    </tr>
                  </thead>
                  <tbody>
                    {etsRoutes.map((route) => (
                      <tr
                        key={`${route.namespace}/${route.worker}`}
                        className="clickable"
                        onClick={() => onSelectWorker(route.worker)}
                      >
                        <td style={{ whiteSpace: 'nowrap' }}>
                          <div style={{ fontWeight: 600, color: 'var(--text-primary)' }}>{route.worker}</div>
                          <div className="text-xs text-muted mono">{route.namespace || 'default'}</div>
                        </td>
                        <td className="mono text-xs text-secondary" style={{ maxWidth: 210, overflow: 'hidden', textOverflow: 'ellipsis', whiteSpace: 'nowrap' }}>
                          {route.service_url}
                        </td>
                        <td className="mono text-xs text-muted">{shortVersion(route.version_id)}</td>
                        <td>
                          <span className={`badge ${route.ready ? 'badge-green' : 'badge-amber'}`}>
                            <span className={`dot ${route.ready ? 'dot-green' : 'dot-amber'}`} />
                            {route.ready ? 'Ready' : 'Syncing'}
                          </span>
                        </td>
                      </tr>
                    ))}
                  </tbody>
                </table>
              </div>
            )}
          </div>
        </div>

        {/* Wrangler CLI Quickstart Panel */}
        <div className="card">
          <div className="card-header">
            <div>
              <h2 className="card-title">
                <Terminal size={16} color="#f6821f" />
                Wrangler CLI Quickstart
              </h2>
              <p className="card-subtitle">
                Drop-in Wrangler v4 compatibility pointed directly at this cluster
              </p>
            </div>
            <CopyButton text={activeSnippet} label="Copy" size="sm" />
          </div>

          <div className="card-body" style={{ display: 'flex', flexDirection: 'column', gap: 14 }}>
            <div className="pill-tabs" style={{ alignSelf: 'flex-start' }}>
              <button
                type="button"
                className={`pill-tab ${quickstartTab === 'login' ? 'active' : ''}`}
                onClick={() => setQuickstartTab('login')}
              >
                wrangler login (OAuth)
              </button>
              <button
                type="button"
                className={`pill-tab ${quickstartTab === 'token' ? 'active' : ''}`}
                onClick={() => setQuickstartTab('token')}
              >
                API Token / CI
              </button>
              <button
                type="button"
                className={`pill-tab ${quickstartTab === 'toml' ? 'active' : ''}`}
                onClick={() => setQuickstartTab('toml')}
              >
                wrangler.toml
              </button>
            </div>

            <div className="code-block">
              <div className="code-block-header">
                <span>
                  {quickstartTab === 'login'
                    ? 'wrangler login (tokenless OAuth2 + PKCE)'
                    : quickstartTab === 'token'
                      ? 'wrangler v4 api token'
                      : 'wrangler.toml'}
                </span>
                <CopyButton text={activeSnippet} />
              </div>
              <pre>{activeSnippet}</pre>
            </div>

            <div
              style={{
                background: 'var(--bg-input)',
                border: '1px solid var(--border-subtle)',
                borderRadius: 10,
                padding: '12px 14px',
                display: 'flex',
                flexDirection: 'column',
                gap: 8,
              }}
            >
              <div className="text-xs text-muted" style={{ fontWeight: 600, textTransform: 'uppercase', letterSpacing: '0.05em' }}>
                Detected Cluster Endpoints
              </div>
              <div className="flex-between text-xs">
                <span className="text-secondary">API Base URL</span>
                <span className="mono text-primary">{apiBaseUrl}</span>
              </div>
              <div className="flex-between text-xs">
                <span className="text-secondary">Account ID</span>
                <span className="mono text-primary">{accountId}</span>
              </div>
              <div className="flex-between text-xs">
                <span className="text-secondary">Path Gateway</span>
                <span className="mono text-primary">{origin}/w/&lt;worker&gt;</span>
              </div>
              {health?.wrangler?.public_domain && (
                <div className="flex-between text-xs">
                  <span className="text-secondary">Subdomain Gateway</span>
                  <span className="mono text-primary">*.{health.wrangler.public_domain}</span>
                </div>
              )}
            </div>

            <div className="flex-between" style={{ paddingTop: 4 }}>
              <span className="text-xs text-secondary">Prefer deploying directly from the browser?</span>
              <button type="button" className="btn btn-primary btn-sm" onClick={onOpenDeployDrawer}>
                <Plus size={14} /> Upload Worker
              </button>
            </div>
          </div>
        </div>
      </div>

      {/* Recent Workers Quick Strip */}
      {workers.length > 0 && (
        <div className="card">
          <div className="card-header">
            <h2 className="card-title">Active Workers Snapshot</h2>
            <button type="button" className="btn btn-sm" onClick={() => onNavigate('workers')}>
              View All Workers
            </button>
          </div>
          <div className="table-wrap">
            <table className="data-table">
              <thead>
                <tr>
                  <th>Worker</th>
                  <th>Status</th>
                  <th>Bindings</th>
                  <th>Endpoint</th>
                  <th></th>
                </tr>
              </thead>
              <tbody>
                {workers.slice(0, 5).map((w) => (
                  <tr key={w.name} className="clickable" onClick={() => onSelectWorker(w.name)}>
                    <td>
                      <span style={{ fontWeight: 600 }}>{w.name}</span>
                      <span className="badge badge-slate mono" style={{ marginLeft: 8 }}>
                        {w.format || 'esm'}
                      </span>
                    </td>
                    <td>
                      <span
                        className={`badge ${
                          w.phase === 'Ready'
                            ? 'badge-green'
                            : w.phase === 'Failed'
                              ? 'badge-red'
                              : 'badge-amber'
                        }`}
                      >
                        <span
                          className={`dot ${
                            w.phase === 'Ready'
                              ? 'dot-green'
                              : w.phase === 'Failed'
                                ? 'dot-red'
                                : 'dot-amber dot-pulse'
                          }`}
                        />
                        {w.phase} ({w.ready_replicas}/{w.replicas})
                      </span>
                    </td>
                    <td>
                      <div className="flex-wrap">
                        {(w.bindings ?? []).slice(0, 4).map((b) => (
                          <span
                            key={`${b.name}-${b.type}`}
                            className={`badge mono ${b.type.startsWith('custom_') ? 'badge-purple' : 'badge-slate'}`}
                          >
                            {b.name}
                          </span>
                        ))}
                        {(w.bindings?.length ?? 0) > 4 && (
                          <span className="badge badge-slate">+{w.bindings.length - 4}</span>
                        )}
                      </div>
                    </td>
                    <td>
                      <a
                        href={w.public_url || `/w/${w.name}`}
                        target="_blank"
                        rel="noreferrer"
                        className="mono text-xs flex-row"
                        onClick={(e) => e.stopPropagation()}
                      >
                        /w/{w.name}
                        <ExternalLink size={12} />
                      </a>
                    </td>
                    <td style={{ textAlign: 'right' }}>
                      <button
                        type="button"
                        className="btn btn-xs"
                        onClick={(e) => {
                          e.stopPropagation();
                          onSelectWorker(w.name);
                        }}
                      >
                        Inspect
                      </button>
                    </td>
                  </tr>
                ))}
              </tbody>
            </table>
          </div>
        </div>
      )}
    </>
  );
}
