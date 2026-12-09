import { useEffect, useMemo, useState } from 'react';
import {
  Badge,
  Banner,
  Button,
  Dialog,
  Empty,
  Input,
  InputArea,
  LayerCard,
  Select,
  Text,
} from '@cloudflare/kumo';
import {
  CheckCircleIcon,
  CpuIcon,
  PencilSimpleIcon,
  PlayIcon,
  PlusIcon,
  StackIcon,
  TerminalWindowIcon,
  TrashIcon,
  WarningCircleIcon,
  XCircleIcon,
  XIcon,
} from '@phosphor-icons/react';
import { api } from '../api/client';
import type {
  BindingTestResponse,
  CreateBindingRequest,
  CustomBinding,
} from '../api/types';
import {
  generateWorkerUsageSnippet,
  generateWranglerBindingSnippet,
  getSampleArgsForMethod,
} from '../utils/format';
import type { KumoBadgeVariant } from '../utils/format';
import { BindingDrawer } from './BindingDrawer';
import { CopyButton } from './CopyButton';
import { JsonView } from './JsonView';

interface BindingsPageProps {
  bindings: CustomBinding[];
  loading: boolean;
  preselectedBindingType?: string | null;
  onSaveBinding: (req: CreateBindingRequest, isEdit: boolean) => Promise<void>;
  onDeleteBinding: (name: string) => Promise<void>;
  onNotify: (type: 'success' | 'error' | 'info', title: string, detail?: string) => void;
}

interface RpcHistoryEntry {
  id: string;
  bindingType: string;
  method: string;
  ok: boolean;
  durationMs: number;
  timestamp: string;
}

function providerVariant(kind: string): KumoBadgeVariant {
  switch (kind) {
    case 'echo':
      return 'blue';
    case 'kv':
      return 'green';
    case 'pubsub':
      return 'purple';
    case 'redis':
      return 'red';
    case 'http_service':
      return 'orange';
    default:
      return 'secondary';
  }
}

