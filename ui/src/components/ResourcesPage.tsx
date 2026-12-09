import { useCallback, useEffect, useState } from 'react';
import {
  Badge,
  Banner,
  Button,
  Dialog,
  Empty,
  Input,
  InputArea,
  LayerCard,
  Select,
  Table,
  Tabs,
  Text,
} from '@cloudflare/kumo';
import {
  ArrowsClockwiseIcon,
  ChartBarIcon,
  CubeIcon,
  DatabaseIcon,
  EyeIcon,
  HardDrivesIcon,
  LinkSimpleIcon,
  PaperPlaneRightIcon,
  PlayIcon,
  PlusIcon,
  QueueIcon,
  TableIcon,
  TrashIcon,
  WarningIcon,
  XIcon,
} from '@phosphor-icons/react';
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
  if (!backing || !backing.provider) return 'Unconfigured — attach backing bucket';
  if (backing.provider === 's3') {
    const b = backing.backing_bucket || 'bucket';
    const p = backing.prefix ? `/${backing.prefix.replace(/^\/+/, '')}` : '';
    return `S3: s3://${b}${p}`;
  }
  if (backing.provider === 'filesystem') {
    return `PVC: ${backing.path || '/data/r2'}`;
  }
  return 'Memory (dev only)';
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
      onNotify('success', `Backing bucket attached to "${selectedBucket}"`, formatBackingSummary(saved));
    } catch (err) {
      onNotify('error', 'Failed to attach backing bucket', err instanceof Error ? err.message : String(err));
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
      if (!res.success && res.error) onNotify('error', 'SQL error', res.error);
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
        // raw string
      }
      await api.enqueueMessage(queueTarget, parsed);
      setQueues(await api.listQueues());
      onNotify('success', `Enqueued message to "${queueTarget}"`);
    } catch (err) {
      onNotify('error', 'Failed to send queue message', err instanceof Error ? err.message : String(err));
    }
  };

  const d1Columns =
    d1Result?.columns?.length
      ? d1Result.columns
      : d1Result?.results?.[0]
        ? Object.keys(d1Result.results[0])
        : [];

  return (
    <div className="grid gap-6">
      {/* Header + Tabs */}
      <LayerCard>
        <LayerCard.Secondary className="flex flex-wrap items-center justify-between gap-4 px-5 py-4">
          <div className="grid gap-0.5">
            <div className="flex items-center gap-2">
              <span className="h-lh flex items-center text-kumo-brand">
                <DatabaseIcon size={18} />
              </span>
              <Text as="h2" variant="heading">
                Native Cloudflare resources explorer
              </Text>
            </div>
            <Text variant="secondary" size="sm">
              Inspect Erlang/OTP-backed KV (HLC CRDT), R2 Storage, D1 SQL, Durable Objects, Queues, and Analytics Engine.
            </Text>
          </div>

          <div className="flex flex-wrap items-center gap-2">
            {backends && (
              <div className="flex flex-wrap gap-1.5">
                <Badge variant="green" className="font-mono text-xs">KV: {backends.kv}</Badge>
                <Badge variant="blue" className="font-mono text-xs">R2: {backends.r2}</Badge>
                <Badge variant="purple" className="font-mono text-xs">D1: {backends.d1}</Badge>
                <Badge variant="orange" className="font-mono text-xs">DO: {backends.do}</Badge>
                <Badge variant="secondary" className="font-mono text-xs">Queues: {backends.queues}</Badge>
              </div>
            )}
            <Button
              size="sm"
              variant="secondary"
              icon={<ArrowsClockwiseIcon size={14} />}
              onClick={() => void loadTab(tab)}
            >
              Refresh
            </Button>
          </div>
        </LayerCard.Secondary>

        <LayerCard.Primary className="px-5 py-2.5">
          <Tabs
            variant="underline"
            value={tab}
            onValueChange={(v) => setTab(v as ResourceTab)}
            tabs={[
              { value: 'kv', label: 'KV namespaces' },
              { value: 'r2', label: 'R2 storage' },
              { value: 'd1', label: 'D1 SQL console' },
              { value: 'do', label: 'Durable Objects' },
              { value: 'queues', label: 'Queues' },
              { value: 'analytics', label: 'Analytics Engine' },
            ]}
          />
        </LayerCard.Primary>
      </LayerCard>

      {/* TAB 1: KV NAMESPACES */}
      {tab === 'kv' && (
        <div className="grid gap-6 xl:grid-cols-12">
          <div className="xl:col-span-8">
            <LayerCard>
              <LayerCard.Secondary className="flex flex-wrap items-center justify-between gap-3 px-5 py-3.5">
                <div className="flex flex-wrap items-center gap-3">
                  <Text as="h3" variant="heading">
                    KV keys
                  </Text>
                  <Select
                    aria-label="Select KV namespace"
                    size="sm"
                    className="w-60"
                    value={selectedKvNs}
                    onValueChange={(v) => v && void handleSelectKvNs(v)}
                    items={
                      kvNamespaces.length > 0
                        ? Object.fromEntries(kvNamespaces.map((ns) => [ns.id, `${ns.title || ns.id} (${ns.key_count ?? 0})`]))
                        : { '': 'No KV namespaces' }
                    }
                  />
                </div>
                <Badge variant="success">HLC + LWW CRDT</Badge>
              </LayerCard.Secondary>

              <LayerCard.Primary className="overflow-x-auto px-0 py-0">
                {loading && kvKeys.length === 0 ? (
                  <div className="px-5 py-8 text-center">
                    <Text variant="secondary">Loading KV entries...</Text>
                  </div>
                ) : kvKeys.length === 0 ? (
                  <div className="px-5 py-8">
                    <Empty size="sm" title="No keys in this namespace" description="Add a key on the right to replicate it across POPs." />
                  </div>
                ) : (
                  <Table>
                    <Table.Header>
                      <Table.Row>
                        <Table.Head>Key</Table.Head>
                        <Table.Head>Value</Table.Head>
                        <Table.Head>Origin POP</Table.Head>
                        <Table.Head>HLC version</Table.Head>
                        <Table.Head className="text-right">Actions</Table.Head>
                      </Table.Row>
                    </Table.Header>
                    <Table.Body>
                      {kvKeys.map((entry) => {
                        const originPop = entry.origin_pop || entry.hlc?.pop_id || 'local';
                        const hlcLabel = entry.hlc
                          ? `${formatTimeHms(entry.hlc.wall_ms)} · L${entry.hlc.logical}`
                          : 'local';
                        return (
                          <Table.Row key={entry.name}>
                            <Table.Cell className="whitespace-nowrap font-mono text-xs font-medium text-kumo-strong">
                              {entry.name}
                            </Table.Cell>
                            <Table.Cell
                              className="max-w-[200px] truncate font-mono text-xs text-kumo-subtle"
                              title={entry.value}
                            >
                              {entry.value ?? '—'}
                            </Table.Cell>
                            <Table.Cell>
                              <Badge variant="blue" className="font-mono text-xs">
                                {originPop}
                              </Badge>
                            </Table.Cell>
                            <Table.Cell className="whitespace-nowrap font-mono text-xs text-kumo-subtle">
                              {hlcLabel}
                            </Table.Cell>
                            <Table.Cell className="text-right">
                              <div className="flex items-center justify-end gap-1">
                                <CopyButton text={entry.value ?? ''} label="" variant="ghost" />
                                <Button
                                  size="xs"
                                  variant="secondary-destructive"
                                  shape="square"
                                  aria-label={`Delete ${entry.name}`}
                                  icon={<TrashIcon size={12} />}
                                  onClick={() => void handleDeleteKv(entry.name)}
                                />
                              </div>
                            </Table.Cell>
                          </Table.Row>
                        );
                      })}
                    </Table.Body>
                  </Table>
                )}
              </LayerCard.Primary>
            </LayerCard>
          </div>

          <div className="xl:col-span-4">
            <LayerCard>
              <LayerCard.Secondary className="flex items-center justify-between px-5 py-3.5">
                <Text as="h3" variant="heading">
                  Put KV entry
                </Text>
                <span className="font-mono text-xs text-kumo-subtle">{selectedKvNs || 'default'}</span>
              </LayerCard.Secondary>
              <LayerCard.Primary className="px-5 py-4">
                <form onSubmit={handlePutKv} className="grid gap-3.5">
                  <Input
                    label="Key"
                    size="sm"
                    className="font-mono text-[0.9em]"
                    value={newKvKey}
                    onChange={(e) => setNewKvKey(e.target.value)}
                    placeholder="feature:dark-mode"
                    required
                  />
                  <InputArea
                    label="Value (string or JSON)"
                    rows={5}
                    className="font-mono text-[0.9em]"
                    value={newKvVal}
                    onChange={(e) => setNewKvVal(e.target.value)}
                    placeholder='{"enabled": true}'
                    required
                  />
                  <Input
                    label="Expiration TTL in seconds (optional)"
                    type="number"
                    min={1}
                    size="sm"
                    className="font-mono text-[0.9em]"
                    value={newKvTtl}
                    onChange={(e) => setNewKvTtl(e.target.value)}
                    placeholder="3600"
                  />
                  <Button type="submit" variant="primary" disabled={!selectedKvNs} icon={<PlusIcon size={14} />}>
                    Put value &amp; replicate
                  </Button>
                </form>
              </LayerCard.Primary>
            </LayerCard>
          </div>
        </div>
      )}

      {/* TAB 2: R2 STORAGE */}
      {tab === 'r2' && (
        <div className="grid gap-6 xl:grid-cols-12">
          <div className="xl:col-span-8">
            <LayerCard>
              <LayerCard.Secondary className="flex flex-wrap items-center justify-between gap-3 px-5 py-3.5">
                <div className="flex flex-wrap items-center gap-2.5">
                  <span className="h-lh flex items-center text-kumo-info">
                    <HardDrivesIcon size={16} />
                  </span>
                  <Text as="h3" variant="heading">
                    R2 bucket
                  </Text>
                  <Select
                    aria-label="Select R2 bucket"
                    size="sm"
                    className="w-56"
                    value={selectedBucket}
                    onValueChange={(v) => v && void handleSelectBucket(v)}
                    items={
                      r2Buckets.length > 0
                        ? Object.fromEntries(
                            r2Buckets.map((b) => [
                              b.name,
                              `${b.name} (${b.backing ? b.backing.provider.toUpperCase() : 'UNCONFIGURED'})`,
                            ])
                          )
                        : { '': 'No R2 buckets' }
                    }
                  />
                  {activeBucketInfo && (
                    <Badge
                      variant={activeBucketInfo.backing ? 'blue' : 'warning'}
                      className="font-mono text-xs"
                    >
                      {formatBackingSummary(activeBucketInfo.backing)}
                    </Badge>
                  )}
                </div>

                <Button
                  size="sm"
                  variant={activeBucketInfo && !activeBucketInfo.backing ? 'primary' : 'secondary'}
                  disabled={!selectedBucket}
                  icon={<LinkSimpleIcon size={14} />}
                  onClick={openAttachBackingModal}
                >
                  {activeBucketInfo?.backing ? 'Configure backing' : 'Attach backing bucket'}
                </Button>
              </LayerCard.Secondary>

              <LayerCard.Primary className="grid gap-4 px-5 py-4">
                {r2Buckets.length > 0 && (
                  <div className="flex flex-wrap gap-1.5">
                    {r2Buckets.map((b) => (
                      <Button
                        key={b.name}
                        size="xs"
                        variant={b.name === selectedBucket ? 'primary' : 'outline'}
                        onClick={() => void handleSelectBucket(b.name)}
                      >
                        <span className="font-mono text-xs">{b.name}</span>
                      </Button>
                    ))}
                  </div>
                )}

                {activeBucketInfo && !activeBucketInfo.backing && (
                  <Banner
                    variant="alert"
                    size="sm"
                    icon={<WarningIcon size={16} weight="fill" />}
                    title={`R2 bucket "${activeBucketInfo.name}" has no backing bucket`}
                    description="Attach an S3/MinIO bucket or Kubernetes PVC filesystem path to enable persistent reads and writes."
                    action={
                      <Banner.Action onClick={openAttachBackingModal}>
                        Attach backing bucket
                      </Banner.Action>
                    }
                  />
                )}

                {r2Objects.length === 0 ? (
                  <Empty size="sm" title="No objects in this bucket" description="Upload an object using the form on the right." />
                ) : (
                  <div className="overflow-x-auto rounded-lg border border-kumo-line">
                    <Table>
                      <Table.Header>
                        <Table.Row>
                          <Table.Head>Object key</Table.Head>
                          <Table.Head>Content-Type</Table.Head>
                          <Table.Head>Size</Table.Head>
                          <Table.Head>Uploaded</Table.Head>
                          <Table.Head className="text-right">Actions</Table.Head>
                        </Table.Row>
                      </Table.Header>
                      <Table.Body>
                        {r2Objects.map((o) => (
                          <Table.Row key={o.key}>
                            <Table.Cell className="font-mono text-xs font-medium text-kumo-strong">
                              {o.key}
                            </Table.Cell>
                            <Table.Cell className="font-mono text-xs text-kumo-subtle">
                              {o.content_type || 'application/octet-stream'}
                            </Table.Cell>
                            <Table.Cell className="font-mono text-xs text-kumo-subtle">
                              {formatBytes(o.size)}
                            </Table.Cell>
                            <Table.Cell className="text-xs text-kumo-subtle">
                              {formatRelativeTime(o.uploaded)}
                            </Table.Cell>
                            <Table.Cell className="text-right">
                              <div className="flex items-center justify-end gap-1">
                                <Button
                                  size="xs"
                                  variant="secondary"
                                  icon={<EyeIcon size={12} />}
                                  onClick={() => void handleInspectR2(o)}
                                >
                                  View
                                </Button>
                                <Button
                                  size="xs"
                                  variant="secondary-destructive"
                                  shape="square"
                                  aria-label={`Delete ${o.key}`}
                                  icon={<TrashIcon size={12} />}
                                  onClick={() => void handleDeleteR2(o.key)}
                                />
                              </div>
                            </Table.Cell>
                          </Table.Row>
                        ))}
                      </Table.Body>
                    </Table>
                  </div>
                )}

                {inspectedObj && (
                  <div className="overflow-hidden rounded-lg border border-kumo-line bg-kumo-recessed">
                    <div className="flex items-center justify-between border-b border-kumo-line bg-kumo-elevated px-3.5 py-2">
                      <span className="font-mono text-xs text-kumo-subtle">
                        {selectedBucket}/{inspectedObj.key} ({formatBytes(inspectedObj.size)})
                      </span>
                      <CopyButton text={inspectedObj.body ?? ''} />
                    </div>
                    <pre className="m-0 max-h-56 overflow-auto px-3.5 py-3 font-mono text-xs text-kumo-default">
                      {inspectedObj.body || '(binary / empty)'}
                    </pre>
                  </div>
                )}
              </LayerCard.Primary>
            </LayerCard>
          </div>

          <div className="xl:col-span-4">
            <LayerCard>
              <LayerCard.Secondary className="px-5 py-3.5">
                <Text as="h3" variant="heading">
                  Put R2 object
                </Text>
              </LayerCard.Secondary>
              <LayerCard.Primary className="px-5 py-4">
                <form onSubmit={handlePutR2} className="grid gap-3.5">
                  <Input
                    label="Object key"
                    size="sm"
                    className="font-mono text-[0.9em]"
                    value={newObjKey}
                    onChange={(e) => setNewObjKey(e.target.value)}
                    placeholder="config/settings.json"
                    required
                  />
                  <Input
                    label="Content-Type"
                    size="sm"
                    className="font-mono text-[0.9em]"
                    value={newObjType}
                    onChange={(e) => setNewObjType(e.target.value)}
                  />
                  <InputArea
                    label="Body"
                    rows={6}
                    className="font-mono text-[0.9em]"
                    value={newObjBody}
                    onChange={(e) => setNewObjBody(e.target.value)}
                    placeholder='{"hello": "r2"}'
                    required
                  />
                  <Button type="submit" variant="primary" disabled={!selectedBucket} icon={<PlusIcon size={14} />}>
                    Upload object
                  </Button>
                </form>
              </LayerCard.Primary>
            </LayerCard>
          </div>
        </div>
      )}

      {/* TAB 3: D1 SQL CONSOLE */}
      {tab === 'd1' && (
        <LayerCard>
          <LayerCard.Secondary className="flex flex-wrap items-center justify-between gap-3 px-5 py-3.5">
            <div className="flex flex-wrap items-center gap-3">
              <span className="h-lh flex items-center text-kumo-info">
                <TableIcon size={16} />
              </span>
              <Text as="h3" variant="heading">
                D1 SQL console
              </Text>
              <Select
                aria-label="Select D1 database"
                size="sm"
                className="w-60"
                value={selectedD1}
                onValueChange={(v) => v && setSelectedD1(v)}
                items={
                  d1Dbs.length > 0
                    ? Object.fromEntries(d1Dbs.map((db) => [db.uuid, `${db.name} (${db.uuid})`]))
                    : { '': 'No D1 databases' }
                }
              />
            </div>
            <div className="flex flex-wrap gap-1.5">
              {[
                { label: 'List tables', q: "SELECT type, name FROM sqlite_master WHERE type='table';" },
                { label: 'Select orders', q: 'SELECT id, customer, region, status, total_cents FROM orders ORDER BY id DESC LIMIT 10;' },
                { label: 'Insert sample row', q: "INSERT INTO orders (customer, region, status, total_cents) VALUES ('edge-client', 'us-east', 'paid', 9900);" },
              ].map((p) => (
                <Button key={p.label} type="button" size="xs" variant="outline" onClick={() => setSql(p.q)}>
                  {p.label}
                </Button>
              ))}
            </div>
          </LayerCard.Secondary>

          <LayerCard.Primary className="grid gap-4 px-5 py-4">
            <form onSubmit={handleRunSql} className="grid gap-3">
              <InputArea
                aria-label="SQL query"
                rows={4}
                className="font-mono text-[0.9em]"
                value={sql}
                onChange={(e) => setSql(e.target.value)}
                placeholder="SELECT * FROM orders LIMIT 20;"
              />
              <div className="flex flex-wrap items-center justify-between gap-2">
                <Text variant="secondary" size="xs">
                  Executes against{' '}
                  <span className="font-mono text-[0.9em]">
                    POST /api/v1/resources/d1/{selectedD1 || ':db'}/query
                  </span>
                </Text>
                <Button
                  type="submit"
                  variant="primary"
                  size="sm"
                  loading={runningSql}
                  disabled={!selectedD1}
                  icon={<PlayIcon size={14} />}
                >
                  Execute SQL
                </Button>
              </div>
            </form>

            {d1Result && (
              <div className="grid gap-3">
                <div className="flex flex-wrap items-center gap-2">
                  <Badge variant={d1Result.success ? 'success' : 'error'}>
                    {d1Result.success ? 'Query OK' : 'Error'}
                  </Badge>
                  {d1Result.meta?.duration_ms != null && (
                    <Badge variant="blue" className="font-mono text-xs">
                      {d1Result.meta.duration_ms} ms
                    </Badge>
                  )}
                  <Badge variant="secondary" className="font-mono text-xs">
                    {d1Result.results?.length ?? 0} rows
                  </Badge>
                  {d1Result.meta?.changes ? (
                    <Badge variant="warning" className="font-mono text-xs">
                      {d1Result.meta.changes} changes
                    </Badge>
                  ) : null}
                </div>

                {d1Result.error ? (
                  <Banner variant="error" size="sm" title="SQL error" description={d1Result.error} />
                ) : d1Columns.length > 0 ? (
                  <div className="overflow-x-auto rounded-lg border border-kumo-line">
                    <Table>
                      <Table.Header>
                        <Table.Row>
                          {d1Columns.map((col) => (
                            <Table.Head key={col} className="font-mono text-xs">
                              {col}
                            </Table.Head>
                          ))}
                        </Table.Row>
                      </Table.Header>
                      <Table.Body>
                        {d1Result.results.map((row, rIdx) => (
                          <Table.Row key={rIdx}>
                            {d1Columns.map((col) => (
                              <Table.Cell key={col} className="font-mono text-xs text-kumo-default">
                                {row[col] == null ? 'NULL' : String(row[col])}
                              </Table.Cell>
                            ))}
                          </Table.Row>
                        ))}
                      </Table.Body>
                    </Table>
                  </div>
                ) : (
                  <Text variant="secondary" size="sm">
                    Statement executed successfully (0 rows returned).
                  </Text>
                )}
              </div>
            )}
          </LayerCard.Primary>
        </LayerCard>
      )}

      {/* TAB 4: DURABLE OBJECTS */}
      {tab === 'do' && (
        <LayerCard>
          <LayerCard.Secondary className="flex items-center justify-between px-5 py-3.5">
            <div className="flex items-center gap-2">
              <span className="h-lh flex items-center text-kumo-brand">
                <CubeIcon size={16} />
              </span>
              <Text as="h3" variant="heading">
                Durable Object namespaces ({doList.length})
              </Text>
            </div>
          </LayerCard.Secondary>
          <LayerCard.Primary className="overflow-x-auto px-0 py-0">
            {doList.length === 0 ? (
              <div className="px-5 py-8">
                <Empty size="sm" title="No Durable Object namespaces" description="Attach a durable_object_namespace binding to any Worker." />
              </div>
            ) : (
              <Table>
                <Table.Header>
                  <Table.Row>
                    <Table.Head>Namespace</Table.Head>
                    <Table.Head>Class</Table.Head>
                    <Table.Head>Script</Table.Head>
                    <Table.Head>Storage backend</Table.Head>
                    <Table.Head>Active instances</Table.Head>
                  </Table.Row>
                </Table.Header>
                <Table.Body>
                  {doList.map((ns) => (
                    <Table.Row key={ns.id}>
                      <Table.Cell className="font-mono text-xs font-medium text-kumo-strong">
                        {ns.name}
                      </Table.Cell>
                      <Table.Cell className="font-mono text-xs text-kumo-default">{ns.class_name}</Table.Cell>
                      <Table.Cell className="font-mono text-xs text-kumo-subtle">{ns.script_name}</Table.Cell>
                      <Table.Cell>
                        <Badge variant="orange" className="font-mono text-xs">
                          {ns.backend || 'ets'}
                        </Badge>
                      </Table.Cell>
                      <Table.Cell>
                        <div className="flex flex-wrap items-center gap-1.5">
                          <Badge variant="blue" className="font-mono text-xs">
                            {ns.active_objects ?? 0} active
                          </Badge>
                          {(ns.object_ids ?? []).slice(0, 3).map((oid) => (
                            <Badge key={oid} variant="outline" className="font-mono text-[11px]">
                              {oid}
                            </Badge>
                          ))}
                        </div>
                      </Table.Cell>
                    </Table.Row>
                  ))}
                </Table.Body>
              </Table>
            )}
          </LayerCard.Primary>
        </LayerCard>
      )}

      {/* TAB 5: QUEUES */}
      {tab === 'queues' && (
        <div className="grid gap-6 xl:grid-cols-12">
          <div className="xl:col-span-7">
            <LayerCard>
              <LayerCard.Secondary className="flex items-center justify-between px-5 py-3.5">
                <div className="flex items-center gap-2">
                  <span className="h-lh flex items-center text-kumo-subtle">
                    <QueueIcon size={16} />
                  </span>
                  <Text as="h3" variant="heading">
                    Queues ({queues.length})
                  </Text>
                </div>
              </LayerCard.Secondary>
              <LayerCard.Primary className="overflow-x-auto px-0 py-0">
                {queues.length === 0 ? (
                  <div className="px-5 py-8">
                    <Empty size="sm" title="No queues configured" />
                  </div>
                ) : (
                  <Table>
                    <Table.Header>
                      <Table.Row>
                        <Table.Head>Queue</Table.Head>
                        <Table.Head>Pending depth</Table.Head>
                        <Table.Head>Delivered</Table.Head>
                        <Table.Head>DLQ</Table.Head>
                        <Table.Head>Consumers</Table.Head>
                      </Table.Row>
                    </Table.Header>
                    <Table.Body>
                      {queues.map((q) => (
                        <Table.Row
                          key={q.name}
                          className="cursor-pointer hover:bg-kumo-tint"
                          onClick={() => setQueueTarget(q.name)}
                        >
                          <Table.Cell className="font-mono text-xs font-medium text-kumo-strong">
                            {q.name}
                          </Table.Cell>
                          <Table.Cell>
                            <Badge variant={q.depth > 0 ? 'warning' : 'success'} className="font-mono text-xs">
                              {q.depth}
                            </Badge>
                          </Table.Cell>
                          <Table.Cell className="font-mono text-xs text-kumo-subtle">
                            {q.delivered ?? 0}
                          </Table.Cell>
                          <Table.Cell>
                            <Badge variant={(q.dead_letter ?? 0) > 0 ? 'error' : 'secondary'} className="font-mono text-xs">
                              {q.dead_letter ?? 0}
                            </Badge>
                          </Table.Cell>
                          <Table.Cell className="font-mono text-xs text-kumo-subtle">
                            {(q.consumers ?? []).join(', ') || '—'}
                          </Table.Cell>
                        </Table.Row>
                      ))}
                    </Table.Body>
                  </Table>
                )}
              </LayerCard.Primary>
            </LayerCard>
          </div>

          <div className="xl:col-span-5">
            <LayerCard>
              <LayerCard.Secondary className="px-5 py-3.5">
                <Text as="h3" variant="heading">
                  Send test queue message
                </Text>
              </LayerCard.Secondary>
              <LayerCard.Primary className="px-5 py-4">
                <form onSubmit={handleEnqueue} className="grid gap-3.5">
                  <Input
                    label="Target queue"
                    size="sm"
                    className="font-mono text-[0.9em]"
                    value={queueTarget}
                    onChange={(e) => setQueueTarget(e.target.value)}
                    placeholder="email-jobs"
                    required
                  />
                  <InputArea
                    label="Message payload (JSON)"
                    rows={5}
                    className="font-mono text-[0.9em]"
                    value={queueBody}
                    onChange={(e) => setQueueBody(e.target.value)}
                    required
                  />
                  <Button type="submit" variant="primary" icon={<PaperPlaneRightIcon size={14} />}>
                    Enqueue message
                  </Button>
                </form>
              </LayerCard.Primary>
            </LayerCard>
          </div>
        </div>
      )}

      {/* TAB 6: ANALYTICS ENGINE */}
      {tab === 'analytics' && (
        <LayerCard>
          <LayerCard.Secondary className="flex flex-wrap items-center justify-between gap-3 px-5 py-3.5">
            <div className="flex flex-wrap items-center gap-3">
              <span className="h-lh flex items-center text-kumo-success">
                <ChartBarIcon size={16} />
              </span>
              <Text as="h3" variant="heading">
                Analytics Engine datapoints ({datapoints.length})
              </Text>
              <Select
                aria-label="Select dataset"
                size="sm"
                className="w-48"
                value={selectedDataset}
                onValueChange={(v) => {
                  if (!v) return;
                  setSelectedDataset(v);
                  api.queryAnalytics(v).then(setDatapoints).catch(() => {});
                }}
                items={Object.fromEntries(datasets.map((ds) => [ds, ds]))}
              />
            </div>
          </LayerCard.Secondary>
          <LayerCard.Primary className="overflow-x-auto px-0 py-0">
            {datapoints.length === 0 ? (
              <div className="px-5 py-8">
                <Empty size="sm" title="No datapoints recorded" description="Invoke a Worker calling env.METRICS.writeDataPoint()." />
              </div>
            ) : (
              <Table>
                <Table.Header>
                  <Table.Row>
                    <Table.Head>Timestamp</Table.Head>
                    <Table.Head>Indexes</Table.Head>
                    <Table.Head>Blobs</Table.Head>
                    <Table.Head>Doubles</Table.Head>
                  </Table.Row>
                </Table.Header>
                <Table.Body>
                  {datapoints.map((dp, idx) => (
                    <Table.Row key={idx}>
                      <Table.Cell className="font-mono text-xs text-kumo-subtle">
                        {formatTimeHms(dp.timestamp_ms)}
                      </Table.Cell>
                      <Table.Cell className="font-mono text-xs font-medium text-kumo-strong">
                        {(dp.indexes ?? []).join(', ') || '—'}
                      </Table.Cell>
                      <Table.Cell className="font-mono text-xs text-kumo-default">
                        {(dp.blobs ?? []).join(' · ') || '—'}
                      </Table.Cell>
                      <Table.Cell className="font-mono text-xs text-kumo-info">
                        {(dp.doubles ?? []).join(', ') || '—'}
                      </Table.Cell>
                    </Table.Row>
                  ))}
                </Table.Body>
              </Table>
            )}
          </LayerCard.Primary>
        </LayerCard>
      )}

      {/* Always-mounted Attach R2 Backing Bucket Dialog */}
      <Dialog.Root
        open={backingModalOpen}
        onOpenChange={(next) => !savingBacking && setBackingModalOpen(next)}
      >
        <Dialog size="lg" className="px-6 py-5">
          <form onSubmit={handleSaveBacking} className="grid gap-4">
            <div className="flex items-start justify-between gap-3">
              <div className="grid gap-1">
                <Dialog.Title className="text-lg font-semibold text-kumo-strong">
                  Attach backing bucket to {selectedBucket}
                </Dialog.Title>
                <Dialog.Description className="text-sm text-kumo-subtle">
                  Bind this R2 bucket to an S3/MinIO bucket (SigV4), Kubernetes PVC filesystem path, or dev memory.
                </Dialog.Description>
              </div>
              <Dialog.Close
                aria-label="Close"
                render={(props) => (
                  <Button {...props} variant="ghost" size="sm" shape="square" aria-label="Close" icon={<XIcon size={16} />} />
                )}
              />
            </div>

            <Select
              label="Backing provider"
              value={backingProvider}
              onValueChange={(v) => setBackingProvider((v ?? 's3') as 's3' | 'filesystem' | 'memory')}
              items={{
                s3: 'S3 / MinIO / GCS (AWS SigV4)',
                filesystem: 'Kubernetes PVC / local filesystem',
                memory: 'In-memory ETS (dev only)',
              }}
            />

            {backingProvider === 's3' && (
              <div className="grid gap-3">
                <div className="grid gap-3 sm:grid-cols-2">
                  <Input
                    label="S3 endpoint URL"
                    size="sm"
                    className="font-mono text-[0.9em]"
                    value={backingEndpoint}
                    onChange={(e) => setBackingEndpoint(e.target.value)}
                    required
                  />
                  <Input
                    label="Region"
                    size="sm"
                    className="font-mono text-[0.9em]"
                    value={backingRegion}
                    onChange={(e) => setBackingRegion(e.target.value)}
                  />
                </div>
                <div className="grid gap-3 sm:grid-cols-2">
                  <Input
                    label="Backing bucket name"
                    size="sm"
                    className="font-mono text-[0.9em]"
                    value={backingBucketName}
                    onChange={(e) => setBackingBucketName(e.target.value)}
                    required
                  />
                  <Input
                    label="Key prefix (optional)"
                    size="sm"
                    className="font-mono text-[0.9em]"
                    value={backingPrefix}
                    onChange={(e) => setBackingPrefix(e.target.value)}
                  />
                </div>
                <div className="grid gap-3 sm:grid-cols-2">
                  <Input
                    label="Access Key ID (optional)"
                    size="sm"
                    className="font-mono text-[0.9em]"
                    value={backingAccessKey}
                    onChange={(e) => setBackingAccessKey(e.target.value)}
                  />
                  <Input
                    label="Secret Access Key (optional)"
                    type="password"
                    size="sm"
                    className="font-mono text-[0.9em]"
                    value={backingSecretKey}
                    onChange={(e) => setBackingSecretKey(e.target.value)}
                  />
                </div>
              </div>
            )}

            {backingProvider === 'filesystem' && (
              <Input
                label="Mounted filesystem path"
                size="sm"
                className="font-mono text-[0.9em]"
                value={backingPath}
                onChange={(e) => setBackingPath(e.target.value)}
                placeholder="/data/r2/user-uploads"
                required
              />
            )}

            <div className="flex justify-end gap-2 border-t border-kumo-line pt-4">
              <Button
                type="button"
                variant="secondary"
                disabled={savingBacking}
                onClick={() => setBackingModalOpen(false)}
              >
                Cancel
              </Button>
              <Button type="submit" variant="primary" loading={savingBacking} icon={<LinkSimpleIcon size={14} />}>
                Save backing config
              </Button>
            </div>
          </form>
        </Dialog>
      </Dialog.Root>
    </div>
  );
}
