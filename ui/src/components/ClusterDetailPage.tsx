import { useCallback, useEffect, useState } from 'react';
import { ArrowLeft, ArrowRightLeft, RefreshCw } from 'lucide-react';
import { api } from '@/api/client';
import type { ClusterDetailResponse } from '@/api/types';
import { StatusDot } from '@/components/StatusDot';
import { Badge } from '@/components/ui/badge';
import { Button } from '@/components/ui/button';
import {
  Dialog,
  DialogContent,
  DialogDescription,
  DialogFooter,
  DialogHeader,
  DialogTitle,
} from '@/components/ui/dialog';
import {
  Table,
  TableBody,
  TableCell,
  TableHead,
  TableHeader,
  TableRow,
} from '@/components/ui/table';
import { formatRelativeTime } from '@/lib/utils';

export function ClusterDetailPage({
  popId,
  onBack,
  onClustersChanged,
  notify,
}: {
  popId: string;
  onBack: () => void;
  onClustersChanged: () => Promise<void>;
  notify: (type: 'success' | 'error' | 'info', title: string, detail?: string) => void;
}) {
  const [detail, setDetail] = useState<ClusterDetailResponse | null>(null);
  const [loading, setLoading] = useState(true);
  const [syncing, setSyncing] = useState(false);
  const [failoverOpen, setFailoverOpen] = useState(false);
  const [failingOver, setFailingOver] = useState(false);

  const load = useCallback(async () => {
    try {
      const res = await api.getClusterDetail(popId);
      setDetail(res);
    } catch (err) {
      notify('error', 'Failed to load cluster detail', err instanceof Error ? err.message : undefined);
    } finally {
      setLoading(false);
    }
  }, [popId, notify]);

  useEffect(() => {
    setLoading(true);
    void load();
  }, [load]);

  const handleSync = async () => {
    setSyncing(true);
    try {
      await api.triggerPopSync(popId);
      await load();
      await onClustersChanged();
      notify('success', 'POP sync triggered', popId);
    } catch (err) {
      notify('error', 'Sync failed', err instanceof Error ? err.message : undefined);
    } finally {
      setSyncing(false);
    }
  };

  const handleFailover = async () => {
    setFailingOver(true);
    try {
      await api.triggerPopFailover(popId);
      setFailoverOpen(false);
      await load();
      await onClustersChanged();
      notify('success', 'Global leader failover triggered', `Promoted next healthy POP (term incremented)`);
    } catch (err) {
      notify('error', 'Failover failed', err instanceof Error ? err.message : undefined);
    } finally {
      setFailingOver(false);
    }
  };

  if (loading || !detail) {
    return (
      <div className="space-y-4">
        <Button variant="ghost" size="sm" onClick={onBack}>
          <ArrowLeft className="h-3.5 w-3.5" /> Back to Clusters
        </Button>
        <div className="h-48 rounded-lg border border-border bg-card animate-pulse" />
      </div>
    );
  }

  const { cluster, lag_from_pop, versions } = detail;

  return (
    <div className="space-y-6">
      <div className="flex flex-wrap items-start justify-between gap-4">
        <div className="space-y-1">
          <button
            type="button"
            onClick={onBack}
            className="inline-flex items-center gap-1 text-xs text-muted-foreground hover:text-foreground cursor-pointer"
          >
            <ArrowLeft className="h-3.5 w-3.5" /> All clusters
          </button>
          <div className="flex flex-wrap items-center gap-2.5">
            <h1 className="text-xl font-semibold tracking-tight text-foreground">{cluster.name}</h1>
            <StatusDot status={cluster.status} label={cluster.status} />
            <Badge variant="outline">
              {cluster.role === 'primary_ingress' ? 'Primary ingress' : 'Edge POP'}
            </Badge>
            {cluster.is_global_leader && <Badge variant="secondary">Global leader</Badge>}
          </div>
          <p className="font-mono text-xs text-muted-foreground">
            {cluster.pop_id} · {cluster.region} · {cluster.public_url || 'internal'}
          </p>
        </div>

        <div className="flex items-center gap-2">
          <Button variant="outline" size="sm" onClick={handleSync} disabled={syncing}>
            <RefreshCw className="h-3.5 w-3.5" />
            {syncing ? 'Syncing...' : 'Sync now'}
          </Button>
          <Button variant="outline" size="sm" onClick={() => setFailoverOpen(true)}>
            <ArrowRightLeft className="h-3.5 w-3.5" />
            Trigger failover
          </Button>
        </div>
      </div>

      {/* Summary Strip */}
      <div className="grid grid-cols-2 divide-y divide-border rounded-lg border border-border bg-card sm:grid-cols-4 sm:divide-x sm:divide-y-0">
        <div className="p-4">
          <div className="text-xs text-muted-foreground">Global term</div>
          <div className="mt-1 font-mono text-lg font-semibold">#{cluster.global_term}</div>
        </div>
        <div className="p-4">
          <div className="text-xs text-muted-foreground">Active Workers</div>
          <div className="mt-1 font-mono text-lg font-semibold">{cluster.active_workers}</div>
        </div>
        <div className="p-4">
          <div className="text-xs text-muted-foreground">CRDT KV keys</div>
          <div className="mt-1 font-mono text-lg font-semibold">{cluster.kv_keys}</div>
        </div>
        <div className="p-4">
          <div className="text-xs text-muted-foreground">Lag behind leader</div>
          <div className="mt-1 font-mono text-lg font-semibold">
            {cluster.lag_behind_leader_ms} ms
          </div>
        </div>
      </div>

      {/* Erlang Nodes + Storage Backends */}
      <div className="grid grid-cols-1 gap-6 lg:grid-cols-2">
        <div className="rounded-lg border border-border bg-card p-4 space-y-3">
          <h2 className="text-sm font-semibold text-foreground">Erlang/OTP RPC nodes</h2>
          <div className="divide-y divide-border text-xs">
            {(cluster.erlang_nodes.length ? cluster.erlang_nodes : ['workerd_rpc@local']).map((node) => (
              <div key={node} className="flex items-center justify-between py-2">
                <span className="font-mono text-foreground">{node}</span>
                {node === cluster.intra_pop_leader && <Badge variant="outline">POP leader</Badge>}
              </div>
            ))}
          </div>
        </div>

        <div className="rounded-lg border border-border bg-card p-4 space-y-3">
          <h2 className="text-sm font-semibold text-foreground">Storage backends</h2>
          <div className="divide-y divide-border text-xs">
            {Object.entries(cluster.storage_backends).map(([k, v]) => (
              <div key={k} className="flex items-center justify-between py-2">
                <span className="uppercase font-mono text-muted-foreground">{k}</span>
                <span className="font-mono font-medium text-foreground">{v}</span>
              </div>
            ))}
          </div>
        </div>
      </div>

      {/* Peer Lag */}
      <div className="space-y-3">
        <h2 className="text-sm font-semibold text-foreground">Outbound peer lag</h2>
        <div className="rounded-lg border border-border bg-card overflow-hidden">
          <Table>
            <TableHeader>
              <TableRow className="hover:bg-transparent">
                <TableHead>Target POP</TableHead>
                <TableHead className="text-right">RTT</TableHead>
                <TableHead className="text-right">KV lag</TableHead>
                <TableHead className="text-right">Version lag</TableHead>
                <TableHead>Status</TableHead>
              </TableRow>
            </TableHeader>
            <TableBody>
              {lag_from_pop.map((l, i) => (
                <TableRow key={i}>
                  <TableCell className="font-mono text-xs font-medium">
                    {l.to_pop} ({l.to_region})
                  </TableCell>
                  <TableCell className="text-right font-mono text-xs">{l.rtt_ms} ms</TableCell>
                  <TableCell className="text-right font-mono text-xs">{l.kv_lag_ms} ms</TableCell>
                  <TableCell className="text-right font-mono text-xs">{l.version_lag_ms} ms</TableCell>
                  <TableCell>
                    <StatusDot status={l.status} label={l.status} />
                  </TableCell>
                </TableRow>
              ))}
              {lag_from_pop.length === 0 && (
                <TableRow>
                  <TableCell colSpan={5} className="py-6 text-center text-xs text-muted-foreground">
                    No outbound peers measured.
                  </TableCell>
                </TableRow>
              )}
            </TableBody>
          </Table>
        </div>
      </div>

      {/* Replicated Versions */}
      {versions && versions.length > 0 && (
        <div className="space-y-3">
          <h2 className="text-sm font-semibold text-foreground">Replicated Worker versions</h2>
          <div className="rounded-lg border border-border bg-card overflow-hidden">
            <Table>
              <TableHeader>
                <TableRow className="hover:bg-transparent">
                  <TableHead>Worker</TableHead>
                  <TableHead>Version ID</TableHead>
                  <TableHead>Origin POP</TableHead>
                  <TableHead>HLC timestamp</TableHead>
                </TableRow>
              </TableHeader>
              <TableBody>
                {versions.map((v) => (
                  <TableRow key={`${v.script_name}-${v.version_id}`}>
                    <TableCell className="font-medium text-xs">{v.script_name}</TableCell>
                    <TableCell className="font-mono text-xs text-muted-foreground">
                      {v.version_id.slice(0, 12)}
                    </TableCell>
                    <TableCell className="font-mono text-xs">{v.origin_pop}</TableCell>
                    <TableCell className="text-xs text-muted-foreground">
                      {formatRelativeTime(v.hlc?.wall_ms)}
                    </TableCell>
                  </TableRow>
                ))}
              </TableBody>
            </Table>
          </div>
        </div>
      )}

      <Dialog open={failoverOpen} onOpenChange={setFailoverOpen}>
        <DialogContent>
          <DialogHeader>
            <DialogTitle>Trigger global leader failover?</DialogTitle>
            <DialogDescription>
              The current global leader ({cluster.global_leader_pop || cluster.pop_id}) will step
              down and trigger an election across connected POPs.
            </DialogDescription>
          </DialogHeader>
          <DialogFooter>
            <Button variant="outline" onClick={() => setFailoverOpen(false)}>
              Cancel
            </Button>
            <Button onClick={handleFailover} disabled={failingOver}>
              {failingOver ? 'Failing over...' : 'Confirm failover'}
            </Button>
          </DialogFooter>
        </DialogContent>
      </Dialog>
    </div>
  );
}
