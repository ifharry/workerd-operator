import { useState } from 'react';
import {
  ArrowRight,
  KeyRound,
  Lock,
  ShieldCheck,
  Terminal,
  User,
  Zap,
} from 'lucide-react';
import { api, isDemoMode } from '../api/client';
import type { AuthProvidersResponse, AuthUser } from '../api/types';

interface LoginPageProps {
  providers: AuthProvidersResponse | null;
  required?: boolean;
  nextUrl?: string;
  onSuccess: (user: AuthUser) => void;
  onCancel?: () => void;
}

export function LoginPage({
  providers,
  required = false,
  nextUrl = '/',
  onSuccess,
  onCancel,
}: LoginPageProps) {
  const [username, setUsername] = useState(isDemoMode() ? 'admin' : '');
  const [password, setPassword] = useState(isDemoMode() ? 'admin' : '');
  const [loading, setLoading] = useState(false);
  const [error, setError] = useState<string | null>(null);

  const showLocal = providers ? providers.local : true;
  const oidc = providers?.oidc;
  const saml = providers?.saml;

  const handleSubmit = async (e: React.FormEvent) => {
    e.preventDefault();
    setError(null);
    setLoading(true);
    try {
      const user = await api.login(username.trim(), password);
      onSuccess(user);
    } catch (err) {
      setError(err instanceof Error ? err.message : 'Invalid username or password');
    } finally {
      setLoading(false);
    }
  };

  const handleSsoRedirect = (url: string, label: string) => {
    if (isDemoMode()) {
      setLoading(true);
      api
        .login('admin', 'demo-sso')
        .then((u) => onSuccess({ ...u, provider: label.toLowerCase().includes('saml') ? 'saml' : 'oidc' }))
        .catch((err) => setError(String(err)))
        .finally(() => setLoading(false));
      return;
    }
    const target = `${url}${url.includes('?') ? '&' : '?'}next=${encodeURIComponent(nextUrl)}`;
    window.location.assign(target);
  };

  return (
    <div
      style={{
        minHeight: required ? '100vh' : undefined,
        display: 'flex',
        alignItems: 'center',
        justifyContent: 'center',
        padding: 24,
        background: required
          ? 'radial-gradient(ellipse at top, rgba(246,130,31,0.12), transparent 55%), var(--bg-canvas)'
          : undefined,
      }}
    >
      <div
        className="card"
        style={{
          width: 'min(440px, 100%)',
          boxShadow: 'var(--shadow-lg)',
          borderColor: 'var(--border-default)',
        }}
      >
        <div
          className="card-body"
          style={{ padding: '28px 26px', display: 'flex', flexDirection: 'column', gap: 18 }}
        >
          {/* Brand Header */}
          <div style={{ display: 'flex', flexDirection: 'column', alignItems: 'center', textAlign: 'center', gap: 10 }}>
            <div className="brand-mark" style={{ width: 44, height: 44, borderRadius: 12 }}>
              <Zap size={24} strokeWidth={2.4} />
            </div>
            <div>
              <h1 style={{ margin: 0, fontSize: 20, fontWeight: 700, letterSpacing: '-0.02em' }}>
                Sign in to workerd-operator
              </h1>
              <p className="text-sm text-secondary" style={{ margin: '4px 0 0' }}>
                Edge Workers Control Plane • Multi-POP Kubernetes Platform
              </p>
            </div>
          </div>

          {error && (
            <div
              className="banner-warn"
              style={{
                background: 'var(--rose-soft)',
                borderColor: 'rgba(244,63,94,0.35)',
                color: '#fda4af',
                padding: '9px 12px',
              }}
            >
              <span>{error}</span>
            </div>
          )}

          {/* Enterprise SSO Buttons (OIDC / Okta & SAML 2.0) */}
          {(oidc?.enabled || saml?.enabled) && (
            <div style={{ display: 'flex', flexDirection: 'column', gap: 9 }}>
              {oidc?.enabled && (
                <button
                  type="button"
                  className="btn"
                  style={{ width: '100%', padding: '10px 14px', justifyContent: 'space-between' }}
                  disabled={loading}
                  onClick={() => handleSsoRedirect(oidc.login_url || '/auth/oidc/login', oidc.name || 'OIDC')}
                >
                  <span className="flex-row">
                    <ShieldCheck size={16} color="#38bdf8" />
                    <span>Sign in with {oidc.name || 'Okta / OIDC SSO'}</span>
                  </span>
                  <ArrowRight size={14} color="#94a3b8" />
                </button>
              )}

              {saml?.enabled && (
                <button
                  type="button"
                  className="btn"
                  style={{ width: '100%', padding: '10px 14px', justifyContent: 'space-between' }}
                  disabled={loading}
                  onClick={() => handleSsoRedirect(saml.login_url || '/auth/saml/login', saml.name || 'SAML')}
                >
                  <span className="flex-row">
                    <KeyRound size={16} color="#a78bfa" />
                    <span>Sign in with {saml.name || 'SAML 2.0'}</span>
                  </span>
                  <ArrowRight size={14} color="#94a3b8" />
                </button>
              )}
            </div>
          )}

          {(oidc?.enabled || saml?.enabled) && showLocal && (
            <div
              style={{
                display: 'flex',
                alignItems: 'center',
                gap: 10,
                color: 'var(--text-muted)',
                fontSize: 11.5,
              }}
            >
              <div style={{ flex: 1, height: 1, background: 'var(--border-subtle)' }} />
              <span>OR SIGN IN WITH LOCAL CREDENTIALS</span>
              <div style={{ flex: 1, height: 1, background: 'var(--border-subtle)' }} />
            </div>
          )}

          {/* Local Username & Password Form */}
          {showLocal && (
            <form onSubmit={handleSubmit} style={{ display: 'flex', flexDirection: 'column', gap: 12 }}>
              <div className="field">
                <label className="field-label">Username or Email</label>
                <div style={{ position: 'relative' }}>
                  <User
                    size={14}
                    style={{
                      position: 'absolute',
                      left: 11,
                      top: '50%',
                      transform: 'translateY(-50%)',
                      color: 'var(--text-muted)',
                    }}
                  />
                  <input
                    className="input"
                    style={{ paddingLeft: 34 }}
                    value={username}
                    onChange={(e) => setUsername(e.target.value)}
                    placeholder="admin"
                    autoComplete="username"
                    required
                  />
                </div>
              </div>

              <div className="field">
                <label className="field-label">Password</label>
                <div style={{ position: 'relative' }}>
                  <Lock
                    size={14}
                    style={{
                      position: 'absolute',
                      left: 11,
                      top: '50%',
                      transform: 'translateY(-50%)',
                      color: 'var(--text-muted)',
                    }}
                  />
                  <input
                    type="password"
                    className="input"
                    style={{ paddingLeft: 34 }}
                    value={password}
                    onChange={(e) => setPassword(e.target.value)}
                    placeholder="••••••••"
                    autoComplete="current-password"
                    required
                  />
                </div>
              </div>

              <button
                type="submit"
                className="btn btn-primary"
                style={{ width: '100%', padding: '10px 14px', marginTop: 4 }}
                disabled={loading}
              >
                {loading ? 'Signing in...' : 'Sign In'}
              </button>
            </form>
          )}

          <div
            style={{
              background: 'var(--bg-input)',
              border: '1px solid var(--border-subtle)',
              borderRadius: 8,
              padding: '10px 12px',
              display: 'flex',
              alignItems: 'center',
              justifyContent: 'space-between',
              gap: 10,
            }}
          >
            <div className="flex-row text-xs text-secondary">
              <Terminal size={14} color="#f6821f" />
              <span>
                CLI users can authenticate tokenlessly with <code className="mono">wrangler login</code>
              </span>
            </div>
            {!required && onCancel && (
              <button type="button" className="btn btn-xs btn-ghost" onClick={onCancel}>
                Close
              </button>
            )}
          </div>
        </div>
      </div>
    </div>
  );
}
