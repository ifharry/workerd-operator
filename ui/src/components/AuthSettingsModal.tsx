import { useEffect, useState } from 'react';
import {
  Badge,
  Banner,
  Button,
  Dialog,
  Input,
  Select,
  Table,
  Tabs,
  Text,
} from '@cloudflare/kumo';
import {
  ArrowUpRightIcon,
  PlusIcon,
  ShieldCheckIcon,
  SignOutIcon,
  TrashIcon,
  UserPlusIcon,
  XIcon,
} from '@phosphor-icons/react';
import { api, getApiToken, setApiToken } from '../api/client';
import type {
  AuthProvidersResponse,
  AuthUser,
  PersonalAccessToken,
  UserRole,
} from '../api/types';
import { formatRelativeTime } from '../utils/format';
import { CopyButton } from './CopyButton';

interface AuthSettingsModalProps {
  open: boolean;
  user: AuthUser | null;
  providers: AuthProvidersResponse | null;
  onClose: () => void;
  onLoggedOut: () => void;
  onOpenLogin: () => void;
  onNotify: (type: 'success' | 'error' | 'info', title: string, detail?: string) => void;
}

export function AuthSettingsModal({
  open,
  user,
  providers,
  onClose,
  onLoggedOut,
  onOpenLogin,
  onNotify,
}: AuthSettingsModalProps) {
  const [tab, setTab] = useState<'profile' | 'tokens' | 'users'>('profile');

  // Personal API Tokens state
  const [tokens, setTokens] = useState<PersonalAccessToken[]>([]);
  const [tokenName, setTokenName] = useState('');
  const [tokenDays, setTokenDays] = useState('90');
  const [createdSecret, setCreatedSecret] = useState<string | null>(null);
  const [manualToken, setManualToken] = useState(() => getApiToken());

  // Local Users state (Admin)
  const [users, setUsers] = useState<AuthUser[]>([]);
  const [newUsername, setNewUsername] = useState('');
  const [newEmail, setNewEmail] = useState('');
  const [newDisplay, setNewDisplay] = useState('');
  const [newPassword, setNewPassword] = useState('');
  const [newRole, setNewRole] = useState<UserRole>('developer');

  const isAdmin = !user || user.role === 'admin';

  useEffect(() => {
    if (!open) return;
    setCreatedSecret(null);
    setManualToken(getApiToken());
    if (tab === 'tokens') {
      api.listTokens().then(setTokens).catch(() => setTokens([]));
    } else if (tab === 'users' && isAdmin) {
      api.listUsers().then(setUsers).catch(() => setUsers([]));
    }
  }, [open, tab, isAdmin]);

  const handleLogout = async () => {
    try {
      await api.logout();
      onLoggedOut();
      onClose();
      onNotify('info', 'Signed out');
    } catch (err) {
      onNotify('error', 'Logout failed', err instanceof Error ? err.message : String(err));
    }
  };

  const handleCreateToken = async (e: React.FormEvent) => {
    e.preventDefault();
    if (!tokenName.trim()) return;
    try {
      const res = await api.createToken(tokenName.trim(), Number(tokenDays) || 90);
      setCreatedSecret(res.secret);
      setTokenName('');
      setTokens((prev) => [res.token, ...prev]);
      onNotify('success', 'Personal API Token created', 'Copy the secret now — it will only be shown once.');
    } catch (err) {
      onNotify('error', 'Failed to create token', err instanceof Error ? err.message : String(err));
    }
  };

  const handleDeleteToken = async (id: string) => {
    try {
      await api.deleteToken(id);
      setTokens((prev) => prev.filter((t) => t.id !== id));
      onNotify('info', 'Token revoked');
    } catch (err) {
      onNotify('error', 'Failed to revoke token', err instanceof Error ? err.message : String(err));
    }
  };

  const handleCreateUser = async (e: React.FormEvent) => {
    e.preventDefault();
    if (!newUsername.trim() || !newPassword) return;
    try {
      const created = await api.createUser({
        username: newUsername.trim(),
        email: newEmail.trim() || `${newUsername.trim()}@workerd.local`,
        display_name: newDisplay.trim() || newUsername.trim(),
        password: newPassword,
        role: newRole,
      });
      setUsers((prev) => [...prev, created]);
      setNewUsername('');
      setNewEmail('');
      setNewDisplay('');
      setNewPassword('');
      onNotify('success', `User "${created.username}" created`, `Role: ${created.role}`);
    } catch (err) {
      onNotify('error', 'Failed to create user', err instanceof Error ? err.message : String(err));
    }
  };

  const handleRoleChange = async (id: string, role: UserRole) => {
    try {
      const updated = await api.updateUser(id, { role });
      setUsers((prev) => prev.map((u) => (u.id === id ? updated : u)));
      onNotify('success', `Updated role to ${role}`);
    } catch (err) {
      onNotify('error', 'Failed to update user', err instanceof Error ? err.message : String(err));
    }
  };

  const handleDeleteUser = async (id: string) => {
    try {
      await api.deleteUser(id);
      setUsers((prev) => prev.filter((u) => u.id !== id));
      onNotify('info', 'User deleted');
    } catch (err) {
      onNotify('error', 'Failed to delete user', err instanceof Error ? err.message : String(err));
    }
  };

  const roleVariant = (role: string): 'orange' | 'blue' | 'secondary' =>
    role === 'admin' ? 'orange' : role === 'developer' ? 'blue' : 'secondary';

  const tabItems = [
    { value: 'profile', label: 'Profile & SSO' },
    { value: 'tokens', label: 'API tokens' },
    ...(isAdmin ? [{ value: 'users', label: 'Local users' }] : []),
  ];

  return (
    <Dialog.Root open={open} onOpenChange={(next) => !next && onClose()}>
      <Dialog size="xl" className="max-h-[90vh] overflow-y-auto px-6 py-5">
        <div className="grid gap-5">
          <div className="flex items-start justify-between gap-4">
            <div className="grid gap-1">
              <div className="flex items-center gap-2">
                <span className="h-lh flex items-center text-kumo-brand">
                  <ShieldCheckIcon size={18} />
                </span>
                <Dialog.Title className="text-lg font-semibold text-kumo-strong">
                  Account, access tokens &amp; SSO settings
                </Dialog.Title>
              </div>
              <Dialog.Description className="text-sm text-kumo-subtle">
                Manage your session, Personal API Tokens (PATs), RBAC users, and Enterprise SSO.
              </Dialog.Description>
            </div>
            <Dialog.Close
              aria-label="Close"
              render={(props) => (
                <Button {...props} variant="ghost" size="sm" shape="square" aria-label="Close" icon={<XIcon size={16} />} />
              )}
            />
          </div>

          <Tabs
            variant="underline"
            value={tab}
            onValueChange={(v) => setTab(v as 'profile' | 'tokens' | 'users')}
            tabs={tabItems}
          />

          {/* TAB 1: PROFILE & SSO */}
          {tab === 'profile' && (
            <div className="grid gap-4">
              <div className="grid gap-3 rounded-xl border border-kumo-line bg-kumo-elevated px-4 py-3.5">
                <div className="flex flex-wrap items-center justify-between gap-3">
                  <div className="grid gap-1">
                    <div className="flex flex-wrap items-center gap-2">
                      <Text as="span" variant="heading">
                        {user ? user.display_name || user.username : 'Anonymous (auth optional)'}
                      </Text>
                      {user && (
                        <Badge variant={roleVariant(user.role)} className="font-mono text-xs">
                          {user.role}
                        </Badge>
                      )}
                      {user && (
                        <Badge variant="secondary" className="font-mono text-xs">
                          {user.provider}
                        </Badge>
                      )}
                    </div>
                    <Text variant="mono-secondary">
                      {user
                        ? `${user.username} · ${user.email}`
                        : 'Sign in with Local Credentials, Okta/OIDC, or SAML 2.0'}
                    </Text>
                  </div>
                  {user ? (
                    <Button
                      size="sm"
                      variant="secondary-destructive"
                      icon={<SignOutIcon size={14} />}
                      onClick={() => void handleLogout()}
                    >
                      Sign out
                    </Button>
                  ) : (
                    <Button
                      size="sm"
                      variant="primary"
                      onClick={() => {
                        onClose();
                        onOpenLogin();
                      }}
                    >
                      Sign in
                    </Button>
                  )}
                </div>

                {user?.groups && user.groups.length > 0 && (
                  <div className="flex flex-wrap items-center gap-1.5">
                    <Text variant="secondary" size="xs">
                      Groups:
                    </Text>
                    {user.groups.map((g) => (
                      <Badge key={g} variant="purple" className="font-mono text-xs">
                        {g}
                      </Badge>
                    ))}
                  </div>
                )}
              </div>

              <div className="grid gap-2.5 rounded-xl border border-kumo-line bg-kumo-elevated px-4 py-3.5">
                <Text size="sm" bold>
                  Configured identity providers
                </Text>
                <div className="flex items-center justify-between text-xs">
                  <span className="text-kumo-subtle">Auth mode</span>
                  <Badge variant="blue" className="font-mono text-xs">
                    {providers?.auth_mode || (providers?.auth_enabled ? 'required' : 'optional')}
                  </Badge>
                </div>
                <div className="flex items-center justify-between text-xs">
                  <span className="text-kumo-subtle">Local username &amp; password</span>
                  <Badge variant={providers?.local !== false ? 'success' : 'secondary'}>
                    {providers?.local !== false ? 'Enabled' : 'Disabled'}
                  </Badge>
                </div>
                <div className="flex items-center justify-between text-xs">
                  <span className="text-kumo-subtle">OIDC / OAuth 2.0 ({providers?.oidc?.name || 'Okta'})</span>
                  <Badge variant={providers?.oidc?.enabled ? 'success' : 'secondary'}>
                    {providers?.oidc?.enabled ? 'Enabled' : 'Not configured'}
                  </Badge>
                </div>
                <div className="flex items-center justify-between gap-2 text-xs">
                  <span className="text-kumo-subtle">SAML 2.0 SP ({providers?.saml?.name || 'SAML'})</span>
                  <div className="flex items-center gap-2">
                    <Badge variant={providers?.saml?.enabled ? 'success' : 'secondary'}>
                      {providers?.saml?.enabled ? 'Enabled' : 'Not configured'}
                    </Badge>
                    <a
                      href={providers?.saml?.metadata_url || '/auth/saml/metadata'}
                      target="_blank"
                      rel="noreferrer"
                      className="inline-flex items-center gap-1 text-kumo-link hover:underline"
                    >
                      SP metadata XML <ArrowUpRightIcon size={11} />
                    </a>
                  </div>
                </div>
              </div>

              <div className="grid gap-2.5 rounded-xl border border-kumo-line bg-kumo-elevated px-4 py-3.5">
                <Text size="sm" bold>
                  Static API bearer token (optional)
                </Text>
                <Text variant="secondary" size="xs">
                  When using session cookies or <span className="font-mono text-[0.9em]">wrangler login</span>, no manual token is needed.
                </Text>
                <div className="flex items-center gap-2">
                  <div className="flex-1">
                    <Input
                      aria-label="Bearer token"
                      type="password"
                      size="sm"
                      className="font-mono text-[0.9em]"
                      value={manualToken}
                      onChange={(e) => setManualToken(e.target.value)}
                      placeholder="dev-token or wkd_pat_..."
                    />
                  </div>
                  <Button
                    size="sm"
                    variant="secondary"
                    onClick={() => {
                      setApiToken(manualToken);
                      onNotify('success', manualToken.trim() ? 'Bearer token saved' : 'Bearer token cleared');
                    }}
                  >
                    Save
                  </Button>
                </div>
              </div>
            </div>
          )}

          {/* TAB 2: PERSONAL API TOKENS */}
          {tab === 'tokens' && (
            <div className="grid gap-4">
              <form
                onSubmit={handleCreateToken}
                className="grid gap-3 rounded-xl border border-kumo-line bg-kumo-elevated px-4 py-3.5"
              >
                <Text size="sm" bold>
                  Create Personal API Token (PAT)
                </Text>
                <div className="grid gap-3 sm:grid-cols-3">
                  <div className="sm:col-span-2">
                    <Input
                      label="Token name"
                      size="sm"
                      value={tokenName}
                      onChange={(e) => setTokenName(e.target.value)}
                      placeholder="ci-github-actions"
                      required
                    />
                  </div>
                  <Input
                    label="Expires in (days)"
                    type="number"
                    min={1}
                    max={365}
                    size="sm"
                    className="font-mono text-[0.9em]"
                    value={tokenDays}
                    onChange={(e) => setTokenDays(e.target.value)}
                  />
                </div>
                <div className="flex justify-end">
                  <Button type="submit" size="sm" variant="primary" icon={<PlusIcon size={13} />}>
                    Generate token
                  </Button>
                </div>
              </form>

              {createdSecret && (
                <Banner
                  variant="default"
                  size="sm"
                  title="New token secret (shown once — copy now)"
                  description={
                    <span className="break-all font-mono text-xs">{createdSecret}</span>
                  }
                  action={<CopyButton text={createdSecret} label="Copy token" size="xs" />}
                />
              )}

              <div className="overflow-x-auto rounded-lg border border-kumo-line">
                <Table>
                  <Table.Header>
                    <Table.Row>
                      <Table.Head>Name</Table.Head>
                      <Table.Head>Prefix</Table.Head>
                      <Table.Head>Role</Table.Head>
                      <Table.Head>Last used</Table.Head>
                      <Table.Head className="text-right">Revoke</Table.Head>
                    </Table.Row>
                  </Table.Header>
                  <Table.Body>
                    {tokens.length === 0 ? (
                      <Table.Row>
                        <Table.Cell colSpan={5} className="py-6 text-center text-xs text-kumo-subtle">
                          No Personal API Tokens issued yet.
                        </Table.Cell>
                      </Table.Row>
                    ) : (
                      tokens.map((t) => (
                        <Table.Row key={t.id}>
                          <Table.Cell className="font-medium text-kumo-strong">{t.name}</Table.Cell>
                          <Table.Cell className="font-mono text-xs text-kumo-subtle">{t.prefix}•••</Table.Cell>
                          <Table.Cell>
                            <Badge variant={roleVariant(t.role)} className="font-mono text-xs">
                              {t.role}
                            </Badge>
                          </Table.Cell>
                          <Table.Cell className="text-xs text-kumo-subtle">
                            {formatRelativeTime(t.last_used_at || t.created_at)}
                          </Table.Cell>
                          <Table.Cell className="text-right">
                            <Button
                              size="xs"
                              variant="secondary-destructive"
                              shape="square"
                              aria-label={`Revoke ${t.name}`}
                              icon={<TrashIcon size={12} />}
                              onClick={() => void handleDeleteToken(t.id)}
                            />
                          </Table.Cell>
                        </Table.Row>
                      ))
                    )}
                  </Table.Body>
                </Table>
              </div>
            </div>
          )}

          {/* TAB 3: LOCAL USERS */}
          {tab === 'users' && isAdmin && (
            <div className="grid gap-4">
              <form
                onSubmit={handleCreateUser}
                className="grid gap-3 rounded-xl border border-kumo-line bg-kumo-elevated px-4 py-3.5"
              >
                <Text size="sm" bold>
                  Add local user
                </Text>
                <div className="grid gap-3 sm:grid-cols-2">
                  <Input
                    label="Username"
                    size="sm"
                    className="font-mono text-[0.9em]"
                    value={newUsername}
                    onChange={(e) => setNewUsername(e.target.value)}
                    placeholder="bob"
                    required
                  />
                  <Input
                    label="Email"
                    type="email"
                    size="sm"
                    value={newEmail}
                    onChange={(e) => setNewEmail(e.target.value)}
                    placeholder="bob@acme.io"
                  />
                </div>
                <div className="grid gap-3 sm:grid-cols-3">
                  <Input
                    label="Display name"
                    size="sm"
                    value={newDisplay}
                    onChange={(e) => setNewDisplay(e.target.value)}
                    placeholder="Bob Engineer"
                  />
                  <Input
                    label="Password"
                    type="password"
                    size="sm"
                    value={newPassword}
                    onChange={(e) => setNewPassword(e.target.value)}
                    placeholder="••••••••"
                    required
                  />
                  <Select
                    label="Role"
                    size="sm"
                    value={newRole}
                    onValueChange={(v) => setNewRole((v ?? 'developer') as UserRole)}
                    items={{
                      admin: 'admin',
                      developer: 'developer',
                      viewer: 'viewer',
                    }}
                  />
                </div>
                <div className="flex justify-end">
                  <Button type="submit" size="sm" variant="primary" icon={<UserPlusIcon size={13} />}>
                    Create user
                  </Button>
                </div>
              </form>

              <div className="overflow-x-auto rounded-lg border border-kumo-line">
                <Table>
                  <Table.Header>
                    <Table.Row>
                      <Table.Head>User</Table.Head>
                      <Table.Head>Provider</Table.Head>
                      <Table.Head>Role</Table.Head>
                      <Table.Head className="text-right">Action</Table.Head>
                    </Table.Row>
                  </Table.Header>
                  <Table.Body>
                    {users.map((u) => (
                      <Table.Row key={u.id}>
                        <Table.Cell>
                          <div className="font-medium text-kumo-strong">{u.display_name || u.username}</div>
                          <div className="font-mono text-xs text-kumo-subtle">
                            {u.username} · {u.email}
                          </div>
                        </Table.Cell>
                        <Table.Cell>
                          <Badge variant="secondary" className="font-mono text-xs">
                            {u.provider}
                          </Badge>
                        </Table.Cell>
                        <Table.Cell>
                          <Select
                            aria-label={`Role for ${u.username}`}
                            size="xs"
                            className="w-32"
                            value={u.role}
                            onValueChange={(v) => v && void handleRoleChange(u.id, v)}
                            items={{
                              admin: 'admin',
                              developer: 'developer',
                              viewer: 'viewer',
                            }}
                          />
                        </Table.Cell>
                        <Table.Cell className="text-right">
                          <Button
                            size="xs"
                            variant="secondary-destructive"
                            shape="square"
                            disabled={u.id === user?.id}
                            aria-label={`Delete ${u.username}`}
                            icon={<TrashIcon size={12} />}
                            onClick={() => void handleDeleteUser(u.id)}
                          />
                        </Table.Cell>
                      </Table.Row>
                    ))}
                  </Table.Body>
                </Table>
              </div>
            </div>
          )}
        </div>
      </Dialog>
    </Dialog.Root>
  );
}
