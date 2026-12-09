import { useMemo, useState } from 'react';
import { ExternalLink, Search } from 'lucide-react';
import type { BindingCatalogEntry } from '@/api/types';
import { CopyButton } from '@/components/CopyButton';
import { StatusDot } from '@/components/StatusDot';
import { Badge } from '@/components/ui/badge';
import { Button } from '@/components/ui/button';
import { Input } from '@/components/ui/input';
import {
  Select,
  SelectContent,
  SelectItem,
  SelectTrigger,
  SelectValue,
} from '@/components/ui/select';
import { Switch } from '@/components/ui/switch';
import {
  Table,
  TableBody,
  TableCell,
  TableHead,
  TableHeader,
  TableRow,
} from '@/components/ui/table';
import { cn } from '@/lib/utils';

export function BindingCatalogTable({
  catalog,
  mode = 'browse',
  excludeKeys = [],
  onSelect,
}: {
  catalog: BindingCatalogEntry[];
  mode?: 'browse' | 'pick';
  excludeKeys?: string[];
  onSelect?: (entry: BindingCatalogEntry) => void;
}) {
  const [search, setSearch] = useState('');
  const [category, setCategory] = useState('all');
  const [enabledOnly, setEnabledOnly] = useState(false);

  const categories = useMemo(() => {
    const set = new Set<string>();
    for (const item of catalog) set.add(item.category);
    return Array.from(set).sort();
  }, [catalog]);

  const filtered = useMemo(() => {
    const q = search.trim().toLowerCase();
    return catalog.filter((item) => {
      if (excludeKeys.includes(item.key)) return false;
      if (category !== 'all' && item.category !== category) return false;
      if (enabledOnly && !item.enabled) return false;
      if (!q) return true;
      return (
        item.name.toLowerCase().includes(q) ||
        item.key.toLowerCase().includes(q) ||
        item.description.toLowerCase().includes(q) ||
        item.category.toLowerCase().includes(q) ||
        item.toml_block.toLowerCase().includes(q) ||
        (item.downstream_provider || '').toLowerCase().includes(q)
      );
    });
  }, [catalog, excludeKeys, category, enabledOnly, search]);

  return (
    <div className="space-y-4">
      <div className="flex flex-wrap items-center justify-between gap-3">
        <div className="flex flex-wrap items-center gap-2.5">
          <div className="relative w-64">
            <Search className="pointer-events-none absolute left-2.5 top-2.5 h-4 w-4 text-muted-foreground" />
            <Input
              value={search}
              onChange={(e) => setSearch(e.target.value)}
              placeholder="Search bindings or providers..."
              className="pl-8"
            />
          </div>
          <Select value={category} onValueChange={setCategory}>
            <SelectTrigger className="w-44">
              <SelectValue placeholder="All categories" />
            </SelectTrigger>
            <SelectContent>
              <SelectItem value="all">All categories</SelectItem>
              {categories.map((c) => (
                <SelectItem key={c} value={c}>
                  {c}
                </SelectItem>
              ))}
            </SelectContent>
          </Select>
        </div>

        <label className="flex items-center gap-2 text-xs text-muted-foreground cursor-pointer">
          <Switch checked={enabledOnly} onCheckedChange={setEnabledOnly} />
          <span>Enabled only</span>
        </label>
      </div>

      <div className="rounded-lg border border-border bg-card overflow-hidden">
        <Table>
          <TableHeader>
            <TableRow className="hover:bg-transparent">
              <TableHead>Binding</TableHead>
              <TableHead>Category</TableHead>
              <TableHead>Wrangler</TableHead>
              {mode === 'browse' && <TableHead>Downstream</TableHead>}
              {mode === 'browse' && <TableHead className="text-right">Workers</TableHead>}
              <TableHead>Status</TableHead>
              <TableHead className="text-right">{mode === 'pick' ? 'Action' : ''}</TableHead>
            </TableRow>
          </TableHeader>
          <TableBody>
            {filtered.map((item) => {
              const needsDownstream = Boolean(item.requires_downstream && !item.downstream_configured);
              const disabled = !item.enabled;
              const unselectable = disabled || needsDownstream;
              const helmCmd = `--set ${item.helm_flag}=true`;
              return (
                <TableRow
                  key={item.key}
                  className={cn(
                    disabled && 'bg-muted/20',
                    mode === 'pick' && !unselectable && 'cursor-pointer'
                  )}
                  onClick={() => {
                    if (mode === 'pick' && !unselectable) onSelect?.(item);
                  }}
                >
                  <TableCell className="max-w-[220px]">
                    <div className="flex items-baseline gap-2 flex-wrap">
                      <span className="font-medium text-foreground whitespace-nowrap">
                        {item.name}
                      </span>
                      <code className="text-[11px] text-muted-foreground">{item.key}</code>
                    </div>
                    <p
                      className="mt-0.5 text-xs text-muted-foreground truncate"
                      title={
                        (disabled || needsDownstream) && item.downstream_hint
                          ? item.downstream_hint
                          : item.description
                      }
                    >
                      {(disabled || needsDownstream) && item.downstream_hint
                        ? item.downstream_hint
                        : item.description}
                    </p>
                  </TableCell>
                  <TableCell className="text-xs text-muted-foreground whitespace-nowrap">
                    {item.category}
                  </TableCell>
                  <TableCell>
                    <code className="inline-block max-w-[130px] truncate rounded bg-muted/70 px-1.5 py-0.5 text-[11px] text-foreground align-middle" title={item.toml_block}>
                      {item.toml_block}
                    </code>
                  </TableCell>
                  {mode === 'browse' && (
                    <TableCell className="whitespace-nowrap">
                      {item.requires_downstream ? (
                        item.downstream_configured ? (
                          <Badge variant="success">
                            Connected: {item.downstream_provider || item.backend}
                          </Badge>
                        ) : (
                          <Badge variant="warning">Downstream required</Badge>
                        )
                      ) : (
                        <span className="text-xs text-muted-foreground">
                          {item.backend || 'Built-in'}
                        </span>
                      )}
                    </TableCell>
                  )}
                  {mode === 'browse' && (
                    <TableCell className="text-right font-mono text-xs tabular-nums text-foreground">
                      {item.worker_count}
                    </TableCell>
                  )}
                  <TableCell className="max-w-[145px]">
                    <div className="flex flex-col gap-0.5">
                      <StatusDot
                        status={disabled ? 'muted' : needsDownstream ? 'warning' : 'enabled'}
                        label={disabled ? 'Disabled' : needsDownstream ? 'Needs config' : 'Enabled'}
                      />
                      {disabled && (
                        <div
                          className="flex items-center gap-1 min-w-0"
                          onClick={(e) => e.stopPropagation()}
                        >
                          <code
                            className="truncate text-[11px] text-muted-foreground"
                            title={helmCmd}
                          >
                            {helmCmd}
                          </code>
                          <CopyButton value={helmCmd} className="h-5 w-5 shrink-0" />
                        </div>
                      )}
                    </div>
                  </TableCell>
                  <TableCell className="text-right whitespace-nowrap" onClick={(e) => e.stopPropagation()}>
                    {mode === 'pick' ? (
                      <Button
                        size="sm"
                        variant={unselectable ? 'outline' : 'secondary'}
                        disabled={unselectable}
                        onClick={() => onSelect?.(item)}
                      >
                        {disabled ? 'Disabled' : needsDownstream ? 'Unconfigured' : 'Add'}
                      </Button>
                    ) : (
                      <div className="flex items-center justify-end gap-1">
                        {onSelect && !disabled && (
                          <Button
                            size="sm"
                            variant="ghost"
                            className="h-7 px-2 text-xs"
                            onClick={() => onSelect(item)}
                          >
                            Explore
                          </Button>
                        )}
                        {item.docs_url && (
                          <a
                            href={item.docs_url}
                            target="_blank"
                            rel="noreferrer"
                            className="inline-flex h-7 w-7 items-center justify-center rounded-md text-muted-foreground hover:bg-accent hover:text-foreground"
                            title={`Open ${item.name} documentation`}
                            aria-label={`Open ${item.name} documentation`}
                          >
                            <ExternalLink className="h-3.5 w-3.5" />
                          </a>
                        )}
                      </div>
                    )}
                  </TableCell>
                </TableRow>
              );
            })}
            {filtered.length === 0 && (
              <TableRow>
                <TableCell colSpan={7} className="py-8 text-center text-xs text-muted-foreground">
                  No bindings match the current filter.
                </TableCell>
              </TableRow>
            )}
          </TableBody>
        </Table>
      </div>
    </div>
  );
}
