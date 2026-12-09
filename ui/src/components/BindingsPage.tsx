import { useState } from 'react';
import { Play, Plus, Trash2 } from 'lucide-react';
import { api } from '@/api/client';
import type { BindingTestResponse, CreateBindingRequest, CustomBinding } from '@/api/types';
import { CopyButton } from '@/components/CopyButton';
import { JsonView } from '@/components/JsonView';
import { StatusDot } from '@/components/StatusDot';
import { Badge } from '@/components/ui/badge';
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
import { Textarea } from '@/components/ui/textarea';

export function BindingsPage({
  bindings,
  onReload,
  notify,
}: {
  bindings: CustomBinding[];
  onReload: () => Promise<void>;
  notify: (type: 'success' | 'error' | 'info', title: string, detail?: string) => void;
}) {
  const [createOpen, setCreateOpen] = useState(false);
  const [name, setName] = useState('');
  const [bindingType, setBindingType] = useState('');
  const [providerKind, setProviderKind] = useState('http_service');
  const [endpoint, setEndpoint] = useState('');
  const [description, setDescription] = useState('');
  const [methodsStr, setMethodsStr] = useState('invoke, ping');
  const [saving, setSaving] = useState(false);

  // RPC Tester state
  const [selectedType, setSelectedType] = useState(bindings[0]?.binding_type || 'echo');
  const [testMethod, setTestMethod] = useState('ping');
  const [testArgs, setTestArgs] = useState('["hello-edge"]');
  const [testConfig, setTestConfig] = useState('{}');
  const [testing, setTesting] = useState(false);
  const [testResult, setTestResult] = useState<BindingTestResponse | null>(null);

  const selectedBinding =
    bindings.find((b) => b.binding_type === selectedType) ?? bindings[0];

  const wranglerSnippet = `[[unsafe.bindings]]
name = "${(selectedBinding?.binding_type || 'CUSTOM').toUpperCase()}"
type = "${selectedBinding?.binding_type || 'echo'}"`;

  const handleCreate = async (e: React.FormEvent) => {
    e.preventDefault();
    if (!name.trim() || !bindingType.trim()) return;
    setSaving(true);
    try {
      const req: CreateBindingRequest = {
        name: name.trim(),
        binding_type: bindingType.trim(),
        description: description.trim() || 'Custom Erlang RPC binding',
        provider_kind: providerKind,
        endpoint: endpoint.trim() || undefined,
        methods: methodsStr
          .split(',')
          .map((s) => s.trim())
          .filter(Boolean),
      };
      await api.saveCustomBinding(req);
      setCreateOpen(false);
      setName('');
      setBindingType('');
      setEndpoint('');
      setDescription('');
      await onReload();
      notify('success', 'Custom binding registered', req.binding_type);
    } catch (err) {
      notify('error', 'Failed to create binding', err instanceof Error ? err.message : undefined);
    } finally {
      setSaving(false);
    }
  };

  const handleDelete = async (bName: string) => {
    try {
      await api.deleteCustomBinding(bName);
      await onReload();
      notify('success', 'Custom binding deleted', bName);
    } catch (err) {
      notify('error', 'Failed to delete binding', err instanceof Error ? err.message : undefined);
    }
  };

  const handleRunTest = async () => {
    setTesting(true);
    try {
      const args = JSON.parse(testArgs || '[]') as unknown[];
      const config = JSON.parse(testConfig || '{}') as Record<string, unknown>;
      const res = await api.testCustomBinding(selectedType, {
        method: testMethod.trim() || 'ping',
        args,
        config,
      });
      setTestResult(res);
    } catch (err) {
      notify('error', 'RPC test failed', err instanceof Error ? err.message : undefined);
    } finally {
      setTesting(false);
    }
  };

  return (
    <div className="space-y-6">
      <div className="flex flex-wrap items-center justify-between gap-4">
        <div>
          <h1 className="text-xl font-semibold tracking-tight text-foreground">Custom Bindings</h1>
          <p className="mt-0.5 text-xs text-muted-foreground">
            Extensible <code className="font-mono">CustomBinding</code> CRDs exposed to Workers over Erlang/OTP RPC.
          </p>
        </div>
        <Button onClick={() => setCreateOpen(true)}>
          <Plus className="h-4 w-4" />
          New Custom Binding
        </Button>
      </div>

      {/* Registry Table */}
      <div className="rounded-lg border border-border bg-card overflow-hidden">
        <Table>
          <TableHeader>
            <TableRow className="hover:bg-transparent">
              <TableHead>Name</TableHead>
              <TableHead>Binding type</TableHead>
              <TableHead>Provider</TableHead>
              <TableHead>Methods</TableHead>
              <TableHead>Status</TableHead>
              <TableHead className="w-24 text-right">Actions</TableHead>
            </TableRow>
          </TableHeader>
          <TableBody>
            {bindings.map((b) => (
              <TableRow key={b.name}>
                <TableCell>
                  <div className="font-medium text-foreground">{b.name}</div>
                  <div className="text-xs text-muted-foreground line-clamp-1">{b.description}</div>
                </TableCell>
                <TableCell className="font-mono text-xs">{b.binding_type}</TableCell>
                <TableCell>
                  <Badge variant="outline" className="font-mono text-[11px]">
                    {b.provider_kind}
                  </Badge>
                </TableCell>
                <TableCell className="font-mono text-xs text-muted-foreground">
                  {b.methods.join(', ') || 'invoke'}
                </TableCell>
                <TableCell>
                  <StatusDot
                    status={b.registered ? 'healthy' : 'warning'}
                    label={b.registered ? 'Registered' : 'Pending'}
                  />
                </TableCell>
                <TableCell className="text-right">
                  <div className="flex items-center justify-end gap-1">
                    <Button
                      variant="ghost"
                      size="sm"
                      onClick={() => {
                        setSelectedType(b.binding_type);
                        if (b.methods[0]) setTestMethod(b.methods[0]);
                      }}
                    >
                      Test
                    </Button>
                    {!b.builtin && (
                      <Button
                        variant="ghost"
                        size="icon"
                        className="h-7 w-7 text-muted-foreground hover:text-destructive"
                        onClick={() => handleDelete(b.name)}
                      >
                        <Trash2 className="h-3.5 w-3.5" />
                      </Button>
                    )}
                  </div>
                </TableCell>
              </TableRow>
            ))}
          </TableBody>
        </Table>
      </div>

      {/* Wrangler Snippet + Interactive Erlang RPC Tester */}
      <div className="grid grid-cols-1 gap-6 lg:grid-cols-2">
        <div className="rounded-lg border border-border bg-card p-4 space-y-3">
          <div className="flex items-center justify-between">
            <h2 className="text-sm font-semibold text-foreground">wrangler.toml configuration</h2>
            <CopyButton value={wranglerSnippet} label="Copy" />
          </div>
          <pre className="rounded-md border border-border bg-muted/35 p-3 font-mono text-xs text-foreground overflow-x-auto">
            {wranglerSnippet}
          </pre>
          <p className="text-xs text-muted-foreground">
            Deploy with <code className="font-mono">wrangler deploy</code> and call{' '}
            <code className="font-mono">
              await env.{(selectedBinding?.binding_type || 'CUSTOM').toUpperCase()}.{testMethod}()
            </code>{' '}
            inside your Worker.
          </p>
        </div>

        <div className="rounded-lg border border-border bg-card p-4 space-y-3.5">
          <div className="flex items-center justify-between">
            <h2 className="text-sm font-semibold text-foreground">Erlang RPC Tester</h2>
            <Button size="sm" onClick={handleRunTest} disabled={testing}>
              <Play className="h-3.5 w-3.5" />
              {testing ? 'Invoking...' : 'Run RPC'}
            </Button>
          </div>

          <div className="grid grid-cols-2 gap-3">
            <div className="space-y-1">
              <Label>Binding type</Label>
              <Select value={selectedType} onValueChange={setSelectedType}>
                <SelectTrigger className="font-mono text-xs">
                  <SelectValue />
                </SelectTrigger>
                <SelectContent>
                  {bindings.map((b) => (
                    <SelectItem key={b.binding_type} value={b.binding_type} className="font-mono text-xs">
                      {b.binding_type}
                    </SelectItem>
                  ))}
                </SelectContent>
              </Select>
            </div>
            <div className="space-y-1">
              <Label>Method</Label>
              <Input
                value={testMethod}
                onChange={(e) => setTestMethod(e.target.value)}
                className="font-mono text-xs"
              />
            </div>
          </div>

          <div className="grid grid-cols-2 gap-3">
            <div className="space-y-1">
              <Label>Args (JSON array)</Label>
              <Textarea
                value={testArgs}
                onChange={(e) => setTestArgs(e.target.value)}
                className="min-h-[68px] font-mono text-xs"
              />
            </div>
            <div className="space-y-1">
              <Label>Config (JSON object)</Label>
              <Textarea
                value={testConfig}
                onChange={(e) => setTestConfig(e.target.value)}
                className="min-h-[68px] font-mono text-xs"
              />
            </div>
          </div>

          {testResult && (
            <div className="space-y-1.5">
              <div className="flex items-center justify-between text-xs">
                <StatusDot
                  status={testResult.ok ? 'healthy' : 'error'}
                  label={testResult.ok ? 'Success' : 'Error'}
                />
                <span className="font-mono text-muted-foreground">{testResult.duration_ms} ms</span>
              </div>
              <JsonView data={testResult.ok ? testResult.result : testResult.error} />
            </div>
          )}
        </div>
      </div>

      {/* Create Custom Binding Dialog */}
      <Dialog open={createOpen} onOpenChange={setCreateOpen}>
        <DialogContent>
          <DialogHeader>
            <DialogTitle>New Custom Binding</DialogTitle>
            <DialogDescription>
              Register an Erlang RPC provider accessible to Workers via <code className="font-mono">[[unsafe.bindings]]</code>.
            </DialogDescription>
          </DialogHeader>
          <form onSubmit={handleCreate} className="space-y-3.5">
            <div className="grid grid-cols-2 gap-3">
              <div className="space-y-1.5">
                <Label>CRD Name</Label>
                <Input
                  value={name}
                  onChange={(e) => setName(e.target.value)}
                  placeholder="billing-rpc"
                  className="font-mono"
                  required
                />
              </div>
              <div className="space-y-1.5">
                <Label>Binding type</Label>
                <Input
                  value={bindingType}
                  onChange={(e) => setBindingType(e.target.value)}
                  placeholder="billing_rpc"
                  className="font-mono"
                  required
                />
              </div>
            </div>
            <div className="space-y-1.5">
              <Label>Provider kind</Label>
              <Select value={providerKind} onValueChange={setProviderKind}>
                <SelectTrigger>
                  <SelectValue />
                </SelectTrigger>
                <SelectContent>
                  <SelectItem value="http_service">HTTP Service</SelectItem>
                  <SelectItem value="echo">Echo</SelectItem>
                  <SelectItem value="kv">KV</SelectItem>
                  <SelectItem value="pubsub">PubSub</SelectItem>
                  <SelectItem value="redis">Redis</SelectItem>
                </SelectContent>
              </Select>
            </div>
            {providerKind === 'http_service' && (
              <div className="space-y-1.5">
                <Label>Endpoint URL</Label>
                <Input
                  value={endpoint}
                  onChange={(e) => setEndpoint(e.target.value)}
                  placeholder="http://service.internal:9000/rpc"
                  className="font-mono text-xs"
                />
              </div>
            )}
            <div className="space-y-1.5">
              <Label>Methods (comma-separated)</Label>
              <Input
                value={methodsStr}
                onChange={(e) => setMethodsStr(e.target.value)}
                className="font-mono text-xs"
              />
            </div>
            <div className="space-y-1.5">
              <Label>Description</Label>
              <Input
                value={description}
                onChange={(e) => setDescription(e.target.value)}
                placeholder="Internal billing and quota service"
              />
            </div>
            <DialogFooter>
              <Button type="button" variant="outline" onClick={() => setCreateOpen(false)}>
                Cancel
              </Button>
              <Button type="submit" disabled={saving}>
                {saving ? 'Saving...' : 'Register binding'}
              </Button>
            </DialogFooter>
          </form>
        </DialogContent>
      </Dialog>
    </div>
  );
}