export function BindingsPage({
  bindings,
  loading,
  preselectedBindingType,
  onSaveBinding,
  onDeleteBinding,
  onNotify,
}: BindingsPageProps) {
  const [search, setSearch] = useState('');
  const [drawerOpen, setDrawerOpen] = useState(false);
  const [editingBinding, setEditingBinding] = useState<CustomBinding | null>(null);
  const [snippetModal, setSnippetModal] = useState<CustomBinding | null>(null);
  const [confirmDelete, setConfirmDelete] = useState<string | null>(null);

  // Interactive Erlang RPC Tester state
  const [selectedType, setSelectedType] = useState<string>('');
  const [rpcMethod, setRpcMethod] = useState('ping');
  const [rpcArgsJson, setRpcArgsJson] = useState('[]');
  const [rpcConfigJson, setRpcConfigJson] = useState('{}');
  const [testing, setTesting] = useState(false);
  const [testResult, setTestResult] = useState<BindingTestResponse | null>(null);
  const [testError, setTestError] = useState<string | null>(null);
  const [history, setHistory] = useState<RpcHistoryEntry[]>([]);

  const selectedBinding = useMemo(
    () =>
      bindings.find((b) => b.binding_type === selectedType || b.name === selectedType) ??
      bindings[0] ??
      null,
    [bindings, selectedType]
  );

  function selectForTester(b: CustomBinding, methodOverride?: string) {
    setSelectedType(b.binding_type);
    const m = methodOverride || b.methods?.[0] || 'ping';
    setRpcMethod(m);
    const sampleArgs = getSampleArgsForMethod(b.provider_kind, m);
    setRpcArgsJson(JSON.stringify(sampleArgs, null, 2));
    setRpcConfigJson(JSON.stringify(b.default_config ?? {}, null, 2));
    setTestError(null);
  }

  useEffect(() => {
    if (preselectedBindingType && bindings.some((b) => b.binding_type === preselectedBindingType)) {
      selectForTester(bindings.find((b) => b.binding_type === preselectedBindingType)!);
      return;
    }
    if (!selectedType && bindings.length > 0) {
      selectForTester(bindings[0]);
    }
  }, [bindings, preselectedBindingType]);

  const filtered = useMemo(() => {
    const q = search.trim().toLowerCase();
    if (!q) return bindings;
    return bindings.filter(
      (b) =>
        b.name.toLowerCase().includes(q) ||
        b.binding_type.toLowerCase().includes(q) ||
        b.provider_kind.toLowerCase().includes(q) ||
        (b.description || '').toLowerCase().includes(q)
    );
  }, [bindings, search]);

  const handleInvokeRpc = async (e: React.FormEvent) => {
    e.preventDefault();
    if (!selectedBinding) return;
    setTestError(null);

    let args: unknown[];
    try {
      const parsed = JSON.parse(rpcArgsJson || '[]');
      if (!Array.isArray(parsed)) {
        setTestError('Arguments must be a JSON array, e.g. ["hello", 42]');
        return;
      }
      args = parsed;
    } catch {
      setTestError('Invalid JSON in Args array.');
      return;
    }

    let config: Record<string, unknown> = {};
    if (rpcConfigJson.trim()) {
      try {
        config = JSON.parse(rpcConfigJson);
      } catch {
        setTestError('Invalid JSON in Binding Config object.');
        return;
      }
    }

    setTesting(true);
    try {
      const res = await api.testBinding(selectedBinding.binding_type, {
        method: rpcMethod.trim(),
        args,
        config,
        worker: 'web-ui-tester',
        binding_name: selectedBinding.binding_type.replace(/^custom_/, '').toUpperCase(),
      });
      setTestResult(res);
      setHistory((prev) => [
        {
          id: `${Date.now()}`,
          bindingType: selectedBinding.binding_type,
          method: rpcMethod.trim(),
          ok: res.ok,
          durationMs: res.duration_ms,
          timestamp: new Date().toLocaleTimeString('en-US', { hour12: false }),
        },
        ...prev.slice(0, 5),
      ]);
    } catch (err) {
      const msg = err instanceof Error ? err.message : String(err);
      setTestError(msg);
      onNotify('error', 'Erlang RPC call failed', msg);
    } finally {
      setTesting(false);
    }
  };

  return (
    <div className="grid gap-6 xl:grid-cols-12">
      {/* LEFT: Custom Bindings Registry */}
      <div className="xl:col-span-7">
        <LayerCard>
          <LayerCard.Secondary className="flex flex-wrap items-center justify-between gap-3 px-5 py-4">
            <div className="grid gap-0.5">
              <div className="flex items-center gap-2">
                <span className="h-lh flex items-center text-kumo-brand">
                  <StackIcon size={18} />
                </span>
                <Text as="h2" variant="heading">
                  Custom Bindings registry ({bindings.length})
                </Text>
              </div>
              <Text variant="secondary" size="sm">
                Kubernetes CustomBinding CRDs and built-in Erlang/OTP providers.
              </Text>
            </div>
            <div className="flex flex-wrap items-center gap-2">
              <Input
                aria-label="Filter bindings"
                size="sm"
                className="w-48"
                placeholder="Filter bindings..."
                value={search}
                onChange={(e) => setSearch(e.target.value)}
              />
              <Button
                size="sm"
                variant="primary"
                icon={<PlusIcon size={14} />}
                onClick={() => {
                  setEditingBinding(null);
                  setDrawerOpen(true);
                }}
              >
                Create binding
              </Button>
            </div>
          </LayerCard.Secondary>

          <LayerCard.Primary className="grid gap-3 px-5 py-4">
            {loading && bindings.length === 0 ? (
              <div className="py-6 text-center">
                <Text variant="secondary">Loading Custom Bindings...</Text>
              </div>
            ) : filtered.length === 0 ? (
              <Empty size="sm" title="No Custom Bindings match your filter" />
            ) : (
              filtered.map((b) => {
                const isSelected = selectedBinding?.binding_type === b.binding_type;
                return (
                  <div
                    key={`${b.namespace}/${b.name}/${b.binding_type}`}
                    className={`grid gap-3 rounded-xl px-4 py-3.5 ring ${
                      isSelected
                        ? 'bg-kumo-elevated ring-kumo-focus'
                        : 'bg-kumo-base ring-kumo-line hover:bg-kumo-elevated'
                    }`}
                  >
                    <div className="flex flex-wrap items-center justify-between gap-2">
                      <div className="flex flex-wrap items-center gap-1.5">
                        <Text as="span" bold>
                          {b.name}
                        </Text>
                        <Badge variant="purple" className="font-mono text-xs">
                          {b.binding_type}
                        </Badge>
                        <Badge variant={providerVariant(b.provider_kind)} className="font-mono text-xs">
                          {b.provider_kind}
                        </Badge>
                        <Badge variant={b.builtin ? 'secondary' : 'orange'}>
                          {b.builtin ? 'Built-in' : 'CRD'}
                        </Badge>
                      </div>
                      <Badge variant={b.registered ? 'success' : 'warning'}>
                        {b.registered ? 'Registered' : 'Pending'}
                      </Badge>
                    </div>

                    {b.description && (
                      <Text variant="secondary" size="sm">
                        {b.description}
                      </Text>
                    )}

                    <div className="flex flex-wrap items-center justify-between gap-2 font-mono text-xs text-kumo-subtle">
                      <span>ns: {b.namespace || 'workerd-system'}</span>
                      <span>endpoint: {b.endpoint || 'erlang-rpc internal'}</span>
                    </div>

                    {b.methods && b.methods.length > 0 && (
                      <div className="flex flex-wrap items-center gap-1.5">
                        <Text variant="secondary" size="xs">
                          Methods:
                        </Text>
                        {b.methods.map((m) => (
                          <Button
                            key={m}
                            size="xs"
                            variant={isSelected && rpcMethod === m ? 'primary' : 'outline'}
                            onClick={() => selectForTester(b, m)}
                          >
                            <span className="font-mono text-[11px]">{m}()</span>
                          </Button>
                        ))}
                      </div>
                    )}

                    <div className="flex flex-wrap items-center justify-between gap-2 border-t border-kumo-hairline pt-2.5">
                      <div className="flex items-center gap-1.5">
                        <Button
                          size="xs"
                          variant="secondary"
                          icon={<PlayIcon size={12} />}
                          onClick={() => selectForTester(b)}
                        >
                          Test RPC
                        </Button>
                        <Button
                          size="xs"
                          variant="secondary"
                          icon={<TerminalWindowIcon size={12} />}
                          onClick={() => setSnippetModal(b)}
                        >
                          wrangler.toml
                        </Button>
                      </div>

                      {!b.builtin && (
                        <div className="flex items-center gap-1.5">
                          <Button
                            size="xs"
                            variant="secondary"
                            icon={<PencilSimpleIcon size={12} />}
                            onClick={() => {
                              setEditingBinding(b);
                              setDrawerOpen(true);
                            }}
                          >
                            Edit
                          </Button>
                          <Button
                            size="xs"
                            variant="secondary-destructive"
                            shape="square"
                            aria-label={`Delete ${b.name}`}
                            icon={<TrashIcon size={12} />}
                            onClick={() => setConfirmDelete(b.name)}
                          />
                        </div>
                      )}
                    </div>
                  </div>
                );
              })
            )}
          </LayerCard.Primary>
        </LayerCard>
      </div>

      {/* RIGHT: Interactive Erlang RPC Tester */}
      <div className="xl:col-span-5">
        <LayerCard className="sticky top-20">
          <LayerCard.Secondary className="flex items-center justify-between gap-2 px-5 py-4">
            <div className="grid gap-0.5">
              <div className="flex items-center gap-2">
                <span className="h-lh flex items-center text-kumo-info">
                  <CpuIcon size={17} />
                </span>
                <Text as="h2" variant="heading">
                  Interactive Erlang RPC tester
                </Text>
              </div>
              <Text variant="secondary" size="xs">
                Execute <span className="font-mono text-[0.9em]">binding.invoke</span> directly against{' '}
                <span className="font-mono text-[0.9em]">workerd-rpc</span>.
              </Text>
            </div>
            {testResult && (
              <Badge variant="blue" className="font-mono text-xs">
                {testResult.duration_ms} ms
              </Badge>
            )}
          </LayerCard.Secondary>

          <LayerCard.Primary className="px-5 py-4">
            <form onSubmit={handleInvokeRpc} className="grid gap-3.5">
              <Select
                label="Custom binding"
                size="sm"
                value={selectedBinding?.binding_type || ''}
                onValueChange={(v) => {
                  const found = bindings.find((b) => b.binding_type === v);
                  if (found) selectForTester(found);
                }}
                items={Object.fromEntries(
                  bindings.map((b) => [b.binding_type, `${b.binding_type} (${b.provider_kind}) — ${b.name}`])
                )}
              />

              {selectedBinding && selectedBinding.methods?.length > 0 && (
                <div className="flex flex-wrap gap-1.5">
                  {selectedBinding.methods.map((m) => (
                    <Button
                      key={m}
                      type="button"
                      size="xs"
                      variant={rpcMethod === m ? 'primary' : 'outline'}
                      onClick={() => {
                        setRpcMethod(m);
                        setRpcArgsJson(
                          JSON.stringify(getSampleArgsForMethod(selectedBinding.provider_kind, m), null, 2)
                        );
                      }}
                    >
                      <span className="font-mono text-[11px]">{m}</span>
                    </Button>
                  ))}
                </div>
              )}

              <Input
                label="Method name"
                size="sm"
                className="font-mono text-[0.9em]"
                value={rpcMethod}
                onChange={(e) => setRpcMethod(e.target.value)}
                placeholder="echo"
                required
              />

              <InputArea
                label="Arguments (JSON array)"
                rows={3}
                className="font-mono text-[0.9em]"
                value={rpcArgsJson}
                onChange={(e) => setRpcArgsJson(e.target.value)}
                placeholder='["hello", {"count": 1}]'
              />

              <InputArea
                label="Per-call config override (JSON object)"
                rows={2}
                className="font-mono text-[0.9em]"
                value={rpcConfigJson}
                onChange={(e) => setRpcConfigJson(e.target.value)}
                placeholder='{"prefix": "demo:"}'
              />

              {testError && (
                <Banner
                  variant="error"
                  size="sm"
                  icon={<WarningCircleIcon size={15} weight="fill" />}
                  title="RPC error"
                  description={testError}
                />
              )}

              <Button
                type="submit"
                variant="primary"
                loading={testing}
                disabled={!selectedBinding}
                icon={<PlayIcon size={14} />}
              >
                Invoke Erlang RPC
              </Button>

              {testResult && (
                <div className="grid gap-2.5">
                  <div className="flex items-center gap-2">
                    <Badge variant={testResult.ok ? 'success' : 'error'}>
                      <span className="inline-flex items-center gap-1">
                        {testResult.ok ? <CheckCircleIcon size={12} weight="fill" /> : <XCircleIcon size={12} weight="fill" />}
                        {testResult.ok ? 'ok: true' : 'ok: false'}
                      </span>
                    </Badge>
                    <Badge variant="blue" className="font-mono text-xs">
                      RTT {testResult.duration_ms} ms
                    </Badge>
                  </div>
                  <JsonView
                    title={testResult.ok ? 'Erlang RPC result' : 'Erlang RPC error'}
                    value={testResult.ok ? testResult.result : testResult.error ?? testResult}
                    maxHeight={240}
                  />
                </div>
              )}

              {history.length > 0 && (
                <div className="grid gap-1.5 border-t border-kumo-hairline pt-3">
                  <Text variant="secondary" size="xs">
                    Recent RPC invocations
                  </Text>
                  {history.map((h) => (
                    <div
                      key={h.id}
                      className="flex items-center justify-between rounded-md bg-kumo-elevated px-2.5 py-1.5 font-mono text-xs"
                    >
                      <span>
                        <span className={h.ok ? 'text-kumo-success' : 'text-kumo-danger'}>
                          {h.ok ? 'OK' : 'ERR'}
                        </span>{' '}
                        {h.bindingType}.{h.method}()
                      </span>
                      <span className="text-kumo-subtle">
                        {h.durationMs}ms · {h.timestamp}
                      </span>
                    </div>
                  ))}
                </div>
              )}
            </form>
          </LayerCard.Primary>
        </LayerCard>
      </div>

      {/* Create / Edit Binding Dialog */}
      <BindingDrawer
        open={drawerOpen}
        editing={editingBinding}
        onClose={() => setDrawerOpen(false)}
        onSave={onSaveBinding}
      />

      {/* Always-mounted Wrangler Snippet Dialog */}
      <Dialog.Root
        open={Boolean(snippetModal)}
        onOpenChange={(next) => !next && setSnippetModal(null)}
      >
        <Dialog size="lg" className="px-6 py-5">
          {snippetModal && (
            <div className="grid gap-4">
              <div className="flex items-start justify-between gap-3">
                <div className="grid gap-1">
                  <Dialog.Title className="text-lg font-semibold text-kumo-strong">
                    Bind {snippetModal.binding_type} in Wrangler
                  </Dialog.Title>
                  <Dialog.Description className="text-sm text-kumo-subtle">
                    Add this block to <span className="font-mono text-[0.9em]">wrangler.toml</span> and run{' '}
                    <span className="font-mono text-[0.9em]">wrangler deploy</span>.
                  </Dialog.Description>
                </div>
                <Dialog.Close
                  aria-label="Close"
                  render={(props) => (
                    <Button {...props} variant="ghost" size="sm" shape="square" aria-label="Close" icon={<XIcon size={16} />} />
                  )}
                />
              </div>

              <div className="overflow-hidden rounded-lg border border-kumo-line bg-kumo-recessed">
                <div className="flex items-center justify-between border-b border-kumo-line bg-kumo-elevated px-3.5 py-2">
                  <span className="font-mono text-xs text-kumo-subtle">wrangler.toml</span>
                  <CopyButton text={generateWranglerBindingSnippet(snippetModal)} />
                </div>
                <pre className="m-0 overflow-x-auto px-3.5 py-3 font-mono text-xs text-kumo-default">
                  {generateWranglerBindingSnippet(snippetModal)}
                </pre>
              </div>

              <div className="overflow-hidden rounded-lg border border-kumo-line bg-kumo-recessed">
                <div className="flex items-center justify-between border-b border-kumo-line bg-kumo-elevated px-3.5 py-2">
                  <span className="font-mono text-xs text-kumo-subtle">Worker ES Module usage</span>
                  <CopyButton text={generateWorkerUsageSnippet(snippetModal)} />
                </div>
                <pre className="m-0 overflow-x-auto px-3.5 py-3 font-mono text-xs text-kumo-default">
                  {generateWorkerUsageSnippet(snippetModal)}
                </pre>
              </div>
            </div>
          )}
        </Dialog>
      </Dialog.Root>

      {/* Always-mounted Delete Confirmation Dialog */}
      <Dialog.Root
        open={Boolean(confirmDelete)}
        onOpenChange={(next) => !next && setConfirmDelete(null)}
      >
        <Dialog size="base" className="px-6 py-5">
          <div className="grid gap-4">
            <Dialog.Title className="text-lg font-semibold text-kumo-strong">
              Delete CustomBinding
            </Dialog.Title>
            <Dialog.Description className="text-sm text-kumo-subtle">
              Delete <span className="font-mono text-[0.9em] font-medium text-kumo-strong">{confirmDelete}</span>? It will be unregistered from the Erlang RPC hub.
            </Dialog.Description>
            <div className="flex justify-end gap-2 pt-2">
              <Button variant="secondary" onClick={() => setConfirmDelete(null)}>
                Cancel
              </Button>
              <Button
                variant="destructive"
                icon={<TrashIcon size={14} />}
                onClick={async () => {
                  if (!confirmDelete) return;
                  await onDeleteBinding(confirmDelete);
                  setConfirmDelete(null);
                }}
              >
                Delete binding
              </Button>
            </div>
          </div>
        </Dialog>
      </Dialog.Root>
    </div>
  );
}
