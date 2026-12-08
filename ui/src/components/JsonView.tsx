import { useMemo } from 'react';
import { CopyButton } from './CopyButton';

interface JsonViewProps {
  value: unknown;
  title?: string;
  maxHeight?: number;
}

function highlightJsonLine(line: string, idx: number) {
  // Simple tokenizer for keys, strings, numbers, booleans, null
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
    <div className="code-block">
      {title && (
        <div className="code-block-header">
          <span>{title}</span>
          <CopyButton text={formatted} />
        </div>
      )}
      <pre style={{ maxHeight, overflow: 'auto' }}>
        {lines.map((line, i) => (
          <div key={i}>{highlightJsonLine(line, i)}</div>
        ))}
      </pre>
    </div>
  );
}
