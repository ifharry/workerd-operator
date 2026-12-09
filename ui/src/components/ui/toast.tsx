import { CheckCircle2, Info, X, AlertCircle } from 'lucide-react';
import { cn } from '@/lib/utils';

export interface ToastItem {
  id: string;
  type: 'success' | 'error' | 'info';
  title: string;
  detail?: string;
}

export function ToastViewport({
  toasts,
  onDismiss,
}: {
  toasts: ToastItem[];
  onDismiss: (id: string) => void;
}) {
  if (toasts.length === 0) return null;
  return (
    <div className="fixed bottom-4 right-4 z-[60] flex w-full max-w-sm flex-col gap-2 pointer-events-none">
      {toasts.map((t) => (
        <div
          key={t.id}
          className={cn(
            'pointer-events-auto flex items-start gap-2.5 rounded-lg border bg-card px-3.5 py-3 text-sm shadow-md',
            t.type === 'error'
              ? 'border-destructive/40'
              : t.type === 'success'
                ? 'border-emerald-500/35'
                : 'border-border'
          )}
        >
          {t.type === 'success' && (
            <CheckCircle2 className="mt-0.5 h-4 w-4 shrink-0 text-emerald-600 dark:text-emerald-400" />
          )}
          {t.type === 'error' && (
            <AlertCircle className="mt-0.5 h-4 w-4 shrink-0 text-destructive" />
          )}
          {t.type === 'info' && (
            <Info className="mt-0.5 h-4 w-4 shrink-0 text-muted-foreground" />
          )}
          <div className="min-w-0 flex-1">
            <div className="font-medium text-foreground leading-snug">{t.title}</div>
            {t.detail && (
              <div className="mt-0.5 text-xs text-muted-foreground leading-relaxed">{t.detail}</div>
            )}
          </div>
          <button
            type="button"
            onClick={() => onDismiss(t.id)}
            className="rounded p-0.5 text-muted-foreground hover:bg-accent hover:text-foreground cursor-pointer"
            aria-label="Dismiss notification"
          >
            <X className="h-3.5 w-3.5" />
          </button>
        </div>
      ))}
    </div>
  );
}
