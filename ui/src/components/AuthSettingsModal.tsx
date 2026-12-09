import { useEffect, useState } from 'react';
import { Plus, Trash2 } from 'lucide-react';
import { api } from '@/api/client';
import type {
  AuthMeResponse,
  AuthProvidersResponse,
  AuthUser,
  PersonalAccessToken,
  UserRole,
} from '@/api/types';
import { CopyButton } from '@/components/CopyButton';
import { Badge } from '@/components/ui/badge';
import { Button } from '@/components/ui/button';
import {
  Dialog,
  DialogContent,
  DialogDescription,
  DialogHeader,
  DialogTitle,
} from '@/components/ui/dialog';
import { Input } from '@/components/ui/input';
import {
  Select,
  SelectContent,
  SelectItem,
  SelectTrigger,
  SelectValue,
} from '@/components/ui/select';
import {
  Table,
  TableBody,
  TableCell,
  TableHead,
  TableHeader,
  TableRow,
} from '@/components/ui/table';
import { Tabs, TabsContent, TabsList, TabsTrigger } from '@/components/ui/tabs';
import { formatRelativeTime } from '@/lib/utils';

export function AuthSettingsModal({
  open,
  onOpenChange,
  authMe,
  providers,
  notify,
}: {
  open: boolean;
  onOpenChange: (open: boolean) => void;
  authMe: AuthMeResponse | null;
  providers: AuthProvidersResponse | null;
  notify: (type: 'success' | 'error' | 'info', title: string, detail?: string) => void;
}) {
  const [tokens, setTokens] = useState<PersonalAccessToken[]>([]);
  const [users, setUsers] = useState<AuthUser[]>([]);
  const [tokenName, setTokenName] = useState('');
  const [newTokenSecret, setNewTokenSecret] = useState<string | null>(null);

  const [newUsername, setNewUsername] = useState('');
  const [newEmail, setNewEmail] = useState('');
  const [newPassword, setNewPassword] = useState('');
  const [newRole, setNewRole] = useState<UserRole>('developer');

  const isAdmin = !authMe?.auth_enabled || authMe?.user?.role === 'admin';

  useEffect(() => {
    if (!open) return;
    api.listTokens().then(setTokens).catch(() => setTokens([]));
    if (isAdmin) {
      api.listUsers().then(setUsers).catch(() => setUsers([]));
    }
  }, [open, isAdmin]);

  const handleCreateToken = async (e: React.FormEvent) => {
    e.preventDefault();
    if (!tokenName.trim()) return;
    try {
      const res = await api.createToken(tokenName.trim(), 90);
      setNewTokenSecret(res.secret);
      setTokenName('');
      setTokens(await api.listTokens());
      notify('success', 'API token created', 'Copy the secret now — it will not be shown again.');
    } catch (err) {
      notify('error', 'Failed to create token', err instanceof Error ? err.message : undefined);
    }
  };

  const handleCreateUser = async (e: React.FormEvent) => {
    e.preventDefault();
    if (!newUsername.trim() || !newPassword) return;
    try {
      await api.createUser({
        username: newUsername.trim(),
        email: newEmail.trim() || `${newUsername.trim()}@local`,
        display_name: newUsername.trim(),
        password: newPassword,
        role: newRole,
      });
      setNewUsername('');
      setNewEmail('');
      setNewPassword('');
      setUsers(await api.listUsers());
      notify('success', 'User created', newUsername.trim());
    } catch (err) {
      notify('error', 'Failed to create user', err instanceof Error ? err.message : undefined);
    }
  };

  return (
    <Dialog open={open} onOpenChange={onOpenChange}>
      <DialogContent className="max-w-2xl">
        <DialogHeader>
          <DialogTitle>Account, API Tokens &amp; Access</DialogTitle>
          <DialogDescription>
            Manage Personal Access Tokens for Wrangler CI/CD and local RBAC accounts.
          </DialogDescription>
        </DialogHeader>

        <Tabs defaultValue="tokens">
          <TabsList>
            <TabsTrigger value="tokens">API Tokens</TabsTrigger>
            <TabsTrigger value="profile">Session &amp; SSO</TabsTrigger>
            {isAdmin && <TabsTrigger value="users">Users ({users.length})</TabsTrigger>}
          </TabsList>

          <TabsContent value="tokens" className="space-y-4">
            <form onSubmit={handleCreateToken} className="flex gap-2">
              <Input
                value={tokenName}
                onChange={(e) => setTokenName(e.target.value)}
                placeholder="Token name (e.g. GitHub Actions)"
                required
              />
              <Button type="submit" size="sm">
                <Plus className="h-3.5 w-3.5" /> Create token
              </Button>
            </form>

            {newTokenSecret && (
              <div className="rounded-md border border-emerald-500/35 bg-emerald-500/8 p-3 space-y-1.5">
                <div className="text-xs font-medium text-foreground">
                  New token secret (copy once):
                </div>
                <div className="flex items-center justify-between gap-2 font-mono text-xs">
                  <span className="break-all">{newTokenSecret}</span>
                  <CopyButton value={newTokenSecret} label="Copy" />
                </div>
              </div>
            )}

            <div className="rounded-md border border-border overflow-hidden">
              <Table>
                <TableHeader>
                  <TableRow className="hover:bg-transparent">
                    <TableHead>Name</TableHead>
                    <TableHead>Prefix</TableHead>
                    <TableHead>Role</TableHead>
                    <TableHead>Last used</TableHead>
                    <TableHead className="w-10" />
                  </TableRow>
                </TableHeader>
                <TableBody>
                  {tokens.map((t) => (
                    <TableRow key={t.id}>
                      <TableCell className="font-medium text-xs">{t.name}</TableCell>
                      <TableCell className="font-mono text-xs text-muted-foreground">
                        {t.prefix}…
                      </TableCell>
                      <TableCell>
                        <Badge variant="outline">{t.role}</Badge>
                      </TableCell>
                      <TableCell className="text-xs text-muted-foreground">
                        {formatRelativeTime(t.last_used_at || t.created_at)}
                      </TableCell>
                      <TableCell>
                        <Button
                          variant="ghost"
                          size="icon"
                          className="h-7 w-7 text-muted-foreground hover:text-destructive"
                          onClick={async () => {
                            await api.deleteToken(t.id);
                            setTokens(await api.listTokens());
                            notify('success', 'Token revoked', t.name);
                          }}
                        >
                          <Trash2 className="h-3.5 w-3.5" />
                        </Button>
                      </TableCell>
                    </TableRow>
                  ))}
                  {tokens.length === 0 && (
                    <TableRow>
                      <TableCell colSpan={5} className="py-6 text-center text-xs text-muted-foreground">
                        No personal access tokens created yet.
                      </TableCell>
                    </TableRow>
                  )}
                </TableBody>
              </Table>
            </div>
          </TabsContent>

          <TabsContent value="profile" className="space-y-3 text-xs">
            <div className="rounded-md border border-border divide-y divide-border">
              <div className="flex justify-between px-4 py-2.5">
                <span className="text-muted-foreground">Signed-in user</span>
                <span className="font-medium">
                  {authMe?.user ? `${authMe.user.display_name} (${authMe.user.email})` : 'Anonymous (auth optional)'}
                </span>
              </div>
              <div className="flex justify-between px-4 py-2.5">
                <span className="text-muted-foreground">Role</span>
                <Badge variant="outline">{authMe?.user?.role || 'admin'}</Badge>
              </div>
              <div className="flex justify-between px-4 py-2.5">
                <span className="text-muted-foreground">OIDC SSO</span>
                <span>{providers?.oidc.enabled ? providers.oidc.name : 'Not configured'}</span>
              </div>
              <div className="flex justify-between px-4 py-2.5">
                <span className="text-muted-foreground">SAML 2.0 SP Metadata</span>
                <a
                  href={providers?.saml.metadata_url || '/auth/saml/metadata'}
                  target="_blank"
                  rel="noreferrer"
                  className="font-mono underline text-foreground"
                >
                  {providers?.saml.metadata_url || '/auth/saml/metadata'}
                </a>
              </div>
            </div>
          </TabsContent>

          {isAdmin && (
            <TabsContent value="users" className="space-y-4">
              <form onSubmit={handleCreateUser} className="grid grid-cols-2 gap-2 sm:grid-cols-5">
                <Input
                  value={newUsername}
                  onChange={(e) => setNewUsername(e.target.value)}
                  placeholder="username"
                  required
                />
                <Input
                  value={newEmail}
                  onChange={(e) => setNewEmail(e.target.value)}
                  placeholder="email"
                />
                <Input
                  type="password"
                  value={newPassword}
                  onChange={(e) => setNewPassword(e.target.value)}
                  placeholder="password"
                  required
                />
                <Select value={newRole} onValueChange={setNewRole}>
                  <SelectTrigger>
                    <SelectValue />
                  </SelectTrigger>
                  <SelectContent>
                    <SelectItem value="admin">Admin</SelectItem>
                    <SelectItem value="developer">Developer</SelectItem>
                    <SelectItem value="viewer">Viewer</SelectItem>
                  </SelectContent>
                </Select>
                <Button type="submit" size="sm">
                  Add user
                </Button>
              </form>

              <div className="rounded-md border border-border overflow-hidden">
                <Table>
                  <TableHeader>
                    <TableRow className="hover:bg-transparent">
                      <TableHead>User</TableHead>
                      <TableHead>Role</TableHead>
                      <TableHead>Provider</TableHead>
                      <TableHead className="w-10" />
                    </TableRow>
                  </TableHeader>
                  <TableBody>
                    {users.map((u) => (
                      <TableRow key={u.id}>
                        <TableCell>
                          <div className="font-medium text-xs">{u.display_name || u.username}</div>
                          <div className="text-[11px] text-muted-foreground">{u.email}</div>
                        </TableCell>
                        <TableCell>
                          <Badge variant="outline">{u.role}</Badge>
                        </TableCell>
                        <TableCell className="text-xs text-muted-foreground">{u.provider}</TableCell>
                        <TableCell>
                          <Button
                            variant="ghost"
                            size="icon"
                            className="h-7 w-7 text-muted-foreground hover:text-destructive"
                            onClick={async () => {
                              await api.deleteUser(u.id);
                              setUsers(await api.listUsers());
                              notify('success', 'User removed', u.username);
                            }}
                          >
                            <Trash2 className="h-3.5 w-3.5" />
                          </Button>
                        </TableCell>
                      </TableRow>
                    ))}
                  </TableBody>
                </Table>
              </div>
            </TabsContent>
          )}
        </Tabs>
      </DialogContent>
    </Dialog>
  );
}
