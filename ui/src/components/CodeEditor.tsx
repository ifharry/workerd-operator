import { useMemo } from 'react';
import { cn } from '@/lib/utils';

export function CodeEditor({
  value,
  onChange,
  readOnly = false,
  minHeight = 320,
  className,
  placeholder,
}: {
  value: string;
  onChange?: (val: string) => void;
  readOnly?: boolean;
  minHeight?: number;
  className?: string;
  placeholder?: string;
}) {
  const lineCount = useMemo(() => Math.max(12, value.split('\n').length), [value]);

  return (
    <div
      className={cn(
        'relative flex w-full overflow-hidden rounded-md border border-input bg-muted/25 font-mono text-xs leading-5 focus-within:ring-2 focus-within:ring-ring',
        className
      )}
      style={{ minHeight }}
    >
      <div
        aria-hidden="true"
        className="select-none border-r border-border bg-muted/40 px-2.5 py-3 text-right text-muted-foreground/70"
      >
        {Array.from({ length: lineCount }, (_, i) => (
          <div key={i}>{i + 1}</div>
        ))}
      </div>
      <textarea
        value={value}
        onChange={(e) => onChange?.(e.target.value)}
        readOnly={readOnly}
        spellCheck={false}
        placeholder={placeholder}
        className="w-full flex-1 resize-y bg-transparent px-3 py-3 text-foreground outline-none"
        style={{ minHeight }}
      />
    </div>
  );
}
