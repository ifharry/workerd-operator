import { useMemo } from 'react';
import { CopyButton } from './CopyButton';

interface JsonViewProps {
  value: unknown;
  title?: string;
  maxHeight?: number;
}

function highlightJsonLine(line: string, idx: number) {
  const regex = /("(\\u[a-zA-Z0-9]{4}|\\[^u]|[^\\"])*"(\s*:)?|\b(true|false|null)\b|-?\d+(?:\.\d*)?(?:[eE][+-]?\d+)?)/g;
  const parts: React.ReactNode[] = [];
  let lastIndex = 0;
  let match: RegExpExecArray | null;
  let keyIdx = 0;

  while ((match = regex.exec(line)) !== null) {
    if (match.index > lastIndex) {
      parts.push(line.slice(lastIndex, match.index));
    }
    const token = match[0];
    let cls = 'json-num';
    if (token.startsWith('"')) {
      cls = token.endsWith(':') ? 'json-key' : 'json-str';
    } else if (token === 'true' || token === 'false') {
      cls = 'json-bool';
    } else if (token === 'null') {
      cls = 'json-null';
    }
    parts.push(
      <span key={`${idx}-${keyIdx++}`} className={cls}>
        {token}
      </span>
    );
    lastIndex = match.index + token.length;
  }

  if (lastIndex < line.length) {
    parts.push(line.slice(lastIndex));
  }
  return parts;
}

export function JsonView({ value, title, maxHeight = 360 }: JsonViewProps) {
  const formatted = useMemo(() => {
    if (typeof value === 'string') {
      try {
        return JSON.stringify(JSON.parse(value), null, 2);
      } catch {
        return value;
      }
    }
    return JSON.stringify(value ?? null, null, 2);
  }, [value]);

  const lines = useMemo(() => formatted.split('\n'), [formatted]);

  return (
    <div className="overflow-hidden rounded-lg border border-kumo-line bg-kumo-recessed">
      {title && (
        <div className="flex items-center justify-between border-b border-kumo-line bg-kumo-elevated px-3.5 py-2">
          <span className="font-mono text-xs text-kumo-subtle">{title}</span>
          <CopyButton text={formatted} />
        </div>
      )}
      <pre
        className="m-0 overflow-auto px-3.5 py-3 font-mono text-[12.5px] leading-relaxed text-kumo-default"
        style={{ maxHeight }}
      >
        {lines.map((line, i) => (
          <div key={i}>{highlightJsonLine(line, i)}</div>
        ))}
      </pre>
    </div>
  );
}
