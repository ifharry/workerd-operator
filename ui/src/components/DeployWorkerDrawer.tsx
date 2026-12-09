import { useState } from 'react';
import {
  Badge,
  Banner,
  Button,
  Dialog,
  Input,
  Select,
  Text,
} from '@cloudflare/kumo';
import {
  ClockIcon,
  DatabaseIcon,
  PlusIcon,
  RocketLaunchIcon,
  StackIcon,
  TrashIcon,
  WarningCircleIcon,
  XIcon,
} from '@phosphor-icons/react';
import type { CreateWorkerRequest, CustomBinding, WorkerBinding } from '../api/types';
import { NATIVE_BINDING_CATALOG } from '../utils/format';
import { CodeEditor } from './CodeEditor';

interface DeployWorkerDrawerProps {
  open: boolean;
  availableBindings: CustomBinding[];
  onClose: () => void;
  onDeploy: (req: CreateWorkerRequest) => Promise<void>;
}

const TEMPLATES: Record<string, { label: string; code: string }> = {
  custom: {
    label: 'Hello + KV + Custom',
    code: `export default {
  async fetch(request, env, ctx) {
    const url = new URL(request.url);
    console.log(\`[worker] \${request.method} \${url.pathname}\`);

    if (url.pathname === "/health") {
      return Response.json({ ok: true });
    }

    const hits = env.STATE ? await env.STATE.incr("hits", 1) : 1;
    const echo = env.ECHO ? await env.ECHO.ping() : { skipped: true };

    return Response.json({
      greeting: env.GREETING || "Hello from workerd-operator!",
      path: url.pathname,
      hits,
      echo,
    });
  },
};`,
  },
  fullNative: {
    label: 'Full Native (KV/D1/R2)',
    code: `export default {
  async fetch(request, env) {
    const url = new URL(request.url);
    const kvVal = env.APP_KV ? await env.APP_KV.get("feature:banner") : null;
    const dbRes = env.ORDERS_DB
      ? await env.ORDERS_DB.prepare("SELECT id, customer, status FROM orders LIMIT 5").all()
      : { results: [] };
    return Response.json({ path: url.pathname, kvVal, orders: dbRes.results });
  },
  async scheduled(controller, env, ctx) {
    console.log("Cron fired:", controller.cron);
  },
};`,
  },
  minimal: {
    label: 'Minimal Fetch',
    code: `export default {
  async fetch(request, env) {
    return Response.json({
      ok: true,
      url: request.url,
      method: request.method,
      env: env.APP_ENV || "development",
    });
  },
};`,
  },
};

interface NativeBindingDraft {
  id: string;
  type: string;
  name: string;
  primary: string;
  secondary: string;
  extraJson: string;
}

interface AttachedCustomBinding {
  id: string;
  varName: string;
  bindingType: string;
  configText: string;
}

function defaultDraftForType(type: string): Omit<NativeBindingDraft, 'id'> {
  switch (type) {
    case 'plain_text':
      return { type, name: 'GREETING', primary: 'Hello from workerd-operator!', secondary: '', extraJson: '' };
    case 'json':
      return { type, name: 'APP_CONFIG', primary: '{"featureX":true}', secondary: '', extraJson: '' };
    case 'kv_namespace':
      return { type, name: 'APP_KV', primary: 'app-kv-prod', secondary: '', extraJson: '' };
    case 'durable_object_namespace':
      return { type, name: 'CHAT_ROOM', primary: 'ChatRoom', secondary: '', extraJson: '{"enableSql":true}' };
    case 'r2_bucket':
      return { type, name: 'MEDIA_BUCKET', primary: 'media-assets', secondary: '', extraJson: '' };
    case 'd1':
      return { type, name: 'ORDERS_DB', primary: 'd1-orders-prod', secondary: 'orders-db', extraJson: '' };
    case 'queue':
      return { type, name: 'EMAIL_QUEUE', primary: 'email-jobs', secondary: '', extraJson: '' };
    case 'service':
      return { type, name: 'AUTH_SVC', primary: 'edge-auth-gateway', secondary: 'default', extraJson: '{"tier":"edge"}' };
    case 'analytics_engine':
      return { type, name: 'METRICS', primary: 'edge_requests', secondary: '', extraJson: '' };
    case 'hyperdrive':
      return { type, name: 'PG_POOL', primary: 'hd-analytics-pg', secondary: '', extraJson: '{"database":"analytics","host":"pg.db.svc","port":5432}' };
    case 'ratelimit':
      return { type, name: 'API_LIMITER', primary: 'rl-api', secondary: '100/60', extraJson: '' };
    case 'assets':
      return { type, name: 'ASSETS', primary: '/etc/workerd/assets', secondary: '', extraJson: '' };
    case 'crypto_key':
      return { type, name: 'HMAC_KEY', primary: 'raw', secondary: 'sign,verify', extraJson: '{"name":"HMAC","hash":"SHA-256"}' };
    case 'wasm_module':
      return { type, name: 'WASM_MOD', primary: 'module.wasm', secondary: '', extraJson: '' };
    case 'data_blob':
      return { type, name: 'STATIC_BIN', primary: 'aGVsbG8=', secondary: '', extraJson: '' };
    case 'text_blob':
      return { type, name: 'STATIC_TXT', primary: 'hello text blob', secondary: '', extraJson: '' };
    default:
      return { type, name: 'VAR', primary: '', secondary: '', extraJson: '' };
  }
}

