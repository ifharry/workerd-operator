import { useCallback, useEffect, useState } from 'react';
import {
  Badge,
  Button,
  Empty,
  InlineCopyText,
  LayerCard,
  Surface,
  Table,
  Text,
} from '@cloudflare/kumo';
import {
  ArrowLeftIcon,
  ArrowRightIcon,
  ArrowsClockwiseIcon,
  CheckCircleIcon,
  CpuIcon,
  CrownIcon,
  HardDrivesIcon,
  SwapIcon,
  WarningCircleIcon,
} from '@phosphor-icons/react';
import { api, isDemoMode } from '../api/client';
import { mockApi } from '../api/mock';
import type {
  ClusterDetailResponse,
  ReplicatedWorkerVersion,
} from '../api/types';
import { formatRelativeTime, shortVersion } from '../utils/format';

interface ClusterDetailPageProps {
  popId: string;
  replicatedVersions: ReplicatedWorkerVersion[];
  onBack: () => void;
  onSelectCluster: (popId: string) => void;
  onSelectWorker: (name: string) => void;
  onRefresh: () => Promise<void>;
  onNotify: (type: 'success' | 'error' | 'info', title: string, detail?: string) => void;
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

function lagVariant(ms: number, status?: string): 'success' | 'warning' | 'error' {
  if (status && status !== 'healthy') return 'error';
  if (ms <= 50) return 'success';
  if (ms <= 120) return 'warning';
  return 'error';
}

export function ClusterDetailPage({
  popId,
  replicatedVersions,
  onBack,
  onSelectCluster,
  onSelectWorker,
  onRefresh,
  onNotify,
}: ClusterDetailPageProps) {
  const initialDemo = isDemoMode() ? mockApi.getClusterDetailSync(popId) : null;
  const [detail, setDetail] = useState<ClusterDetailResponse | null>(initialDemo);
  const [loading, setLoading] = useState(!initialDemo);
  const [error, setError] = useState<string | null>(null);
  const [syncing, setSyncing] = useState(false);
  const [failingOver, setFailingOver] = useState(false);

  const loadDetail = useCallback(async () => {
    setLoading(true);
    setError(null);
    try {
      const res = await api.getClusterDetail(popId);
      setDetail(res);
    } catch (err) {
      setError(err instanceof Error ? err.message : `Unable to load cluster "${popId}"`);
    } finally {
      setLoading(false);
    }
  }, [popId]);

  useEffect(() => {
    void loadDetail();
  }, [loadDetail]);

  const handleSync = async () => {
    setSyncing(true);
    try {
      const res = await api.triggerPopSync();
      onNotify(
        'success',
        `Triggered sync on ${popId}`,
        `Synced ${res.synced_peers ?? 0} peer POPs (${res.entries_applied ?? 0} KV entries).`
      );
      await onRefresh();
      await loadDetail();
    } catch (err) {
      onNotify('error', 'Sync failed', err instanceof Error ? err.message : String(err));
    } finally {
      setSyncing(false);
    }
  };

  const handleFailover = async () => {
    setFailingOver(true);
    try {
      const next = await api.triggerPopFailover();
      onNotify(
        'info',
        `Leader failover -> ${next.global_leader_pop}`,
        `Term #${next.global_term} active.`
      );
      await onRefresh();
      await loadDetail();
    } catch (err) {
      onNotify('error', 'Failover failed', err instanceof Error ? err.message : String(err));
    } finally {
      setFailingOver(false);
    }
  };

  if (loading && !detail) {
    return (
      <Surface className="rounded-xl px-5 py-10 text-center ring ring-kumo-line">
        <Text variant="secondary">Loading cluster {popId}...</Text>
      </Surface>
    );
  }

  if (error || !detail) {
    return (
      <Surface className="rounded-xl px-5 py-8 ring ring-kumo-line">
        <Empty
          icon={<WarningCircleIcon size={36} className="text-kumo-danger" />}
          title={error || `Cluster "${popId}" not found`}
          contents={
            <Button variant="secondary" icon={<ArrowLeftIcon size={14} />} onClick={onBack}>
              Back to clusters
            </Button>
          }
        />
      </Surface>
    );
  }

  const c = detail.cluster;
  const versions = detail.versions?.length ? detail.versions : replicatedVersions;
  const leaseRemainingSec = c.lease_expires_at_ms
    ? Math.max(0, Math.round((c.lease_expires_at_ms - Date.now()) / 1000))
    : null;
  const storageEntries = Object.entries(c.storage_backends ?? {});

  return (
    <div className="grid gap-6">
      {/* Header Card */}
      <LayerCard>
        <LayerCard.Secondary className="flex flex-wrap items-center justify-between gap-4 px-5 py-4">
          <div className="flex flex-wrap items-center gap-3">
            <Button size="sm" variant="secondary" icon={<ArrowLeftIcon size={14} />} onClick={onBack}>
              Clusters
            </Button>
            <div className="grid gap-1">
              <div className="flex flex-wrap items-center gap-2">
                <Text as="h2" variant="heading" size="lg">
                  {c.name || c.pop_id}
                </Text>
                <Badge variant={c.role === 'primary_ingress' ? 'orange' : 'blue'}>
                  {c.role === 'primary_ingress' ? 'Primary Ingress' : 'Edge POP'}
                </Badge>
                <Badge variant={c.is_global_leader ? 'warning' : 'secondary'}>
                  <span className="inline-flex items-center gap-1">
                    {c.is_global_leader && <CrownIcon size={12} weight="fill" />}
                    {c.is_global_leader ? 'Global Leader' : 'Follower'} · Term #{c.global_term}
                  </span>
                </Badge>
                <Badge variant={c.status === 'healthy' ? 'success' : 'error'}>{c.status}</Badge>
              </div>
              <div className="flex flex-wrap items-center gap-3 font-mono text-xs text-kumo-subtle">
                <span>pop_id: {c.pop_id}</span>
                <span>region: {c.region}</span>
                {c.public_url && <span>url: {c.public_url}</span>}
              </div>
            </div>
          </div>

          <div className="flex flex-wrap items-center gap-2">
            <Button
              size="sm"
              variant="secondary"
              loading={syncing}
              icon={<ArrowsClockwiseIcon size={14} />}
              onClick={() => void handleSync()}
            >
              Sync now
            </Button>
            <Button
              size="sm"
              variant="primary"
              loading={failingOver}
              icon={<SwapIcon size={14} />}
              onClick={() => void handleFailover()}
            >
              Trigger failover
            </Button>
          </div>
        </LayerCard.Secondary>

        <LayerCard.Primary className="grid gap-4 px-5 py-4 sm:grid-cols-2 lg:grid-cols-4">
          <div className="grid gap-1 rounded-lg border border-kumo-line bg-kumo-elevated px-4 py-3">
            <Text variant="secondary" size="xs">
              Global leader election
            </Text>
            <span className="font-mono text-sm font-semibold text-kumo-strong">
              {c.global_leader_pop || c.pop_id}
            </span>
            <Text variant="secondary" size="xs">
              Term #{c.global_term}
              {leaseRemainingSec !== null ? ` · lease ${leaseRemainingSec}s` : ''}
            </Text>
          </div>

          <div className="grid gap-1 rounded-lg border border-kumo-line bg-kumo-elevated px-4 py-3">
            <Text variant="secondary" size="xs">
              Lag behind leader
            </Text>
            <div className="flex items-center gap-2">
              <span className="font-mono text-sm font-semibold text-kumo-strong">
                {c.is_global_leader ? '0 ms' : `${c.lag_behind_leader_ms} ms`}
              </span>
              <Badge variant={c.is_global_leader ? 'success' : lagVariant(c.lag_behind_leader_ms, c.status)}>
                KV {c.kv_lag_ms} ms
              </Badge>
            </div>
            <Text variant="secondary" size="xs">
              Version sync lag: {c.version_lag_ms} ms
            </Text>
          </div>

          <div className="grid gap-1 rounded-lg border border-kumo-line bg-kumo-elevated px-4 py-3">
            <Text variant="secondary" size="xs">
              Runtime &amp; Workers
            </Text>
            <span className="font-mono text-sm font-semibold text-kumo-strong">
              {c.active_workers} active · {c.replicated_versions} versions
            </span>
            <Text variant="secondary" size="xs">
              workerd runtime {c.workerd_healthy ? 'healthy' : 'unhealthy'}
            </Text>
          </div>

          <div className="grid gap-1 rounded-lg border border-kumo-line bg-kumo-elevated px-4 py-3">
            <Text variant="secondary" size="xs">
              CRDT KV entries
            </Text>
            <span className="font-mono text-sm font-semibold text-kumo-strong">{c.kv_keys} keys</span>
            <Text variant="secondary" size="xs">
              Anycast VIPs: {(c.anycast_ips ?? ['198.51.100.10']).join(', ')}
            </Text>
          </div>
        </LayerCard.Primary>
      </LayerCard>

      {/* Split: Erlang OTP Nodes & Lease + Storage Backends */}
      <div className="grid gap-6 lg:grid-cols-2">
        <LayerCard>
          <LayerCard.Secondary className="flex items-center justify-between px-5 py-3.5">
            <div className="flex items-center gap-2">
              <span className="h-lh flex items-center text-kumo-info">
                <CpuIcon size={16} />
              </span>
              <Text as="h3" variant="heading">
                Erlang/OTP nodes &amp; intra-POP leader
              </Text>
            </div>
            <Badge variant="info" className="font-mono text-xs">
              {Math.max(1, c.erlang_nodes?.length ?? 0)} nodes
            </Badge>
          </LayerCard.Secondary>
          <LayerCard.Primary className="grid gap-3 px-5 py-4">
            <div className="grid gap-1 rounded-lg border border-kumo-line bg-kumo-elevated px-3.5 py-2.5">
              <Text variant="secondary" size="xs">
                Intra-POP leader (local term #{c.local_term ?? 1})
              </Text>
              <InlineCopyText
                value={c.intra_pop_leader || `workerd_rpc@${c.pop_id}`}
                className="font-mono text-xs text-kumo-strong"
              >
                {c.intra_pop_leader || `workerd_rpc@${c.pop_id}`}
              </InlineCopyText>
            </div>
            <div className="grid gap-2">
              {(c.erlang_nodes?.length ? c.erlang_nodes : [`workerd_rpc@${c.pop_id}`]).map((node) => (
                <div
                  key={node}
                  className="flex items-center justify-between gap-2 rounded-lg border border-kumo-hairline bg-kumo-base px-3.5 py-2"
                >
                  <div className="flex items-center gap-2 min-w-0">
                    <span className="h-2 w-2 shrink-0 rounded-full bg-kumo-success" />
                    <span className="truncate font-mono text-xs text-kumo-default">{node}</span>
                  </div>
                  {node === c.intra_pop_leader && <Badge variant="warning">Local leader</Badge>}
                </div>
              ))}
            </div>
          </LayerCard.Primary>
        </LayerCard>

        <LayerCard>
          <LayerCard.Secondary className="flex items-center justify-between px-5 py-3.5">
            <div className="flex items-center gap-2">
              <span className="h-lh flex items-center text-kumo-brand">
                <HardDrivesIcon size={16} />
              </span>
              <Text as="h3" variant="heading">
                Storage backends
              </Text>
            </div>
            <Badge variant="secondary">Pluggable</Badge>
          </LayerCard.Secondary>
          <LayerCard.Primary className="grid gap-3 px-5 py-4">
            {storageEntries.length === 0 ? (
              <Text variant="secondary" size="sm">
                Default in-cluster ETS / SQLite backends active.
              </Text>
            ) : (
              <div className="grid gap-2 sm:grid-cols-2">
                {storageEntries.map(([service, backend]) => (
                  <div
                    key={service}
                    className="flex items-center justify-between rounded-lg border border-kumo-line bg-kumo-elevated px-3.5 py-2.5"
                  >
                    <Text size="sm" bold>
                      {service.toUpperCase()}
                    </Text>
                    <Badge variant="blue" className="font-mono text-xs">
                      {formatBackendValue(backend)}
                    </Badge>
                  </div>
                ))}
              </div>
            )}
          </LayerCard.Primary>
        </LayerCard>
      </div>

      {/* Directional Lag From This POP to Every Other Region */}
      <LayerCard>
        <LayerCard.Secondary className="flex items-center justify-between px-5 py-3.5">
          <div className="grid gap-0.5">
            <Text as="h3" variant="heading">
              Directional lag from {c.pop_id} to peer regions
            </Text>
            <Text variant="secondary" size="sm">
              Measured RTT, CRDT replication delay, and Worker version sync lag to each remote POP.
            </Text>
          </div>
          <Badge variant="info">{detail.lag_from_pop.length} peers</Badge>
        </LayerCard.Secondary>
        <LayerCard.Primary className="overflow-x-auto px-0 py-0">
          {detail.lag_from_pop.length === 0 ? (
            <div className="px-5 py-6">
              <Text variant="secondary" size="sm">
                No outbound peer lag probes recorded for {c.pop_id}.
              </Text>
            </div>
          ) : (
            <Table>
              <Table.Header>
                <Table.Row>
                  <Table.Head>Target POP</Table.Head>
                  <Table.Head>Region</Table.Head>
                  <Table.Head>Network RTT</Table.Head>
                  <Table.Head>KV CRDT lag</Table.Head>
                  <Table.Head>Worker version lag</Table.Head>
                  <Table.Head>HLC drift</Table.Head>
                  <Table.Head>Parity</Table.Head>
                </Table.Row>
              </Table.Header>
              <Table.Body>
                {detail.lag_from_pop.map((row) => (
                  <Table.Row
                    key={`${row.from_pop}-${row.to_pop}`}
                    className="cursor-pointer hover:bg-kumo-tint"
                    onClick={() => onSelectCluster(row.to_pop)}
                  >
                    <Table.Cell className="font-mono text-sm font-medium text-kumo-strong">
                      <span className="inline-flex items-center gap-1.5">
                        <ArrowRightIcon size={13} className="text-kumo-subtle" />
                        {row.to_pop}
                      </span>
                    </Table.Cell>
                    <Table.Cell className="font-mono text-xs text-kumo-subtle">{row.to_region}</Table.Cell>
                    <Table.Cell>
                      <Badge variant={lagVariant(row.rtt_ms, row.status)} className="font-mono text-[0.9em]">
                        {row.rtt_ms} ms
                      </Badge>
                    </Table.Cell>
                    <Table.Cell>
                      <Badge variant={lagVariant(row.kv_lag_ms, row.status)} className="font-mono text-[0.9em]">
                        {row.kv_lag_ms} ms
                      </Badge>
                    </Table.Cell>
                    <Table.Cell>
                      <Badge variant={lagVariant(row.version_lag_ms, row.status)} className="font-mono text-[0.9em]">
                        {row.version_lag_ms} ms
                      </Badge>
                    </Table.Cell>
                    <Table.Cell className="font-mono text-xs text-kumo-subtle">
                      {row.hlc_drift_ms >= 0 ? `+${row.hlc_drift_ms}` : row.hlc_drift_ms} ms
                    </Table.Cell>
                    <Table.Cell>
                      <Badge variant={row.version_parity ? 'success' : 'warning'}>
                        <span className="inline-flex items-center gap-1">
                          <CheckCircleIcon size={12} weight="fill" />
                          {row.version_parity ? 'Synced' : 'Lagging'}
                        </span>
                      </Badge>
                    </Table.Cell>
                  </Table.Row>
                ))}
              </Table.Body>
            </Table>
          )}
        </LayerCard.Primary>
      </LayerCard>

      {/* Local vs Replicated Worker Versions */}
      <LayerCard>
        <LayerCard.Secondary className="flex items-center justify-between px-5 py-3.5">
          <div className="grid gap-0.5">
            <Text as="h3" variant="heading">
              Local &amp; replicated Worker versions ({versions.length})
            </Text>
            <Text variant="secondary" size="sm">
              HLC-versioned Worker bundles synchronized across all POPs.
            </Text>
          </div>
        </LayerCard.Secondary>
        <LayerCard.Primary className="overflow-x-auto px-0 py-0">
          {versions.length === 0 ? (
            <div className="px-5 py-6">
              <Text variant="secondary" size="sm">
                No Worker versions replicated yet.
              </Text>
            </div>
          ) : (
            <Table>
              <Table.Header>
                <Table.Row>
                  <Table.Head>Worker</Table.Head>
                  <Table.Head>Active version</Table.Head>
                  <Table.Head>Origin POP</Table.Head>
                  <Table.Head>Scope</Table.Head>
                  <Table.Head>Synced</Table.Head>
                </Table.Row>
              </Table.Header>
              <Table.Body>
                {versions.map((v) => {
                  const isLocalOrigin = v.origin_pop === c.pop_id;
                  return (
                    <Table.Row
                      key={`${v.namespace}/${v.script_name}/${v.version_id}`}
                      className="cursor-pointer hover:bg-kumo-tint"
                      onClick={() => onSelectWorker(v.script_name)}
                    >
                      <Table.Cell className="font-medium text-kumo-strong">{v.script_name}</Table.Cell>
                      <Table.Cell className="font-mono text-xs text-kumo-subtle">
                        {shortVersion(v.version_id)}
                      </Table.Cell>
                      <Table.Cell>
                        <Badge variant={isLocalOrigin ? 'orange' : 'blue'} className="font-mono text-xs">
                          {v.origin_pop}
                        </Badge>
                      </Table.Cell>
                      <Table.Cell>
                        <Badge variant={isLocalOrigin ? 'success' : 'secondary'}>
                          {isLocalOrigin ? 'Local origin' : 'Replicated'}
                        </Badge>
                      </Table.Cell>
                      <Table.Cell className="text-xs text-kumo-subtle">
                        {formatRelativeTime(v.hlc?.wall_ms)}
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
  );
}
