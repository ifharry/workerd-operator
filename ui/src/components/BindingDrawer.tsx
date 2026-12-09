import { useEffect, useMemo, useState } from 'react';
import {
  Banner,
  Button,
  Dialog,
  Input,
  InputArea,
  Select,
  Text,
} from '@cloudflare/kumo';
import {
  CodeIcon,
  FloppyDiskIcon,
  StackIcon,
  TerminalWindowIcon,
  WarningCircleIcon,
  XIcon,
} from '@phosphor-icons/react';
import type { CreateBindingRequest, CustomBinding, ProviderKind } from '../api/types';
import {
  generateWorkerUsageSnippet,
  generateWranglerBindingSnippet,
} from '../utils/format';
import { CodeEditor } from './CodeEditor';
import { CopyButton } from './CopyButton';

interface BindingDrawerProps {
  open: boolean;
  editing: CustomBinding | null;
  onClose: () => void;
  onSave: (req: CreateBindingRequest, isEdit: boolean) => Promise<void>;
}

const PROVIDER_PRESETS: Record<
  string,
  { methods: string[]; endpointPlaceholder: string; defaultConfig: string; description: string }
> = {
  echo: {
    methods: ['ping', 'echo', 'add', 'info'],
    endpointPlaceholder: '(built-in Erlang provider — no endpoint needed)',
    defaultConfig: '{\n  "label": "demo"\n}',
    description: 'Built-in Erlang/OTP echo & diagnostics provider',
  },
  kv: {
    methods: ['get', 'put', 'delete', 'incr', 'list'],
    endpointPlaceholder: '(built-in Erlang ETS table — no endpoint needed)',
    defaultConfig: '{\n  "prefix": "app:"\n}',
    description: 'Erlang ETS-backed low-latency key-value store with TTL',
  },
  pubsub: {
    methods: ['publish', 'history', 'topics'],
    endpointPlaceholder: '(built-in Erlang pg process group — no endpoint needed)',
    defaultConfig: '{}',
    description: 'Erlang pg pub/sub fan-out with topic history ring buffer',
  },
  redis: {
    methods: ['get', 'set', 'del', 'incr', 'expire', 'cmd'],
    endpointPlaceholder: 'redis://redis-master.cache.svc.cluster.local:6379',
    defaultConfig: '{\n  "keyPrefix": "cache:"\n}',
    description: 'RESP2 Redis client executed by supervised Erlang gen_tcp workers',
  },
  http_service: {
    methods: ['getQuote', 'call', 'health'],
    endpointPlaceholder: 'http://my-service.default.svc.cluster.local:8080/rpc',
    defaultConfig: '{\n  "mode": "rpc"\n}',
    description: 'HTTP JSON-RPC or raw REST bridge to an internal Kubernetes service',
  },
};