function primaryPlaceholder(type: string): string {
  switch (type) {
    case 'plain_text': return 'String value';
    case 'json': return '{"key": "value"}';
    case 'kv_namespace': return 'Namespace ID (e.g. app-kv-prod)';
    case 'durable_object_namespace': return 'Class name (e.g. ChatRoom)';
    case 'r2_bucket': return 'Bucket name (e.g. media-assets)';
    case 'd1': return 'Database ID (e.g. d1-orders-prod)';
    case 'queue': return 'Queue name (e.g. email-jobs)';
    case 'service': return 'Target Worker name';
    case 'analytics_engine': return 'Dataset name (e.g. edge_requests)';
    case 'hyperdrive': return 'Hyperdrive ID';
    case 'ratelimit': return 'RateLimit namespace ID';
    case 'assets': return 'Assets directory';
    case 'crypto_key': return 'Key format (raw / jwk)';
    case 'wasm_module': return 'Module part name';
    case 'data_blob': return 'Base64 data';
    case 'text_blob': return 'Text content';
    default: return 'Value';
  }
}

function draftToWorkerBinding(d: NativeBindingDraft): WorkerBinding {
  const name = d.name.trim();
  const parsedExtra = (() => {
    if (!d.extraJson.trim()) return undefined;
    try {
      return JSON.parse(d.extraJson) as Record<string, unknown>;
    } catch {
      return undefined;
    }
  })();

  switch (d.type) {
    case 'plain_text':
      return { name, type: 'plain_text', text: d.primary };
    case 'text_blob':
      return { name, type: 'text_blob', text: d.primary };
    case 'json':
      return { name, type: 'json', json: d.primary || '{}' };
    case 'kv_namespace':
      return { name, type: 'kv_namespace', namespaceId: d.primary || 'default' };
    case 'durable_object_namespace':
      return {
        name,
        type: 'durable_object_namespace',
        className: d.primary || 'DurableObject',
        scriptName: d.secondary || undefined,
        enableSql: Boolean(parsedExtra?.enableSql),
      };
    case 'r2_bucket':
      return { name, type: 'r2_bucket', bucketName: d.primary || 'default', jurisdiction: d.secondary || undefined };
    case 'd1':
      return { name, type: 'd1', databaseId: d.primary || 'default', databaseName: d.secondary || d.primary || 'default' };
    case 'queue':
      return { name, type: 'queue', queueName: d.primary || 'default' };
    case 'service':
      return {
        name,
        type: 'service',
        service: d.primary || 'other-worker',
        entrypoint: d.secondary || undefined,
        props: parsedExtra,
      };
    case 'analytics_engine':
      return { name, type: 'analytics_engine', dataset: d.primary || 'default' };
    case 'hyperdrive':
      return { name, type: 'hyperdrive', id: d.primary || 'default', config: parsedExtra };
    case 'ratelimit': {
      const [lim, per] = (d.secondary || '100/60').split('/').map((n) => Number(n.trim()));
      return {
        name,
        type: 'ratelimit',
        namespaceId: d.primary || 'rl',
        simple: { limit: lim || 100, period: per || 60 },
      };
    }
    case 'assets':
      return { name, type: 'assets', directory: d.primary || '/etc/workerd/assets' };
    case 'crypto_key':
      return {
        name,
        type: 'crypto_key',
        cryptoKey: {
          format: d.primary || 'raw',
          usages: (d.secondary || 'sign').split(',').map((u) => u.trim()).filter(Boolean),
          algorithm: parsedExtra,
        },
      };
    case 'wasm_module':
      return { name, type: 'wasm_module', part: d.primary || 'module.wasm' };
    case 'data_blob':
      return { name, type: 'data_blob', data: d.primary };
    default:
      return { name, type: d.type, text: d.primary };
  }
}

