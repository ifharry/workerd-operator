import { useState } from 'react';
import {
  ArrowLeftRight,
  Crown,
  Database,
  Globe,
  Plus,
  RefreshCw,
  Server,
  ShieldAlert,
  Trash2,
  X,
} from 'lucide-react';
import { api } from '../api/client';
import type { PopStatusResponse, ReplicatedWorkerVersion } from '../api/types';
import { formatRelativeTime, formatTimeHms, shortVersion } from '../utils/format';

interface PopsPageProps {
  popStatus: PopStatusResponse | null;
  replicatedVersions: ReplicatedWorkerVersion[];
  onRefresh: () => Promise<void>;
  onSelectWorker: (name: string) => void;
  onNotify: (type: 'success' | 'error' | 'info', title: string, detail?: string) => void;
}

export function PopsPage({
  popStatus,
  replicatedVersions,
  onRefresh,
  onSelectWorker,
  onNotify,
}: PopsPageProps) {
  const [syncing, setSyncing] = useState(false);
  const [failingOver, setFailingOver] = useState(false);
  const [confirmFailover, setConfirmFailover] = useState(false);
  const [addPeerOpen, setAddPeerOpen] = useState(false);

  const [peerId, setPeerId] = useState('pop-fra');
  const [peerRegion, setPeerRegion] = useState('eu-central');
  const [peerEndpoint, setPeerEndpoint] = useState('https://pop-fra-rpc.edge.example.com:8081');
  const [peerPriority, setPeerPriority] = useState(85);

  const leaseSec = popStatus?.lease_expires_at_ms
    ? Math.max(0, Math.round((popStatus.lease_expires_at_ms - Date.now()) / 1000))
    : 0;

  const handleSyncNow = async () => {
    setSyncing(true);
    try {
      const res = await api.triggerPopSync();
      await onRefresh();
      onNotify(
        'success',
        'Multi-POP sync completed',
        `Synchronized ${res.synced_peers ?? popStatus?.peers?.length ?? 0} peer POP(s) with HLC KV CRDT & Worker versions.`
      );
    } catch (err) {
      onNotify('error', 'POP sync failed', err instanceof Error ? err.message : String(err));
    } finally {
      setSyncing(false);
    }
  };

  const handleFailover = async () => {
    setFailingOver(true);
    try {
      const next = await api.triggerPopFailover();
      setConfirmFailover(false);
      await onRefresh();
      onNotify(
        'info',
        `Global Leader elected: ${next.global_leader_pop}`,
        `Term ${next.global_term} active across federated POPs.`
      );
    } catch (err) {
      onNotify('error', 'Leader failover failed', err instanceof Error ? err.message : String(err));
    } finally {
      setFailingOver(false);
    }
  };

  const handleAddPeer = async (e: React.FormEvent) => {
    e.preventDefault();
    try {
      await api.addPopPeer({
        id: peerId.trim(),
        region: peerRegion.trim(),
        endpoint: peerEndpoint.trim(),
        priority: Number(peerPriority) || 50,
      });
      setAddPeerOpen(false);
      await onRefresh();
      onNotify('success', `Peer POP "${peerId.trim()}" registered`);
    } catch (err) {
      onNotify('error', 'Failed to add peer POP', err instanceof Error ? err.message : String(err));
    }
  };

  const handleDeletePeer = async (id: string) => {
    try {
      await api.deletePopPeer(id);
      await onRefresh();
      onNotify('info', `Removed peer POP "${id}"`);
    } catch (err) {
      onNotify('error', 'Failed to remove peer', err instanceof Error ? err.message : String(err));
    }
  };

  const peers = popStatus?.peers ?? [];
  const totalPops = 1 + peers.length;

  return (
    <>
      {/* Multi-POP KPI Cards */}
      <div className="kpi-grid">
        <div className="kpi-card" style={{ '--kpi-accent': '#f6821f' } as React.CSSProperties}>
          <div className="kpi-top">
            <span>Current POP Identity</span>
            <div className="kpi-icon">
              <Globe size={16} />
            </div>
          </div>
          <div className="kpi-value mono">{popStatus?.pop_id || 'pop-local'}</div>
          <div className="kpi-meta">
            <span className="badge badge-orange mono">{popStatus?.region || 'local'}</span>
            <span className="badge badge-slate mono">priority {popStatus?.priority ?? 100}</span>
          </div>
        </div>

        <div className="kpi-card" style={{ '--kpi-accent': '#f59e0b' } as React.CSSProperties}>
          <div className="kpi-top">
            <span>Global Leader POP</span>
            <div className="kpi-icon">
              <Crown size={16} />
            </div>
          </div>
          <div className="kpi-value mono">{popStatus?.global_leader_pop || popStatus?.pop_id || '—'}</div>
          <div className="kpi-meta">
            <span className={`badge ${popStatus?.is_global_leader ? 'badge-green' : 'badge-blue'}`}>
              {popStatus?.is_global_leader ? 'This POP Leads' : 'Follower POP'}
            </span>
            <span className="mono text-xs text-muted">
              Term #{popStatus?.global_term ?? 1} • lease {leaseSec}s
            </span>
          </div>
        </div>

        <div className="kpi-card" style={{ '--kpi-accent': '#38bdf8' } as React.CSSProperties}>
          <div className="kpi-top">
            <span>Intra-POP Erlang Leader</span>
            <div className="kpi-icon">
              <Server size={16} />
            </div>
          </div>
          <div className="kpi-value" style={{ fontSize: 16 }}>
            <span className="mono">{(popStatus?.local_leader || 'workerd_rpc@local').split('.')[0]}</span>
          </div>
          <div className="kpi-meta">
            <span className="badge badge-blue">Term #{popStatus?.local_term ?? 1}</span>
            <span className="text-xs text-muted">{totalPops} federated POPs</span>
          </div>
        </div>

        <div className="kpi-card" style={{ '--kpi-accent': '#10b981' } as React.CSSProperties}>
          <div className="kpi-top">
            <span>Global KV CRDT Sync</span>
            <div className="kpi-icon">
              <Database size={16} />
            </div>
          </div>
          <div className="kpi-value">{popStatus?.kv_stats?.entries ?? 0} keys</div>
          <div className="kpi-meta">
            <span className="badge badge-green mono">
              {popStatus?.kv_stats?.sync_count ?? 0} syncs
            </span>
            <span className="badge badge-slate mono">
              {popStatus?.kv_stats?.tombstones ?? 0} tombstones
            </span>
          </div>
        </div>
      </div>

      {/* Federated POPs Topology Card */}
      <div className="card">
        <div className="card-header" style={{ flexWrap: 'wrap' }}>
          <div>
            <h2 className="card-title">
              <Globe size={16} color="#f6821f" />
              Federated POP Topology &amp; Leader Election
            </h2>
            <p className="card-subtitle">
              Two-tier automated leader election (intra-POP Erlang + inter-POP Global Leader) with WAN anti-entropy sync
            </p>
          </div>
          <div className="flex-row" style={{ flexWrap: 'wrap' }}>
            <button
              type="button"
              className="btn btn-primary btn-sm"
              disabled={syncing}
              onClick={() => void handleSyncNow()}
            >
              <RefreshCw size={13} />
              {syncing ? 'Syncing...' : 'Sync Now'}
            </button>
            <button
              type="button"
              className="btn btn-sm"
              onClick={() => setConfirmFailover(true)}
            >
              <ArrowLeftRight size={13} /> Step Down / Failover
            </button>
            <button
              type="button"
              className="btn btn-sm"
              onClick={() => setAddPeerOpen(true)}
            >
              <Plus size={13} /> Add Peer POP
            </button>
          </div>
        </div>

        <div className="card-body">
          <div
            style={{
              display: 'grid',
              gridTemplateColumns: 'repeat(auto-fit, minmax(310px, 1fr))',
              gap: 14,
            }}
          >
            {/* Local POP Card */}
            <div
              className={`binding-card ${popStatus?.is_global_leader ? 'selected' : ''}`}
              style={{ borderWidth: popStatus?.is_global_leader ? 1.5 : 1 }}
            >
              <div className="flex-between">
                <div className="flex-row">
                  <span className="mono" style={{ fontWeight: 700, fontSize: 15 }}>
                    {popStatus?.pop_id || 'pop-local'}
                  </span>
                  <span className="badge badge-orange">Local POP</span>
                </div>
                {popStatus?.is_global_leader ? (
                  <span className="badge badge-amber">
                    <Crown size={11} /> Global Leader
                  </span>
                ) : (
                  <span className="badge badge-slate">Follower</span>
                )}
              </div>

              <div className="flex-wrap">
                <span className="badge badge-blue mono">{popStatus?.region || 'local'}</span>
                <span className="badge badge-slate mono">priority: {popStatus?.priority ?? 100}</span>
                <span className="badge badge-green">
                  <span className="dot dot-green dot-pulse" /> Healthy (0ms)
                </span>
              </div>

              <div className="text-xs text-muted mono" style={{ wordBreak: 'break-all' }}>
                {popStatus?.public_url || window.location.origin}
              </div>

              <div
                style={{
                  borderTop: '1px solid var(--border-subtle)',
                  paddingTop: 10,
                  display: 'grid',
                  gridTemplateColumns: '1fr 1fr',
                  gap: 8,
                }}
              >
                <div>
                  <div className="text-xs text-muted">KV CRDT Digest</div>
                  <div className="mono text-xs">{popStatus?.kv_stats?.digest || 'in-sync'}</div>
                </div>
                <div>
                  <div className="text-xs text-muted">Worker Versions</div>
                  <div className="mono text-xs">{popStatus?.version_count ?? replicatedVersions.length} replicated</div>
                </div>
              </div>
            </div>

            {/* Peer POP Cards */}
            {peers.map((peer) => (
              <div
                key={peer.id}
                className={`binding-card ${peer.is_global_leader ? 'selected' : ''}`}
              >
                <div className="flex-between">
                  <div className="flex-row">
                    <span className="mono" style={{ fontWeight: 700, fontSize: 15 }}>
                      {peer.id}
                    </span>
                    <span className="badge badge-slate mono">{peer.region}</span>
                  </div>
                  <div className="flex-row">
                    {peer.is_global_leader && (
                      <span className="badge badge-amber">
                        <Crown size={11} /> Global Leader
                      </span>
                    )}
                    <button
                      type="button"
                      className="btn btn-xs btn-ghost"
                      title="Remove peer"
                      onClick={() => void handleDeletePeer(peer.id)}
                    >
                      <Trash2 size={12} />
                    </button>
                  </div>
                </div>

                <div className="flex-wrap">
                  <span
                    className={`badge ${
                      peer.status === 'healthy'
                        ? 'badge-green'
                        : peer.status === 'degraded'
                          ? 'badge-amber'
                          : 'badge-red'
                    }`}
                  >
                    <span
                      className={`dot ${
                        peer.status === 'healthy'
                          ? 'dot-green'
                          : peer.status === 'degraded'
                            ? 'dot-amber'
                            : 'dot-red'
                      }`}
                    />
                    {peer.status} {peer.latency_ms != null ? `(${peer.latency_ms}ms)` : ''}
                  </span>
                  <span className="badge badge-slate mono">priority: {peer.priority}</span>
                </div>

                <div className="text-xs text-muted mono" style={{ wordBreak: 'break-all' }}>
                  {peer.endpoint}
                </div>

                <div
                  style={{
                    borderTop: '1px solid var(--border-subtle)',
                    paddingTop: 10,
                    display: 'grid',
                    gridTemplateColumns: '1fr 1fr',
                    gap: 8,
                  }}
                >
                  <div>
                    <div className="text-xs text-muted">KV Digest / Lag</div>
                    <div className="mono text-xs">
                      {peer.kv_digest || 'synced'}{' '}
                      {peer.kv_lag_ms != null ? `(${peer.kv_lag_ms}ms)` : ''}
                    </div>
                  </div>
                  <div>
                    <div className="text-xs text-muted">Heartbeat / Versions</div>
                    <div className="mono text-xs">
                      {formatRelativeTime(peer.last_seen_ms)} • {peer.replicated_versions ?? replicatedVersions.length} ver
                    </div>
                  </div>
                </div>
              </div>
            ))}
          </div>
        </div>
      </div>

      {/* Replicated Worker Versions Table */}
      <div className="card">
        <div className="card-header">
          <div>
            <h2 className="card-title">Globally Replicated Worker Versions ({replicatedVersions.length})</h2>
            <p className="card-subtitle">
              Deploying a Worker to any POP replicates its immutable bundle across all peer clusters via HLC anti-entropy
            </p>
          </div>
        </div>

        {replicatedVersions.length === 0 ? (
          <div className="empty-state">No replicated Worker versions recorded yet.</div>
        ) : (
          <div className="table-wrap">
            <table className="data-table">
              <thead>
                <tr>
                  <th>Worker</th>
                  <th>Version ID</th>
                  <th>Origin POP</th>
                  <th>HLC Stamp</th>
                  <th>Replicas</th>
                  <th>Format</th>
                </tr>
              </thead>
              <tbody>
                {replicatedVersions.map((v) => (
                  <tr
                    key={`${v.script_name}-${v.version_id}`}
                    className="clickable"
                    onClick={() => onSelectWorker(v.script_name)}
                  >
                    <td style={{ fontWeight: 600 }}>{v.script_name}</td>
                    <td className="mono text-xs text-secondary">{shortVersion(v.version_id)}</td>
                    <td>
                      <span className="badge badge-orange mono">{v.origin_pop}</span>
                    </td>
                    <td className="mono text-xs text-muted">
                      {v.hlc ? `${formatTimeHms(v.hlc.wall_ms)} · L${v.hlc.logical}` : '—'}
                    </td>
                    <td className="mono text-xs">{v.replicas ?? 1}</td>
                    <td>
                      <span className="badge badge-slate mono">{(v.format || 'esm').toUpperCase()}</span>
                    </td>
                  </tr>
                ))}
              </tbody>
            </table>
          </div>
        )}
      </div>

      {/* Failover Confirmation Modal */}
      {confirmFailover && (
        <div className="modal-center" onClick={() => !failingOver && setConfirmFailover(false)}>
          <div className="modal-box" onClick={(e) => e.stopPropagation()}>
            <div className="card-header">
              <h3 className="card-title">
                <ShieldAlert size={16} color="#f59e0b" />
                Trigger Global Leader Failover
              </h3>
            </div>
            <div className="card-body">
              <p style={{ marginTop: 0 }}>
                Invoke <code className="mono">POST /api/v1/pop/failover</code> (<code className="mono">leader.step_down</code>) to increment the Global Election Term and hand off leadership to the next healthy POP?
              </p>
              <div className="flex-row" style={{ justifyContent: 'flex-end', marginTop: 18 }}>
                <button type="button" className="btn" onClick={() => setConfirmFailover(false)}>
                  Cancel
                </button>
                <button
                  type="button"
                  className="btn btn-primary"
                  disabled={failingOver}
                  onClick={() => void handleFailover()}
                >
                  <ArrowLeftRight size={14} />
                  {failingOver ? 'Electing...' : 'Trigger Failover'}
                </button>
              </div>
            </div>
          </div>
        </div>
      )}

      {/* Add Peer POP Modal */}
      {addPeerOpen && (
        <div className="modal-center" onClick={() => setAddPeerOpen(false)}>
          <div className="modal-box" onClick={(e) => e.stopPropagation()}>
            <div className="card-header">
              <h3 className="card-title">Register Federation Peer POP</h3>
              <button type="button" className="btn btn-xs btn-ghost" onClick={() => setAddPeerOpen(false)}>
                <X size={14} />
              </button>
            </div>
            <form
              className="card-body"
              onSubmit={handleAddPeer}
              style={{ display: 'flex', flexDirection: 'column', gap: 12 }}
            >
              <div className="form-row">
                <div className="field">
                  <label className="field-label">POP ID</label>
                  <input className="input mono" value={peerId} onChange={(e) => setPeerId(e.target.value)} required />
                </div>
                <div className="field">
                  <label className="field-label">Region</label>
                  <input className="input mono" value={peerRegion} onChange={(e) => setPeerRegion(e.target.value)} required />
                </div>
              </div>
              <div className="field">
                <label className="field-label">Federation RPC Endpoint URL</label>
                <input className="input mono" value={peerEndpoint} onChange={(e) => setPeerEndpoint(e.target.value)} required />
              </div>
              <div className="field">
                <label className="field-label">Election Priority (higher preferred)</label>
                <input
                  type="number"
                  min={1}
                  max={1000}
                  className="input mono"
                  value={peerPriority}
                  onChange={(e) => setPeerPriority(Number(e.target.value))}
                />
              </div>
              <div className="flex-row" style={{ justifyContent: 'flex-end', marginTop: 6 }}>
                <button type="button" className="btn" onClick={() => setAddPeerOpen(false)}>
                  Cancel
                </button>
                <button type="submit" className="btn btn-primary">
                  <Plus size={14} /> Register Peer
                </button>
              </div>
            </form>
          </div>
        </div>
      )}
    </>
  );
}
