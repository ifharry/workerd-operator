import { useEffect, useState } from 'react';
import type { BrandingConfig } from '@/api/types';
import { BrandLogo } from '@/components/BrandLogo';
import { Button } from '@/components/ui/button';
import {
  Dialog,
  DialogContent,
  DialogDescription,
  DialogFooter,
  DialogHeader,
  DialogTitle,
} from '@/components/ui/dialog';
import { Input } from '@/components/ui/input';
import { Label } from '@/components/ui/label';
import type { ColorMode } from '@/utils/theme';

const ACCENT_PRESETS = ['#F6821F', '#2563EB', '#059669', '#7C3AED', '#E11D48', '#18181B'];

export function BrandingSettingsDialog({
  open,
  onOpenChange,
  branding,
  colorMode,
  onSave,
}: {
  open: boolean;
  onOpenChange: (open: boolean) => void;
  branding: BrandingConfig;
  colorMode: ColorMode;
  onSave: (cfg: BrandingConfig) => Promise<void>;
}) {
  const [draft, setDraft] = useState<BrandingConfig>({ ...branding });
  const [saving, setSaving] = useState(false);

  useEffect(() => {
    if (open) setDraft({ ...branding });
  }, [open, branding]);

  const handleFileUpload = (e: React.ChangeEvent<HTMLInputElement>) => {
    const file = e.target.files?.[0];
    if (!file) return;
    const reader = new FileReader();
    reader.onload = () => {
      if (typeof reader.result === 'string') {
        setDraft((d) => ({ ...d, logo_url: reader.result as string }));
      }
    };
    reader.readAsDataURL(file);
  };

  const handleSubmit = async (e: React.FormEvent) => {
    e.preventDefault();
    setSaving(true);
    try {
      await onSave(draft);
      onOpenChange(false);
    } finally {
      setSaving(false);
    }
  };

  return (
    <Dialog open={open} onOpenChange={onOpenChange}>
      <DialogContent className="max-w-lg">
        <DialogHeader>
          <DialogTitle>Branding &amp; Platform Settings</DialogTitle>
          <DialogDescription>
            White-label the sidebar, login page, Wrangler OAuth consent screen, and primary domain.
          </DialogDescription>
        </DialogHeader>

        <form onSubmit={handleSubmit} className="space-y-4">
          <div className="flex items-center gap-3 rounded-md border border-border bg-muted/35 p-3">
            <BrandLogo branding={draft} colorMode={colorMode} size={28} />
            <div>
              <div className="text-sm font-semibold text-foreground">
                {draft.company_name || 'workerd-operator'}
              </div>
              <div className="text-xs text-muted-foreground">
                {draft.tagline || 'Workers & Pages'} · {draft.primary_domain || 'edge.workerd.local'}
              </div>
            </div>
          </div>

          <div className="grid grid-cols-1 gap-3 sm:grid-cols-2">
            <div className="space-y-1.5">
              <Label>Company name</Label>
              <Input
                value={draft.company_name}
                onChange={(e) => setDraft((d) => ({ ...d, company_name: e.target.value }))}
                required
              />
            </div>
            <div className="space-y-1.5">
              <Label>Primary Anycast domain</Label>
              <Input
                value={draft.primary_domain}
                onChange={(e) => setDraft((d) => ({ ...d, primary_domain: e.target.value }))}
                className="font-mono text-xs"
              />
            </div>
          </div>

          <div className="space-y-1.5">
            <Label>Logo URL or upload SVG/PNG</Label>
            <div className="flex gap-2">
              <Input
                value={draft.logo_url}
                onChange={(e) => setDraft((d) => ({ ...d, logo_url: e.target.value }))}
                placeholder="https://example.com/logo.svg"
                className="font-mono text-xs"
              />
              <label className="inline-flex h-9 shrink-0 cursor-pointer items-center rounded-md border border-input bg-background px-3 text-xs font-medium hover:bg-accent">
                Upload
                <input
                  type="file"
                  accept="image/svg+xml,image/png,image/webp"
                  onChange={handleFileUpload}
                  className="hidden"
                />
              </label>
            </div>
          </div>

          <div className="space-y-1.5">
            <Label>Accent color</Label>
            <div className="flex items-center gap-2">
              {ACCENT_PRESETS.map((hex) => (
                <button
                  key={hex}
                  type="button"
                  onClick={() => setDraft((d) => ({ ...d, accent_color: hex }))}
                  className={`h-6 w-6 rounded-full border cursor-pointer ${
                    draft.accent_color.toLowerCase() === hex.toLowerCase()
                      ? 'ring-2 ring-ring ring-offset-2 ring-offset-background'
                      : 'border-border'
                  }`}
                  style={{ backgroundColor: hex }}
                  title={hex}
                />
              ))}
              <Input
                value={draft.accent_color}
                onChange={(e) => setDraft((d) => ({ ...d, accent_color: e.target.value }))}
                className="ml-2 h-8 w-28 font-mono text-xs"
              />
            </div>
          </div>

          <div className="space-y-1.5">
            <Label>Support / Status URL (optional)</Label>
            <Input
              value={draft.support_url}
              onChange={(e) => setDraft((d) => ({ ...d, support_url: e.target.value }))}
              placeholder="https://status.example.com"
              className="font-mono text-xs"
            />
          </div>

          <DialogFooter>
            <Button type="button" variant="outline" onClick={() => onOpenChange(false)}>
              Cancel
            </Button>
            <Button type="submit" disabled={saving}>
              {saving ? 'Saving...' : 'Save branding'}
            </Button>
          </DialogFooter>
        </form>
      </DialogContent>
    </Dialog>
  );
}
