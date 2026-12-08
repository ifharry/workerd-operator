import { useEffect, useState } from 'react';
import {
  CheckCircle2,
  ShieldCheck,
  Terminal,
  User,
  XCircle,
  Zap,
} from 'lucide-react';
import { api, isDemoMode } from '../api/client';
import { mockApi } from '../api/mock';
import type {
  AuthProvidersResponse,
  AuthUser,
  OAuthConsentRequestInfo,
} from '../api/types';
import { LoginPage } from './LoginPage';

interface OAuthConsentPageProps {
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
    <div
      style={{
        minHeight: '100vh',
        display: 'flex',
        alignItems: 'center',
        justifyContent: 'center',
        padding: 24,
        background:
          'radial-gradient(ellipse at top, rgba(246,130,31,0.14), transparent 55%), var(--bg-canvas)',
      }}
    >
      <div className="card" style={{ width: 'min(500px, 100%)', boxShadow: 'var(--shadow-lg)' }}>
        <div
          className="card-body"
          style={{ padding: '28px 26px', display: 'flex', flexDirection: 'column', gap: 18 }}
        >
          <div style={{ display: 'flex', flexDirection: 'column', alignItems: 'center', textAlign: 'center', gap: 10 }}>
            <div className="flex-row" style={{ gap: 12 }}>
              <div className="brand-mark" style={{ width: 42, height: 42, borderRadius: 11 }}>
                <Zap size={22} strokeWidth={2.4} />
              </div>
              <span className="text-muted mono">↔</span>
              <div
                style={{
                  width: 42,
                  height: 42,
                  borderRadius: 11,
                  background: 'var(--bg-surface-2)',
                  border: '1px solid var(--border-default)',
                  display: 'flex',
                  alignItems: 'center',
                  justifyContent: 'center',
                }}
              >
                <Terminal size={20} color="#38bdf8" />
              </div>
            </div>
            <div>
              <h1 style={{ margin: 0, fontSize: 20, fontWeight: 700 }}>
                Authorize {info?.client_name || 'Wrangler CLI'}
              </h1>
              <p className="text-sm text-secondary" style={{ margin: '4px 0 0' }}>
                OAuth 2.0 + PKCE authorization request for your cluster account
              </p>
            </div>
          </div>

          {loading ? (
            <div className="empty-state" style={{ padding: 24 }}>
              Loading authorization details...
            </div>
          ) : error ? (
            <div
              className="banner-warn"
              style={{
                background: 'var(--rose-soft)',
                borderColor: 'rgba(244,63,94,0.35)',
                color: '#fda4af',
              }}
            >
              <span>{error}</span>
            </div>
          ) : demoOutcome ? (
            <div style={{ display: 'flex', flexDirection: 'column', gap: 12 }}>
              <div
                className="banner-warn"
                style={{
                  background: demoOutcome.action === 'approve' ? 'var(--emerald-soft)' : 'var(--rose-soft)',
                  borderColor: demoOutcome.action === 'approve' ? 'rgba(16,185,129,0.35)' : 'rgba(244,63,94,0.35)',
                  color: demoOutcome.action === 'approve' ? '#6ee7b7' : '#fda4af',
                }}
              >
                <span>
                  {demoOutcome.action === 'approve'
                    ? 'Authorization approved! Wrangler CLI would now receive its PKCE authorization code.'
                    : 'Authorization denied.'}
                </span>
              </div>
              <div className="code-block">
                <div className="code-block-header">
                  <span>Redirect Target</span>
                </div>
                <pre>{demoOutcome.url}</pre>
              </div>
              {onExitDemo && (
                <button type="button" className="btn btn-primary" onClick={onExitDemo}>
                  Return to Dashboard
                </button>
              )}
            </div>
          ) : (
            <>
              {/* Authenticated user strip */}
              {effectiveUser && (
                <div
                  className="flex-between"
                  style={{
                    background: 'var(--bg-input)',
                    border: '1px solid var(--border-subtle)',
                    borderRadius: 10,
                    padding: '10px 14px',
                  }}
                >
                  <div className="flex-row">
                    <User size={15} color="#38bdf8" />
                    <div>
                      <div style={{ fontWeight: 600, fontSize: 13 }}>
                        {effectiveUser.display_name || effectiveUser.username}
                      </div>
                      <div className="text-xs text-muted mono">{effectiveUser.email}</div>
                    </div>
                  </div>
                  <span className="badge badge-orange mono">{effectiveUser.role}</span>
                </div>
              )}

              {/* Requested Scopes */}
              <div>
                <div className="text-xs text-muted" style={{ fontWeight: 600, textTransform: 'uppercase', marginBottom: 8 }}>
                  Requested Permissions ({info?.scopes?.length ?? 0})
                </div>
                <div
                  style={{
                    background: 'var(--bg-input)',
                    border: '1px solid var(--border-subtle)',
                    borderRadius: 10,
                    padding: '10px 14px',
                    display: 'flex',
                    flexDirection: 'column',
                    gap: 8,
                    maxHeight: 220,
                    overflowY: 'auto',
                  }}
                >
                  {(info?.scopes ?? []).map((scope) => (
                    <div key={scope} className="flex-row" style={{ alignItems: 'flex-start' }}>
                      <ShieldCheck size={14} color="#10b981" style={{ marginTop: 2, flexShrink: 0 }} />
                      <div>
                        <div className="mono text-xs" style={{ color: 'var(--text-primary)', fontWeight: 600 }}>
                          {scope}
                        </div>
                        {SCOPE_LABELS[scope] && (
                          <div className="text-xs text-muted">{SCOPE_LABELS[scope]}</div>
                        )}
                      </div>
                    </div>
                  ))}
                </div>
              </div>

              <div className="text-xs text-muted mono" style={{ wordBreak: 'break-all' }}>
                Callback: {info?.redirect_uri || 'http://localhost:8976/oauth/callback'}
              </div>

              <div className="form-row">
                <button
                  type="button"
                  className="btn btn-danger"
                  disabled={submitting !== null}
                  onClick={() => void handleDecision('deny')}
                >
                  <XCircle size={15} />
                  {submitting === 'deny' ? 'Denying...' : 'Deny'}
                </button>
                <button
                  type="button"
                  className="btn btn-primary"
                  disabled={submitting !== null}
                  onClick={() => void handleDecision('approve')}
                >
                  <CheckCircle2 size={15} />
                  {submitting === 'approve' ? 'Authorizing...' : 'Approve Access'}
                </button>
              </div>
            </>
          )}
        </div>
      </div>
    </div>
  );
}
