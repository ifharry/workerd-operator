import { useMemo, useState } from 'react';
import {
  Badge,
  Banner,
  Button,
  Dialog,
  Empty,
  InlineCopyText,
  Input,
  LayerCard,
  Meter,
  Surface,
  Table,
  Text,
} from '@cloudflare/kumo';
import {
  ArrowRightIcon,
  ArrowsClockwiseIcon,
  BroadcastIcon,
  CheckCircleIcon,
  CrownIcon,
  GlobeHemisphereWestIcon,
  HardDrivesIcon,
  LightningIcon,
  PlusIcon,
  PulseIcon,
  SwapIcon,
  WarningCircleIcon,
  XIcon,
} from '@phosphor-icons/react';
import { api } from '../api/client';
import type {
  ClusterPopInfo,
  ClustersResponse,
  PopStatusResponse,
  RegionLagEntry,
} from '../api/types';

interface ClustersPageProps {
  clustersData: ClustersResponse | null;
  popStatus: PopStatusResponse | null;
  loading: boolean;
  onSelectCluster: (popId: string) => void;
  onRefresh: () => Promise<void>;
  onNotify: (type: 'success' | 'error' | 'info', title: string, detail?: string) => void;
}

function lagBadgeVariant(ms: number, status?: string): 'success' | 'warning' | 'error' {
  if (status && status !== 'healthy') return 'error';
  if (ms <= 50) return 'success';
  if (ms <= 120) return 'warning';
  return 'error';
}

function formatRoleLabel(role: string): string {
  return role === 'primary_ingress' ? 'Primary Ingress' : 'Edge POP';
}

function formatBackendValue(v: unknown): string {
  if (typeof v === 'string') return v;
  if (v && typeof v === 'object') {
    const o = v as Record<string, unknown>;
    if (typeof o.backend === 'string') return o.backend;
    if (typeof o.provider === 'string') return o.provider;
    if (typeof o.type === 'string') return o.type;
  }
  return v == null ? '—' : String(v);
}

function formatCoastLabel(coast?: string): string {
  if (!coast) return '';
  if (coast === 'east') return 'East Coast';
  if (coast === 'west') return 'West Coast';
  return coast.toUpperCase();
}

