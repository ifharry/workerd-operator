import { useState } from 'react';
import { Play, Plus, Trash2 } from 'lucide-react';
import { api } from '@/api/client';
import type { WorkerDetail } from '@/api/types';
import { StatusDot } from '@/components/StatusDot';
import { Button } from '@/components/ui/button';
import {
  Dialog,
  DialogContent,
  DialogDescription,
  DialogFooter,
  DialogHeader,
  DialogTitle,
} from '@/components/ui/dialog';
import { Input } from '@/components/ui/input';
import { Label } from '@/components/ui/label';
import { Switch } from '@/components/ui/switch';
import { formatRelativeTime } from '@/lib/utils';

function describeCron(expr: string): string {
  const e = expr.trim();
  if (e === '* * * * *') return 'Every minute (UTC)';
  const minStep = e.match(/^\*\/(\d+) \* \* \* \*$/);
  if (minStep) return `Every ${minStep[1]} minutes (UTC)`;
  if (e === '0 * * * *') return 'Every hour on the hour (UTC)';
  if (e === '0 0 * * *') return 'Daily at 00:00 UTC';
  const daily = e.match(/^(\d+) (\d+) \* \* \*$/);
  if (daily) return `Daily at ${daily[2].padStart(2, '0')}:${daily[1].padStart(2, '0')} UTC`;
  return 'UTC schedule';
}

