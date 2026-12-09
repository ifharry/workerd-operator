import { useEffect, useRef, useState } from 'react';
import {
  Button,
  Dialog,
  Input,
  Banner,
  Surface,
  Text,
} from '@cloudflare/kumo';
import {
  ArrowCounterClockwiseIcon,
  FloppyDiskIcon,
  PaintBrushIcon,
  UploadSimpleIcon,
  WarningCircleIcon,
  XIcon,
} from '@phosphor-icons/react';
import type { BrandingConfig } from '../api/types';
import { DEFAULT_BRANDING } from '../api/types';
import type { ColorMode } from '../utils/theme';
import { BrandLogo } from './BrandLogo';

interface BrandingSettingsDialogProps {
  open: boolean;
  branding: BrandingConfig;
  colorMode: ColorMode;
  onOpenChange: (open: boolean) => void;
  onSave: (cfg: BrandingConfig) => Promise<void>;
}

const ACCENT_PRESETS = [
  { label: 'Cloudflare Orange', value: '#f6821f' },
  { label: 'Ocean Blue', value: '#2563eb' },
  { label: 'Emerald', value: '#059669' },
  { label: 'Violet', value: '#7c3aed' },
  { label: 'Crimson', value: '#dc2626' },
  { label: 'Slate', value: '#334155' },
];

const MAX_DATA_URI_BYTES = 512 * 1024;

