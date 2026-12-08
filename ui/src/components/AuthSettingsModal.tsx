import { useEffect, useState } from 'react';
import {
  ExternalLink,
  KeyRound,
  LogOut,
  Plus,
  Shield,
  Trash2,
  UserPlus,
  Users,
  X,
} from 'lucide-react';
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
  const [tokenDays, setTokenDays] = useState(90);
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

  if (!open) return null;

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
      const res = await api.createToken(tokenName.trim(), tokenDays);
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

  const roleBadgeClass = (role: string) =>
    role === 'admin' ? 'badge-orange' : role === 'developer' ? 'badge-blue' : 'badge-slate';

  return (
    <div className="overlay-backdrop" onClick={onClose}>
      <div className="drawer" style={{ width: 'min(680px, 96vw)' }} onClick={(e) => e.stopPropagation()}>
        <div className="drawer-header">
          <div>
            <h2 className="card-title">
              <Shield size={17} color="#f6821f" />
              Account, Access Tokens &amp; SSO Settings
            </h2>
            <p className="card-subtitle">
              Manage your session, Personal API Tokens (PATs), local users, and Enterprise SSO
            </p>
          </div>
          <button type="button" className="btn btn-ghost btn-sm" onClick={onClose}>
            <X size={16} />
          </button>
        </div>

        <div style={{ padding: '0 22px', borderBottom: '1px solid var(--border-subtle)' }}>
          <div className="tabs-bar" style={{ borderBottom: 'none' }}>
            <button
              type="button"
              className={`tab-btn ${tab === 'profile' ? 'active' : ''}`}
              onClick={() => setTab('profile')}
            >
              <Shield size={14} /> Profile &amp; SSO
            </button>
            <button
              type="button"
              className={`tab-btn ${tab === 'tokens' ? 'active' : ''}`}
              onClick={() => setTab('tokens')}
            >
              <KeyRound size={14} /> API Tokens
            </button>
            {isAdmin && (
              <button
                type="button"
                className={`tab-btn ${tab === 'users' ? 'active' : ''}`}
                onClick={() => setTab('users')}
              >
                <Users size={14} /> Local Users
              </button>
            )}
          </div>
        </div>

        <div className="drawer-body">
          {/* TAB 1: PROFILE & SSO */}
          {tab === 'profile' && (
            <>
              <div className="binding-card">
                <div className="flex-between" style={{ flexWrap: 'wrap' }}>
                  <div>
                    <div className="flex-row">
                      <span style={{ fontWeight: 700, fontSize: 16 }}>
                        {user ? user.display_name || user.username : 'Anonymous (Auth Optional)'}
                      </span>
                      {user && <span className={`badge mono ${roleBadgeClass(user.role)}`}>{user.role}</span>}
                      {user && <span className="badge badge-slate mono">{user.provider}</span>}
                    </div>
                    <div className="text-xs text-muted mono" style={{ marginTop: 4 }}>
                      {user ? `${user.username} • ${user.email}` : 'Sign in with Local Credentials, Okta/OIDC, or SAML 2.0'}
                    </div>
                  </div>
                  {user ? (
                    <button type="button" className="btn btn-sm btn-danger" onClick={() => void handleLogout()}>
                      <LogOut size={13} /> Sign Out
                    </button>
                  ) : (
                    <button
                      type="button"
                      className="btn btn-sm btn-primary"
                      onClick={() => {
                        onClose();
                        onOpenLogin();
                      }}
                    >
                      Sign In
                    </button>
                  )}
                </div>

                {user?.groups && user.groups.length > 0 && (
                  <div className="flex-wrap" style={{ marginTop: 6 }}>
                    <span className="text-xs text-muted">Groups:</span>
                    {user.groups.map((g) => (
                      <span key={g} className="badge badge-purple mono">
                        {g}
                      </span>
                    ))}
                  </div>
                )}
              </div>

              {/* Configured Auth Providers Summary */}
              <div className="binding-card">
                <div style={{ fontWeight: 600, fontSize: 13.5 }}>Configured Identity Providers</div>
                <div style={{ display: 'flex', flexDirection: 'column', gap: 8 }}>
                  <div className="flex-between text-xs">
                    <span className="text-secondary">Auth Mode</span>
                    <span className="badge badge-blue mono">
                      {providers?.auth_mode || (providers?.auth_enabled ? 'required' : 'optional')}
                    </span>
                  </div>
                  <div className="flex-between text-xs">
                    <span className="text-secondary">Local Username &amp; Password</span>
                    <span className={`badge ${providers?.local !== false ? 'badge-green' : 'badge-slate'}`}>
                      {providers?.local !== false ? 'Enabled' : 'Disabled'}
                    </span>
                  </div>
                  <div className="flex-between text-xs">
                    <span className="text-secondary">OIDC / OAuth 2.0 ({providers?.oidc?.name || 'Okta'})</span>
                    <span className={`badge ${providers?.oidc?.enabled ? 'badge-green' : 'badge-slate'}`}>
                      {providers?.oidc?.enabled ? 'Enabled' : 'Not Configured'}
                    </span>
                  </div>
                  <div className="flex-between text-xs">
                    <span className="text-secondary">SAML 2.0 SP ({providers?.saml?.name || 'SAML'})</span>
                    <div className="flex-row">
                      <span className={`badge ${providers?.saml?.enabled ? 'badge-green' : 'badge-slate'}`}>
                        {providers?.saml?.enabled ? 'Enabled' : 'Not Configured'}
                      </span>
                      <a
                        href={providers?.saml?.metadata_url || '/auth/saml/metadata'}
                        target="_blank"
                        rel="noreferrer"
                        className="btn btn-xs"
                      >
                        SP Metadata XML <ExternalLink size={11} />
                      </a>
                    </div>
                  </div>
                </div>
              </div>

              {/* Optional Browser Bearer Token Override */}
              <div className="binding-card">
                <div style={{ fontWeight: 600, fontSize: 13.5 }}>Static API Bearer Token (Optional)</div>
                <p className="text-xs text-muted" style={{ margin: 0 }}>
                  When using session cookies or <code className="mono">wrangler login</code>, no manual token is needed. You can optionally store a static Bearer token here for API calls.
                </p>
                <div className="flex-row">
                  <input
                    type="password"
                    className="input mono"
                    value={manualToken}
                    onChange={(e) => setManualToken(e.target.value)}
                    placeholder="dev-token or wkd_pat_..."
                  />
                  <button
                    type="button"
                    className="btn btn-sm"
                    onClick={() => {
                      setApiToken(manualToken);
                      onNotify('success', manualToken.trim() ? 'Bearer token saved' : 'Bearer token cleared');
                    }}
                  >
                    Save
                  </button>
                </div>
              </div>
            </>
          )}

          {/* TAB 2: PERSONAL API TOKENS */}
          {tab === 'tokens' && (
            <>
              <form className="binding-card" onSubmit={handleCreateToken}>
                <div style={{ fontWeight: 600, fontSize: 13.5 }}>Create Personal API Token (PAT)</div>
                <div className="form-row">
                  <div className="field">
                    <label className="field-label">Token Name</label>
                    <input
                      className="input"
                      value={tokenName}
                      onChange={(e) => setTokenName(e.target.value)}
                      placeholder="ci-github-actions"
                      required
                    />
                  </div>
                  <div className="field">
                    <label className="field-label">Expires In (Days)</label>
                    <input
                      type="number"
                      min={1}
                      max={365}
                      className="input mono"
                      value={tokenDays}
                      onChange={(e) => setTokenDays(Number(e.target.value))}
                    />
                  </div>
                </div>
                <div style={{ display: 'flex', justifyContent: 'flex-end' }}>
                  <button type="submit" className="btn btn-primary btn-sm">
                    <Plus size={13} /> Generate Token
                  </button>
                </div>
              </form>

              {createdSecret && (
                <div
                  className="binding-card"
                  style={{ borderColor: 'rgba(16,185,129,0.45)', background: 'rgba(16,185,129,0.08)' }}
                >
                  <div className="flex-between">
                    <span style={{ fontWeight: 600, color: '#6ee7b7', fontSize: 13 }}>
                      New Token Secret (shown once — copy now)
                    </span>
                    <CopyButton text={createdSecret} label="Copy Token" />
                  </div>
                  <code className="mono text-xs" style={{ wordBreak: 'break-all', color: '#f8fafc' }}>
                    {createdSecret}
                  </code>
                </div>
              )}

              <div className="table-wrap" style={{ border: '1px solid var(--border-subtle)', borderRadius: 10 }}>
                <table className="data-table">
                  <thead>
                    <tr>
                      <th>Name</th>
                      <th>Prefix</th>
                      <th>Role</th>
                      <th>Last Used</th>
                      <th style={{ textAlign: 'right' }}>Revoke</th>
                    </tr>
                  </thead>
                  <tbody>
                    {tokens.length === 0 ? (
                      <tr>
                        <td colSpan={5} className="text-xs text-muted" style={{ textAlign: 'center', padding: 20 }}>
                          No Personal API Tokens issued yet.
                        </td>
                      </tr>
                    ) : (
                      tokens.map((t) => (
                        <tr key={t.id}>
                          <td style={{ fontWeight: 600 }}>{t.name}</td>
                          <td className="mono text-xs text-secondary">{t.prefix}•••</td>
                          <td>
                            <span className={`badge mono ${roleBadgeClass(t.role)}`}>{t.role}</span>
                          </td>
                          <td className="text-xs text-muted">{formatRelativeTime(t.last_used_at || t.created_at)}</td>
                          <td style={{ textAlign: 'right' }}>
                            <button
                              type="button"
                              className="btn btn-xs btn-danger"
                              onClick={() => void handleDeleteToken(t.id)}
                            >
                              <Trash2 size={12} />
                            </button>
                          </td>
                        </tr>
                      ))
                    )}
                  </tbody>
                </table>
              </div>
            </>
          )}

          {/* TAB 3: LOCAL USERS (ADMIN) */}
          {tab === 'users' && isAdmin && (
            <>
              <form className="binding-card" onSubmit={handleCreateUser}>
                <div style={{ fontWeight: 600, fontSize: 13.5 }}>Add Local User</div>
                <div className="form-row">
                  <div className="field">
                    <label className="field-label">Username</label>
                    <input
                      className="input mono"
                      value={newUsername}
                      onChange={(e) => setNewUsername(e.target.value)}
                      placeholder="bob"
                      required
                    />
                  </div>
                  <div className="field">
                    <label className="field-label">Email</label>
                    <input
                      type="email"
                      className="input"
                      value={newEmail}
                      onChange={(e) => setNewEmail(e.target.value)}
                      placeholder="bob@acme.io"
                    />
                  </div>
                </div>
                <div className="form-row-3">
                  <div className="field">
                    <label className="field-label">Display Name</label>
                    <input
                      className="input"
                      value={newDisplay}
                      onChange={(e) => setNewDisplay(e.target.value)}
                      placeholder="Bob Engineer"
                    />
                  </div>
                  <div className="field">
                    <label className="field-label">Password</label>
                    <input
                      type="password"
                      className="input"
                      value={newPassword}
                      onChange={(e) => setNewPassword(e.target.value)}
                      placeholder="••••••••"
                      required
                    />
                  </div>
                  <div className="field">
                    <label className="field-label">Role</label>
                    <select
                      className="select mono"
                      value={newRole}
                      onChange={(e) => setNewRole(e.target.value)}
                    >
                      <option value="admin">admin</option>
                      <option value="developer">developer</option>
                      <option value="viewer">viewer</option>
                    </select>
                  </div>
                </div>
                <div style={{ display: 'flex', justifyContent: 'flex-end' }}>
                  <button type="submit" className="btn btn-primary btn-sm">
                    <UserPlus size={13} /> Create User
                  </button>
                </div>
              </form>

              <div className="table-wrap" style={{ border: '1px solid var(--border-subtle)', borderRadius: 10 }}>
                <table className="data-table">
                  <thead>
                    <tr>
                      <th>User</th>
                      <th>Provider</th>
                      <th>Role</th>
                      <th style={{ textAlign: 'right' }}>Action</th>
                    </tr>
                  </thead>
                  <tbody>
                    {users.map((u) => (
                      <tr key={u.id}>
                        <td>
                          <div style={{ fontWeight: 600 }}>{u.display_name || u.username}</div>
                          <div className="text-xs text-muted mono">{u.username} • {u.email}</div>
                        </td>
                        <td>
                          <span className="badge badge-slate mono">{u.provider}</span>
                        </td>
                        <td>
                          <select
                            className="select mono"
                            style={{ padding: '4px 8px', width: 118, fontSize: 12 }}
                            value={u.role}
                            onChange={(e) => void handleRoleChange(u.id, e.target.value)}
                          >
                            <option value="admin">admin</option>
                            <option value="developer">developer</option>
                            <option value="viewer">viewer</option>
                          </select>
                        </td>
                        <td style={{ textAlign: 'right' }}>
                          <button
                            type="button"
                            className="btn btn-xs btn-danger"
                            disabled={u.id === user?.id}
                            onClick={() => void handleDeleteUser(u.id)}
                          >
                            <Trash2 size={12} />
                          </button>
                        </td>
                      </tr>
                    ))}
                  </tbody>
                </table>
              </div>
            </>
          )}
        </div>
      </div>
    </div>
  );
}
