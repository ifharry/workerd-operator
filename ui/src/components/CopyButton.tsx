import { useState } from 'react';
import { Check, Copy } from 'lucide-react';
import { copyToClipboard } from '../utils/format';

interface CopyButtonProps {
  text: string;
  label?: string;
  size?: 'xs' | 'sm';
  className?: string;
}

export function CopyButton({ text, label = 'Copy', size = 'xs', className = '' }: CopyButtonProps) {
  const [copied, setCopied] = useState(false);

  const handleCopy = async (e: React.MouseEvent) => {
    e.stopPropagation();
    const ok = await copyToClipboard(text);
    if (ok) {
      setCopied(true);
      window.setTimeout(() => setCopied(false), 1600);
    }
  };

  return (
    <button
      type="button"
      onClick={handleCopy}
      className={`btn btn-${size} ${className}`}
      title="Copy to clipboard"
    >
      {copied ? <Check size={13} color="#10b981" /> : <Copy size={13} />}
      {label && <span>{copied ? 'Copied' : label}</span>}
    </button>
  );
}
