import { useRef } from 'react';
import { Upload } from 'lucide-react';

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
    >
      {allowFileUpload && (
        <div className="flex-between" style={{ marginBottom: 8 }}>
          <span className="text-xs text-muted">
            Supports ES Modules (.js, .mjs) — paste code or drop a file directly here
          </span>
          <div>
            <input
              ref={fileInputRef}
              type="file"
              accept=".js,.mjs,.cjs,.ts,.txt"
              style={{ display: 'none' }}
              onChange={handleFileChange}
            />
            <button
              type="button"
              className="btn btn-xs"
              onClick={() => fileInputRef.current?.click()}
            >
              <Upload size={13} />
              Upload .js / .mjs
            </button>
          </div>
        </div>
      )}
      <div className="editor-shell">
        <div
          ref={gutterRef}
          className="editor-gutter"
          style={{ maxHeight: minRows * 20.5 + 24 }}
        >
          {Array.from({ length: lineCount }, (_, idx) => (
            <div key={idx}>{idx + 1}</div>
          ))}
        </div>
        <textarea
          className="editor-textarea"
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
