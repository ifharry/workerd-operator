import type { BrandingConfig } from '@/api/types';

export type ColorMode = 'light' | 'dark';

const MODE_STORAGE_KEY = 'workerd_theme';

export function getInitialColorMode(): ColorMode {
  if (typeof window !== 'undefined') {
    const q = new URLSearchParams(window.location.search).get('theme');
    if (q === 'dark' || q === 'light') return q;
  }
  if (typeof document !== 'undefined') {
    if (document.documentElement.classList.contains('dark')) return 'dark';
    const attr = document.documentElement.getAttribute('data-theme');
    if (attr === 'dark' || attr === 'light') return attr;
  }
  try {
    const saved = localStorage.getItem(MODE_STORAGE_KEY);
    if (saved === 'dark' || saved === 'light') return saved;
  } catch {
    // ignore
  }
  return 'light';
}

export function applyColorMode(mode: ColorMode): void {
  if (typeof document !== 'undefined') {
    if (mode === 'dark') {
      document.documentElement.classList.add('dark');
    } else {
      document.documentElement.classList.remove('dark');
    }
    document.documentElement.setAttribute('data-theme', mode);
  }
  try {
    localStorage.setItem(MODE_STORAGE_KEY, mode);
  } catch {
    // ignore
  }
}

export function applyBrandingToDocument(branding: BrandingConfig): void {
  if (typeof document === 'undefined') return;
  const company = branding.company_name?.trim() || 'workerd-operator';
  const tagline = branding.tagline?.trim() || 'Workers & Pages';
  document.title = `${company} — ${tagline}`;

  if (branding.accent_color && /^#[0-9a-fA-F]{3,8}$/.test(branding.accent_color.trim())) {
    document.documentElement.style.setProperty('--brand-accent', branding.accent_color.trim());
  }

  const faviconHref = branding.favicon_url?.trim() || branding.logo_url?.trim();
  if (faviconHref) {
    let link = document.querySelector<HTMLLinkElement>('link[rel="icon"]');
    if (!link) {
      link = document.createElement('link');
      link.rel = 'icon';
      document.head.appendChild(link);
    }
    link.href = faviconHref;
  }
}
