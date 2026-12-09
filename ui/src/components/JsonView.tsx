import { cn } from '@/lib/utils';

export function JsonView({ data, className }: { data: unknown; className?: string }) {
  let formatted = '';
  if (typeof data === 'string') {
    try {
      formatted = JSON.stringify(JSON.parse(data), null, 2);
    } catch {
      formatted = data;
    }
  } else {
    try {
      formatted = JSON.stringify(data, null, 2);
    } catch {
      formatted = String(data);
    }
  }

  return (
    <pre
      className={cn(
        'max-h-96 overflow-auto rounded-md border border-border bg-muted/35 p-3 font-mono text-xs leading-relaxed text-foreground whitespace-pre-wrap break-words',
        className
      )}
    >
      {formatted}
    </pre>
  );
}
