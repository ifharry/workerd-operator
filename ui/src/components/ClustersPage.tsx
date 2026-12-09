import { useState } from 'react';
import { ArrowRight, RefreshCw } from 'lucide-react';
import { api } from '@/api/client';
import type { ClustersResponse } from '@/api/types';
import { CopyButton } from '@/components/CopyButton';
import { StatusDot } from '@/components/StatusDot';
import { Badge } from '@/components/ui/badge';
import { Button } from '@/components/ui/button';
import {
  Table,
  TableBody,
  TableCell,
  TableHead,
  TableHeader,
  TableRow,
} from '@/components/ui/table';
import { cn } from '@/lib/utils';

function lagTone(ms: number): string {
  if (ms <= 50) return 'text-emerald-700 dark:text-emerald-400';
  if (ms <= 120) return 'text-amber-700 dark:text-amber-400';
  return 'text-destructive';
}

export function ClustersPage({
  clustersData,
  onSelectCluster,
  onRefresh,
  notify,
}: {
  clustersData: ClustersResponse | null;
  onSelectCluster: (popId: string) => void;
  onRefresh: () => Promise<void>;
  notify: (type: 'success' | 'error' | 'info', title: string, detail?: string) => void;
}) {
  const [syncing, setSyncing] = useState(false);

  const handleSyncAll = async () => {
    setSyncing(true);
    try {
      const res = await api.triggerPopSync();
      await onRefresh();
      notify(
        'success',
        'Federation sync completed',
        res.entries_applied != null ? `${res.entries_applied} KV entries reconciled.` : undefined
      );
    } catch (err) {
      notify('error', 'Sync failed', err instanceof Error ? err.message : undefined);
    } finally {
      setSyncing(false);
    }
  };

  if (!clustersData) {
    return (
      <div className="rounded-lg border border-border bg-card p-6 text-xs text-muted-foreground">
        Loading cluster topology...
      </div>
    );
  }

  const { anycast, clusters, lag_matrix } = clustersData;
  const globalTerm = clusters[0]?.global_term ?? 1;

  return (
    <div className="space-y-6">
      <div className="flex flex-wrap items-center justify-between gap-4">
        <div>
          <h1 className="text-xl font-semibold tracking-tight text-foreground">
            Clusters &amp; Region Lag
          </h1>
          <p className="mt-0.5 text-xs text-muted-foreground">
            Global leader <span className="font-mono text-foreground">{clustersData.primary_ingress_pop}</span> · term{' '}
            {globalTerm} · {anycast.healthy_pops}/{anycast.total_pops} POPs healthy
          </p>
        </div>
        <Button variant="outline" size="sm" onClick={handleSyncAll} disabled={syncing}>
          <RefreshCw className={cn('h-3.5 w-3.5', syncing && 'animate-spin')} />
          {syncing ? 'Syncing...' : 'Sync all POPs'}
        </Button>
      </div>

      {/* Single Divided Anycast Summary Strip */}
      <div className="grid grid-cols-1 divide-y divide-border rounded-lg border border-border bg-card sm:grid-cols-4 sm:divide-x sm:divide-y-0">
        <div className="p-4">
          <div className="text-xs text-muted-foreground">Single Anycast domain</div>
          <div className="mt-1 flex items-center gap-1 font-mono text-sm font-medium text-foreground">
            <span className="truncate">{anycast.single_domain || clustersData.single_domain}</span>
            <CopyButton
              value={anycast.single_domain || clustersData.single_domain}
              className="h-5 w-5"
            />
          </div>
        </div>
        <div className="p-4">
          <div className="text-xs text-muted-foreground">Anycast VIPs</div>
          <div className="mt-1 font-mono text-xs text-foreground">
            {(anycast.vips ?? []).join(', ') || '198.51.100.10'}
          </div>
        </div>
        <div className="p-4">
          <div className="text-xs text-muted-foreground">Primary ingress</div>
          <div className="mt-1 font-mono text-sm font-medium text-foreground">
            {anycast.primary_ingress_pop}
          </div>
        </div>
        <div className="p-4">
          <div className="text-xs text-muted-foreground">Healthy POPs</div>
          <div className="mt-1 flex items-center gap-2">
            <span className="text-sm font-semibold tabular-nums">
              {anycast.healthy_pops} / {anycast.total_pops}
            </span>
            <StatusDot
              status={anycast.healthy_pops === anycast.total_pops ? 'healthy' : 'degraded'}
              label={anycast.healthy_pops === anycast.total_pops ? 'All healthy' : 'Degraded'}
            />
          </div>
        </div>
      </div>

      {/* Regional POP Cluster Cards */}
      <div className="grid grid-cols-1 gap-4 md:grid-cols-2">
        {clusters.map((pop) => (
          <div
            key={pop.pop_id}
            onClick={() => onSelectCluster(pop.pop_id)}
            className="group rounded-lg border border-border bg-card p-5 transition-colors hover:border-foreground/25 cursor-pointer space-y-4"
          >
            <div className="flex items-start justify-between gap-3">
              <div>
                <div className="flex items-center gap-2">
                  <h2 className="text-sm font-semibold text-foreground">{pop.name}</h2>
                  <StatusDot status={pop.status} label="" />
                </div>
                <div className="mt-0.5 font-mono text-xs text-muted-foreground">
                  {pop.pop_id} · {pop.region}
                </div>
              </div>
              <div className="flex items-center gap-1.5">
                <Badge variant="outline">
                  {pop.role === 'primary_ingress' ? 'Primary ingress' : 'Edge POP'}
                </Badge>
                {pop.is_global_leader && <Badge variant="secondary">Global leader</Badge>}
              </div>
            </div>

            <dl className="grid grid-cols-2 gap-x-4 gap-y-2.5 text-xs sm:grid-cols-3">
              <div>
                <dt className="text-muted-foreground">Workers</dt>
                <dd className="mt-0.5 font-mono font-medium text-foreground">{pop.active_workers}</dd>
              </div>
              <div>
                <dt className="text-muted-foreground">Versions</dt>
                <dd className="mt-0.5 font-mono font-medium text-foreground">
                  {pop.replicated_versions}
                </dd>
              </div>
              <div>
                <dt className="text-muted-foreground">KV keys</dt>
                <dd className="mt-0.5 font-mono font-medium text-foreground">{pop.kv_keys}</dd>
              </div>
              <div>
                <dt className="text-muted-foreground">Leader lag</dt>
                <dd className={cn('mt-0.5 font-mono font-medium', lagTone(pop.lag_behind_leader_ms))}>
                  {pop.lag_behind_leader_ms} ms
                </dd>
              </div>
              <div>
                <dt className="text-muted-foreground">KV lag</dt>
                <dd className={cn('mt-0.5 font-mono font-medium', lagTone(pop.kv_lag_ms))}>
                  {pop.kv_lag_ms} ms
                </dd>
              </div>
              <div>
                <dt className="text-muted-foreground">Erlang nodes</dt>
                <dd className="mt-0.5 font-mono font-medium text-foreground">
                  {pop.erlang_nodes.length || 1}
                </dd>
              </div>
            </dl>

            <div className="flex items-center justify-between border-t border-border pt-3 text-xs text-muted-foreground">
              <span className="truncate font-mono">
                {Object.entries(pop.storage_backends)
                  .slice(0, 4)
                  .map(([k, v]) => `${k}:${v}`)
                  .join(' · ') || 'ets · sqlite'}
              </span>
              <span className="inline-flex items-center gap-1 text-foreground group-hover:underline shrink-0">
                Inspect <ArrowRight className="h-3 w-3" />
              </span>
            </div>
          </div>
        ))}
      </div>

      {/* Inter-Region Lag Matrix */}
      <div className="space-y-3">
        <div>
          <h2 className="text-sm font-semibold text-foreground">Inter-Region Lag Matrix</h2>
          <p className="text-xs text-muted-foreground">
            Directional network RTT, KV CRDT replication lag, Worker version sync lag, and HLC clock drift.
          </p>
        </div>

        <div className="rounded-lg border border-border bg-card overflow-hidden">
          <Table>
            <TableHeader>
              <TableRow className="hover:bg-transparent">
                <TableHead>From POP</TableHead>
                <TableHead>To POP</TableHead>
                <TableHead className="text-right">RTT</TableHead>
                <TableHead className="text-right">KV lag</TableHead>
                <TableHead className="text-right">Version lag</TableHead>
                <TableHead className="text-right">HLC drift</TableHead>
                <TableHead>Parity</TableHead>
                <TableHead>Status</TableHead>
              </TableRow>
            </TableHeader>
            <TableBody>
              {lag_matrix.map((row, i) => (
                <TableRow key={`${row.from_pop}-${row.to_pop}-${i}`}>
                  <TableCell>
                    <div className="font-mono text-xs font-medium">{row.from_pop}</div>
                    <div className="text-[11px] text-muted-foreground">{row.from_region}</div>
                  </TableCell>
                  <TableCell>
                    <div className="font-mono text-xs font-medium">{row.to_pop}</div>
                    <div className="text-[11px] text-muted-foreground">{row.to_region}</div>
                  </TableCell>
                  <TableCell className={cn('text-right font-mono text-xs font-medium', lagTone(row.rtt_ms))}>
                    {row.rtt_ms} ms
                  </TableCell>
                  <TableCell className={cn('text-right font-mono text-xs', lagTone(row.kv_lag_ms))}>
                    {row.kv_lag_ms} ms
                  </TableCell>
                  <TableCell className="text-right font-mono text-xs text-muted-foreground">
                    {row.version_lag_ms} ms
                  </TableCell>
                  <TableCell className="text-right font-mono text-xs text-muted-foreground">
                    {row.hlc_drift_ms} ms
                  </TableCell>
                  <TableCell>
                    {row.version_parity ? (
                      <Badge variant="success">In sync</Badge>
                    ) : (
                      <Badge variant="warning">
                        -{row.missing_versions || 1} behind
                      </Badge>
                    )}
                  </TableCell>
                  <TableCell>
                    <StatusDot status={row.status} label={row.status} />
                  </TableCell>
                </TableRow>
              ))}
              {lag_matrix.length === 0 && (
                <TableRow>
                  <TableCell colSpan={8} className="py-6 text-center text-xs text-muted-foreground">
                    Single-POP deployment — add federated peers to measure inter-region lag.
                  </TableCell>
                </TableRow>
              )}
            </TableBody>
          </Table>
        </div>
      </div>
    </div>
  );
}