export function WorkerTriggersTab({
  worker,
  primaryDomain,
  onReload,
  notify,
}: {
  worker: WorkerDetail;
  primaryDomain: string;
  onReload: () => Promise<void>;
  notify: (type: 'success' | 'error' | 'info', title: string, detail?: string) => void;
}) {
  // Custom Domain modal state
  const [domainOpen, setDomainOpen] = useState(false);
  const [hostname, setHostname] = useState('');
  const [domainZone, setDomainZone] = useState('');
  const [tlsSecret, setTlsSecret] = useState('');
  const [overrideDns, setOverrideDns] = useState(false);
  const [savingDomain, setSavingDomain] = useState(false);

  // Custom Route modal state
  const [routeOpen, setRouteOpen] = useState(false);
  const [routePattern, setRoutePattern] = useState('');
  const [routeZone, setRouteZone] = useState('');
  const [routePriority, setRoutePriority] = useState('100');
  const [savingRoute, setSavingRoute] = useState(false);

  // Cron modal state
  const [cronOpen, setCronOpen] = useState(false);
  const [cronExpr, setCronExpr] = useState('*/5 * * * *');
  const [savingCron, setSavingCron] = useState(false);
  const [triggeringCron, setTriggeringCron] = useState<string | null>(null);

  const [togglingSubdomain, setTogglingSubdomain] = useState(false);
  const [confirmDeleteDomain, setConfirmDeleteDomain] = useState<string | null>(null);

  const handleAddDomain = async (e: React.FormEvent) => {
    e.preventDefault();
    if (!hostname.trim()) return;
    setSavingDomain(true);
    try {
      await api.addCustomDomain(worker.name, {
        hostname: hostname.trim().toLowerCase(),
        zone_name: domainZone.trim() || hostname.trim().split('.').slice(-2).join('.'),
        tls_secret_ref: tlsSecret.trim(),
        override_existing_dns: overrideDns,
      });
      setHostname('');
      setDomainZone('');
      setTlsSecret('');
      setOverrideDns(false);
      setDomainOpen(false);
      await onReload();
      notify('success', 'Custom domain added', `Requests to ${hostname.trim()} now route to ${worker.name}.`);
    } catch (err) {
      notify('error', 'Failed to add custom domain', err instanceof Error ? err.message : undefined);
    } finally {
      setSavingDomain(false);
    }
  };

  const handleDeleteDomain = async (host: string) => {
    try {
      await api.deleteCustomDomain(worker.name, host);
      setConfirmDeleteDomain(null);
      await onReload();
      notify('success', 'Custom domain removed', host);
    } catch (err) {
      notify('error', 'Failed to remove domain', err instanceof Error ? err.message : undefined);
    }
  };

  const handleAddRoute = async (e: React.FormEvent) => {
    e.preventDefault();
    if (!routePattern.trim()) return;
    setSavingRoute(true);
    try {
      await api.addCustomRoute(worker.name, {
        pattern: routePattern.trim(),
        zone_name: routeZone.trim(),
        priority: Number(routePriority) || 100,
      });
      setRoutePattern('');
      setRouteZone('');
      setRoutePriority('100');
      setRouteOpen(false);
      await onReload();
      notify('success', 'Route added', routePattern.trim());
    } catch (err) {
      notify('error', 'Failed to add route', err instanceof Error ? err.message : undefined);
    } finally {
      setSavingRoute(false);
    }
  };

  const handleDeleteRoute = async (id: string, pattern: string) => {
    try {
      await api.deleteCustomRoute(worker.name, id, pattern);
      await onReload();
      notify('success', 'Route removed', pattern);
    } catch (err) {
      notify('error', 'Failed to remove route', err instanceof Error ? err.message : undefined);
    }
  };

  const handleAddCron = async (e: React.FormEvent) => {
    e.preventDefault();
    const expr = cronExpr.trim();
    if (!expr) return;
    setSavingCron(true);
    try {
      const next = Array.from(new Set([...worker.crons, expr]));
      await api.updateCronTriggers(worker.name, next);
      setCronOpen(false);
      await onReload();
      notify('success', 'Cron trigger added', expr);
    } catch (err) {
      notify('error', 'Failed to update crons', err instanceof Error ? err.message : undefined);
    } finally {
      setSavingCron(false);
    }
  };

  const handleDeleteCron = async (expr: string) => {
    try {
      await api.updateCronTriggers(
        worker.name,
        worker.crons.filter((c) => c !== expr)
      );
      await onReload();
      notify('success', 'Cron trigger removed', expr);
    } catch (err) {
      notify('error', 'Failed to remove cron', err instanceof Error ? err.message : undefined);
    }
  };

  const handleTriggerCron = async (expr: string) => {
    setTriggeringCron(expr);
    try {
      const res = await api.triggerCronNow(worker.name, expr);
      notify(
        res.triggered ? 'success' : 'error',
        `Scheduled trigger executed (${res.status_code})`,
        `${expr} completed in ${res.duration_ms} ms`
      );
    } catch (err) {
      notify('error', 'Cron execution failed', err instanceof Error ? err.message : undefined);
    } finally {
      setTriggeringCron(null);
    }
  };

  const handleToggleSubdomain = async (enabled: boolean) => {
    setTogglingSubdomain(true);
    try {
      await api.updateWorkerSettings(worker.name, {
        ...worker.settings,
        subdomain_enabled: enabled,
      });
      await onReload();
      notify('success', enabled ? 'Default subdomain enabled' : 'Default subdomain disabled');
    } catch (err) {
      notify('error', 'Failed to update subdomain setting', err instanceof Error ? err.message : undefined);
    } finally {
      setTogglingSubdomain(false);
    }
  };

  return (
    <div className="max-w-4xl space-y-8">
      {/* 1. Custom Domains */}
      <section className="space-y-3">
        <div className="flex items-center justify-between gap-4">
          <div>
            <h3 className="text-sm font-semibold text-foreground">Custom Domains</h3>
            <p className="text-xs text-muted-foreground">
              Bind exact hostnames directly to this Worker with optional Kubernetes TLS Secrets.
            </p>
          </div>
          <Button variant="outline" size="sm" onClick={() => setDomainOpen(true)}>
            <Plus className="h-3.5 w-3.5" />
            Add Custom Domain
          </Button>
        </div>

        <div className="rounded-lg border border-border bg-card divide-y divide-border">
          {worker.custom_domains.length === 0 ? (
            <div className="px-4 py-6 text-xs text-muted-foreground">
              No custom domains attached. Add a hostname such as{' '}
              <code className="font-mono text-foreground">api.example.com</code>.
            </div>
          ) : (
            worker.custom_domains.map((d) => (
              <div key={d.id || d.hostname} className="flex flex-wrap items-center justify-between gap-3 px-4 py-3">
                <div className="min-w-0 space-y-0.5">
                  <div className="flex items-center gap-2.5">
                    <span className="font-mono text-sm font-medium text-foreground">{d.hostname}</span>
                    <StatusDot status={d.status || 'active'} label={d.status || 'Active'} />
                  </div>
                  <div className="flex flex-wrap items-center gap-3 text-xs text-muted-foreground">
                    <span>Zone: {d.zone_name || '—'}</span>
                    <span>TLS secret: {d.tls_secret_ref ? <code className="font-mono">{d.tls_secret_ref}</code> : 'Cluster default'}</span>
                    <span>Added {formatRelativeTime(d.created_at)}</span>
                  </div>
                </div>
                <Button
                  variant="ghost"
                  size="icon"
                  className="text-muted-foreground hover:text-destructive"
                  onClick={() => setConfirmDeleteDomain(d.hostname)}
                  title={`Delete custom domain ${d.hostname}`}
                  aria-label={`Delete custom domain ${d.hostname}`}
                >
                  <Trash2 className="h-4 w-4" />
                </Button>
              </div>
            ))
          )}
        </div>
      </section>

      {/* 2. Custom Routes */}
      <section className="space-y-3">
        <div className="flex items-center justify-between gap-4">
          <div>
            <h3 className="text-sm font-semibold text-foreground">Routes</h3>
            <p className="text-xs text-muted-foreground">
              Match wildcard host and path patterns in ascending priority order (lower priority wins).
            </p>
          </div>
          <Button variant="outline" size="sm" onClick={() => setRouteOpen(true)}>
            <Plus className="h-3.5 w-3.5" />
            Add Route
          </Button>
        </div>

        <div className="rounded-lg border border-border bg-card divide-y divide-border">
          {worker.routes.length === 0 ? (
            <div className="px-4 py-6 text-xs text-muted-foreground">
              No custom routes configured. Supports patterns like{' '}
              <code className="font-mono text-foreground">*.example.com/api/*</code>.
            </div>
          ) : (
            worker.routes.map((rt) => (
              <div key={rt.id || rt.pattern} className="flex flex-wrap items-center justify-between gap-3 px-4 py-3">
                <div className="min-w-0 space-y-0.5">
                  <div className="font-mono text-sm font-medium text-foreground">{rt.pattern}</div>
                  <div className="flex items-center gap-3 text-xs text-muted-foreground">
                    <span>Zone: {rt.zone_name || '—'}</span>
                    <span>Priority: {rt.priority}</span>
                  </div>
                </div>
                <Button
                  variant="ghost"
                  size="icon"
                  className="text-muted-foreground hover:text-destructive"
                  onClick={() => handleDeleteRoute(rt.id, rt.pattern)}
                  title={`Delete route ${rt.pattern}`}
                  aria-label={`Delete route ${rt.pattern}`}
                >
                  <Trash2 className="h-4 w-4" />
                </Button>
              </div>
            ))
          )}
        </div>
      </section>

      {/* 3. Default Subdomain */}
      <section className="space-y-3">
        <div>
          <h3 className="text-sm font-semibold text-foreground">Workers Subdomain</h3>
          <p className="text-xs text-muted-foreground">
            Route requests on the default cluster subdomain directly to this Worker.
          </p>
        </div>
        <div className="flex items-center justify-between gap-4 rounded-lg border border-border bg-card px-4 py-3.5">
          <div>
            <div className="font-mono text-sm text-foreground">
              {worker.name}.{primaryDomain}
            </div>
            <div className="text-xs text-muted-foreground">
              {worker.settings.subdomain_enabled
                ? 'Active on all healthy POPs'
                : 'Disabled — only Custom Domains and Routes will serve traffic'}
            </div>
          </div>
          <Switch
            checked={worker.settings.subdomain_enabled}
            disabled={togglingSubdomain}
            onCheckedChange={handleToggleSubdomain}
          />
        </div>
      </section>

      {/* 4. Cron Triggers */}
      <section className="space-y-3">
        <div className="flex items-center justify-between gap-4">
          <div>
            <h3 className="text-sm font-semibold text-foreground">Cron Triggers</h3>
            <p className="text-xs text-muted-foreground">
              Schedule periodic executions of the Worker&apos;s <code className="font-mono">scheduled()</code> handler.
            </p>
          </div>
          <Button variant="outline" size="sm" onClick={() => setCronOpen(true)}>
            <Plus className="h-3.5 w-3.5" />
            Add Cron Trigger
          </Button>
        </div>

        <div className="rounded-lg border border-border bg-card divide-y divide-border">
          {worker.crons.length === 0 ? (
            <div className="px-4 py-6 text-xs text-muted-foreground">
              No cron triggers configured.
            </div>
          ) : (
            worker.crons.map((expr) => (
              <div key={expr} className="flex items-center justify-between gap-3 px-4 py-3">
                <div className="flex items-center gap-3">
                  <code className="rounded bg-muted px-2 py-0.5 font-mono text-xs font-medium text-foreground">
                    {expr}
                  </code>
                  <span className="text-xs text-muted-foreground">{describeCron(expr)}</span>
                </div>
                <div className="flex items-center gap-1.5">
                  <Button
                    variant="outline"
                    size="sm"
                    disabled={triggeringCron === expr}
                    onClick={() => handleTriggerCron(expr)}
                  >
                    <Play className="h-3 w-3" />
                    {triggeringCron === expr ? 'Running...' : 'Trigger now'}
                  </Button>
                  <Button
                    variant="ghost"
                    size="icon"
                    className="text-muted-foreground hover:text-destructive"
                    onClick={() => handleDeleteCron(expr)}
                    title={`Delete cron trigger ${expr}`}
                    aria-label={`Delete cron trigger ${expr}`}
                  >
                    <Trash2 className="h-4 w-4" />
                  </Button>
                </div>
              </div>
            ))
          )}
        </div>
      </section>

      {/* 5. Queue Consumers */}
      <section className="space-y-3">
        <div>
          <h3 className="text-sm font-semibold text-foreground">Queue Consumers</h3>
          <p className="text-xs text-muted-foreground">
            Queues delivering batches to this Worker&apos;s <code className="font-mono">queue()</code> handler (configured via <code className="font-mono">[[queues.consumers]]</code>).
          </p>
        </div>
        <div className="rounded-lg border border-border bg-card divide-y divide-border">
          {(worker.queue_consumers ?? []).length === 0 ? (
            <div className="px-4 py-5 text-xs text-muted-foreground">
              No queue consumers attached to this Worker.
            </div>
          ) : (
            (worker.queue_consumers ?? []).map((q) => (
              <div key={q} className="flex items-center justify-between px-4 py-3">
                <span className="font-mono text-sm text-foreground">{q}</span>
                <StatusDot status="active" label="Subscribed" />
              </div>
            ))
          )}
        </div>
      </section>

      {/* Add Custom Domain Dialog */}
      <Dialog open={domainOpen} onOpenChange={setDomainOpen}>
        <DialogContent>
          <DialogHeader>
            <DialogTitle>Add Custom Domain</DialogTitle>
            <DialogDescription>
              Route an exact FQDN to <span className="font-mono">{worker.name}</span> across all POPs.
            </DialogDescription>
          </DialogHeader>
          <form onSubmit={handleAddDomain} className="space-y-4">
            <div className="space-y-1.5">
              <Label htmlFor="cd-host">Hostname</Label>
              <Input
                id="cd-host"
                value={hostname}
                onChange={(e) => setHostname(e.target.value)}
                placeholder="api.acme.example.com"
                className="font-mono"
                required
              />
            </div>
            <div className="space-y-1.5">
              <Label htmlFor="cd-zone">Zone name</Label>
              <Input
                id="cd-zone"
                value={domainZone}
                onChange={(e) => setDomainZone(e.target.value)}
                placeholder="acme.example.com"
                className="font-mono"
              />
            </div>
            <div className="space-y-1.5">
              <Label htmlFor="cd-tls">Kubernetes TLS Secret (optional)</Label>
              <Input
                id="cd-tls"
                value={tlsSecret}
                onChange={(e) => setTlsSecret(e.target.value)}
                placeholder="acme-api-tls"
                className="font-mono"
              />
            </div>
            <label className="flex items-center gap-2.5 text-xs text-muted-foreground cursor-pointer">
              <Switch checked={overrideDns} onCheckedChange={setOverrideDns} />
              <span>Override existing domain ownership if bound to another worker</span>
            </label>
            <DialogFooter>
              <Button type="button" variant="outline" onClick={() => setDomainOpen(false)}>
                Cancel
              </Button>
              <Button type="submit" disabled={savingDomain}>
                {savingDomain ? 'Adding...' : 'Add Custom Domain'}
              </Button>
            </DialogFooter>
          </form>
        </DialogContent>
      </Dialog>

      {/* Add Route Dialog */}
      <Dialog open={routeOpen} onOpenChange={setRouteOpen}>
        <DialogContent>
          <DialogHeader>
            <DialogTitle>Add Custom Route</DialogTitle>
            <DialogDescription>
              Bind a Cloudflare-style wildcard URL pattern to <span className="font-mono">{worker.name}</span>.
            </DialogDescription>
          </DialogHeader>
          <form onSubmit={handleAddRoute} className="space-y-4">
            <div className="space-y-1.5">
              <Label htmlFor="rt-pattern">Route pattern</Label>
              <Input
                id="rt-pattern"
                value={routePattern}
                onChange={(e) => setRoutePattern(e.target.value)}
                placeholder="*.acme.example.com/api/*"
                className="font-mono"
                required
              />
            </div>
            <div className="grid grid-cols-2 gap-3">
              <div className="space-y-1.5">
                <Label htmlFor="rt-zone">Zone name</Label>
                <Input
                  id="rt-zone"
                  value={routeZone}
                  onChange={(e) => setRouteZone(e.target.value)}
                  placeholder="acme.example.com"
                  className="font-mono"
                />
              </div>
              <div className="space-y-1.5">
                <Label htmlFor="rt-prio">Priority</Label>
                <Input
                  id="rt-prio"
                  type="number"
                  min={1}
                  max={10000}
                  value={routePriority}
                  onChange={(e) => setRoutePriority(e.target.value)}
                />
              </div>
            </div>
            <DialogFooter>
              <Button type="button" variant="outline" onClick={() => setRouteOpen(false)}>
                Cancel
              </Button>
              <Button type="submit" disabled={savingRoute}>
                {savingRoute ? 'Adding...' : 'Add Route'}
              </Button>
            </DialogFooter>
          </form>
        </DialogContent>
      </Dialog>

      {/* Confirm Delete Custom Domain Dialog */}
      <Dialog
        open={Boolean(confirmDeleteDomain)}
        onOpenChange={(o) => !o && setConfirmDeleteDomain(null)}
      >
        <DialogContent>
          <DialogHeader>
            <DialogTitle>Remove custom domain?</DialogTitle>
            <DialogDescription>
              Traffic to <code className="font-mono text-foreground">{confirmDeleteDomain}</code> will
              no longer route to <code className="font-mono text-foreground">{worker.name}</code>.
            </DialogDescription>
          </DialogHeader>
          <DialogFooter>
            <Button variant="outline" onClick={() => setConfirmDeleteDomain(null)}>
              Cancel
            </Button>
            <Button
              variant="destructive"
              onClick={() => confirmDeleteDomain && handleDeleteDomain(confirmDeleteDomain)}
            >
              Remove domain
            </Button>
          </DialogFooter>
        </DialogContent>
      </Dialog>

      {/* Add Cron Dialog */}
      <Dialog open={cronOpen} onOpenChange={setCronOpen}>
        <DialogContent>
          <DialogHeader>
            <DialogTitle>Add Cron Trigger</DialogTitle>
            <DialogDescription>
              Standard 5-field UTC cron expression (e.g. <code className="font-mono">*/5 * * * *</code>).
            </DialogDescription>
          </DialogHeader>
          <form onSubmit={handleAddCron} className="space-y-4">
            <div className="space-y-1.5">
              <Label htmlFor="cron-expr">Cron expression</Label>
              <Input
                id="cron-expr"
                value={cronExpr}
                onChange={(e) => setCronExpr(e.target.value)}
                placeholder="*/5 * * * *"
                className="font-mono"
                required
              />
            </div>
            <DialogFooter>
              <Button type="button" variant="outline" onClick={() => setCronOpen(false)}>
                Cancel
              </Button>
              <Button type="submit" disabled={savingCron}>
                {savingCron ? 'Saving...' : 'Add Trigger'}
              </Button>
            </DialogFooter>
          </form>
        </DialogContent>
      </Dialog>
    </div>
  );
}
