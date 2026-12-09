import { useEffect, useState } from 'react';
import { Terminal } from 'lucide-react';
import { api } from '@/api/client';
import type { BrandingConfig, OAuthConsentRequestInfo } from '@/api/types';
import { BrandLogo } from '@/components/BrandLogo';
import { Badge } from '@/components/ui/badge';
import { Button } from '@/components/ui/button';
import type { ColorMode } from '@/utils/theme';

export function OAuthConsentPage({
  requestId,
  branding,
  colorMode,
  onDone,
}: {
  requestId: string;
  branding: BrandingConfig;
  colorMode: ColorMode;
  onDone: () => void;
}) {
  const [info, setInfo] = useState<OAuthConsentRequestInfo | null>(null);
  const [submitting, setSubmitting] = useState(false);
  const [error, setError] = useState<string | null>(null);

  useEffect(() => {
    api
      .getOAuthConsent(requestId)
      .then(setInfo)
      .catch((err) => setError(err instanceof Error ? err.message : 'Invalid consent request'));
  }, [requestId]);

  const handleAction = async (action: 'approve' | 'deny') => {
    setSubmitting(true);
    try {
      const res = await api.submitOAuthConsent(requestId, action);
      if (res.redirect_url && res.redirect_url.startsWith('http')) {
        window.location.href = res.redirect_url;
      } else {
        onDone();
      }
    } catch (err) {
      setError(err instanceof Error ? err.message : 'Unable to complete authorization');
      setSubmitting(false);
    }
  };

  return (
    <div className="flex min-h-screen items-center justify-center bg-background p-6">
      <div className="w-full max-w-md rounded-lg border border-border bg-card p-6 space-y-5">
        <div className="flex items-center justify-center gap-4">
          <BrandLogo branding={branding} colorMode={colorMode} size={36} />
          <span className="text-xs text-muted-foreground">↔</span>
          <div className="flex h-9 w-9 items-center justify-center rounded-md border border-border bg-muted">
            <Terminal className="h-4 w-4 text-foreground" />
          </div>
        </div>

        <div className="text-center space-y-1">
          <h1 className="text-base font-semibold text-foreground">
            Authorize {info?.client_name || 'Wrangler CLI'}
          </h1>
          <p className="text-xs text-muted-foreground">
            {info?.user
              ? `Signed in as ${info.user.display_name} (${info.user.email})`
              : `Grant access to ${branding.company_name}`}
          </p>
        </div>

        {error && (
          <div className="rounded-md border border-destructive/30 bg-destructive/8 px-3 py-2 text-xs text-destructive">
            {error}
          </div>
        )}

        {info && (
          <div className="rounded-md border border-border bg-muted/30 p-3.5 space-y-2">
            <div className="text-xs font-medium text-foreground">Requested permissions</div>
            <div className="flex flex-wrap gap-1.5">
              {info.scopes.map((s) => (
                <Badge key={s} variant="outline" className="font-mono text-[11px]">
                  {s}
                </Badge>
              ))}
            </div>
            <div className="pt-1 font-mono text-[11px] text-muted-foreground truncate">
              Callback: {info.redirect_uri}
            </div>
          </div>
        )}

        <div className="flex items-center justify-end gap-2">
          <Button variant="outline" disabled={submitting} onClick={() => handleAction('deny')}>
            Deny
          </Button>
          <Button disabled={submitting || !info} onClick={() => handleAction('approve')}>
            {submitting ? 'Authorizing...' : 'Approve access'}
          </Button>
        </div>
      </div>
    </div>
  );
}
