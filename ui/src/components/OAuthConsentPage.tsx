import { useEffect, useState } from 'react';
import {
  Badge,
  Banner,
  Button,
  Surface,
  Text,
} from '@cloudflare/kumo';
import {
  ArrowsLeftRightIcon,
  CheckCircleIcon,
  ShieldCheckIcon,
  TerminalWindowIcon,
  UserCircleIcon,
  WarningCircleIcon,
  XCircleIcon,
} from '@phosphor-icons/react';
import { api, isDemoMode } from '../api/client';
import { mockApi } from '../api/mock';
import type {
  AuthProvidersResponse,
  AuthUser,
  BrandingConfig,
  OAuthConsentRequestInfo,
} from '../api/types';
import type { ColorMode } from '../utils/theme';
import { BrandLogo } from './BrandLogo';
import { LoginPage } from './LoginPage';

interface OAuthConsentPageProps {
  branding: BrandingConfig;
  colorMode: ColorMode;
  requestId: string;
  providers: AuthProvidersResponse | null;
  currentUser: AuthUser | null;
  onUserLoggedIn: (user: AuthUser) => void;
  onExitDemo?: () => void;
}

const SCOPE_LABELS: Record<string, string> = {
  'account:read': 'Read account details and cluster configuration',
  'user:read': 'Read your authenticated profile and email',
  'workers:write': 'Deploy, update, and delete Workers scripts & secrets',
  'workers_kv:write': 'Read and write Workers KV namespaces',
  'workers_r2:write': 'Manage R2 storage buckets and objects',
  'd1:write': 'Create and query D1 SQL databases',
  'workers_tail:read': 'Stream live Worker tail logs',
  'workers_scripts:write': 'Upload Worker bundles and versions',
  'workers_routes:write': 'Manage Worker routes and subdomains',
};

