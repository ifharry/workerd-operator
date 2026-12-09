import { useMemo, useState } from 'react';
import { MoreHorizontal, Plus, Search, Trash2, Settings, ExternalLink } from 'lucide-react';
import type { WorkerSummary } from '@/api/types';
import { StatusDot } from '@/components/StatusDot';
import { Button } from '@/components/ui/button';
import {
  DropdownMenu,
  DropdownMenuContent,
  DropdownMenuItem,
  DropdownMenuSeparator,
  DropdownMenuTrigger,
} from '@/components/ui/dropdown-menu';
import { Input } from '@/components/ui/input';
import {
  Table,
  TableBody,
  TableCell,
  TableHead,
  TableHeader,
  TableRow,
} from '@/components/ui/table';
import { formatNumber, formatRelativeTime } from '@/lib/utils';

function shortVersion(id: string | undefined): string {
  if (!id) return '—';
  return id.slice(0, 8);
}

function hostFromUrl(url: string): string {
  try {
    return new URL(url).host;
  } catch {
    return url.replace(/^https?:\/\//, '');
  }
}

export function WorkersPage({
  workers,
  loading,
  primaryDomain,
  onSelectWorker,
  onCreateWorker,
  onDeleteWorker,
}: {
  workers: WorkerSummary[];
  loading: boolean;
  primaryDomain: string;
  onSelectWorker: (name: string, tab?: string) => void;
  onCreateWorker: () => void;
  onDeleteWorker: (name: string) => void;
}) {
  const [search, setSearch] = useState('');

  const filtered = useMemo(() => {
    const q = search.trim().toLowerCase();
    if (!q) return workers;
    return workers.filter(
      (w) =>
        w.name.toLowerCase().includes(q) ||
        w.custom_domains.some((d) => d.hostname.toLowerCase().includes(q)) ||
        w.routes.some((r) => r.pattern.toLowerCase().includes(q))
    );
  }, [workers, search]);

  return (
    <div className="space-y-6">
      <div className="flex flex-wrap items-center justify-between gap-4">
        <div>
          <h1 className="text-xl font-semibold tracking-tight text-foreground">Workers</h1>
          <p className="mt-0.5 text-xs text-muted-foreground">
            {workers.length} {workers.length === 1 ? 'worker' : 'workers'} deployed on{' '}
            <span className="font-mono">{primaryDomain}</span>
          </p>
        </div>
        <Button onClick={onCreateWorker}>
          <Plus className="h-4 w-4" />
          Create Worker
        </Button>
      </div>

      <div className="flex items-center justify-between gap-3">
        <div className="relative w-full max-w-xs">
          <Search className="pointer-events-none absolute left-2.5 top-2.5 h-4 w-4 text-muted-foreground" />
          <Input
            value={search}
            onChange={(e) => setSearch(e.target.value)}
            placeholder="Filter by name, domain, or route..."
            className="pl-8"
          />
        </div>
      </div>

      {loading && workers.length === 0 ? (
        <div className="rounded-lg border border-border divide-y divide-border">
          {Array.from({ length: 4 }).map((_, i) => (
            <div key={i} className="flex items-center justify-between px-4 py-3.5">
              <div className="h-4 w-44 rounded bg-muted animate-pulse" />
              <div className="h-4 w-24 rounded bg-muted animate-pulse" />
              <div className="h-4 w-32 rounded bg-muted animate-pulse" />
              <div className="h-4 w-20 rounded bg-muted animate-pulse" />
            </div>
          ))}
        </div>
      ) : filtered.length === 0 ? (
        <div className="rounded-lg border border-border bg-card px-6 py-12 text-center">
          <p className="text-sm font-medium text-foreground">
            {search ? `No workers match "${search}"` : 'No workers deployed yet'}
          </p>
          <p className="mt-1 text-xs text-muted-foreground">
            Create a Worker from the dashboard or deploy with{' '}
            <code className="rounded bg-muted px-1.5 py-0.5 text-foreground">wrangler deploy</code>.
          </p>
          {!search && (
            <div className="mt-4">
              <Button onClick={onCreateWorker}>
                <Plus className="h-4 w-4" />
                Create Worker
              </Button>
            </div>
          )}
        </div>
      ) : (
        <div className="rounded-lg border border-border bg-card overflow-hidden">
          <Table>
            <TableHeader>
              <TableRow className="hover:bg-transparent">
                <TableHead>Worker</TableHead>
                <TableHead>Status</TableHead>
                <TableHead>Domains &amp; routes</TableHead>
                <TableHead>Active isolates</TableHead>
                <TableHead className="text-right">Requests</TableHead>
                <TableHead>Compatibility</TableHead>
                <TableHead>Version</TableHead>
                <TableHead className="text-right">Last modified</TableHead>
                <TableHead className="w-10" />
              </TableRow>
            </TableHeader>
            <TableBody>
              {filtered.map((w) => {
                const activeIso = w.scaling_status?.active_isolates ?? w.ready_replicas ?? 1;
                const maxIso = w.scaling?.max_isolates ?? Math.max(10, w.replicas || 1);
                const maxReq = w.scaling?.max_requests_per_isolate ?? 50;
                const totalTriggers = w.custom_domains.length + w.routes.length;
                const primaryTrigger =
                  w.custom_domains[0]?.hostname || w.routes[0]?.pattern || null;

                return (
                  <TableRow
                    key={w.name}
                    className="cursor-pointer"
                    onClick={() => onSelectWorker(w.name, 'metrics')}
                  >
                    <TableCell>
                      <div className="font-medium text-foreground">{w.name}</div>
                      <div className="font-mono text-xs text-muted-foreground truncate max-w-[230px]">
                        {hostFromUrl(w.public_url)}
                      </div>
                    </TableCell>
                    <TableCell>
                      <StatusDot status={w.phase || 'Ready'} label={w.phase || 'Ready'} />
                    </TableCell>
                    <TableCell>
                      {primaryTrigger ? (
                        <div className="flex items-center gap-1.5">
                          <span className="font-mono text-xs text-foreground truncate max-w-[200px]">
                            {primaryTrigger}
                          </span>
                          {totalTriggers > 1 && (
                            <span className="text-xs text-muted-foreground">
                              +{totalTriggers - 1}
                            </span>
                          )}
                        </div>
                      ) : (
                        <span className="text-xs text-muted-foreground">
                          {w.crons.length > 0
                            ? `${w.crons.length} cron ${w.crons.length === 1 ? 'trigger' : 'triggers'}`
                            : 'Subdomain only'}
                        </span>
                      )}
                    </TableCell>
                    <TableCell>
                      <div className="text-xs text-foreground tabular-nums">
                        <span className="font-medium">
                          {activeIso} / {maxIso}
                        </span>{' '}
                        <span className="text-muted-foreground">
                          (max {maxReq} req/isolate)
                        </span>
                      </div>
                    </TableCell>
                    <TableCell className="text-right font-mono text-xs tabular-nums text-foreground">
                      {formatNumber(w.scaling_status?.total_requests ?? w.requests_24h ?? 0)}
                    </TableCell>
                    <TableCell className="font-mono text-xs text-muted-foreground">
                      {w.compatibility_date || '2026-10-01'}
                    </TableCell>
                    <TableCell className="font-mono text-xs text-muted-foreground">
                      {shortVersion(w.active_version_id)}
                    </TableCell>
                    <TableCell className="text-right text-xs text-muted-foreground whitespace-nowrap">
                      {formatRelativeTime(w.updated_at)}
                    </TableCell>
                    <TableCell onClick={(e) => e.stopPropagation()}>
                      <DropdownMenu>
                        <DropdownMenuTrigger asChild>
                          <Button variant="ghost" size="icon" className="h-7 w-7">
                            <MoreHorizontal className="h-4 w-4" />
                            <span className="sr-only">Worker actions</span>
                          </Button>
                        </DropdownMenuTrigger>
                        <DropdownMenuContent align="end">
                          <DropdownMenuItem
                            onClick={() => onSelectWorker(w.name, 'code')}
                          >
                            <ExternalLink className="h-3.5 w-3.5 text-muted-foreground" />
                            Code &amp; Playground
                          </DropdownMenuItem>
                          <DropdownMenuItem
                            onClick={() => onSelectWorker(w.name, 'settings')}
                          >
                            <Settings className="h-3.5 w-3.5 text-muted-foreground" />
                            Settings
                          </DropdownMenuItem>
                          <DropdownMenuSeparator />
                          <DropdownMenuItem
                            className="text-destructive focus:text-destructive"
                            onClick={() => onDeleteWorker(w.name)}
                          >
                            <Trash2 className="h-3.5 w-3.5" />
                            Delete worker
                          </DropdownMenuItem>
                        </DropdownMenuContent>
                      </DropdownMenu>
                    </TableCell>
                  </TableRow>
                );
              })}
            </TableBody>
          </Table>
        </div>
      )}
    </div>
  );
}