export function ClustersPage({
  clustersData,
  popStatus,
  loading,
  onSelectCluster,
  onRefresh,
  onNotify,
}: ClustersPageProps) {
  const [syncing, setSyncing] = useState(false);
  const [failingOver, setFailingOver] = useState(false);
  const [addPeerOpen, setAddPeerOpen] = useState(false);
  const [peerId, setPeerId] = useState('pop-ap-south');
  const [peerRegion, setPeerRegion] = useState('ap-south-1');
  const [peerEndpoint, setPeerEndpoint] = useState('http://rpc-ap-south:8081');
  const [peerPriority, setPeerPriority] = useState('70');
  const [addingPeer, setAddingPeer] = useState(false);

  const clusters = clustersData?.clusters ?? [];
  const lagMatrix = clustersData?.lag_matrix ?? [];
  const anycast = clustersData?.anycast;
  const singleDomain = anycast?.single_domain || clustersData?.single_domain || 'edge.workerd.local';
  const vips = anycast?.vips?.length ? anycast.vips : ['198.51.100.10', '203.0.113.10'];
  const primaryIngressPop =
    anycast?.primary_ingress_pop ||
    clustersData?.primary_ingress_pop ||
    clusters.find((c) => c.role === 'primary_ingress')?.pop_id ||
    popStatus?.global_leader_pop ||
    'pop-us-east';

  const requestsByPop = anycast?.requests_by_pop ?? {};
  const totalRequests = useMemo(
    () => Object.values(requestsByPop).reduce((acc, v) => acc + (Number(v) || 0), 0),
    [requestsByPop]
  );

  const avgRtt = useMemo(() => {
    if (lagMatrix.length === 0) return 0;
    const sum = lagMatrix.reduce((acc, r) => acc + (r.rtt_ms || 0), 0);
    return Math.round(sum / lagMatrix.length);
  }, [lagMatrix]);

  const maxKvLag = useMemo(() => {
    if (lagMatrix.length === 0) return 0;
    return Math.max(...lagMatrix.map((r) => r.kv_lag_ms || 0));
  }, [lagMatrix]);

  const allParity = useMemo(
    () => lagMatrix.length === 0 || lagMatrix.every((r) => r.version_parity),
    [lagMatrix]
  );

  const handleSyncNow = async () => {
    setSyncing(true);
    try {
      const res = await api.triggerPopSync();
      onNotify(
        'success',
        'Multi-region CRDT sync completed',
        `Synced ${res.synced_peers ?? Math.max(0, clusters.length - 1)} peer POPs (${res.entries_applied ?? 0} KV entries).`
      );
      await onRefresh();
    } catch (err) {
      onNotify('error', 'Sync failed', err instanceof Error ? err.message : String(err));
    } finally {
      setSyncing(false);
    }
  };

  const handleTriggerFailover = async () => {
    setFailingOver(true);
    try {
      const next = await api.triggerPopFailover();
      onNotify(
        'info',
        `Global leader failover -> ${next.global_leader_pop}`,
        `Elected in Term #${next.global_term}.`
      );
      await onRefresh();
    } catch (err) {
      onNotify('error', 'Failover failed', err instanceof Error ? err.message : String(err));
    } finally {
      setFailingOver(false);
    }
  };

  const handleAddPeer = async (e: React.FormEvent) => {
    e.preventDefault();
    if (!peerId.trim() || !peerEndpoint.trim()) return;
    setAddingPeer(true);
    try {
      await api.addPopPeer({
        id: peerId.trim(),
        region: peerRegion.trim() || 'us-east-1',
        endpoint: peerEndpoint.trim(),
        priority: Number(peerPriority) || 80,
      });
      onNotify('success', `Peer POP "${peerId.trim()}" joined federation`);
      setAddPeerOpen(false);
      await onRefresh();
    } catch (err) {
      onNotify('error', 'Failed to add peer POP', err instanceof Error ? err.message : String(err));
    } finally {
      setAddingPeer(false);
    }
  };

  return (
    <div className="grid gap-6">
      {/* Anycast & Single-Domain Ingress Banner + KPI Strip */}
      <LayerCard>
        <LayerCard.Secondary className="flex flex-wrap items-center justify-between gap-4 px-5 py-3.5">
          <div className="grid max-w-xl gap-0.5">
            <div className="flex flex-wrap items-center gap-2">
              <span className="h-lh flex items-center text-kumo-brand">
                <BroadcastIcon size={18} weight="fill" />
              </span>
              <Text as="h2" variant="heading">
                Global Anycast &amp; single-domain ingress
              </Text>
              <Badge variant={anycast?.enabled !== false ? 'success' : 'secondary'}>
                {anycast?.enabled !== false ? 'Anycast active' : 'Standalone'}
              </Badge>
            </div>
            <Text variant="secondary" size="sm">
              Single global hostname with East Coast primary ingress and geo-nearest edge routing.
            </Text>
          </div>
          <div className="flex flex-wrap items-center gap-2">
            <Button
              size="sm"
              variant="secondary"
              icon={<PlusIcon size={14} />}
              onClick={() => setAddPeerOpen(true)}
            >
              Add peer POP
            </Button>
            <Button
              size="sm"
              variant="secondary"
              loading={syncing}
              icon={<ArrowsClockwiseIcon size={14} />}
              onClick={() => void handleSyncNow()}
            >
              Sync CRDT now
            </Button>
            <Button
              size="sm"
              variant="primary"
              loading={failingOver}
              icon={<SwapIcon size={14} />}
              onClick={() => void handleTriggerFailover()}
            >
              Trigger failover
            </Button>
          </div>
        </LayerCard.Secondary>

        <LayerCard.Primary className="grid gap-5 px-5 py-4">
          <div className="grid gap-4 sm:grid-cols-2 lg:grid-cols-4">
            <div className="grid gap-1.5 rounded-lg border border-kumo-line bg-kumo-elevated px-4 py-3">
              <Text variant="secondary" size="xs">
                Single global domain
              </Text>
              <div className="flex items-center gap-1.5">
                <InlineCopyText value={singleDomain} className="font-mono text-[0.9em] font-medium text-kumo-strong">
                  {singleDomain}
                </InlineCopyText>
              </div>
              <Text variant="mono-secondary">
                *.{singleDomain}
              </Text>
            </div>

            <div className="grid gap-1.5 rounded-lg border border-kumo-line bg-kumo-elevated px-4 py-3">
              <Text variant="secondary" size="xs">
                Anycast BGP VIPs
              </Text>
              <div className="flex flex-wrap gap-1.5">
                {vips.map((vip) => (
                  <Badge key={vip} variant="blue" className="font-mono text-[0.9em]">
                    {vip}
                  </Badge>
                ))}
              </div>
              <Text variant="secondary" size="xs">
                {anycast?.routing_policy || 'Geo-nearest + automatic failover'}
              </Text>
            </div>

            <div className="grid gap-1.5 rounded-lg border border-kumo-line bg-kumo-elevated px-4 py-3">
              <Text variant="secondary" size="xs">
                Primary ingress POP
              </Text>
              <div className="flex flex-wrap items-center gap-1.5">
                <Badge variant="orange" className="font-mono text-[0.9em]">
                  {primaryIngressPop}
                </Badge>
                <Badge variant="secondary">East Coast Main</Badge>
              </div>
              <Text variant="secondary" size="xs">
                {anycast?.healthy_pops ?? clusters.filter((c) => c.status === 'healthy').length}/
                {anycast?.total_pops ?? clusters.length} POPs healthy
              </Text>
            </div>

            <div className="grid gap-1.5 rounded-lg border border-kumo-line bg-kumo-elevated px-4 py-3">
              <Text variant="secondary" size="xs">
                Inter-region health
              </Text>
              <div className="flex flex-wrap items-center gap-2">
                <Text as="span" variant="heading" size="lg">
                  {avgRtt} ms
                </Text>
                <Badge variant={lagBadgeVariant(maxKvLag)}>max KV lag {maxKvLag} ms</Badge>
              </div>
              <Text variant="secondary" size="xs">
                {allParity ? '100% Worker version parity' : 'Version sync in progress'}
              </Text>
            </div>
          </div>

          {/* Per-POP Traffic Distribution */}
          {totalRequests > 0 && (
            <div className="grid gap-3 rounded-lg border border-kumo-line bg-kumo-elevated px-4 py-3.5">
              <div className="flex flex-wrap items-center justify-between gap-2">
                <Text as="h3" size="sm" bold>
                  Anycast traffic distribution by POP
                </Text>
                <Text variant="mono-secondary">
                  {totalRequests.toLocaleString()} total edge requests
                </Text>
              </div>
              <div className="grid gap-3 sm:grid-cols-3">
                {clusters.map((c) => {
                  const count = requestsByPop[c.pop_id] ?? 0;
                  const pct = totalRequests > 0 ? Math.round((count / totalRequests) * 100) : 0;
                  return (
                    <Meter
                      key={c.pop_id}
                      label={`${c.pop_id} (${c.region})`}
                      value={pct}
                      customValue={`${count.toLocaleString()} (${pct}%)`}
                    />
                  );
                })}
              </div>
            </div>
          )}
        </LayerCard.Primary>
      </LayerCard>

      {/* Cluster / POP Cards (East Coast, West Coast, & Peers) */}
      <div className="grid gap-3">
        <div className="flex flex-wrap items-center justify-between gap-2">
          <div className="grid gap-0.5">
            <Text as="h2" variant="heading">
              Regional POP clusters ({clusters.length})
            </Text>
            <Text variant="secondary" size="sm">
              Click any regional POP to inspect Erlang/OTP nodes, leader leases, storage backends, and per-peer lag.
            </Text>
          </div>
          {popStatus && (
            <Badge variant="info" className="font-mono text-[0.9em]">
              Global leader: {popStatus.global_leader_pop} · Term #{popStatus.global_term}
            </Badge>
          )}
        </div>

        {loading && clusters.length === 0 ? (
          <Surface className="rounded-xl px-5 py-8 text-center ring ring-kumo-line">
            <Text variant="secondary">Loading multi-region clusters...</Text>
          </Surface>
        ) : clusters.length === 0 ? (
          <Surface className="rounded-xl px-5 py-8 ring ring-kumo-line">
            <Empty
              icon={<GlobeHemisphereWestIcon size={40} className="text-kumo-inactive" />}
              title="No cluster POPs detected"
              description="Connect to a live workerd-api instance or enable Demo Mode to explore the East and West Coast multi-POP cluster."
            />
          </Surface>
        ) : (
          <div className="grid gap-4 lg:grid-cols-3">
            {clusters.map((pop: ClusterPopInfo) => {
              const healthy = pop.status === 'healthy';
              const isPrimary = pop.role === 'primary_ingress';
              const storageEntries = Object.entries(pop.storage_backends ?? {});
              const coast = formatCoastLabel(pop.coast);

              return (
                <button
                  key={pop.pop_id}
                  type="button"
                  onClick={() => onSelectCluster(pop.pop_id)}
                  className="group flex flex-col justify-between gap-4 rounded-xl bg-kumo-base px-5 py-4 text-left ring ring-kumo-line hover:bg-kumo-elevated focus-visible:outline-2 focus-visible:outline-kumo-focus cursor-pointer"
                >
                  <div className="grid gap-3">
                    {/* Top row */}
                    <div className="flex items-start justify-between gap-2">
                      <div className="grid gap-1">
                        <div className="flex flex-wrap items-center gap-2">
                          <span
                            className={`h-2.5 w-2.5 rounded-full ${
                              healthy ? 'bg-kumo-success status-pulse' : 'bg-kumo-danger'
                            }`}
                          />
                          <Text as="span" variant="heading">
                            {pop.name || pop.pop_id}
                          </Text>
                        </div>
                        <div className="flex flex-wrap items-center gap-1.5 font-mono text-xs text-kumo-subtle">
                          <span>{pop.pop_id}</span>
                          <span>·</span>
                          <span>{pop.region}</span>
                          {coast && (
                            <>
                              <span>·</span>
                              <span>{coast}</span>
                            </>
                          )}
                        </div>
                      </div>
                      <span className="h-lh flex items-center text-kumo-subtle group-hover:text-kumo-strong">
                        <ArrowRightIcon size={16} />
                      </span>
                    </div>

                    {/* Role & Leader Election Badges */}
                    <div className="flex flex-wrap items-center gap-1.5">
                      <Badge variant={isPrimary ? 'orange' : 'blue'}>
                        {formatRoleLabel(pop.role)}
                      </Badge>
                      <Badge variant={pop.is_global_leader ? 'warning' : 'secondary'}>
                        <span className="inline-flex items-center gap-1">
                          {pop.is_global_leader && <CrownIcon size={12} weight="fill" />}
                          {pop.is_global_leader ? 'Global Leader' : 'Follower'} · T{pop.global_term}
                        </span>
                      </Badge>
                      <Badge variant={pop.workerd_healthy ? 'success' : 'error'}>
                        workerd {pop.workerd_healthy ? 'ready' : 'degraded'}
                      </Badge>
                    </div>

                    {/* Key Metrics Grid */}
                    <div className="grid grid-cols-2 gap-2.5 rounded-lg bg-kumo-elevated px-3.5 py-3 ring ring-kumo-hairline">
                      <div className="grid gap-0.5">
                        <Text variant="secondary" size="xs">
                          Lag behind leader
                        </Text>
                        <div className="flex items-center gap-1.5">
                          <span className="font-mono text-sm font-semibold text-kumo-strong">
                            {pop.is_global_leader ? '0 ms' : `${pop.lag_behind_leader_ms} ms`}
                          </span>
                          <Badge
                            variant={
                              pop.is_global_leader
                                ? 'success'
                                : lagBadgeVariant(pop.lag_behind_leader_ms, pop.status)
                            }
                          >
                            {pop.is_global_leader ? 'Leader' : pop.lag_behind_leader_ms <= 50 ? 'Low' : 'WAN'}
                          </Badge>
                        </div>
                      </div>

                      <div className="grid gap-0.5">
                        <Text variant="secondary" size="xs">
                          Erlang OTP nodes
                        </Text>
                        <span className="font-mono text-sm font-semibold text-kumo-strong">
                          {Math.max(1, pop.erlang_nodes?.length ?? 1)} node
                          {(pop.erlang_nodes?.length ?? 1) === 1 ? '' : 's'}
                        </span>
                      </div>

                      <div className="grid gap-0.5">
                        <Text variant="secondary" size="xs">
                          Active Workers
                        </Text>
                        <span className="font-mono text-sm font-semibold text-kumo-strong">
                          {pop.active_workers} ({pop.replicated_versions} synced)
                        </span>
                      </div>

                      <div className="grid gap-0.5">
                        <Text variant="secondary" size="xs">
                          CRDT KV keys
                        </Text>
                        <span className="font-mono text-sm font-semibold text-kumo-strong">
                          {pop.kv_keys}
                        </span>
                      </div>
                    </div>
                  </div>

                  {/* Storage Backends Pills */}
                  {storageEntries.length > 0 && (
                    <div className="flex flex-wrap items-center gap-1.5 border-t border-kumo-hairline pt-3">
                      <span className="h-lh flex items-center text-kumo-subtle">
                        <HardDrivesIcon size={13} />
                      </span>
                      {storageEntries.map(([k, v]) => (
                        <Badge key={k} variant="outline" className="font-mono text-[11px]">
                          {k.toUpperCase()}: {formatBackendValue(v)}
                        </Badge>
                      ))}
                    </div>
                  )}
                </button>
              );
            })}
          </div>
        )}
      </div>

      {/* Inter-Region Lag Matrix Table */}
      <LayerCard>
        <LayerCard.Secondary className="flex flex-wrap items-center justify-between gap-3 px-5 py-3.5">
          <div className="grid max-w-2xl gap-0.5">
            <div className="flex items-center gap-2">
              <span className="h-lh flex items-center text-kumo-info">
                <PulseIcon size={18} />
              </span>
              <Text as="h2" variant="heading">
                Inter-region replication &amp; network lag matrix
              </Text>
            </div>
            <Text variant="secondary" size="sm">
              Directional Erlang/OTP federation probes: HTTP RTT, KV CRDT lag, Worker version sync lag, and HLC drift.
            </Text>
          </div>
          <div className="flex flex-wrap items-center gap-2">
            <Badge variant="success">&le; 50 ms low</Badge>
            <Badge variant="warning">51–120 ms WAN</Badge>
            <Badge variant="error">&gt; 120 ms / degraded</Badge>
          </div>
        </LayerCard.Secondary>

        <LayerCard.Primary className="overflow-x-auto px-0 py-0">
          {lagMatrix.length === 0 ? (
            <div className="px-5 py-8">
              <Empty
                size="sm"
                icon={<LightningIcon size={32} className="text-kumo-inactive" />}
                title="No inter-region peer probes yet"
                description="Add a peer POP or launch the East + West Coast multi-POP stack to see live inter-region RTT and CRDT lag."
              />
            </div>
          ) : (
            <Table>
              <Table.Header>
                <Table.Row>
                  <Table.Head>From POP / region</Table.Head>
                  <Table.Head>To POP / region</Table.Head>
                  <Table.Head>Network RTT</Table.Head>
                  <Table.Head>KV CRDT lag</Table.Head>
                  <Table.Head>Worker version lag</Table.Head>
                  <Table.Head>HLC clock drift</Table.Head>
                  <Table.Head>Version parity</Table.Head>
                  <Table.Head>Status</Table.Head>
                </Table.Row>
              </Table.Header>
              <Table.Body>
                {lagMatrix.map((row: RegionLagEntry) => (
                  <Table.Row
                    key={`${row.from_pop}->${row.to_pop}`}
                    className="cursor-pointer hover:bg-kumo-tint"
                    onClick={() => onSelectCluster(row.from_pop)}
                  >
                    <Table.Cell>
                      <div className="font-mono text-sm font-medium text-kumo-strong">{row.from_pop}</div>
                      <div className="font-mono text-xs text-kumo-subtle">{row.from_region}</div>
                    </Table.Cell>
                    <Table.Cell>
                      <div className="flex items-center gap-1.5">
                        <ArrowRightIcon size={13} className="text-kumo-subtle" />
                        <div>
                          <div className="font-mono text-sm font-medium text-kumo-strong">{row.to_pop}</div>
                          <div className="font-mono text-xs text-kumo-subtle">{row.to_region}</div>
                        </div>
                      </div>
                    </Table.Cell>
                    <Table.Cell>
                      <Badge variant={lagBadgeVariant(row.rtt_ms, row.status)} className="font-mono text-[0.9em]">
                        {row.rtt_ms} ms
                      </Badge>
                    </Table.Cell>
                    <Table.Cell>
                      <Badge variant={lagBadgeVariant(row.kv_lag_ms, row.status)} className="font-mono text-[0.9em]">
                        {row.kv_lag_ms} ms
                      </Badge>
                    </Table.Cell>
                    <Table.Cell>
                      <Badge
                        variant={lagBadgeVariant(row.version_lag_ms, row.status)}
                        className="font-mono text-[0.9em]"
                      >
                        {row.version_lag_ms} ms
                      </Badge>
                    </Table.Cell>
                    <Table.Cell className="font-mono text-xs text-kumo-subtle">
                      {row.hlc_drift_ms >= 0 ? `+${row.hlc_drift_ms}` : row.hlc_drift_ms} ms
                    </Table.Cell>
                    <Table.Cell>
                      {row.version_parity ? (
                        <Badge variant="success">
                          <span className="inline-flex items-center gap-1">
                            <CheckCircleIcon size={12} weight="fill" /> In sync
                          </span>
                        </Badge>
                      ) : (
                        <Badge variant="warning">
                          <span className="inline-flex items-center gap-1">
                            <WarningCircleIcon size={12} weight="fill" /> {row.missing_versions ?? 1} behind
                          </span>
                        </Badge>
                      )}
                    </Table.Cell>
                    <Table.Cell>
                      <Badge variant={row.status === 'healthy' ? 'success' : 'error'}>
                        {row.status}
                      </Badge>
                    </Table.Cell>
                  </Table.Row>
                ))}
              </Table.Body>
            </Table>
          )}
        </LayerCard.Primary>
      </LayerCard>

      {/* Helpful Anycast Info Banner */}
      <Banner
        variant="default"
        icon={<GlobeHemisphereWestIcon size={18} />}
        title="Test East vs West Coast routing live"
        description={
          <span>
            Open any Worker&apos;s Invoke Playground and pick{' '}
            <span className="font-mono text-[0.9em]">X-Client-Region: us-east</span> or{' '}
            <span className="font-mono text-[0.9em]">us-west</span> to inspect Anycast VIP and serving POP headers.
          </span>
        }
      />

      {/* Always-mounted Add Peer POP Dialog (kumo-design dialog-rendering rule) */}
      <Dialog.Root open={addPeerOpen} onOpenChange={(next) => !addingPeer && setAddPeerOpen(next)}>
        <Dialog size="lg" className="px-6 py-5">
          <form onSubmit={handleAddPeer} className="grid gap-5">
            <div className="flex items-start justify-between gap-4">
              <div className="grid gap-1">
                <Dialog.Title className="text-lg font-semibold text-kumo-strong">
                  Add federation peer POP
                </Dialog.Title>
                <Dialog.Description className="text-sm text-kumo-subtle">
                  Join another regional Erlang/OTP RPC cluster into the multi-POP CRDT mesh.
                </Dialog.Description>
              </div>
              <Dialog.Close
                aria-label="Close"
                render={(props) => (
                  <Button {...props} variant="ghost" size="sm" shape="square" aria-label="Close" icon={<XIcon size={16} />} />
                )}
              />
            </div>

            <div className="grid gap-4 sm:grid-cols-2">
              <Input
                label="POP ID"
                value={peerId}
                onChange={(e) => setPeerId(e.target.value)}
                placeholder="pop-ap-south"
                className="font-mono text-[0.9em]"
                required
              />
              <Input
                label="Region"
                value={peerRegion}
                onChange={(e) => setPeerRegion(e.target.value)}
                placeholder="ap-south-1"
                className="font-mono text-[0.9em]"
                required
              />
            </div>

            <div className="grid gap-4 sm:grid-cols-3">
              <div className="sm:col-span-2">
                <Input
                  label="Peer RPC HTTP endpoint"
                  value={peerEndpoint}
                  onChange={(e) => setPeerEndpoint(e.target.value)}
                  placeholder="http://rpc-west:8081"
                  className="font-mono text-[0.9em]"
                  required
                />
              </div>
              <Input
                label="Election priority"
                type="number"
                value={peerPriority}
                onChange={(e) => setPeerPriority(e.target.value)}
                className="font-mono text-[0.9em]"
              />
            </div>

            <div className="flex justify-end gap-2 border-t border-kumo-line pt-4">
              <Button type="button" variant="secondary" disabled={addingPeer} onClick={() => setAddPeerOpen(false)}>
                Cancel
              </Button>
              <Button type="submit" variant="primary" loading={addingPeer} icon={<PlusIcon size={14} />}>
                Join federation
              </Button>
            </div>
          </form>
        </Dialog>
      </Dialog.Root>
    </div>
  );
}
