import { useState } from 'react';
import {
  Banner,
  Button,
  Input,
  Surface,
  Text,
} from '@cloudflare/kumo';
import {
  ArrowRightIcon,
  KeyIcon,
  ShieldCheckIcon,
  TerminalWindowIcon,
  WarningCircleIcon,
} from '@phosphor-icons/react';
import { api, isDemoMode } from '../api/client';
import type { AuthProvidersResponse, AuthUser, BrandingConfig } from '../api/types';
import type { ColorMode } from '../utils/theme';
import { BrandLogo } from './BrandLogo';

interface LoginPageProps {
  branding: BrandingConfig;
  colorMode: ColorMode;
  providers: AuthProvidersResponse | null;
  required?: boolean;
  nextUrl?: string;
  onSuccess: (user: AuthUser) => void;
  onCancel?: () => void;
}

export function LoginPage({
  branding,
  colorMode,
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

  const card = (
    <Surface className="w-full max-w-[440px] rounded-2xl px-7 py-6 shadow-md ring ring-kumo-line">
      <div className="grid gap-5">
        <div className="grid justify-items-center gap-2 text-center">
          <BrandLogo branding={branding} colorMode={colorMode} size="lg" showText={false} />
          <div className="grid gap-1">
            <Text as="h1" variant="heading" size="lg">
              Sign in to {branding.company_name || 'workerd-operator'}
            </Text>
            <Text variant="secondary" size="sm">
              {branding.tagline || 'Edge Workers Control Plane'}
            </Text>
          </div>
        </div>

        {error && (
          <Banner
            variant="error"
            size="sm"
            icon={<WarningCircleIcon size={16} weight="fill" />}
            title="Authentication failed"
            description={error}
          />
        )}

        {(oidc?.enabled || saml?.enabled) && (
          <div className="grid gap-2.5">
            {oidc?.enabled && (
              <Button
                type="button"
                variant="secondary"
                className="w-full justify-between"
                disabled={loading}
                onClick={() => handleSsoRedirect(oidc.login_url || '/auth/oidc/login', oidc.name || 'OIDC')}
              >
                <span className="inline-flex items-center gap-2">
                  <ShieldCheckIcon size={16} className="text-kumo-info" />
                  Sign in with {oidc.name || 'Okta / OIDC SSO'}
                </span>
                <ArrowRightIcon size={14} className="text-kumo-subtle" />
              </Button>
            )}

            {saml?.enabled && (
              <Button
                type="button"
                variant="secondary"
                className="w-full justify-between"
                disabled={loading}
                onClick={() => handleSsoRedirect(saml.login_url || '/auth/saml/login', saml.name || 'SAML')}
              >
                <span className="inline-flex items-center gap-2">
                  <KeyIcon size={16} className="text-kumo-brand" />
                  Sign in with {saml.name || 'SAML 2.0'}
                </span>
                <ArrowRightIcon size={14} className="text-kumo-subtle" />
              </Button>
            )}
          </div>
        )}

        {(oidc?.enabled || saml?.enabled) && showLocal && (
          <div className="flex items-center gap-3 text-xs text-kumo-subtle">
            <div className="h-px flex-1 bg-kumo-line" />
            <span>or sign in with local credentials</span>
            <div className="h-px flex-1 bg-kumo-line" />
          </div>
        )}

        {showLocal && (
          <form onSubmit={handleSubmit} className="grid gap-3.5">
            <Input
              label="Username or email"
              value={username}
              onChange={(e) => setUsername(e.target.value)}
              placeholder="admin"
              autoComplete="username"
              required
            />
            <Input
              label="Password"
              type="password"
              value={password}
              onChange={(e) => setPassword(e.target.value)}
              placeholder="••••••••"
              autoComplete="current-password"
              required
            />
            <Button type="submit" variant="primary" loading={loading} className="mt-1 w-full justify-center">
              Sign in
            </Button>
          </form>
        )}

        <div className="flex items-center justify-between gap-2 rounded-lg border border-kumo-hairline bg-kumo-elevated px-3.5 py-2.5">
          <div className="flex items-start gap-2 text-xs text-kumo-subtle">
            <span className="h-lh flex items-center text-kumo-brand">
              <TerminalWindowIcon size={14} />
            </span>
            <span>
              CLI users can authenticate tokenlessly with{' '}
              <span className="font-mono text-[0.9em] text-kumo-default">wrangler login</span>
            </span>
          </div>
          {!required && onCancel && (
            <Button type="button" size="xs" variant="ghost" onClick={onCancel}>
              Close
            </Button>
          )}
        </div>
      </div>
    </Surface>
  );

  if (!required) {
    return card;
  }

  return (
    <div className="flex min-h-screen items-center justify-center bg-kumo-canvas px-4 py-8">
      {card}
    </div>
  );
}
