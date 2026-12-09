import { useState } from 'react';
import type { BrandingConfig } from '../api/types';
import type { ColorMode } from '../utils/theme';

interface BrandLogoProps {
  branding: BrandingConfig;
  colorMode: ColorMode;
  size?: 'sm' | 'md' | 'lg';
  showText?: boolean;
  showTagline?: boolean;
  align?: 'left' | 'center';
}

export function BrandLogo({
  branding,
  colorMode,
  size = 'md',
  showText = true,
  showTagline = false,
  align = 'left',
}: BrandLogoProps) {
  const [imgError, setImgError] = useState(false);

  const logoSrc =
    (colorMode === 'dark' ? branding.logo_dark_url?.trim() || branding.logo_url?.trim() : branding.logo_url?.trim() || branding.logo_dark_url?.trim()) || '';

  const accent = branding.accent_color?.trim() || '#f6821f';
  const boxDim = size === 'sm' ? 'h-7 w-7 rounded-md' : size === 'lg' ? 'h-11 w-11 rounded-xl' : 'h-8 w-8 rounded-lg';
  const imgMaxH = size === 'sm' ? 'max-h-7 max-w-[140px]' : size === 'lg' ? 'max-h-11 max-w-[200px]' : 'max-h-8 max-w-[160px]';

  const emblem =
    logoSrc && !imgError ? (
      <img
        src={logoSrc}
        alt={branding.company_name || 'Company logo'}
        className={`${imgMaxH} w-auto shrink-0 rounded-md object-contain`}
        onError={() => setImgError(true)}
      />
    ) : (
      <span
        className={`${boxDim} inline-flex shrink-0 items-center justify-center text-white`}
        style={{ backgroundColor: accent }}
        aria-hidden="true"
      >
        <svg
          viewBox="0 0 24 24"
          className={size === 'sm' ? 'h-4 w-4' : size === 'lg' ? 'h-6 w-6' : 'h-4.5 w-4.5'}
          fill="none"
        >
          <path
            d="M13.2 3.5L6.2 13.3h5.1l-1.1 7.2 7.6-10.2h-5.2l.6-6.8z"
            fill="currentColor"
          />
        </svg>
      </span>
    );

  if (!showText) {
    return emblem;
  }

  if (align === 'center') {
    return (
      <div className="flex flex-col items-center gap-2.5 text-center">
        {emblem}
        <div className="grid gap-1">
          <span className="text-base font-semibold text-kumo-strong">
            {branding.company_name || 'workerd-operator'}
          </span>
          {showTagline && branding.tagline && (
            <span className="text-sm text-kumo-subtle">{branding.tagline}</span>
          )}
        </div>
      </div>
    );
  }

  return (
    <div className="flex min-w-0 items-center gap-2.5">
      {emblem}
      <div className="min-w-0">
        <div className="truncate text-sm font-semibold text-kumo-strong">
          {branding.company_name || 'workerd-operator'}
        </div>
        {showTagline && branding.tagline && (
          <div className="truncate text-xs text-kumo-subtle">{branding.tagline}</div>
        )}
      </div>
    </div>
  );
}