export function BindingDrawer({ open, editing, onClose, onSave }: BindingDrawerProps) {
  const [name, setName] = useState('');
  const [bindingType, setBindingType] = useState('custom_service');
  const [providerKind, setProviderKind] = useState<ProviderKind>('http_service');
  const [customProvider, setCustomProvider] = useState('');
  const [description, setDescription] = useState('');
  const [endpoint, setEndpoint] = useState('');
  const [timeoutMs, setTimeoutMs] = useState('5000');
  const [methodsText, setMethodsText] = useState('ping, call');
  const [headersJson, setHeadersJson] = useState('{}');
  const [defaultConfigJson, setDefaultConfigJson] = useState('{\n  "mode": "rpc"\n}');
  const [showShim, setShowShim] = useState(false);
  const [clientShim, setClientShim] = useState('');
  const [snippetVarName, setSnippetVarName] = useState('');
  const [submitting, setSubmitting] = useState(false);
  const [error, setError] = useState<string | null>(null);

  useEffect(() => {
    if (!open) return;
    setError(null);
    if (editing) {
      setName(editing.name);
      setBindingType(editing.binding_type);
      const isKnown = ['echo', 'kv', 'pubsub', 'redis', 'http_service'].includes(editing.provider_kind);
      setProviderKind(isKnown ? editing.provider_kind : 'custom');
      setCustomProvider(isKnown ? '' : editing.provider_kind);
      setDescription(editing.description || '');
      setEndpoint(editing.endpoint || '');
      setTimeoutMs(String(editing.timeout_ms || 5000));
      setMethodsText((editing.methods ?? []).join(', '));
      setHeadersJson(JSON.stringify(editing.headers ?? {}, null, 2));
      setDefaultConfigJson(JSON.stringify(editing.default_config ?? {}, null, 2));
      setClientShim(editing.client_shim || '');
      setShowShim(Boolean(editing.client_shim));
      setSnippetVarName('');
    } else {
      setName('custom-payments');
      setBindingType('custom_payments');
      setProviderKind('http_service');
      setCustomProvider('');
      setDescription('Internal Kubernetes microservice exposed via Erlang RPC');
      setEndpoint('http://payments.default.svc.cluster.local:8080/rpc');
      setTimeoutMs('5000');
      setMethodsText('getQuote, charge, refund');
      setHeadersJson('{\n  "X-Caller": "workerd-operator"\n}');
      setDefaultConfigJson('{\n  "mode": "rpc"\n}');
      setClientShim('');
      setShowShim(false);
      setSnippetVarName('PAYMENTS');
    }
  }, [open, editing]);

  const effectiveProvider =
    providerKind === 'custom' ? customProvider.trim() || 'custom' : providerKind;

  const parsedDefaultConfig = useMemo(() => {
    try {
      const obj = JSON.parse(defaultConfigJson || '{}');
      return obj && typeof obj === 'object' ? (obj as Record<string, unknown>) : {};
    } catch {
      return {};
    }
  }, [defaultConfigJson]);

  const parsedMethods = useMemo(
    () =>
      methodsText
        .split(',')
        .map((m) => m.trim())
        .filter(Boolean),
    [methodsText]
  );

  const wranglerSnippet = useMemo(
    () =>
      generateWranglerBindingSnippet(
        {
          binding_type: bindingType.trim() || 'custom_binding',
          provider_kind: effectiveProvider,
          default_config: parsedDefaultConfig,
          methods: parsedMethods,
        },
        snippetVarName.trim() || undefined
      ),
    [bindingType, effectiveProvider, parsedDefaultConfig, parsedMethods, snippetVarName]
  );

  const usageSnippet = useMemo(
    () =>
      generateWorkerUsageSnippet(
        {
          binding_type: bindingType.trim() || 'custom_binding',
          provider_kind: effectiveProvider,
          methods: parsedMethods,
        },
        snippetVarName.trim() || undefined
      ),
    [bindingType, effectiveProvider, parsedMethods, snippetVarName]
  );

  const handleProviderSelect = (kind: string) => {
    setProviderKind(kind);
    const preset = PROVIDER_PRESETS[kind];
    if (preset && !editing) {
      setMethodsText(preset.methods.join(', '));
      setDefaultConfigJson(preset.defaultConfig);
      if (!description || Object.values(PROVIDER_PRESETS).some((p) => p.description === description)) {
        setDescription(preset.description);
      }
      if (kind === 'echo' || kind === 'kv' || kind === 'pubsub') {
        setEndpoint('');
      }
    }
  };

  const handleSubmit = async (e: React.FormEvent) => {
    e.preventDefault();
    setError(null);

    const trimmedName = name.trim().toLowerCase();
    const trimmedType = bindingType.trim();
    if (!/^[a-z0-9][a-z0-9-]{0,61}[a-z0-9]?$/.test(trimmedName)) {
      setError('CRD resource name must be lowercase alphanumeric and hyphens.');
      return;
    }
    if (!trimmedType) {
      setError('Binding type (used in wrangler.toml) is required.');
      return;
    }

    let parsedHeaders: Record<string, string> = {};
    if (headersJson.trim()) {
      try {
        parsedHeaders = JSON.parse(headersJson);
      } catch {
        setError('Headers must be a valid JSON object.');
        return;
      }
    }

    let parsedCfg: Record<string, unknown> = {};
    if (defaultConfigJson.trim()) {
      try {
        parsedCfg = JSON.parse(defaultConfigJson);
      } catch {
        setError('Default config must be a valid JSON object.');
        return;
      }
    }

    setSubmitting(true);
    try {
      await onSave(
        {
          name: trimmedName,
          binding_type: trimmedType,
          description: description.trim(),
          provider_kind: effectiveProvider,
          endpoint: endpoint.trim(),
          headers: parsedHeaders,
          timeout_ms: Math.max(250, Number(timeoutMs) || 5000),
          default_config: parsedCfg,
          methods: parsedMethods,
          client_shim: clientShim.trim() || undefined,
        },
        Boolean(editing)
      );
      onClose();
    } catch (err) {
      setError(err instanceof Error ? err.message : 'Failed to save CustomBinding');
    } finally {
      setSubmitting(false);
    }
  };

  const presetInfo = PROVIDER_PRESETS[providerKind];

  return (
    <Dialog.Root open={open} onOpenChange={(next) => !submitting && !next && onClose()}>
      <Dialog size="xl" className="max-h-[92vh] overflow-y-auto px-6 py-5">
        <form onSubmit={handleSubmit} className="grid gap-4">
          <div className="flex items-start justify-between gap-4">
            <div className="grid gap-1">
              <div className="flex items-center gap-2">
                <span className="h-lh flex items-center text-kumo-brand">
                  <StackIcon size={18} />
                </span>
                <Dialog.Title className="text-lg font-semibold text-kumo-strong">
                  {editing ? `Edit CustomBinding: ${editing.name}` : 'Create CustomBinding'}
                </Dialog.Title>
              </div>
              <Dialog.Description className="text-sm text-kumo-subtle">
                Registers a Kubernetes CustomBinding CRD and syncs the provider into Erlang/OTP RPC.
              </Dialog.Description>
            </div>
            <Dialog.Close
              aria-label="Close"
              render={(props) => (
                <Button {...props} variant="ghost" size="sm" shape="square" aria-label="Close" icon={<XIcon size={16} />} />
              )}
            />
          </div>

          {error && (
            <Banner
              variant="error"
              size="sm"
              icon={<WarningCircleIcon size={16} weight="fill" />}
              title="Validation error"
              description={error}
            />
          )}

          <div className="grid gap-3 sm:grid-cols-2">
            <Input
              label="Resource name (K8s CRD)"
              size="sm"
              className="font-mono text-[0.9em]"
              value={name}
              disabled={Boolean(editing)}
              onChange={(e) => setName(e.target.value)}
              placeholder="custom-redis"
              required
            />
            <Input
              label="Binding type (wrangler.toml)"
              size="sm"
              className="font-mono text-[0.9em]"
              value={bindingType}
              onChange={(e) => setBindingType(e.target.value)}
              placeholder="custom_redis"
              required
            />
          </div>

          <div className="grid gap-3 sm:grid-cols-2">
            <Select
              label="Provider kind"
              size="sm"
              value={providerKind}
              onValueChange={(v) => v && handleProviderSelect(v)}
              items={{
                echo: 'echo — Built-in Erlang Echo',
                kv: 'kv — Built-in Erlang ETS KV',
                pubsub: 'pubsub — Built-in Erlang pg Pub/Sub',
                redis: 'redis — RESP2 Redis Client',
                http_service: 'http_service — HTTP / Webhook RPC',
                custom: 'custom — Custom Provider Kind',
              }}
            />

            {providerKind === 'custom' ? (
              <Input
                label="Custom provider name"
                size="sm"
                className="font-mono text-[0.9em]"
                value={customProvider}
                onChange={(e) => setCustomProvider(e.target.value)}
                placeholder="postgres_rpc"
                required
              />
            ) : (
              <Input
                label="Timeout (ms)"
                type="number"
                min={250}
                max={60000}
                size="sm"
                className="font-mono text-[0.9em]"
                value={timeoutMs}
                onChange={(e) => setTimeoutMs(e.target.value)}
              />
            )}
          </div>

          <Input
            label="Description"
            size="sm"
            value={description}
            onChange={(e) => setDescription(e.target.value)}
            placeholder="What capability does this custom binding expose to Workers?"
          />

          <div className="grid gap-3 sm:grid-cols-2">
            <Input
              label={`Backend endpoint ${providerKind === 'redis' || providerKind === 'http_service' ? '(required)' : '(optional)'}`}
              size="sm"
              className="font-mono text-[0.9em]"
              value={endpoint}
              onChange={(e) => setEndpoint(e.target.value)}
              placeholder={presetInfo?.endpointPlaceholder || 'http://service:8080/rpc'}
            />
            <Input
              label="Exposed methods (comma-separated)"
              size="sm"
              className="font-mono text-[0.9em]"
              value={methodsText}
              onChange={(e) => setMethodsText(e.target.value)}
              placeholder="get, set, del, incr"
            />
          </div>

          <div className="grid gap-3 sm:grid-cols-2">
            <InputArea
              label="Default config JSON"
              rows={3}
              className="font-mono text-[0.9em]"
              value={defaultConfigJson}
              onChange={(e) => setDefaultConfigJson(e.target.value)}
            />
            <InputArea
              label="HTTP headers JSON"
              rows={3}
              className="font-mono text-[0.9em]"
              value={headersJson}
              onChange={(e) => setHeadersJson(e.target.value)}
            />
          </div>

          {/* Optional JS Wrapper Shim */}
          <div className="grid gap-2">
            <div className="flex items-center justify-between">
              <div className="flex items-center gap-1.5">
                <CodeIcon size={14} className="text-kumo-info" />
                <Text size="sm" bold>
                  Optional JS wrapper shim
                </Text>
              </div>
              <Button type="button" size="xs" variant="secondary" onClick={() => setShowShim((s) => !s)}>
                {showShim ? 'Hide editor' : 'Customize JS shim'}
              </Button>
            </div>
            {showShim && <CodeEditor value={clientShim} onChange={setClientShim} minRows={7} />}
          </div>

          {/* Live wrangler.toml snippet */}
          <div className="grid gap-2.5 rounded-lg border border-kumo-line bg-kumo-elevated px-4 py-3.5">
            <div className="flex flex-wrap items-center justify-between gap-2">
              <div className="flex items-center gap-1.5">
                <TerminalWindowIcon size={15} className="text-kumo-brand" />
                <Text size="sm" bold>
                  Auto-generated <span className="font-mono text-[0.9em]">wrangler.toml</span> snippet
                </Text>
              </div>
              <div className="flex items-center gap-2">
                <Input
                  aria-label="Env var name"
                  size="xs"
                  className="w-36 font-mono text-[0.9em]"
                  placeholder="env var name"
                  value={snippetVarName}
                  onChange={(e) => setSnippetVarName(e.target.value)}
                />
                <CopyButton text={wranglerSnippet} label="Copy TOML" size="xs" />
              </div>
            </div>

            <pre className="m-0 overflow-x-auto rounded-md border border-kumo-hairline bg-kumo-recessed px-3 py-2.5 font-mono text-xs text-kumo-default">
              {wranglerSnippet}
            </pre>

            <pre className="m-0 overflow-x-auto rounded-md border border-kumo-hairline bg-kumo-recessed px-3 py-2.5 font-mono text-xs text-kumo-subtle">
              {usageSnippet}
            </pre>
          </div>

          <div className="flex justify-end gap-2 border-t border-kumo-line pt-4">
            <Button type="button" variant="secondary" disabled={submitting} onClick={onClose}>
              Cancel
            </Button>
            <Button type="submit" variant="primary" loading={submitting} icon={<FloppyDiskIcon size={14} />}>
              {editing ? 'Update binding' : 'Create CustomBinding'}
            </Button>
          </div>
        </form>
      </Dialog>
    </Dialog.Root>
  );
}
