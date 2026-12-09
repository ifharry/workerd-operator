import { useState } from 'react';
import { ShieldCheck } from 'lucide-react';
import { api } from '@/api/client';
import type { AuthProvidersResponse, AuthUser, BrandingConfig } from '@/api/types';
import { BrandLogo } from '@/components/BrandLogo';
import { Button } from '@/components/ui/button';
import { Input } from '@/components/ui/input';
import { Label } from '@/components/ui/label';
import { Separator } from '@/components/ui/separator';
import type { ColorMode } from '@/utils/theme';

export function LoginPage({
  branding,
  colorMode,
  providers,
  onSuccess,
  onCancel,
}: {
  branding: BrandingConfig;
  colorMode: ColorMode;
  providers: AuthProvidersResponse | null;
  onSuccess: (user: AuthUser) => void;
  onCancel?: () => void;
}) {
  const [username, setUsername] = useState('');
  const [password, setPassword] = useState('');
  const [submitting, setSubmitting] = useState(false);
  const [error, setError] = useState<string | null>(null);

  const handleSubmit = async (e: React.FormEvent) => {
    e.preventDefault();
    setSubmitting(true);
    setError(null);
    try {
      const user = await api.login(username.trim(), password);
      onSuccess(user);
    } catch (err) {
      setError(err instanceof Error ? err.message : 'Invalid credentials');
    } finally {
      setSubmitting(false);
    }
  };

  return (
    <div className="flex min-h-screen items-center justify-center bg-background p-6">
      <div className="w-full max-w-sm rounded-lg border border-border bg-card p-6 space-y-5">
        <div className="flex items-center gap-3">
          <BrandLogo branding={branding} colorMode={colorMode} size={32} />
          <div>
            <h1 className="text-base font-semibold text-foreground">{branding.company_name}</h1>
            <p className="text-xs text-muted-foreground">Sign in to Workers Control Plane</p>
          </div>
        </div>

        {(providers?.oidc.enabled || providers?.saml.enabled) && (
          <div className="space-y-2">
            {providers.oidc.enabled && (
              <Button variant="outline" className="w-full justify-center" asChild>
                <a href={providers.oidc.login_url}>
                  <ShieldCheck className="h-4 w-4 text-muted-foreground" />
                  Continue with {providers.oidc.name || 'Okta OIDC'}
                </a>
              </Button>
            )}
            {providers.saml.enabled && (
              <Button variant="outline" className="w-full justify-center" asChild>
                <a href={providers.saml.login_url}>
                  <ShieldCheck className="h-4 w-4 text-muted-foreground" />
                  Continue with {providers.saml.name || 'SAML 2.0 SSO'}
                </a>
              </Button>
            )}
            <div className="relative py-1">
              <Separator />
              <span className="absolute left-1/2 top-1/2 -translate-x-1/2 -translate-y-1/2 bg-card px-2 text-[11px] text-muted-foreground">
                or local account
              </span>
            </div>
          </div>
        )}

        <form onSubmit={handleSubmit} className="space-y-3.5">
          {error && (
            <div className="rounded-md border border-destructive/30 bg-destructive/8 px-3 py-2 text-xs text-destructive">
              {error}
            </div>
          )}
          <div className="space-y-1.5">
            <Label htmlFor="login-user">Username</Label>
            <Input
              id="login-user"
              value={username}
              onChange={(e) => setUsername(e.target.value)}
              placeholder="admin"
              autoComplete="username"
              required
            />
          </div>
          <div className="space-y-1.5">
            <Label htmlFor="login-pass">Password</Label>
            <Input
              id="login-pass"
              type="password"
              value={password}
              onChange={(e) => setPassword(e.target.value)}
              autoComplete="current-password"
              required
            />
          </div>
          <Button type="submit" className="w-full" disabled={submitting}>
            {submitting ? 'Signing in...' : 'Sign in'}
          </Button>
        </form>

        {onCancel && (
          <div className="text-center">
            <Button variant="link" size="sm" onClick={onCancel}>
              Return to dashboard
            </Button>
          </div>
        )}
      </div>
    </div>
  );
}
