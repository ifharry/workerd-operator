import { useCallback, useEffect, useState } from 'react';
import { ExternalLink, RotateCcw } from 'lucide-react';
import { api } from '@/api/client';
import type {
  BindingCatalogEntry,
  CustomBinding,
  WorkerDetail,
  WorkerMetrics,
} from '@/api/types';
import { CopyButton } from '@/components/CopyButton';
import { StatusDot } from '@/components/StatusDot';
import { WorkerMetricsCharts } from '@/components/WorkerMetricsCharts';
import { WorkerCodePlaygroundTab } from '@/components/worker/WorkerCodePlaygroundTab';
import { WorkerSettingsTab } from '@/components/worker/WorkerSettingsTab';
import { WorkerTriggersTab } from '@/components/worker/WorkerTriggersTab';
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
import { Progress } from '@/components/ui/progress';
import {
  Table,
  TableBody,
  TableCell,
  TableHead,
  TableHeader,
  TableRow,
} from '@/components/ui/table';
import { Tabs, TabsContent, TabsList, TabsTrigger } from '@/components/ui/tabs';
import { formatNumber, formatRelativeTime } from '@/lib/utils';

export type WorkerTabId = 'metrics' | 'deployments' | 'triggers' | 'settings' | 'code';

export function WorkerDetailPage({
  workerName,
  initialTab = 'metrics',
  primaryDomain,
  catalog,
  customBindings,
  onTabChange,
  onBack,
  onWorkersChanged,
  notify,
}: {
  workerName: string;
  initialTab?: WorkerTabId;
  primaryDomain: string;
  catalog: BindingCatalogEntry[];
  customBindings: CustomBinding[];
  onTabChange?: (tab: WorkerTabId) => void;
  onBack: () => void;
  onWorkersChanged: () => void;
  notify: (type: 'success' | 'error' | 'info', title: string, detail?: string) => void;
}) {
  const [tab, setTab] = useState<WorkerTabId>(initialTab);
  const [worker, setWorker] = useState<WorkerDetail | null>(null);
  const [metrics, setMetrics] = useState<WorkerMetrics | null>(null);
  const [windowRange, setWindowRange] = useState<'5m' | '1h' | '24h'>('1h');
  const [loading, setLoading] = useState(true);
  const [error, setError] = useState<string | null>(null);

  const [rollbackTarget, setRollbackTarget] = useState<string | null>(null);
  const [rollingBack, setRollingBack] = useState(false);

  useEffect(() => {
    setTab(initialTab);
  }, [initialTab]);

  const loadWorker = useCallback(async () => {
    try {
      const [detail, m] = await Promise.all([
        api.getWorker(workerName),
        api.getWorkerMetrics(workerName, windowRange).catch(() => null),
      ]);
      setWorker(detail);
      setMetrics(m);
      setError(null);
    } catch (err) {
      setError(err instanceof Error ? err.message : 'Unable to load worker');
    } finally {
      setLoading(false);
    }
  }, [workerName, windowRange]);

  useEffect(() => {
    setLoading(true);
    void loadWorker();
  }, [loadWorker]);

  const handleTabChange = (next: string) => {
    const t = next as WorkerTabId;
    setTab(t);
    onTabChange?.(t);
  };

  const handleConfirmRollback = async () => {
    if (!rollbackTarget) return;
    setRollingBack(true);
    try {
      await api.rollbackDeployment(workerName, rollbackTarget);
      setRollbackTarget(null);
      await loadWorker();
      onWorkersChanged();
      notify('success', 'Deployment rolled back', `Active version is now ${rollbackTarget.slice(0, 8)}`);
    } catch (err) {
      notify('error', 'Rollback failed', err instanceof Error ? err.message : undefined);
    } finally {
      setRollingBack(false);
    }
  };

  if (loading && !worker) {
    return (
      <div className="space-y-4">
        <div className="h-7 w-56 rounded bg-muted animate-pulse" />
        <div className="h-4 w-96 rounded bg-muted animate-pulse" />
        <div className="h-64 rounded-lg border border-border bg-card animate-pulse" />
      </div>
    );
  }

  if (error || !worker) {
    return (
      <div className="rounded-lg border border-border bg-card p-6 space-y-3">
        <p className="text-sm font-medium text-foreground">Unable to load worker</p>
        <p className="text-xs text-muted-foreground">{error || 'Worker not found.'}</p>
        <Button variant="outline" size="sm" onClick={onBack}>
          Back to Workers
        </Button>
      </div>
    );
  }

  const activeIso = metrics?.active_isolates ?? worker.scaling_status.active_isolates ?? 1;
  const maxReqPerIso = metrics?.max_requests_per_isolate ?? worker.scaling.max_requests_per_isolate ?? 50;
  const capacity = Math.max(1, activeIso) * maxReqPerIso;
  const inFlight = metrics?.in_flight_requests ?? worker.scaling_status.in_flight_requests ?? 0;
  const utilPct = metrics?.utilization_pct ?? Number(((inFlight * 100) / capacity).toFixed(1));
  const scaleEvents = metrics?.scale_events?.length
    ? metrics.scale_events
    : worker.scaling_status.scale_events;

  return (
    <div className="space-y-5">
      {/* Worker Header */}
      <div className="flex flex-wrap items-start justify-between gap-4">
        <div className="space-y-1">
          <div className="flex flex-wrap items-center gap-3">
            <h1 className="text-xl font-semibold tracking-tight text-foreground">{worker.name}</h1>
            <StatusDot status={worker.phase || 'Ready'} label={worker.phase || 'Ready'} />
          </div>
          <div className="flex flex-wrap items-center gap-x-3 gap-y-1 text-xs text-muted-foreground">
            <span className="inline-flex items-center gap-1 font-mono text-foreground">
              {worker.public_url}
              <CopyButton value={worker.public_url} className="h-5 w-5" />
            </span>
            <span>·</span>
            <span>
              Version <code className="font-mono">{worker.active_version_id?.slice(0, 8) || '—'}</code>
            </span>
            <span>·</span>
            <span>Updated {formatRelativeTime(worker.updated_at)}</span>
            <span>·</span>
            <span>Compat {worker.compatibility_date}</span>
            <span>·</span>
            <span>
              {activeIso} / {worker.scaling.max_isolates} isolates
            </span>
          </div>
        </div>

        <Button
          variant="outline"
          size="sm"
          onClick={() => handleTabChange('code')}
        >
          <ExternalLink className="h-3.5 w-3.5" />
          Open Playground
        </Button>
      </div>

      {/* Authentic Cloudflare 5-Tab Layout */}
      <Tabs value={tab} onValueChange={handleTabChange}>
        <TabsList>
          <TabsTrigger value="metrics">Metrics</TabsTrigger>
          <TabsTrigger value="deployments">
            Deployments ({worker.deployments.length})
          </TabsTrigger>
          <TabsTrigger value="triggers">
            Triggers ({worker.custom_domains.length + worker.routes.length + worker.crons.length})
          </TabsTrigger>
          <TabsTrigger value="settings">Settings</TabsTrigger>
          <TabsTrigger value="code">Code &amp; Playground</TabsTrigger>
        </TabsList>

        {/* 1. METRICS TAB */}
        <TabsContent value="metrics" className="space-y-6">
          <div className="flex flex-wrap items-center justify-between gap-3">
            <div className="text-xs text-muted-foreground">
              Real-time request throughput, latency percentiles, and isolate concurrency scaling.
            </div>
            <div className="inline-flex rounded-md border border-border bg-card p-0.5">
              {(['5m', '1h', '24h'] as const).map((w) => (
                <button
                  key={w}
                  type="button"
                  onClick={() => setWindowRange(w)}
                  className={`rounded px-2.5 py-1 text-xs font-medium transition-colors cursor-pointer ${
                    windowRange === w
                      ? 'bg-accent text-foreground'
                      : 'text-muted-foreground hover:text-foreground'
                  }`}
                >
                  {w}
                </button>
              ))}
            </div>
          </div>

          {/* Single Bordered Divided KPI Strip */}
          <div className="grid grid-cols-2 divide-y divide-border rounded-lg border border-border bg-card sm:grid-cols-5 sm:divide-x sm:divide-y-0">
            <div className="p-4">
              <div className="text-xs text-muted-foreground">Requests ({windowRange})</div>
              <div className="mt-1 text-xl font-semibold tabular-nums text-foreground">
                {formatNumber(metrics?.requests ?? worker.requests_24h ?? 0)}
              </div>
              <div className="mt-0.5 text-[11px] text-muted-foreground">
                Across all healthy POPs
              </div>
            </div>

            <div className="p-4">
              <div className="text-xs text-muted-foreground">Errors</div>
              <div className="mt-1 text-xl font-semibold tabular-nums text-foreground">
                {formatNumber(metrics?.errors ?? worker.errors_24h ?? 0)}
              </div>
              <div className="mt-0.5 text-[11px] text-muted-foreground">
                {(metrics?.error_rate_pct ?? 0).toFixed(2)}% error rate
              </div>
            </div>

            <div className="p-4">
              <div className="text-xs text-muted-foreground">Latency (p50 / p95 / p99)</div>
              <div className="mt-1 text-base font-semibold tabular-nums text-foreground">
                {(metrics?.p50_ms ?? 0).toFixed(1)}
                <span className="text-muted-foreground font-normal"> / </span>
                {(metrics?.p95_ms ?? 0).toFixed(1)}
                <span className="text-muted-foreground font-normal"> / </span>
                {(metrics?.p99_ms ?? 0).toFixed(1)}
                <span className="ml-1 text-xs font-normal text-muted-foreground">ms</span>
              </div>
              <div className="mt-0.5 text-[11px] text-muted-foreground">Wall time per invocation</div>
            </div>

            <div className="p-4">
              <div className="text-xs text-muted-foreground">Active isolates</div>
              <div className="mt-1 text-xl font-semibold tabular-nums text-foreground">
                {activeIso}
                <span className="text-sm font-normal text-muted-foreground">
                  {' '}
                  / {worker.scaling.max_isolates}
                </span>
              </div>
              <div className="mt-0.5 text-[11px] text-muted-foreground">
                Max {maxReqPerIso} req/isolate
              </div>
            </div>

            <div className="p-4 col-span-2 sm:col-span-1">
              <div className="flex items-center justify-between text-xs text-muted-foreground">
                <span>In-flight capacity</span>
                <span className="font-mono text-foreground">{utilPct.toFixed(0)}%</span>
              </div>
              <Progress value={utilPct} className="mt-2.5" />
              <div className="mt-1.5 font-mono text-[11px] text-muted-foreground">
                {inFlight} / {capacity} concurrent
              </div>
            </div>
          </div>

          <WorkerMetricsCharts series={metrics?.series ?? []} />

          {/* Active Routes & Custom Domains Summary + Recent Scale Events */}
          <div className="grid grid-cols-1 gap-6 lg:grid-cols-3">
            <div className="rounded-lg border border-border bg-card p-4 space-y-3">
              <div className="flex items-center justify-between">
                <h3 className="text-xs font-semibold text-foreground">Active endpoints</h3>
                <Button
                  variant="link"
                  size="sm"
                  className="h-auto p-0 text-xs"
                  onClick={() => handleTabChange('triggers')}
                >
                  Manage triggers
                </Button>
              </div>
              <div className="space-y-2 text-xs">
                <div className="flex items-center justify-between gap-2">
                  <span className="font-mono text-foreground truncate">{worker.public_url}</span>
                  <Badge variant="outline">Subdomain</Badge>
                </div>
                {worker.custom_domains.map((d) => (
                  <div key={d.hostname} className="flex items-center justify-between gap-2">
                    <span className="font-mono text-foreground truncate">{d.hostname}</span>
                    <Badge variant="outline">Domain</Badge>
                  </div>
                ))}
                {worker.routes.map((rt) => (
                  <div key={rt.pattern} className="flex items-center justify-between gap-2">
                    <span className="font-mono text-foreground truncate">{rt.pattern}</span>
                    <Badge variant="outline">Route</Badge>
                  </div>
                ))}
              </div>
            </div>

            <div className="lg:col-span-2 rounded-lg border border-border bg-card overflow-hidden">
              <div className="border-b border-border px-4 py-3 flex items-center justify-between">
                <h3 className="text-xs font-semibold text-foreground">Recent isolate scale events</h3>
                <Button
                  variant="link"
                  size="sm"
                  className="h-auto p-0 text-xs"
                  onClick={() => handleTabChange('settings')}
                >
                  Configure scaling
                </Button>
              </div>
              <Table>
                <TableHeader>
                  <TableRow className="hover:bg-transparent">
                    <TableHead>Time</TableHead>
                    <TableHead>Isolates</TableHead>
                    <TableHead>In-flight</TableHead>
                    <TableHead>Utilization</TableHead>
                    <TableHead>Reason</TableHead>
                  </TableRow>
                </TableHeader>
                <TableBody>
                  {scaleEvents.length === 0 ? (
                    <TableRow>
                      <TableCell colSpan={5} className="py-6 text-center text-xs text-muted-foreground">
                        No scale transitions recorded yet.
                      </TableCell>
                    </TableRow>
                  ) : (
                    scaleEvents.slice(0, 6).map((ev, i) => (
                      <TableRow key={i}>
                        <TableCell className="text-xs text-muted-foreground whitespace-nowrap">
                          {formatRelativeTime(ev.timestamp)}
                        </TableCell>
                        <TableCell className="font-mono text-xs font-medium">
                          {ev.from_isolates} → {ev.to_isolates}
                        </TableCell>
                        <TableCell className="font-mono text-xs">{ev.in_flight_requests}</TableCell>
                        <TableCell className="font-mono text-xs">
                          {ev.utilization_pct.toFixed(1)}%
                        </TableCell>
                        <TableCell className="text-xs text-muted-foreground">{ev.reason}</TableCell>
                      </TableRow>
                    ))
                  )}
                </TableBody>
              </Table>
            </div>
          </div>
        </TabsContent>

        {/* 2. DEPLOYMENTS TAB */}
        <TabsContent value="deployments" className="space-y-4">
          <div className="rounded-lg border border-border bg-card overflow-hidden">
            <Table>
              <TableHeader>
                <TableRow className="hover:bg-transparent">
                  <TableHead>Version</TableHead>
                  <TableHead>Traffic</TableHead>
                  <TableHead>Origin POP</TableHead>
                  <TableHead>Compatibility</TableHead>
                  <TableHead>Message</TableHead>
                  <TableHead>Author</TableHead>
                  <TableHead>Created</TableHead>
                  <TableHead className="text-right">Action</TableHead>
                </TableRow>
              </TableHeader>
              <TableBody>
                {worker.deployments.map((d) => (
                  <TableRow key={d.id || d.version_id}>
                    <TableCell>
                      <div className="flex items-center gap-2">
                        <span className="font-medium text-foreground">v{d.version_number}</span>
                        <code className="font-mono text-xs text-muted-foreground">
                          {d.version_id.slice(0, 8)}
                        </code>
                      </div>
                    </TableCell>
                    <TableCell>
                      {d.active ? (
                        <Badge variant="success">Active · {d.percentage ?? 100}%</Badge>
                      ) : (
                        <span className="text-xs text-muted-foreground">0%</span>
                      )}
                    </TableCell>
                    <TableCell className="font-mono text-xs text-muted-foreground">
                      {d.origin_pop || 'pop-us-east'}
                    </TableCell>
                    <TableCell className="font-mono text-xs text-muted-foreground">
                      {d.compatibility_date || worker.compatibility_date}
                    </TableCell>
                    <TableCell className="text-xs text-foreground max-w-xs truncate">
                      {d.message}
                    </TableCell>
                    <TableCell className="text-xs text-muted-foreground">
                      {d.author} <span className="opacity-65">({d.source})</span>
                    </TableCell>
                    <TableCell className="text-xs text-muted-foreground whitespace-nowrap">
                      {formatRelativeTime(d.created_at)}
                    </TableCell>
                    <TableCell className="text-right">
                      {!d.active ? (
                        <Button
                          variant="ghost"
                          size="sm"
                          onClick={() => setRollbackTarget(d.version_id)}
                        >
                          <RotateCcw className="h-3.5 w-3.5" />
                          Rollback
                        </Button>
                      ) : (
                        <span className="text-xs text-muted-foreground">Current</span>
                      )}
                    </TableCell>
                  </TableRow>
                ))}
              </TableBody>
            </Table>
          </div>
        </TabsContent>

        {/* 3. TRIGGERS TAB */}
        <TabsContent value="triggers">
          <WorkerTriggersTab
            worker={worker}
            primaryDomain={primaryDomain}
            onReload={async () => {
              await loadWorker();
              onWorkersChanged();
            }}
            notify={notify}
          />
        </TabsContent>

        {/* 4. SETTINGS TAB */}
        <TabsContent value="settings">
          <WorkerSettingsTab
            worker={worker}
            catalog={catalog}
            customBindings={customBindings}
            onReload={async () => {
              await loadWorker();
              onWorkersChanged();
            }}
            onDeleted={() => {
              onWorkersChanged();
              onBack();
            }}
            notify={notify}
          />
        </TabsContent>

        {/* 5. CODE & PLAYGROUND TAB */}
        <TabsContent value="code">
          <WorkerCodePlaygroundTab
            worker={worker}
            primaryDomain={primaryDomain}
            onReload={async () => {
              await loadWorker();
              onWorkersChanged();
            }}
            notify={notify}
          />
        </TabsContent>
      </Tabs>

      {/* Rollback Confirmation Dialog */}
      <Dialog open={Boolean(rollbackTarget)} onOpenChange={(o) => !o && setRollbackTarget(null)}>
        <DialogContent>
          <DialogHeader>
            <DialogTitle>Rollback deployment</DialogTitle>
            <DialogDescription>
              Route 100% of traffic for <code className="font-mono">{worker.name}</code> back to version{' '}
              <code className="font-mono">{rollbackTarget?.slice(0, 8)}</code>?
            </DialogDescription>
          </DialogHeader>
          <DialogFooter>
            <Button variant="outline" onClick={() => setRollbackTarget(null)}>
              Cancel
            </Button>
            <Button onClick={handleConfirmRollback} disabled={rollingBack}>
              {rollingBack ? 'Rolling back...' : 'Confirm rollback'}
            </Button>
          </DialogFooter>
        </DialogContent>
      </Dialog>
    </div>
  );
}
