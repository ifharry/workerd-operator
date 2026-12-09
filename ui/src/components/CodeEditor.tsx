import { useRef } from 'react';
import { Button, Text } from '@cloudflare/kumo';
import { UploadSimpleIcon } from '@phosphor-icons/react';

interface CodeEditorProps {
  value: string;
  onChange: (next: string) => void;
  minRows?: number;
  placeholder?: string;
  allowFileUpload?: boolean;
  onFileLoaded?: (filename: string, content: string) => void;
  readOnly?: boolean;
}

export function CodeEditor({
  value,
  onChange,
  minRows = 14,
  placeholder,
  allowFileUpload = false,
  onFileLoaded,
  readOnly = false,
}: CodeEditorProps) {
  const fileInputRef = useRef<HTMLInputElement>(null);
  const gutterRef = useRef<HTMLDivElement>(null);

  const lineCount = Math.max(minRows, value.split('\n').length);

  const handleKeyDown = (e: React.KeyboardEvent<HTMLTextAreaElement>) => {
    if (readOnly) return;
    if (e.key === 'Tab') {
      e.preventDefault();
      const target = e.currentTarget;
      const start = target.selectionStart;
      const end = target.selectionEnd;
      const next = value.slice(0, start) + '  ' + value.slice(end);
      onChange(next);
      window.requestAnimationFrame(() => {
        target.selectionStart = target.selectionEnd = start + 2;
      });
    }
  };

  const handleScroll = (e: React.UIEvent<HTMLTextAreaElement>) => {
    if (gutterRef.current) {
      gutterRef.current.scrollTop = e.currentTarget.scrollTop;
    }
  };

  const handleFileChange = (e: React.ChangeEvent<HTMLInputElement>) => {
    const file = e.target.files?.[0];
    if (!file) return;
    const reader = new FileReader();
    reader.onload = () => {
      const text = typeof reader.result === 'string' ? reader.result : '';
      onChange(text);
      onFileLoaded?.(file.name, text);
    };
    reader.readAsText(file);
    e.target.value = '';
  };

  const handleDrop = (e: React.DragEvent<HTMLDivElement>) => {
    if (!allowFileUpload || readOnly) return;
    e.preventDefault();
    const file = e.dataTransfer.files?.[0];
    if (!file) return;
    const reader = new FileReader();
    reader.onload = () => {
      const text = typeof reader.result === 'string' ? reader.result : '';
      onChange(text);
      onFileLoaded?.(file.name, text);
    };
    reader.readAsText(file);
  };

  return (
    <div
      onDragOver={(e) => {
        if (allowFileUpload) e.preventDefault();
      }}
      onDrop={handleDrop}
      className="grid gap-2"
    >
      {allowFileUpload && (
        <div className="flex flex-wrap items-center justify-between gap-2">
          <Text variant="secondary" size="xs">
            Supports ES Modules (<span className="font-mono text-[0.9em]">.js</span>,{' '}
            <span className="font-mono text-[0.9em]">.mjs</span>) — paste code or drop a file here
          </Text>
          <div>
            <input
              ref={fileInputRef}
              type="file"
              accept=".js,.mjs,.cjs,.ts,.txt"
              className="hidden"
              onChange={handleFileChange}
            />
            <Button
              type="button"
              size="xs"
              variant="secondary"
              icon={<UploadSimpleIcon size={13} />}
              onClick={() => fileInputRef.current?.click()}
            >
              Upload .js / .mjs
            </Button>
          </div>
        </div>
      )}
      <div className="flex overflow-hidden rounded-lg border border-kumo-line bg-kumo-recessed focus-within:ring-2 focus-within:ring-kumo-focus">
        <div
          ref={gutterRef}
          className="select-none overflow-hidden border-r border-kumo-line bg-kumo-elevated px-2.5 py-3 text-right font-mono text-xs leading-[1.6] text-kumo-subtle"
          style={{ minWidth: 42, maxHeight: minRows * 20.8 + 24 }}
        >
          {Array.from({ length: lineCount }, (_, idx) => (
            <div key={idx}>{idx + 1}</div>
          ))}
        </div>
        <textarea
          className="w-full resize-y border-none bg-transparent px-3.5 py-3 font-mono text-[13px] leading-[1.6] text-kumo-default outline-none"
          value={value}
          onChange={(e) => onChange(e.target.value)}
          onKeyDown={handleKeyDown}
          onScroll={handleScroll}
          rows={minRows}
          spellCheck={false}
          readOnly={readOnly}
          placeholder={placeholder}
        />
      </div>
    </div>
  );
}
