import { useState } from 'react';
import { Button } from '@cloudflare/kumo';
import { CheckIcon, CopyIcon } from '@phosphor-icons/react';
import { copyToClipboard } from '../utils/format';

interface CopyButtonProps {
  text: string;
  label?: string;
  size?: 'xs' | 'sm' | 'base';
  variant?: 'secondary' | 'ghost' | 'outline';
}

export function CopyButton({
  text,
  label = 'Copy',
  size = 'xs',
  variant = 'secondary',
}: CopyButtonProps) {
  const [copied, setCopied] = useState(false);

  const handleCopy = async (e: React.MouseEvent) => {
    e.stopPropagation();
    const ok = await copyToClipboard(text);
    if (ok) {
      setCopied(true);
      window.setTimeout(() => setCopied(false), 1600);
    }
  };

  if (!label) {
    return (
      <Button
        type="button"
        size={size}
        variant={variant}
        shape="square"
        aria-label={copied ? 'Copied' : 'Copy to clipboard'}
        icon={copied ? <CheckIcon size={13} className="text-kumo-success" /> : <CopyIcon size={13} />}
        onClick={handleCopy}
      />
    );
  }

  return (
    <Button
      type="button"
      size={size}
      variant={variant}
      icon={copied ? <CheckIcon size={13} className="text-kumo-success" /> : <CopyIcon size={13} />}
      onClick={handleCopy}
    >
      {copied ? 'Copied' : label}
    </Button>
  );
}