export function OAuthConsentPage({
  branding,
  colorMode,
  requestId,
  providers,
  currentUser,
  onUserLoggedIn,
  onExitDemo,
}: OAuthConsentPageProps) {
  const initialInfo = isDemoMode() ? mockApi.getOAuthConsentSync(requestId) : null;
  const [info, setInfo] = useState<OAuthConsentRequestInfo | null>(initialInfo);
  const [loading, setLoading] = useState(!initialInfo);
  const [submitting, setSubmitting] = useState<'approve' | 'deny' | null>(null);
  const [error, setError] = useState<string | null>(null);
  const [demoOutcome, setDemoOutcome] = useState<{ action: 'approve' | 'deny'; url: string } | null>(null);

  useEffect(() => {
    let active = true;
    setLoading(true);
    setError(null);
    api
      .getOAuthConsent(requestId)
      .then((res) => {
        if (active) setInfo(res);
      })
      .catch((err) => {
        if (active) setError(err instanceof Error ? err.message : 'Unable to load OAuth consent request');
      })
      .finally(() => {
        if (active) setLoading(false);
      });
    return () => {
      active = false;
    };
  }, [requestId, currentUser]);

  const effectiveUser = info?.user ?? currentUser;

  if (!loading && !effectiveUser && !error) {
    return (
      <LoginPage
        branding={branding}
        colorMode={colorMode}
        providers={providers}
        required
        nextUrl={window.location.pathname + window.location.search}
        onSuccess={(u) => onUserLoggedIn(u)}
      />
    );
  }

  const handleDecision = async (action: 'approve' | 'deny') => {
    setSubmitting(action);
    setError(null);
    try {
      const res = await api.submitOAuthConsent(requestId, action);
      if (isDemoMode()) {
        setDemoOutcome({ action, url: res.redirect_url });
      } else if (res.redirect_url) {
        window.location.assign(res.redirect_url);
      }
    } catch (err) {
      setError(err instanceof Error ? err.message : 'Failed to submit OAuth decision');
    } finally {
      setSubmitting(null);
    }
  };

  return (
    <div className="flex min-h-screen items-center justify-center bg-kumo-canvas px-4 py-8">
      <Surface className="w-full max-w-[500px] rounded-2xl px-7 py-6 shadow-md ring ring-kumo-line">
        <div className="grid gap-5">
          {/* Header with Company Logo <-> Wrangler CLI */}
          <div className="grid justify-items-center gap-3 text-center">
            <div className="flex items-center gap-3">
              <BrandLogo branding={branding} colorMode={colorMode} size="lg" showText={false} />
              <ArrowsLeftRightIcon size={18} className="text-kumo-subtle" />
              <span className="inline-flex h-11 w-11 items-center justify-center rounded-xl border border-kumo-line bg-kumo-elevated text-kumo-info">
                <TerminalWindowIcon size={22} />
              </span>
            </div>
            <div className="grid gap-1">
              <Text as="h1" variant="heading" size="lg">
                Authorize {info?.client_name || 'Wrangler CLI'}
              </Text>
              <Text variant="secondary" size="sm">
                OAuth 2.0 + PKCE authorization request for {branding.company_name || 'workerd-operator'}
              </Text>
            </div>
          </div>

          {loading ? (
            <div className="py-6 text-center">
              <Text variant="secondary">Loading authorization details...</Text>
            </div>
          ) : error ? (
            <Banner
              variant="error"
              size="sm"
              icon={<WarningCircleIcon size={16} weight="fill" />}
              title="Authorization error"
              description={error}
            />
          ) : demoOutcome ? (
            <div className="grid gap-3">
              <Banner
                variant={demoOutcome.action === 'approve' ? 'default' : 'error'}
                size="sm"
                title={demoOutcome.action === 'approve' ? 'Authorization approved' : 'Authorization denied'}
                description={
                  demoOutcome.action === 'approve'
                    ? 'Wrangler CLI would now receive its PKCE authorization code.'
                    : 'Access request was denied.'
                }
              />
              <div className="overflow-hidden rounded-lg border border-kumo-line bg-kumo-recessed">
                <div className="border-b border-kumo-line bg-kumo-elevated px-3.5 py-2 font-mono text-xs text-kumo-subtle">
                  Redirect target
                </div>
                <pre className="m-0 overflow-x-auto px-3.5 py-3 font-mono text-xs text-kumo-default">
                  {demoOutcome.url}
                </pre>
              </div>
              {onExitDemo && (
                <Button variant="primary" onClick={onExitDemo}>
                  Return to dashboard
                </Button>
              )}
            </div>
          ) : (
            <>
              {effectiveUser && (
                <div className="flex items-center justify-between gap-3 rounded-lg border border-kumo-line bg-kumo-elevated px-4 py-3">
                  <div className="flex items-center gap-2.5">
                    <UserCircleIcon size={20} className="text-kumo-info" />
                    <div>
                      <div className="text-sm font-medium text-kumo-strong">
                        {effectiveUser.display_name || effectiveUser.username}
                      </div>
                      <div className="font-mono text-xs text-kumo-subtle">{effectiveUser.email}</div>
                    </div>
                  </div>
                  <Badge variant="orange" className="font-mono text-xs">
                    {effectiveUser.role}
                  </Badge>
                </div>
              )}

              <div className="grid gap-2">
                <Text size="xs" bold>
                  Requested permissions ({info?.scopes?.length ?? 0})
                </Text>
                <div className="grid max-h-56 gap-2.5 overflow-y-auto rounded-lg border border-kumo-line bg-kumo-elevated px-4 py-3">
                  {(info?.scopes ?? []).map((scope) => (
                    <div key={scope} className="flex items-start gap-2">
                      <span className="h-lh flex items-center text-kumo-success">
                        <ShieldCheckIcon size={15} weight="fill" />
                      </span>
                      <div className="grid gap-0.5">
                        <span className="font-mono text-xs font-medium text-kumo-strong">{scope}</span>
                        {SCOPE_LABELS[scope] && (
                          <Text variant="secondary" size="xs">
                            {SCOPE_LABELS[scope]}
                          </Text>
                        )}
                      </div>
                    </div>
                  ))}
                </div>
              </div>

              <div className="break-all font-mono text-xs text-kumo-subtle">
                Callback: {info?.redirect_uri || 'http://localhost:8976/oauth/callback'}
              </div>

              <div className="grid grid-cols-2 gap-3 pt-1">
                <Button
                  type="button"
                  variant="secondary-destructive"
                  className="w-full justify-center"
                  loading={submitting === 'deny'}
                  disabled={submitting !== null}
                  icon={<XCircleIcon size={15} />}
                  onClick={() => void handleDecision('deny')}
                >
                  Deny
                </Button>
                <Button
                  type="button"
                  variant="primary"
                  className="w-full justify-center"
                  loading={submitting === 'approve'}
                  disabled={submitting !== null}
                  icon={<CheckCircleIcon size={15} />}
                  onClick={() => void handleDecision('approve')}
                >
                  Approve access
                </Button>
              </div>
            </>
          )}
        </div>
      </Surface>
    </div>
  );
}
