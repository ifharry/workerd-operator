import { cn } from '@/lib/utils';

export function StatusDot({
  status,
  label,
  className,
}: {
  status: 'healthy' | 'warning' | 'error' | 'muted' | string;
  label?: string;
  className?: string;
}) {
  const s = status.toLowerCase();
  const color =
    s === 'ready' || s === 'healthy' || s === 'active' || s === 'ok' || s === 'enabled'
      ? 'bg-emerald-500'
      : s === 'deploying' || s === 'pending' || s === 'degraded' || s === 'warning'
        ? 'bg-amber-500'
        : s === 'failed' || s === 'error' || s === 'unreachable' || s === 'offline'
          ? 'bg-destructive'
          : 'bg-muted-foreground/50';

  return (
    <span className={cn('inline-flex items-center gap-1.5 text-xs text-foreground', className)}>
      <span className={cn('h-1.5 w-1.5 shrink-0 rounded-full', color)} />
      {label !== undefined ? <span>{label}</span> : <span className="capitalize">{status}</span>}
    </span>
  );
}
