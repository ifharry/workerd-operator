import { useCallback, useEffect, useState } from 'react';
import {
  AlertTriangle,
  BarChart3,
  Box,
  Database,
  Eye,
  HardDrive,
  Link2,
  ListChecks,
  Play,
  Plus,
  RefreshCw,
  Send,
  Table2,
  Trash2,
  X,
} from 'lucide-react';
import { api, isDemoMode } from '../api/client';
import { mockApi } from '../api/mock';
import type {
  AnalyticsDataPoint,
  D1DatabaseInfo,
  D1QueryResult,
  DurableObjectNamespaceInfo,
  KvKeyEntry,
  KvNamespaceInfo,
  QueueInfo,
  R2BackingConfig,
  R2BucketInfo,
  R2ObjectEntry,
  StorageBackendsResponse,
} from '../api/types';
import { formatBytes, formatRelativeTime, formatTimeHms } from '../utils/format';
import { CopyButton } from './CopyButton';

interface ResourcesPageProps {
  storageBackends?: StorageBackendsResponse | null;
  onNotify: (type: 'success' | 'error' | 'info', title: string, detail?: string) => void;
}

type ResourceTab = 'kv' | 'r2' | 'd1' | 'do' | 'queues' | 'analytics';

function parseInitialTab(): ResourceTab {
  if (typeof window === 'undefined') return 'kv';
  const hash = window.location.hash;
  if (hash.includes('?')) {
    const q = new URLSearchParams(hash.split('?')[1]);
    const t = q.get('tab');
    if (t === 'kv' || t === 'r2' || t === 'd1' || t === 'do' || t === 'queues' || t === 'analytics') {
      return t;
    }
  }
  return 'kv';
}

function formatBackingSummary(backing: R2BackingConfig | null | undefined): string {
  if (!backing || !backing.provider) return 'Unconfigured — Attach Backing Bucket';
  if (backing.provider === 's3') {
    const b = backing.backing_bucket || 'bucket';
    const p = backing.prefix ? `/${backing.prefix.replace(/^\/+/, '')}` : '';
    return `S3: s3://${b}${p}`;
  }
  if (backing.provider === 'filesystem') {
    return `PVC: ${backing.path || '/data/r2'}`;
  }
  return 'Memory (Dev Only)';
}

