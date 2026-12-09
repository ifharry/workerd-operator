import { useState } from 'react';
import type { BrandingConfig } from '@/api/types';
import type { ColorMode } from '@/utils/theme';

export function BrandLogo({
  branding,
  colorMode = 'light',
  size = 24,
  className = '',
}: {
  branding: BrandingConfig;
  colorMode?: ColorMode;
  size?: number;
  className?: string;
}) {
  const [imgFailed, setImgFailed] = useState(false);
  const src =
    colorMode === 'dark' && branding.logo_dark_url?.trim()
      ? branding.logo_dark_url.trim()
      : branding.logo_url?.trim();
  const accent = branding.accent_color?.trim() || '#F6821F';

  if (src && !imgFailed) {
    return (
      <img
        src={src}
        alt={branding.company_name || 'Logo'}
        width={size}
        height={size}
        onError={() => setImgFailed(true)}
        className={`shrink-0 rounded-md object-contain ${className}`}
        style={{ width: size, height: size }}
      />
    );
  }

  return (
    <svg
      width={size}
      height={size}
      viewBox="0 0 32 32"
      fill="none"
      xmlns="http://www.w3.org/2000/svg"
      className={`shrink-0 ${className}`}
      aria-hidden="true"
    >
      <rect width="32" height="32" rx="7" fill={accent} />
      <path d="M17.8 6L9 17.8h6.4L14.2 26 23 14.2h-6.4L17.8 6z" fill="#18181b" />
    </svg>
  );
}