export function DeployWorkerDrawer({
  open,
  availableBindings,
  onClose,
  onDeploy,
}: DeployWorkerDrawerProps) {
  const [name, setName] = useState('my-edge-worker');
  const [mainModule, setMainModule] = useState('index.js');
  const [compatibilityDate, setCompatibilityDate] = useState('2026-10-01');
  const [replicas, setReplicas] = useState('1');
  const [cronsText, setCronsText] = useState('');
  const [code, setCode] = useState(TEMPLATES.custom.code);
  const [nativeBindingType, setNativeBindingType] = useState('kv_namespace');
  const [nativeDrafts, setNativeDrafts] = useState<NativeBindingDraft[]>([
    { id: 'nb-1', ...defaultDraftForType('plain_text') },
  ]);
  const [customBindings, setCustomBindings] = useState<AttachedCustomBinding[]>([]);
  const [submitting, setSubmitting] = useState(false);
  const [error, setError] = useState<string | null>(null);

  const selectableNativeTypes = NATIVE_BINDING_CATALOG.filter((m) => m.type !== 'secret_text');
  const nativeSelectItems = Object.fromEntries(
    selectableNativeTypes.map((m) => [m.type, `${m.label} (${m.type})`])
  );

  const addNativeBinding = (typeToAdd: string) => {
    setNativeDrafts((prev) => [
      ...prev,
      { id: `nb-${Date.now()}-${Math.random().toString(36).slice(2, 5)}`, ...defaultDraftForType(typeToAdd) },
    ]);
  };

  const addCustomBinding = (cb?: CustomBinding) => {
    const target = cb || availableBindings[0];
    const bindingType = target?.binding_type || 'custom_echo';
    const defaultVar = bindingType
      .replace(/^custom_/, '')
      .replace(/[^a-zA-Z0-9_]/g, '_')
      .toUpperCase();
    const defaultCfg = target?.default_config ? JSON.stringify(target.default_config) : '{}';
    setCustomBindings((prev) => [
      ...prev,
      {
        id: `cb-${Date.now()}-${Math.random().toString(36).slice(2, 6)}`,
        varName: defaultVar || 'CUSTOM',
        bindingType,
        configText: defaultCfg,
      },
    ]);
  };

  const handleSubmit = async (e: React.FormEvent) => {
    e.preventDefault();
    setError(null);
    const trimmedName = name.trim().toLowerCase();
    if (!/^[a-z0-9][a-z0-9-]{0,61}[a-z0-9]?$/.test(trimmedName)) {
      setError('Worker name must be lowercase alphanumeric and hyphens (DNS-safe).');
      return;
    }
    if (!code.trim()) {
      setError('Worker JavaScript code cannot be empty.');
      return;
    }

    const bindings: WorkerBinding[] = [];
    for (const draft of nativeDrafts) {
      if (!draft.name.trim()) continue;
      bindings.push(draftToWorkerBinding(draft));
    }

    for (const cb of customBindings) {
      if (!cb.varName.trim()) continue;
      let parsedCfg: Record<string, unknown> = {};
      if (cb.configText.trim()) {
        try {
          parsedCfg = JSON.parse(cb.configText);
        } catch {
          setError(`Invalid JSON config for custom binding "${cb.varName}"`);
          return;
        }
      }
      bindings.push({
        name: cb.varName.trim(),
        type: cb.bindingType,
        config: parsedCfg,
      });
    }

    const crons = cronsText
      .split(',')
      .map((c) => c.trim())
      .filter(Boolean);

    setSubmitting(true);
    try {
      await onDeploy({
        name: trimmedName,
        code,
        main_module: mainModule.trim() || 'index.js',
        format: 'esm',
        compatibility_date: compatibilityDate.trim() || '2026-10-01',
        replicas: Math.max(1, Number(replicas) || 1),
        bindings,
        crons: crons.length > 0 ? crons : undefined,
      });
      onClose();
    } catch (err) {
      setError(err instanceof Error ? err.message : 'Failed to deploy Worker');
    } finally {
      setSubmitting(false);
    }
  };

  return (
    <Dialog.Root open={open} onOpenChange={(next) => !submitting && !next && onClose()}>
      <Dialog size="xl" className="max-h-[92vh] overflow-y-auto px-6 py-5">
        <form onSubmit={handleSubmit} className="grid gap-5">
          <div className="flex items-start justify-between gap-4">
            <div className="grid gap-1">
              <div className="flex items-center gap-2">
                <span className="h-lh flex items-center text-kumo-brand">
                  <RocketLaunchIcon size={18} />
                </span>
                <Dialog.Title className="text-lg font-semibold text-kumo-strong">
                  Deploy or upload Worker
                </Dialog.Title>
              </div>
              <Dialog.Description className="text-sm text-kumo-subtle">
                Deploy an ES Module Cloudflare Worker with all 16+ native bindings, Cron Triggers, and Erlang Custom Bindings.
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
              title="Deployment validation error"
              description={error}
            />
          )}

          <div className="grid gap-3 sm:grid-cols-4">
            <Input
              label="Worker name"
              size="sm"
              className="font-mono text-[0.9em]"
              value={name}
              onChange={(e) => setName(e.target.value)}
              placeholder="hello-worker"
              required
            />
            <Input
              label="Main module"
              size="sm"
              className="font-mono text-[0.9em]"
              value={mainModule}
              onChange={(e) => setMainModule(e.target.value)}
              placeholder="index.js"
            />
            <Input
              label="Compat date"
              size="sm"
              className="font-mono text-[0.9em]"
              value={compatibilityDate}
              onChange={(e) => setCompatibilityDate(e.target.value)}
              placeholder="2026-10-01"
            />
            <Input
              label="Replicas"
              type="number"
              min={1}
              max={20}
              size="sm"
              className="font-mono text-[0.9em]"
              value={replicas}
              onChange={(e) => setReplicas(e.target.value)}
            />
          </div>

          {/* Templates + Code Editor */}
          <div className="grid gap-2">
            <div className="flex flex-wrap items-center justify-between gap-2">
              <Text size="sm" bold>
                Worker ES Module source
              </Text>
              <div className="flex flex-wrap gap-1.5">
                {Object.entries(TEMPLATES).map(([k, tpl]) => (
                  <Button key={k} type="button" size="xs" variant="secondary" onClick={() => setCode(tpl.code)}>
                    {tpl.label}
                  </Button>
                ))}
              </div>
            </div>
            <CodeEditor
              value={code}
              onChange={setCode}
              minRows={10}
              allowFileUpload
              onFileLoaded={(filename) => {
                setMainModule(filename);
                if (name === 'my-edge-worker') {
                  const base = filename
                    .replace(/\.[^.]+$/, '')
                    .toLowerCase()
                    .replace(/[^a-z0-9-]+/g, '-');
                  if (base) setName(base);
                }
              }}
            />
          </div>

          {/* Native Bindings */}
          <div className="grid gap-2.5">
            <div className="flex flex-wrap items-center justify-between gap-2">
              <div className="flex items-center gap-1.5">
                <span className="h-lh flex items-center text-kumo-info">
                  <DatabaseIcon size={15} />
                </span>
                <Text size="sm" bold>
                  Native Cloudflare bindings
                </Text>
              </div>
              <div className="flex items-center gap-2">
                <Select
                  aria-label="Select native binding type"
                  size="sm"
                  className="w-60"
                  value={nativeBindingType}
                  onValueChange={(v) => setNativeBindingType(v ?? 'kv_namespace')}
                  items={nativeSelectItems}
                />
                <Button
                  type="button"
                  size="sm"
                  variant="secondary"
                  icon={<PlusIcon size={13} />}
                  onClick={() => addNativeBinding(nativeBindingType)}
                >
                  Add
                </Button>
              </div>
            </div>

            {nativeDrafts.length === 0 ? (
              <Text variant="secondary" size="xs">
                No native bindings added yet.
              </Text>
            ) : (
              <div className="grid gap-2">
                {nativeDrafts.map((row) => {
                  const needsSecondary = ['durable_object_namespace', 'd1', 'service', 'ratelimit', 'r2_bucket', 'crypto_key'].includes(row.type);
                  const needsExtra = ['service', 'hyperdrive', 'durable_object_namespace', 'crypto_key'].includes(row.type);
                  return (
                    <div
                      key={row.id}
                      className="grid gap-2 rounded-lg border border-kumo-line bg-kumo-elevated px-3 py-2.5"
                    >
                      <div className="flex flex-wrap items-center gap-2">
                        <Badge variant="blue" className="shrink-0 font-mono text-[11px]">
                          {row.type}
                        </Badge>
                        <Input
                          aria-label="Binding env name"
                          size="sm"
                          className="w-36 font-mono text-[0.9em]"
                          placeholder="ENV_NAME"
                          value={row.name}
                          onChange={(e) =>
                            setNativeDrafts((prev) =>
                              prev.map((r) => (r.id === row.id ? { ...r, name: e.target.value } : r))
                            )
                          }
                        />
                        <div className="min-w-[160px] flex-1">
                          <Input
                            aria-label="Binding value"
                            size="sm"
                            className="font-mono text-[0.9em]"
                            placeholder={primaryPlaceholder(row.type)}
                            value={row.primary}
                            onChange={(e) =>
                              setNativeDrafts((prev) =>
                                prev.map((r) => (r.id === row.id ? { ...r, primary: e.target.value } : r))
                              )
                            }
                          />
                        </div>
                        <Button
                          type="button"
                          size="xs"
                          variant="ghost"
                          shape="square"
                          aria-label="Remove binding"
                          icon={<TrashIcon size={13} />}
                          onClick={() => setNativeDrafts((prev) => prev.filter((r) => r.id !== row.id))}
                        />
                      </div>
                      {(needsSecondary || needsExtra) && (
                        <div className="grid gap-2 sm:grid-cols-2">
                          {needsSecondary && (
                            <Input
                              aria-label="Secondary option"
                              size="xs"
                              className="font-mono text-[0.9em]"
                              placeholder={
                                row.type === 'service'
                                  ? 'Entrypoint (optional)'
                                  : row.type === 'ratelimit'
                                    ? 'limit/period (e.g. 100/60)'
                                    : row.type === 'd1'
                                      ? 'Database name'
                                      : row.type === 'durable_object_namespace'
                                        ? 'Target script (optional)'
                                        : 'Secondary option'
                              }
                              value={row.secondary}
                              onChange={(e) =>
                                setNativeDrafts((prev) =>
                                  prev.map((r) =>
                                    r.id === row.id ? { ...r, secondary: e.target.value } : r
                                  )
                                )
                              }
                            />
                          )}
                          {needsExtra && (
                            <Input
                              aria-label="Extra JSON config"
                              size="xs"
                              className="font-mono text-[0.9em]"
                              placeholder={
                                row.type === 'service'
                                  ? 'Props JSON (e.g. {"tier":"pro"})'
                                  : 'Extra JSON config'
                              }
                              value={row.extraJson}
                              onChange={(e) =>
                                setNativeDrafts((prev) =>
                                  prev.map((r) =>
                                    r.id === row.id ? { ...r, extraJson: e.target.value } : r
                                  )
                                )
                              }
                            />
                          )}
                        </div>
                      )}
                    </div>
                  );
                })}
              </div>
            )}
          </div>

          {/* Cron Triggers */}
          <div className="grid gap-1.5">
            <div className="flex items-center gap-1.5">
              <span className="h-lh flex items-center text-kumo-warning">
                <ClockIcon size={15} />
              </span>
              <Text size="sm" bold>
                Cron triggers (optional, comma-separated 5-field expressions)
              </Text>
            </div>
            <Input
              aria-label="Cron triggers"
              size="sm"
              className="font-mono text-[0.9em]"
              value={cronsText}
              onChange={(e) => setCronsText(e.target.value)}
              placeholder="*/5 * * * *, 0 * * * *"
            />
          </div>

          {/* Custom Bindings */}
          <div className="grid gap-2.5">
            <div className="flex flex-wrap items-center justify-between gap-2">
              <div className="flex items-center gap-1.5">
                <span className="h-lh flex items-center text-kumo-subtle">
                  <StackIcon size={15} />
                </span>
                <Text size="sm" bold>
                  Attach Erlang custom bindings
                </Text>
              </div>
              <Button
                type="button"
                size="xs"
                variant="secondary"
                icon={<PlusIcon size={12} />}
                onClick={() => addCustomBinding()}
              >
                Attach binding
              </Button>
            </div>

            {availableBindings.length > 0 && (
              <div className="flex flex-wrap items-center gap-1.5">
                <Text variant="secondary" size="xs">
                  Quick add:
                </Text>
                {availableBindings.map((b) => (
                  <Button key={b.name} type="button" size="xs" variant="outline" onClick={() => addCustomBinding(b)}>
                    <span className="font-mono text-[11px]">
                      + {b.binding_type} ({b.provider_kind})
                    </span>
                  </Button>
                ))}
              </div>
            )}

            {customBindings.length > 0 && (
              <div className="grid gap-2">
                {customBindings.map((cb) => (
                  <div
                    key={cb.id}
                    className="grid gap-2 rounded-lg border border-kumo-line bg-kumo-elevated px-3 py-2.5"
                  >
                    <div className="flex flex-wrap items-center gap-2">
                      <Input
                        aria-label="Custom binding env var"
                        size="sm"
                        className="w-36 font-mono text-[0.9em]"
                        placeholder="ECHO"
                        value={cb.varName}
                        onChange={(e) =>
                          setCustomBindings((prev) =>
                            prev.map((x) => (x.id === cb.id ? { ...x, varName: e.target.value } : x))
                          )
                        }
                      />
                      <Select
                        aria-label="Custom binding type"
                        size="sm"
                        className="flex-1"
                        value={cb.bindingType}
                        onValueChange={(v) =>
                          setCustomBindings((prev) =>
                            prev.map((x) => (x.id === cb.id ? { ...x, bindingType: v ?? cb.bindingType } : x))
                          )
                        }
                        items={Object.fromEntries([
                          ...availableBindings.map((ab) => [ab.binding_type, `${ab.binding_type} (${ab.provider_kind})`]),
                          ...(availableBindings.some((ab) => ab.binding_type === cb.bindingType)
                            ? []
                            : [[cb.bindingType, cb.bindingType]]),
                        ])}
                      />
                      <Button
                        type="button"
                        size="xs"
                        variant="ghost"
                        shape="square"
                        aria-label="Remove custom binding"
                        icon={<TrashIcon size={13} />}
                        onClick={() => setCustomBindings((prev) => prev.filter((x) => x.id !== cb.id))}
                      />
                    </div>
                    <Input
                      aria-label="Custom binding config JSON"
                      size="xs"
                      className="font-mono text-[0.9em]"
                      placeholder='{"prefix": "demo:"}'
                      value={cb.configText}
                      onChange={(e) =>
                        setCustomBindings((prev) =>
                          prev.map((x) => (x.id === cb.id ? { ...x, configText: e.target.value } : x))
                        )
                      }
                    />
                  </div>
                ))}
              </div>
            )}
          </div>

          <div className="flex justify-end gap-2 border-t border-kumo-line pt-4">
            <Button type="button" variant="secondary" disabled={submitting} onClick={onClose}>
              Cancel
            </Button>
            <Button type="submit" variant="primary" loading={submitting} icon={<RocketLaunchIcon size={14} />}>
              Deploy Worker
            </Button>
          </div>
        </form>
      </Dialog>
    </Dialog.Root>
  );
}