export function ResourcesPage({ storageBackends: propBackends, onNotify }: ResourcesPageProps) {
  const demoSnap = isDemoMode() ? mockApi.getDemoResourcesSnapshot() : null;
  const [tab, setTab] = useState<ResourceTab>(() => parseInitialTab());
  const [loading, setLoading] = useState(false);
  const [backends, setBackends] = useState<StorageBackendsResponse | null>(
    () => propBackends ?? demoSnap?.storageBackends ?? null
  );

  // KV state
  const [kvNamespaces, setKvNamespaces] = useState<KvNamespaceInfo[]>(() => demoSnap?.kvNamespaces ?? []);
  const [selectedKvNs, setSelectedKvNs] = useState(() => demoSnap?.firstKvId ?? '');
  const [kvKeys, setKvKeys] = useState<KvKeyEntry[]>(() => demoSnap?.kvKeys ?? []);
  const [newKvKey, setNewKvKey] = useState('');
  const [newKvVal, setNewKvVal] = useState('');
  const [newKvTtl, setNewKvTtl] = useState('');

  // R2 state
  const [r2Buckets, setR2Buckets] = useState<R2BucketInfo[]>(() => demoSnap?.r2Buckets ?? []);
  const [selectedBucket, setSelectedBucket] = useState(() => demoSnap?.firstBucket ?? '');
  const [r2Objects, setR2Objects] = useState<R2ObjectEntry[]>(() => demoSnap?.r2Objects ?? []);
  const [inspectedObj, setInspectedObj] = useState<R2ObjectEntry | null>(null);
  const [newObjKey, setNewObjKey] = useState('');
  const [newObjType, setNewObjType] = useState('application/json');
  const [newObjBody, setNewObjBody] = useState('');

  // R2 Attach Backing Bucket Modal state
  const [backingModalOpen, setBackingModalOpen] = useState(false);
  const [backingProvider, setBackingProvider] = useState<'s3' | 'filesystem' | 'memory'>('s3');
  const [backingEndpoint, setBackingEndpoint] = useState('https://s3.us-east-1.amazonaws.com');
  const [backingRegion, setBackingRegion] = useState('us-east-1');
  const [backingBucketName, setBackingBucketName] = useState('my-corp-r2-bucket');
  const [backingPrefix, setBackingPrefix] = useState('');
  const [backingAccessKey, setBackingAccessKey] = useState('');
  const [backingSecretKey, setBackingSecretKey] = useState('');
  const [backingPath, setBackingPath] = useState('/data/r2/user-uploads');
  const [savingBacking, setSavingBacking] = useState(false);

  // D1 state
  const [d1Dbs, setD1Dbs] = useState<D1DatabaseInfo[]>(() => demoSnap?.d1Dbs ?? []);
  const [selectedD1, setSelectedD1] = useState(() => demoSnap?.firstD1 ?? '');
  const [sql, setSql] = useState('SELECT id, customer, region, status, total_cents FROM orders ORDER BY id DESC LIMIT 10;');
  const [d1Result, setD1Result] = useState<D1QueryResult | null>(null);
  const [runningSql, setRunningSql] = useState(false);

  // DO, Queues, Analytics state
  const [doList, setDoList] = useState<DurableObjectNamespaceInfo[]>([]);
  const [queues, setQueues] = useState<QueueInfo[]>([]);
  const [queueTarget, setQueueTarget] = useState('');
  const [queueBody, setQueueBody] = useState('{\n  "event": "order.shipped",\n  "orderId": 1045\n}');
  const [datasets, setDatasets] = useState<string[]>(['edge_requests']);
  const [selectedDataset, setSelectedDataset] = useState('edge_requests');
  const [datapoints, setDatapoints] = useState<AnalyticsDataPoint[]>([]);

  const loadTab = useCallback(async (targetTab: ResourceTab) => {
    setLoading(true);
    try {
      if (targetTab === 'kv') {
        const list = await api.listKvNamespaces();
        setKvNamespaces(list);
        const ns = selectedKvNs && list.some((n) => n.id === selectedKvNs) ? selectedKvNs : list[0]?.id || '';
        setSelectedKvNs(ns);
        if (ns) setKvKeys(await api.listKvKeys(ns));
        else setKvKeys([]);
      } else if (targetTab === 'r2') {
        const list = await api.listR2Buckets();
        setR2Buckets(list);
        const b = selectedBucket && list.some((x) => x.name === selectedBucket) ? selectedBucket : list[0]?.name || '';
        setSelectedBucket(b);
        if (b) setR2Objects(await api.listR2Objects(b));
        else setR2Objects([]);
      } else if (targetTab === 'd1') {
        const list = await api.listD1Databases();
        setD1Dbs(list);
        const db = selectedD1 && list.some((d) => d.uuid === selectedD1) ? selectedD1 : list[0]?.uuid || '';
        setSelectedD1(db);
      } else if (targetTab === 'do') {
        setDoList(await api.listDoNamespaces());
      } else if (targetTab === 'queues') {
        const list = await api.listQueues();
        setQueues(list);
        if (!queueTarget && list[0]) setQueueTarget(list[0].name);
      } else if (targetTab === 'analytics') {
        const dsList = await api.listAnalyticsDatasets();
        setDatasets(dsList.length > 0 ? dsList : ['edge_requests']);
        const ds = dsList.includes(selectedDataset) ? selectedDataset : dsList[0] || 'edge_requests';
        setSelectedDataset(ds);
        setDatapoints(await api.queryAnalytics(ds));
      }
    } catch (err) {
      onNotify('error', 'Failed to load resource', err instanceof Error ? err.message : String(err));
    } finally {
      setLoading(false);
    }
  }, [selectedKvNs, selectedBucket, selectedD1, queueTarget, selectedDataset, onNotify]);

  useEffect(() => {
    if (propBackends) setBackends(propBackends);
  }, [propBackends]);

  useEffect(() => {
    api.getStorageBackends().then(setBackends).catch(() => {});
  }, []);

  useEffect(() => {
    void loadTab(tab);
  }, [tab]);

  const activeBucketInfo = r2Buckets.find((b) => b.name === selectedBucket) ?? null;

  const openAttachBackingModal = () => {
    const existing = activeBucketInfo?.backing;
    if (existing?.provider === 'filesystem') {
      setBackingProvider('filesystem');
      setBackingPath(existing.path || `/data/r2/${selectedBucket || 'bucket'}`);
    } else if (existing?.provider === 'memory') {
      setBackingProvider('memory');
    } else {
      setBackingProvider('s3');
      setBackingEndpoint(existing?.endpoint || 'https://s3.us-east-1.amazonaws.com');
      setBackingRegion(existing?.region || 'us-east-1');
      setBackingBucketName(existing?.backing_bucket || `corp-${selectedBucket || 'r2'}`);
      setBackingPrefix(existing?.prefix || `${selectedBucket || 'bucket'}/`);
      setBackingPath(`/data/r2/${selectedBucket || 'bucket'}`);
    }
    setBackingAccessKey('');
    setBackingSecretKey('');
    setBackingModalOpen(true);
  };

  const handleSaveBacking = async (e: React.FormEvent) => {
    e.preventDefault();
    if (!selectedBucket) return;
    setSavingBacking(true);
    try {
      const cfg: R2BackingConfig =
        backingProvider === 's3'
          ? {
              provider: 's3',
              endpoint: backingEndpoint.trim(),
              region: backingRegion.trim() || 'us-east-1',
              backing_bucket: backingBucketName.trim(),
              prefix: backingPrefix.trim(),
              access_key_id: backingAccessKey.trim() || undefined,
              secret_access_key: backingSecretKey.trim() || undefined,
            }
          : backingProvider === 'filesystem'
            ? {
                provider: 'filesystem',
                path: backingPath.trim() || `/data/r2/${selectedBucket}`,
              }
            : { provider: 'memory' };

      const saved = await api.configureR2Backing(selectedBucket, cfg);
      setR2Buckets((prev) =>
        prev.map((b) => (b.name === selectedBucket ? { ...b, backing: saved } : b))
      );
      setBackingModalOpen(false);
      onNotify(
        'success',
        `Backing bucket attached to "${selectedBucket}"`,
        formatBackingSummary(saved)
      );
    } catch (err) {
      onNotify(
        'error',
        'Failed to attach backing bucket',
        err instanceof Error ? err.message : String(err)
      );
    } finally {
      setSavingBacking(false);
    }
  };

  const handleSelectKvNs = async (nsId: string) => {
    setSelectedKvNs(nsId);
    setKvKeys(await api.listKvKeys(nsId).catch(() => []));
  };

  const handlePutKv = async (e: React.FormEvent) => {
    e.preventDefault();
    if (!selectedKvNs || !newKvKey.trim()) return;
    try {
      const ttl = newKvTtl.trim() ? Number(newKvTtl) : undefined;
      await api.putKvValue(selectedKvNs, newKvKey.trim(), newKvVal, ttl);
      setNewKvKey('');
      setNewKvVal('');
      setNewKvTtl('');
      setKvKeys(await api.listKvKeys(selectedKvNs));
      onNotify('success', 'KV entry written', 'Stamped with local HLC and queued for CRDT peer sync.');
    } catch (err) {
      onNotify('error', 'KV write failed', err instanceof Error ? err.message : String(err));
    }
  };

  const handleDeleteKv = async (key: string) => {
    if (!selectedKvNs) return;
    try {
      await api.deleteKvValue(selectedKvNs, key);
      setKvKeys((prev) => prev.filter((k) => k.name !== key));
      onNotify('info', `Deleted KV key "${key}"`, 'CRDT tombstone written for multi-POP convergence.');
    } catch (err) {
      onNotify('error', 'KV delete failed', err instanceof Error ? err.message : String(err));
    }
  };

  const handleSelectBucket = async (bucket: string) => {
    setSelectedBucket(bucket);
    setInspectedObj(null);
    setR2Objects(await api.listR2Objects(bucket).catch(() => []));
  };

  const handlePutR2 = async (e: React.FormEvent) => {
    e.preventDefault();
    if (!selectedBucket || !newObjKey.trim()) return;
    try {
      await api.putR2Object(selectedBucket, newObjKey.trim(), newObjBody, newObjType);
      setNewObjKey('');
      setNewObjBody('');
      setR2Objects(await api.listR2Objects(selectedBucket));
      onNotify('success', `Uploaded R2 object to ${selectedBucket}`);
    } catch (err) {
      onNotify('error', 'R2 upload failed', err instanceof Error ? err.message : String(err));
    }
  };

  const handleInspectR2 = async (obj: R2ObjectEntry) => {
    if (!selectedBucket) return;
    try {
      const full = await api.getR2Object(selectedBucket, obj.key);
      setInspectedObj(full);
    } catch {
      setInspectedObj(obj);
    }
  };

  const handleDeleteR2 = async (key: string) => {
    if (!selectedBucket) return;
    try {
      await api.deleteR2Object(selectedBucket, key);
      setR2Objects((prev) => prev.filter((o) => o.key !== key));
      if (inspectedObj?.key === key) setInspectedObj(null);
      onNotify('info', `Deleted R2 object "${key}"`);
    } catch (err) {
      onNotify('error', 'R2 delete failed', err instanceof Error ? err.message : String(err));
    }
  };

  const handleRunSql = async (e?: React.FormEvent) => {
    e?.preventDefault();
    if (!selectedD1 || !sql.trim()) return;
    setRunningSql(true);
    try {
      const res = await api.queryD1(selectedD1, sql.trim());
      setD1Result(res);
      if (!res.success && res.error) {
        onNotify('error', 'SQL error', res.error);
      }
    } catch (err) {
      onNotify('error', 'D1 query failed', err instanceof Error ? err.message : String(err));
    } finally {
      setRunningSql(false);
    }
  };

  const handleEnqueue = async (e: React.FormEvent) => {
    e.preventDefault();
    if (!queueTarget) return;
    try {
      let parsed: unknown = queueBody;
      try {
        parsed = JSON.parse(queueBody);
      } catch {
        // send as string
      }
      await api.enqueueMessage(queueTarget, parsed);
      setQueues(await api.listQueues());
      onNotify('success', `Enqueued message to "${queueTarget}"`);
    } catch (err) {
      onNotify('error', 'Failed to send queue message', err instanceof Error ? err.message : String(err));
    }
  };

  return (
    <>
      {/* Sub-navigation bar */}
      <div className="card">
        <div className="card-header" style={{ flexWrap: 'wrap' }}>
          <div>
            <h2 className="card-title">
              <Database size={16} color="#f6821f" />
              Native Cloudflare Resources Explorer
            </h2>
            <p className="card-subtitle">
              Inspect and interact with Erlang/OTP-backed KV (HLC CRDT), R2, D1 SQL, Durable Objects, Queues, and Analytics Engine
            </p>
          </div>
          <div className="flex-row" style={{ flexWrap: 'wrap' }}>
            {backends && (
              <div className="flex-wrap">
                <span className="badge badge-green mono">KV: {backends.kv}</span>
                <span className="badge badge-blue mono">R2: {backends.r2}</span>
                <span className="badge badge-purple mono">D1: {backends.d1}</span>
                <span className="badge badge-orange mono">DO: {backends.do}</span>
                <span className="badge badge-slate mono">Queues: {backends.queues}</span>
              </div>
            )}
            <button type="button" className="btn btn-sm" onClick={() => void loadTab(tab)}>
              <RefreshCw size={13} /> Refresh
            </button>
          </div>
        </div>

        <div style={{ padding: '0 20px' }}>
          <div className="tabs-bar" style={{ borderBottom: 'none' }}>
            <button type="button" className={`tab-btn ${tab === 'kv' ? 'active' : ''}`} onClick={() => setTab('kv')}>
              <Database size={14} /> KV Namespaces
            </button>
            <button type="button" className={`tab-btn ${tab === 'r2' ? 'active' : ''}`} onClick={() => setTab('r2')}>
              <HardDrive size={14} /> R2 Storage
            </button>
            <button type="button" className={`tab-btn ${tab === 'd1' ? 'active' : ''}`} onClick={() => setTab('d1')}>
              <Table2 size={14} /> D1 SQL Console
            </button>
            <button type="button" className={`tab-btn ${tab === 'do' ? 'active' : ''}`} onClick={() => setTab('do')}>
              <Box size={14} /> Durable Objects
            </button>
            <button type="button" className={`tab-btn ${tab === 'queues' ? 'active' : ''}`} onClick={() => setTab('queues')}>
              <ListChecks size={14} /> Queues
            </button>
            <button type="button" className={`tab-btn ${tab === 'analytics' ? 'active' : ''}`} onClick={() => setTab('analytics')}>
              <BarChart3 size={14} /> Analytics Engine
            </button>
          </div>
        </div>
      </div>

      {/* TAB 1: KV NAMESPACES (WITH HLC CRDT VERSION & ORIGIN POP) */}
      {tab === 'kv' && (
        <div
          className="grid-sidebar-split"
          style={{ gridTemplateColumns: 'minmax(0, 1.6fr) minmax(330px, 1fr)' }}
        >
          <div className="card">
            <div className="card-header" style={{ flexWrap: 'wrap' }}>
              <div className="flex-row">
                <span className="card-title">KV Keys</span>
                <select
                  className="select mono"
                  style={{ width: 230, padding: '5px 10px' }}
                  value={selectedKvNs}
                  onChange={(e) => void handleSelectKvNs(e.target.value)}
                >
                  {kvNamespaces.map((ns) => (
                    <option key={ns.id} value={ns.id}>
                      {ns.title || ns.id} ({ns.key_count ?? 0})
                    </option>
                  ))}
                  {kvNamespaces.length === 0 && <option value="">No KV namespaces</option>}
                </select>
              </div>
              <span className="badge badge-green">HLC + LWW CRDT</span>
            </div>

            {loading && kvKeys.length === 0 ? (
              <div className="empty-state">Loading KV entries...</div>
            ) : kvKeys.length === 0 ? (
              <div className="empty-state">No keys in this namespace yet. Put a key on the right.</div>
            ) : (
              <div className="table-wrap">
                <table className="data-table">
                  <thead>
                    <tr>
                      <th>Key</th>
                      <th>Value</th>
                      <th>Origin POP</th>
                      <th>HLC Version</th>
                      <th style={{ textAlign: 'right' }}>Action</th>
                    </tr>
                  </thead>
                  <tbody>
                    {kvKeys.map((entry) => {
                      const originPop = entry.origin_pop || entry.hlc?.pop_id || 'local';
                      const hlcLabel = entry.hlc
                        ? `${formatTimeHms(entry.hlc.wall_ms)} · L${entry.hlc.logical}`
                        : 'local';
                      return (
                        <tr key={entry.name}>
                          <td className="mono" style={{ fontWeight: 600, whiteSpace: 'nowrap' }}>
                            {entry.name}
                          </td>
                          <td
                            className="mono text-xs text-secondary"
                            style={{ maxWidth: 165, overflow: 'hidden', textOverflow: 'ellipsis', whiteSpace: 'nowrap' }}
                            title={entry.value}
                          >
                            {entry.value ?? '—'}
                          </td>
                          <td>
                            <span className="badge badge-blue mono">{originPop}</span>
                          </td>
                          <td className="mono text-xs text-muted" style={{ whiteSpace: 'nowrap' }}>
                            {hlcLabel}
                          </td>
                          <td style={{ textAlign: 'right' }}>
                            <div className="flex-row" style={{ justifyContent: 'flex-end', gap: 4 }}>
                              <CopyButton text={entry.value ?? ''} label="" />
                              <button
                                type="button"
                                className="btn btn-xs btn-danger"
                                onClick={() => void handleDeleteKv(entry.name)}
                              >
                                <Trash2 size={12} />
                              </button>
                            </div>
                          </td>
                        </tr>
                      );
                    })}
                  </tbody>
                </table>
              </div>
            )}
          </div>

          <form className="card" onSubmit={handlePutKv}>
            <div className="card-header">
              <h3 className="card-title">Put KV Entry</h3>
              <span className="text-xs text-muted mono">{selectedKvNs || 'default'}</span>
            </div>
            <div className="card-body" style={{ display: 'flex', flexDirection: 'column', gap: 12 }}>
              <div className="field">
                <label className="field-label">Key</label>
                <input
                  className="input mono"
                  value={newKvKey}
                  onChange={(e) => setNewKvKey(e.target.value)}
                  placeholder="feature:dark-mode"
                  required
                />
              </div>
              <div className="field">
                <label className="field-label">Value (String or JSON)</label>
                <textarea
                  className="textarea mono"
                  rows={5}
                  value={newKvVal}
                  onChange={(e) => setNewKvVal(e.target.value)}
                  placeholder='{"enabled": true}'
                  required
                />
              </div>
              <div className="field">
                <label className="field-label">Expiration TTL in seconds (optional)</label>
                <input
                  type="number"
                  min={1}
                  className="input mono"
                  value={newKvTtl}
                  onChange={(e) => setNewKvTtl(e.target.value)}
                  placeholder="3600"
                />
              </div>
              <button type="submit" className="btn btn-primary" disabled={!selectedKvNs}>
                <Plus size={14} /> Put Value &amp; Replicate
              </button>
            </div>
          </form>
        </div>
      )}

      {/* TAB 2: R2 STORAGE */}
      {tab === 'r2' && (
        <div
          className="grid-sidebar-split"
          style={{ gridTemplateColumns: 'minmax(0, 1.55fr) minmax(340px, 1fr)' }}
        >
          <div className="card">
            <div className="card-header" style={{ flexWrap: 'wrap' }}>
              <div className="flex-row" style={{ flexWrap: 'wrap' }}>
                <span className="card-title">R2 Bucket</span>
                <select
                  className="select mono"
                  style={{ width: 210, padding: '5px 10px' }}
                  value={selectedBucket}
                  onChange={(e) => void handleSelectBucket(e.target.value)}
                >
                  {r2Buckets.map((b) => (
                    <option key={b.name} value={b.name}>
                      {b.name} ({b.backing ? b.backing.provider.toUpperCase() : 'UNCONFIGURED'})
                    </option>
                  ))}
                  {r2Buckets.length === 0 && <option value="">No R2 buckets</option>}
                </select>
                {activeBucketInfo && (
                  <span
                    className={`badge mono ${
                      activeBucketInfo.backing ? 'badge-blue' : 'badge-amber'
                    }`}
                  >
                    {!activeBucketInfo.backing && <AlertTriangle size={11} />}
                    {formatBackingSummary(activeBucketInfo.backing)}
                  </span>
                )}
              </div>

              <button
                type="button"
                className={`btn btn-sm ${activeBucketInfo && !activeBucketInfo.backing ? 'btn-primary' : ''}`}
                disabled={!selectedBucket}
                onClick={openAttachBackingModal}
              >
                <Link2 size={13} />
                {activeBucketInfo?.backing ? 'Configure Backing' : 'Attach Backing Bucket'}
              </button>
            </div>

            {/* Per-bucket backing overview pills */}
            {r2Buckets.length > 0 && (
              <div
                style={{
                  padding: '10px 18px',
                  borderBottom: '1px solid var(--border-subtle)',
                  display: 'flex',
                  flexWrap: 'wrap',
                  gap: 8,
                  background: 'rgba(11,17,29,0.45)',
                }}
              >
                {r2Buckets.map((b) => {
                  const active = b.name === selectedBucket;
                  const configured = Boolean(b.backing?.provider);
                  return (
                    <button
                      key={b.name}
                      type="button"
                      className={`method-chip ${active ? 'active' : ''}`}
                      style={{ display: 'inline-flex', alignItems: 'center', gap: 6, padding: '4px 10px' }}
                      onClick={() => void handleSelectBucket(b.name)}
                    >
                      <span className={`dot ${configured ? 'dot-green' : 'dot-amber'}`} />
                      <strong>{b.name}</strong>
                      <span className="text-muted">
                        {configured ? formatBackingSummary(b.backing) : 'Unconfigured'}
                      </span>
                    </button>
                  );
                })}
              </div>
            )}

            {activeBucketInfo && !activeBucketInfo.backing && (
              <div style={{ padding: '14px 18px 0' }}>
                <div className="banner-warn">
                  <div className="flex-row">
                    <AlertTriangle size={16} />
                    <span>
                      R2 bucket <code className="mono">{activeBucketInfo.name}</code> has no backing bucket configured. Attach an S3/MinIO bucket or Kubernetes PVC filesystem path to enable reads &amp; writes.
                    </span>
                  </div>
                  <button
                    type="button"
                    className="btn btn-sm btn-primary"
                    onClick={openAttachBackingModal}
                  >
                    <Link2 size={13} /> Attach Backing Bucket
                  </button>
                </div>
              </div>
            )}

            {r2Objects.length === 0 ? (
              <div className="empty-state">No objects in this bucket yet.</div>
            ) : (
              <div className="table-wrap">
                <table className="data-table">
                  <thead>
                    <tr>
                      <th>Object Key</th>
                      <th>Content-Type</th>
                      <th>Size</th>
                      <th>Uploaded</th>
                      <th style={{ textAlign: 'right' }}>Actions</th>
                    </tr>
                  </thead>
                  <tbody>
                    {r2Objects.map((o) => (
                      <tr key={o.key}>
                        <td className="mono" style={{ fontWeight: 600 }}>{o.key}</td>
                        <td className="mono text-xs text-secondary">{o.content_type || 'application/octet-stream'}</td>
                        <td className="mono text-xs text-muted">{formatBytes(o.size)}</td>
                        <td className="text-xs text-muted">{formatRelativeTime(o.uploaded)}</td>
                        <td style={{ textAlign: 'right' }}>
                          <div className="flex-row" style={{ justifyContent: 'flex-end', gap: 5 }}>
                            <button type="button" className="btn btn-xs" onClick={() => void handleInspectR2(o)}>
                              <Eye size={12} /> View
                            </button>
                            <button type="button" className="btn btn-xs btn-danger" onClick={() => void handleDeleteR2(o.key)}>
                              <Trash2 size={12} />
                            </button>
                          </div>
                        </td>
                      </tr>
                    ))}
                  </tbody>
                </table>
              </div>
            )}

            {inspectedObj && (
              <div className="card-body" style={{ borderTop: '1px solid var(--border-subtle)' }}>
                <div className="code-block">
                  <div className="code-block-header">
                    <span>
                      {selectedBucket}/{inspectedObj.key} ({formatBytes(inspectedObj.size)})
                    </span>
                    <CopyButton text={inspectedObj.body ?? ''} />
                  </div>
                  <pre style={{ maxHeight: 220 }}>{inspectedObj.body || '(binary / empty)'}</pre>
                </div>
              </div>
            )}
          </div>

          <form className="card" onSubmit={handlePutR2}>
            <div className="card-header">
              <h3 className="card-title">Put R2 Object</h3>
            </div>
            <div className="card-body" style={{ display: 'flex', flexDirection: 'column', gap: 12 }}>
              <div className="field">
                <label className="field-label">Object Key</label>
                <input
                  className="input mono"
                  value={newObjKey}
                  onChange={(e) => setNewObjKey(e.target.value)}
                  placeholder="config/settings.json"
                  required
                />
              </div>
              <div className="field">
                <label className="field-label">Content-Type</label>
                <input
                  className="input mono"
                  value={newObjType}
                  onChange={(e) => setNewObjType(e.target.value)}
                />
              </div>
              <div className="field">
                <label className="field-label">Body</label>
                <textarea
                  className="textarea mono"
                  rows={6}
                  value={newObjBody}
                  onChange={(e) => setNewObjBody(e.target.value)}
                  placeholder='{"hello": "r2"}'
                  required
                />
              </div>
              <button type="submit" className="btn btn-primary" disabled={!selectedBucket}>
                <Plus size={14} /> Upload Object
              </button>
            </div>
          </form>
        </div>
      )}

      {/* TAB 3: D1 SQL CONSOLE */}
      {tab === 'd1' && (
        <div className="card">
          <div className="card-header" style={{ flexWrap: 'wrap' }}>
            <div className="flex-row">
              <h3 className="card-title">D1 SQL Console</h3>
              <select
                className="select mono"
                style={{ width: 240, padding: '5px 10px' }}
                value={selectedD1}
                onChange={(e) => setSelectedD1(e.target.value)}
              >
                {d1Dbs.map((db) => (
                  <option key={db.uuid} value={db.uuid}>
                    {db.name} ({db.uuid})
                  </option>
                ))}
                {d1Dbs.length === 0 && <option value="">No D1 databases</option>}
              </select>
            </div>
            <div className="flex-wrap">
              {[
                { label: 'List Tables', q: "SELECT type, name FROM sqlite_master WHERE type='table';" },
                { label: 'Select Orders', q: 'SELECT id, customer, region, status, total_cents FROM orders ORDER BY id DESC LIMIT 10;' },
                { label: 'Insert Sample Row', q: "INSERT INTO orders (customer, region, status, total_cents) VALUES ('edge-client', 'us-east', 'paid', 9900);" },
              ].map((p) => (
                <button key={p.label} type="button" className="method-chip" onClick={() => setSql(p.q)}>
                  {p.label}
                </button>
              ))}
            </div>
          </div>

          <form className="card-body" onSubmit={handleRunSql} style={{ display: 'flex', flexDirection: 'column', gap: 14 }}>
            <textarea
              className="textarea mono"
              rows={4}
              value={sql}
              onChange={(e) => setSql(e.target.value)}
              placeholder="SELECT * FROM orders LIMIT 20;"
            />
            <div className="flex-between">
              <span className="text-xs text-muted">
                Executes live against <code className="mono">POST /api/v1/resources/d1/{selectedD1 || ':db'}/query</code>
              </span>
              <button type="submit" className="btn btn-primary" disabled={runningSql || !selectedD1}>
                <Play size={14} /> {runningSql ? 'Running...' : 'Execute SQL'}
              </button>
            </div>

            {d1Result && (
              <div style={{ display: 'flex', flexDirection: 'column', gap: 10 }}>
                <div className="flex-row">
                  <span className={`badge ${d1Result.success ? 'badge-green' : 'badge-red'}`}>
                    {d1Result.success ? 'Query OK' : 'Error'}
                  </span>
                  {d1Result.meta?.duration_ms != null && (
                    <span className="badge badge-blue mono">{d1Result.meta.duration_ms} ms</span>
                  )}
                  <span className="badge badge-slate mono">
                    {d1Result.results?.length ?? 0} rows
                  </span>
                  {d1Result.meta?.changes ? (
                    <span className="badge badge-amber mono">{d1Result.meta.changes} changes</span>
                  ) : null}
                </div>

                {d1Result.error ? (
                  <div className="banner-warn" style={{ background: 'var(--rose-soft)', color: '#fda4af' }}>
                    {d1Result.error}
                  </div>
                ) : d1Result.results.length > 0 ? (
                  <div className="table-wrap" style={{ border: '1px solid var(--border-subtle)', borderRadius: 10 }}>
                    <table className="data-table">
                      <thead>
                        <tr>
                          {(d1Result.columns?.length ? d1Result.columns : Object.keys(d1Result.results[0])).map((col) => (
                            <th key={col}>{col}</th>
                          ))}
                        </tr>
                      </thead>
                      <tbody>
                        {d1Result.results.map((row, idx) => (
                          <tr key={idx}>
                            {(d1Result.columns?.length ? d1Result.columns : Object.keys(d1Result.results[0])).map((col) => (
                              <td key={col} className="mono text-xs">
                                {row[col] === null ? 'NULL' : String(row[col])}
                              </td>
                            ))}
                          </tr>
                        ))}
                      </tbody>
                    </table>
                  </div>
                ) : (
                  <div className="text-xs text-muted">Statement executed cleanly with 0 rows returned.</div>
                )}
              </div>
            )}
          </form>
        </div>
      )}

      {/* TAB 4: DURABLE OBJECTS */}
      {tab === 'do' && (
        <div className="card">
          <div className="card-header">
            <h3 className="card-title">Durable Object Namespaces ({doList.length})</h3>
          </div>
          {doList.length === 0 ? (
            <div className="empty-state">No Durable Object namespaces registered yet.</div>
          ) : (
            <div className="table-wrap">
              <table className="data-table">
                <thead>
                  <tr>
                    <th>Namespace</th>
                    <th>Class Name</th>
                    <th>Script</th>
                    <th>Storage Backend</th>
                    <th>Active Objects</th>
                    <th>Sample IDs</th>
                  </tr>
                </thead>
                <tbody>
                  {doList.map((ns) => (
                    <tr key={ns.id}>
                      <td className="mono" style={{ fontWeight: 600 }}>{ns.name}</td>
                      <td className="mono text-xs">{ns.class_name}</td>
                      <td className="mono text-xs text-secondary">{ns.script_name}</td>
                      <td>
                        <span className="badge badge-orange mono">{ns.backend || 'in-memory'}</span>
                      </td>
                      <td className="mono">{ns.active_objects ?? 0}</td>
                      <td>
                        <div className="flex-wrap">
                          {(ns.object_ids ?? []).map((id) => (
                            <span key={id} className="badge badge-slate mono">
                              {id}
                            </span>
                          ))}
                        </div>
                      </td>
                    </tr>
                  ))}
                </tbody>
              </table>
            </div>
          )}
        </div>
      )}

      {/* TAB 5: QUEUES */}
      {tab === 'queues' && (
        <div className="grid-sidebar-split">
          <div className="card">
            <div className="card-header">
              <h3 className="card-title">Queues ({queues.length})</h3>
            </div>
            <div className="card-body" style={{ display: 'flex', flexDirection: 'column', gap: 12 }}>
              {queues.length === 0 ? (
                <div className="empty-state">No Queues registered yet.</div>
              ) : (
                queues.map((q) => (
                  <div key={q.name} className="binding-card">
                    <div className="flex-between">
                      <span className="mono" style={{ fontWeight: 700 }}>{q.name}</span>
                      <div className="flex-row">
                        <span className="badge badge-blue mono">depth: {q.depth}</span>
                        {q.delivered != null && <span className="badge badge-green mono">delivered: {q.delivered}</span>}
                      </div>
                    </div>
                    <div className="flex-between text-xs text-muted mono">
                      <span>producers: {(q.producers ?? []).join(', ') || '—'}</span>
                      <span>consumers: {(q.consumers ?? []).join(', ') || '—'}</span>
                    </div>
                  </div>
                ))
              )}
            </div>
          </div>

          <form className="card" onSubmit={handleEnqueue}>
            <div className="card-header">
              <h3 className="card-title">Send Test Queue Message</h3>
            </div>
            <div className="card-body" style={{ display: 'flex', flexDirection: 'column', gap: 12 }}>
              <div className="field">
                <label className="field-label">Target Queue</label>
                <select
                  className="select mono"
                  value={queueTarget}
                  onChange={(e) => setQueueTarget(e.target.value)}
                >
                  {queues.map((q) => (
                    <option key={q.name} value={q.name}>{q.name}</option>
                  ))}
                </select>
              </div>
              <div className="field">
                <label className="field-label">Message Payload (JSON)</label>
                <textarea
                  className="textarea mono"
                  rows={5}
                  value={queueBody}
                  onChange={(e) => setQueueBody(e.target.value)}
                />
              </div>
              <button type="submit" className="btn btn-primary" disabled={!queueTarget}>
                <Send size={14} /> Enqueue Message
              </button>
            </div>
          </form>
        </div>
      )}

      {/* TAB 6: ANALYTICS ENGINE */}
      {tab === 'analytics' && (
        <div className="card">
          <div className="card-header">
            <div className="flex-row">
              <h3 className="card-title">Analytics Engine Datapoints</h3>
              <select
                className="select mono"
                style={{ width: 200, padding: '5px 10px' }}
                value={selectedDataset}
                onChange={async (e) => {
                  const ds = e.target.value;
                  setSelectedDataset(ds);
                  setDatapoints(await api.queryAnalytics(ds).catch(() => []));
                }}
              >
                {datasets.map((ds) => (
                  <option key={ds} value={ds}>{ds}</option>
                ))}
              </select>
            </div>
            <span className="badge badge-green">{datapoints.length} recent points</span>
          </div>

          {datapoints.length === 0 ? (
            <div className="empty-state">No datapoints recorded in this dataset yet.</div>
          ) : (
            <div className="table-wrap">
              <table className="data-table">
                <thead>
                  <tr>
                    <th>Time</th>
                    <th>Indexes</th>
                    <th>Blobs</th>
                    <th>Doubles</th>
                  </tr>
                </thead>
                <tbody>
                  {datapoints.map((dp, idx) => (
                    <tr key={idx}>
                      <td className="mono text-xs text-muted">{formatTimeHms(dp.timestamp_ms)}</td>
                      <td>
                        <div className="flex-wrap">
                          {(dp.indexes ?? []).map((i, k) => (
                            <span key={k} className="badge badge-orange mono">{i}</span>
                          ))}
                        </div>
                      </td>
                      <td className="mono text-xs text-secondary">{(dp.blobs ?? []).join(' • ')}</td>
                      <td className="mono text-xs" style={{ color: '#7dd3fc' }}>
                        {(dp.doubles ?? []).join(', ')}
                      </td>
                    </tr>
                  ))}
                </tbody>
              </table>
            </div>
          )}
        </div>
      )}
      {/* R2 Attach Backing Bucket Modal */}
      {backingModalOpen && selectedBucket && (
        <div className="modal-center" onClick={() => !savingBacking && setBackingModalOpen(false)}>
          <div
            className="modal-box"
            style={{ width: 'min(580px, 96vw)' }}
            onClick={(e) => e.stopPropagation()}
          >
            <div className="card-header">
              <div>
                <h3 className="card-title">
                  <Link2 size={15} color="#f6821f" />
                  Attach Backing Bucket — <code className="mono">{selectedBucket}</code>
                </h3>
                <p className="card-subtitle">
                  Connect an S3-compatible bucket (AWS S3, MinIO, GCS, R2), Kubernetes PVC path, or dev memory backend
                </p>
              </div>
              <button
                type="button"
                className="btn btn-xs btn-ghost"
                onClick={() => setBackingModalOpen(false)}
              >
                <X size={14} />
              </button>
            </div>

            <form
              className="card-body"
              onSubmit={handleSaveBacking}
              style={{ display: 'flex', flexDirection: 'column', gap: 12 }}
            >
              <div className="field">
                <label className="field-label">Backing Storage Provider</label>
                <select
                  className="select mono"
                  value={backingProvider}
                  onChange={(e) => setBackingProvider(e.target.value as 's3' | 'filesystem' | 'memory')}
                >
                  <option value="s3">s3 — AWS S3 / MinIO / GCS / R2 (SigV4)</option>
                  <option value="filesystem">filesystem — Kubernetes PVC Directory</option>
                  <option value="memory">memory — In-Memory ETS (Dev / Test Only)</option>
                </select>
              </div>

              {backingProvider === 's3' && (
                <>
                  <div className="form-row">
                    <div className="field">
                      <label className="field-label">S3 Endpoint URL</label>
                      <input
                        className="input mono"
                        value={backingEndpoint}
                        onChange={(e) => setBackingEndpoint(e.target.value)}
                        placeholder="https://s3.us-east-1.amazonaws.com"
                        required
                      />
                    </div>
                    <div className="field">
                      <label className="field-label">Region</label>
                      <input
                        className="input mono"
                        value={backingRegion}
                        onChange={(e) => setBackingRegion(e.target.value)}
                        placeholder="us-east-1"
                        required
                      />
                    </div>
                  </div>
                  <div className="form-row">
                    <div className="field">
                      <label className="field-label">Backing Bucket Name</label>
                      <input
                        className="input mono"
                        value={backingBucketName}
                        onChange={(e) => setBackingBucketName(e.target.value)}
                        placeholder="my-corp-bucket"
                        required
                      />
                    </div>
                    <div className="field">
                      <label className="field-label">Key Prefix (optional)</label>
                      <input
                        className="input mono"
                        value={backingPrefix}
                        onChange={(e) => setBackingPrefix(e.target.value)}
                        placeholder="r2/media-assets/"
                      />
                    </div>
                  </div>
                  <div className="form-row">
                    <div className="field">
                      <label className="field-label">Access Key ID</label>
                      <input
                        className="input mono"
                        value={backingAccessKey}
                        onChange={(e) => setBackingAccessKey(e.target.value)}
                        placeholder="AKIA..."
                      />
                    </div>
                    <div className="field">
                      <label className="field-label">Secret Access Key</label>
                      <input
                        type="password"
                        className="input mono"
                        value={backingSecretKey}
                        onChange={(e) => setBackingSecretKey(e.target.value)}
                        placeholder="••••••••••••"
                      />
                    </div>
                  </div>
                </>
              )}

              {backingProvider === 'filesystem' && (
                <div className="field">
                  <label className="field-label">PVC Mount Directory Path</label>
                  <input
                    className="input mono"
                    value={backingPath}
                    onChange={(e) => setBackingPath(e.target.value)}
                    placeholder="/data/r2/user-uploads"
                    required
                  />
                </div>
              )}

              {backingProvider === 'memory' && (
                <div className="text-xs text-secondary">
                  Objects will be stored in ephemeral Erlang ETS memory. Use S3 or Filesystem PVC for persistent production buckets.
                </div>
              )}

              <div className="flex-row" style={{ justifyContent: 'flex-end', marginTop: 8 }}>
                <button
                  type="button"
                  className="btn"
                  disabled={savingBacking}
                  onClick={() => setBackingModalOpen(false)}
                >
                  Cancel
                </button>
                <button type="submit" className="btn btn-primary" disabled={savingBacking}>
                  <Link2 size={14} />
                  {savingBacking ? 'Attaching...' : 'Attach Backing Bucket'}
                </button>
              </div>
            </form>
          </div>
        </div>
      )}
    </>
  );
}