export function BrandingSettingsDialog({
  open,
  branding,
  colorMode,
  onOpenChange,
  onSave,
}: BrandingSettingsDialogProps) {
  const [draft, setDraft] = useState<BrandingConfig>(branding);
  const [saving, setSaving] = useState(false);
  const [error, setError] = useState<string | null>(null);
  const lightFileRef = useRef<HTMLInputElement>(null);
  const darkFileRef = useRef<HTMLInputElement>(null);

  useEffect(() => {
    if (open) {
      setDraft(branding);
      setError(null);
    }
  }, [open, branding]);

  const handleFileUpload = (field: 'logo_url' | 'logo_dark_url', file: File | undefined) => {
    if (!file) return;
    if (file.size > MAX_DATA_URI_BYTES * 0.72) {
      setError('Logo file must be under 350 KB so its Base64 data URI stays within the 512 KiB API limit.');
      return;
    }
    const reader = new FileReader();
    reader.onload = () => {
      const result = typeof reader.result === 'string' ? reader.result : '';
      if (result.length > MAX_DATA_URI_BYTES) {
        setError('Encoded logo exceeds 512 KiB. Please use a smaller SVG/PNG or paste an HTTPS URL.');
        return;
      }
      setError(null);
      setDraft((prev) => ({ ...prev, [field]: result }));
    };
    reader.readAsDataURL(file);
  };

  const handleSubmit = async (e: React.FormEvent) => {
    e.preventDefault();
    setError(null);
    if (!draft.company_name.trim()) {
      setError('Company name is required.');
      return;
    }
    setSaving(true);
    try {
      await onSave({
        ...draft,
        company_name: draft.company_name.trim(),
        tagline: draft.tagline.trim(),
        primary_domain: draft.primary_domain.trim(),
        accent_color: draft.accent_color.trim() || '#f6821f',
        support_url: draft.support_url.trim(),
      });
      onOpenChange(false);
    } catch (err) {
      setError(err instanceof Error ? err.message : 'Failed to save branding settings');
    } finally {
      setSaving(false);
    }
  };

  return (
    <Dialog.Root open={open} onOpenChange={(next) => !saving && onOpenChange(next)}>
      <Dialog size="xl" className="max-h-[90vh] overflow-y-auto px-6 py-5">
        <form onSubmit={handleSubmit} className="grid gap-5">
          <div className="flex items-start justify-between gap-4">
            <div className="grid gap-1">
              <div className="flex items-center gap-2">
                <span className="h-lh flex items-center text-kumo-brand">
                  <PaintBrushIcon size={18} />
                </span>
                <Dialog.Title className="text-lg font-semibold text-kumo-strong">
                  Company branding settings
                </Dialog.Title>
              </div>
              <Dialog.Description className="text-sm text-kumo-subtle">
                Customize your organization logo, name, and single-domain edge branding across the console, login screen, and Wrangler OAuth consent.
              </Dialog.Description>
            </div>
            <Dialog.Close
              aria-label="Close"
              render={(props) => (
                <Button {...props} variant="ghost" size="sm" shape="square" aria-label="Close" icon={<XIcon size={16} />} />
              )}
            />
          </div>

          {error && (
            <Banner
              variant="error"
              size="sm"
              icon={<WarningCircleIcon size={16} weight="fill" />}
              title="Unable to save branding"
              description={error}
            />
          )}

          {/* Live Preview Strip */}
          <Surface className="rounded-xl p-1 ring ring-kumo-line">
            <div className="grid gap-3 rounded-lg bg-kumo-elevated px-4 py-3.5 sm:grid-cols-2">
              <div className="grid gap-1.5">
                <Text variant="secondary" size="xs">
                  Navigation preview ({colorMode} mode)
                </Text>
                <div className="flex items-center justify-between rounded-lg border border-kumo-line bg-kumo-base px-3.5 py-2.5">
                  <BrandLogo branding={draft} colorMode={colorMode} size="md" showText showTagline />
                </div>
              </div>
              <div className="grid gap-1.5">
                <Text variant="secondary" size="xs">
                  Login &amp; Wrangler OAuth preview
                </Text>
                <div className="flex items-center justify-center rounded-lg border border-kumo-line bg-kumo-base px-3.5 py-2.5">
                  <BrandLogo branding={draft} colorMode={colorMode} size="md" showText align="center" />
                </div>
              </div>
            </div>
          </Surface>

          <div className="grid gap-4 sm:grid-cols-2">
            <Input
              label="Company name"
              value={draft.company_name}
              onChange={(e) => setDraft((p) => ({ ...p, company_name: e.target.value }))}
              placeholder="Acme Edge Cloud"
              required
            />
            <Input
              label="Tagline"
              value={draft.tagline}
              onChange={(e) => setDraft((p) => ({ ...p, tagline: e.target.value }))}
              placeholder="Edge Workers Control Plane"
            />
          </div>

          <div className="grid gap-4 sm:grid-cols-2">
            <Input
              label="Primary global domain"
              value={draft.primary_domain}
              onChange={(e) => setDraft((p) => ({ ...p, primary_domain: e.target.value }))}
              placeholder="edge.workerd.local"
              className="font-mono text-[0.9em]"
            />
            <Input
              label="Support URL (optional)"
              value={draft.support_url}
              onChange={(e) => setDraft((p) => ({ ...p, support_url: e.target.value }))}
              placeholder="https://status.example.com"
            />
          </div>

          {/* Logo URL or File Upload */}
          <div className="grid gap-4 sm:grid-cols-2">
            <div className="grid gap-2">
              <Input
                label="Logo URL or data URI (light / default)"
                value={draft.logo_url}
                onChange={(e) => setDraft((p) => ({ ...p, logo_url: e.target.value }))}
                placeholder="https://example.com/logo.svg or upload below"
                className="font-mono text-[0.9em]"
              />
              <div className="flex items-center gap-2">
                <input
                  ref={lightFileRef}
                  type="file"
                  accept="image/svg+xml,image/png,image/jpeg,image/webp"
                  className="hidden"
                  onChange={(e) => {
                    handleFileUpload('logo_url', e.target.files?.[0]);
                    e.target.value = '';
                  }}
                />
                <Button
                  type="button"
                  size="sm"
                  variant="secondary"
                  icon={<UploadSimpleIcon size={14} />}
                  onClick={() => lightFileRef.current?.click()}
                >
                  Upload logo file
                </Button>
                {draft.logo_url && (
                  <Button
                    type="button"
                    size="sm"
                    variant="ghost"
                    onClick={() => setDraft((p) => ({ ...p, logo_url: '' }))}
                  >
                    Clear
                  </Button>
                )}
              </div>
            </div>

            <div className="grid gap-2">
              <Input
                label="Dark mode logo URL (optional)"
                value={draft.logo_dark_url}
                onChange={(e) => setDraft((p) => ({ ...p, logo_dark_url: e.target.value }))}
                placeholder="Falls back to default logo"
                className="font-mono text-[0.9em]"
              />
              <div className="flex items-center gap-2">
                <input
                  ref={darkFileRef}
                  type="file"
                  accept="image/svg+xml,image/png,image/jpeg,image/webp"
                  className="hidden"
                  onChange={(e) => {
                    handleFileUpload('logo_dark_url', e.target.files?.[0]);
                    e.target.value = '';
                  }}
                />
                <Button
                  type="button"
                  size="sm"
                  variant="secondary"
                  icon={<UploadSimpleIcon size={14} />}
                  onClick={() => darkFileRef.current?.click()}
                >
                  Upload dark logo
                </Button>
                {draft.logo_dark_url && (
                  <Button
                    type="button"
                    size="sm"
                    variant="ghost"
                    onClick={() => setDraft((p) => ({ ...p, logo_dark_url: '' }))}
                  >
                    Clear
                  </Button>
                )}
              </div>
            </div>
          </div>

          {/* Favicon & Accent Color */}
          <div className="grid gap-4 sm:grid-cols-2">
            <Input
              label="Favicon URL (optional)"
              value={draft.favicon_url}
              onChange={(e) => setDraft((p) => ({ ...p, favicon_url: e.target.value }))}
              placeholder="Defaults to uploaded logo"
              className="font-mono text-[0.9em]"
            />

            <div className="grid gap-1.5">
              <Text as="label" size="sm" bold>
                Accent color
              </Text>
              <div className="flex flex-wrap items-center gap-2">
                {ACCENT_PRESETS.map((preset) => (
                  <button
                    key={preset.value}
                    type="button"
                    title={preset.label}
                    onClick={() => setDraft((p) => ({ ...p, accent_color: preset.value }))}
                    className={`h-7 w-7 cursor-pointer rounded-md ring-2 ${
                      draft.accent_color.toLowerCase() === preset.value
                        ? 'ring-kumo-focus ring-offset-2 ring-offset-kumo-base'
                        : 'ring-kumo-line'
                    }`}
                    style={{ backgroundColor: preset.value }}
                  />
                ))}
                <Input
                  aria-label="Accent color hex"
                  size="sm"
                  value={draft.accent_color}
                  onChange={(e) => setDraft((p) => ({ ...p, accent_color: e.target.value }))}
                  className="w-28 font-mono text-[0.9em]"
                />
              </div>
            </div>
          </div>

          <div className="flex items-center justify-between gap-3 border-t border-kumo-line pt-4">
            <Button
              type="button"
              variant="ghost"
              size="sm"
              icon={<ArrowCounterClockwiseIcon size={14} />}
              onClick={() => setDraft({ ...DEFAULT_BRANDING })}
            >
              Reset defaults
            </Button>
            <div className="flex items-center gap-2">
              <Button type="button" variant="secondary" disabled={saving} onClick={() => onOpenChange(false)}>
                Cancel
              </Button>
              <Button
                type="submit"
                variant="primary"
                loading={saving}
                icon={<FloppyDiskIcon size={15} />}
              >
                Save branding
              </Button>
            </div>
          </div>
        </form>
      </Dialog>
    </Dialog.Root>
  );
}
