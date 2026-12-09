import { useCallback, useEffect, useMemo, useRef, useState } from 'react';
import {
  Badge,
  Button,
  Empty,
  Input,
  InputArea,
  LayerCard,
  Select,
  Surface,
  Table,
  Tabs,
  Text,
} from '@cloudflare/kumo';
import {
  ArrowLeftIcon,
  ArrowUpRightIcon,
  ArrowsClockwiseIcon,
  BroadcastIcon,
  CodeIcon,
  KeyIcon,
  PaperPlaneRightIcon,
  PauseIcon,
  PlayIcon,
  PlusIcon,
  RocketLaunchIcon,
  StackIcon,
  TrashIcon,
} from '@phosphor-icons/react';
import { api, isDemoMode } from '../api/client';
import { mockApi } from '../api/mock';
import type {
  InvokeWorkerResponse,
  TraceItem,
  WorkerDetail,
} from '../api/types';
import {
  buildCurlCommand,
  formatRelativeTime,
  formatTimeHms,
  getBindingBadgeVariant,
  isStandardBindingType,
  shortVersion,
  summarizeBindingConfig,
  tryFormatJson,
} from '../utils/format';
import { CodeEditor } from './CodeEditor';
import { CopyButton } from './CopyButton';
import { JsonView } from './JsonView';

interface WorkerDetailPageProps {
  workerName: string;
  initialTab?: 'invoke' | 'bindings' | 'logs' | 'code';
  onBack: () => void;
  onWorkerMutated: () => void;
  onTestBindingType: (bindingType: string) => void;
  onNotify: (type: 'success' | 'error' | 'info', title: string, detail?: string) => void;
}

interface HeaderRow {
  id: string;
  key: string;
  value: string;
}

const REGION_OPTIONS: Record<string, string> = {
  auto: 'Auto (Anycast nearest)',
  'us-east': 'us-east (East Coast Primary)',
  'us-west': 'us-west (West Coast Edge)',
  'eu-west': 'eu-west (EU West Edge)',
};

export function WorkerDetailPage({
  workerName,
  initialTab = 'invoke',
  onBack,
  onWorkerMutated,
  onTestBindingType,
  onNotify,
}: WorkerDetailPageProps) {
  const initialDemoWorker = isDemoMode() ? mockApi.getWorkerSync(workerName) : null;
  const [tab, setTab] = useState<'invoke' | 'bindings' | 'logs' | 'code'>(initialTab);
  const [worker, setWorker] = useState<WorkerDetail | null>(initialDemoWorker);
  const [loading, setLoading] = useState(!initialDemoWorker);
  const [loadError, setLoadError] = useState<string | null>(null);

  // Invoke Playground state
  const [method, setMethod] = useState('GET');
  const [path, setPath] = useState('/');
  const [clientRegion, setClientRegion] = useState('auto');
  const [reqSubTab, setReqSubTab] = useState<'headers' | 'body' | 'curl'>('headers');
  const [headers, setHeaders] = useState<HeaderRow[]>([
    { id: 'h1', key: 'Accept', value: 'application/json' },
  ]);
  const [reqBody, setReqBody] = useState('{\n  "hello": "workerd-operator"\n}');
  const [invoking, setInvoking] = useState(false);
  const [invokeRes, setInvokeRes] = useState<InvokeWorkerResponse | null>(null);
  const [responseView, setResponseView] = useState<'pretty' | 'raw'>('pretty');
  const [showResHeaders, setShowResHeaders] = useState(false);

  // Secrets state
  const [secrets, setSecrets] = useState<string[]>(() => initialDemoWorker?.secret_names ?? []);
  const [secretKey, setSecretKey] = useState('');
  const [secretVal, setSecretVal] = useState('');
  const [savingSecret, setSavingSecret] = useState(false);

  // Live Logs state
  const [logs, setLogs] = useState<TraceItem[]>([]);
  const [logsPaused, setLogsPaused] = useState(false);
  const [sseState, setSseState] = useState<'connecting' | 'open' | 'error'>('connecting');
  const [logLevelFilter, setLogLevelFilter] = useState<'all' | 'log' | 'info' | 'warn' | 'error'>('all');
  const [logSearch, setLogSearch] = useState('');
  const pausedRef = useRef(false);
  pausedRef.current = logsPaused;

  // Code Editor state
  const [selectedModuleIdx, setSelectedModuleIdx] = useState(0);
  const [editedCode, setEditedCode] = useState(() => initialDemoWorker?.modules?.[0]?.content ?? '');
  const [codeDirty, setCodeDirty] = useState(false);
  const [redeploying, setRedeploying] = useState(false);

  useEffect(() => {
    setTab(initialTab);
  }, [initialTab, workerName]);

  const fetchDetail = useCallback(async () => {
    setLoading(true);
    setLoadError(null);
    try {
      const [detail, secList] = await Promise.all([
        api.getWorker(workerName),
        api.listSecrets(workerName).catch(() => []),
      ]);
      setWorker(detail);
      setSecrets(secList.length > 0 ? secList : detail.secret_names ?? []);
      const firstMod = detail.modules?.[0];
      if (firstMod) {
        setEditedCode(firstMod.content ?? '');
        setSelectedModuleIdx(0);
        setCodeDirty(false);
      }
    } catch (err) {
      setLoadError(err instanceof Error ? err.message : 'Failed to load Worker');
    } finally {
      setLoading(false);
    }
  }, [workerName]);

  useEffect(() => {
    void fetchDetail();
  }, [fetchDetail]);

  useEffect(() => {
    if (tab !== 'logs') return;
    let active = true;
    setSseState('connecting');

    api
      .getLogs(workerName)
      .then((history) => {
        if (active) setLogs(history);
      })
      .catch(() => {});

    const unsub = api.subscribeLogs(
      workerName,
      (item) => {
        if (!active || pausedRef.current) return;
        setLogs((prev) => [...prev.slice(-199), item]);
      },
      (status) => {
        if (active) setSseState(status);
      }
    );

    return () => {
      active = false;
      unsub();
    };
  }, [tab, workerName]);

  const headersRecord = useMemo(() => {
    const map: Record<string, string> = {};
    for (const h of headers) {
      if (h.key.trim()) map[h.key.trim()] = h.value;
    }
    if (clientRegion !== 'auto') {
      map['X-Client-Region'] = clientRegion;
    }
    return map;
  }, [headers, clientRegion]);

  const curlCmd = useMemo(() => {
    const base =
      worker?.public_url ||
      `${typeof window !== 'undefined' ? window.location.origin : 'http://localhost:8787'}/w/${workerName}`;
    return buildCurlCommand(base, method, path, headersRecord, reqBody);
  }, [worker?.public_url, workerName, method, path, headersRecord, reqBody]);

  const handleInvoke = async (e?: React.FormEvent) => {
    e?.preventDefault();
    setInvoking(true);
    try {
      const res = await api.invokeWorker(workerName, {
        method,
        path: path.startsWith('/') ? path : `/${path}`,
        headers: headersRecord,
        body: method === 'GET' || method === 'HEAD' ? '' : reqBody,
      });
      setInvokeRes(res);
    } catch (err) {
      onNotify('error', 'Invoke failed', err instanceof Error ? err.message : String(err));
    } finally {
      setInvoking(false);
    }
  };

  const handleAddSecret = async (e: React.FormEvent) => {
    e.preventDefault();
    const k = secretKey.trim();
    if (!k || !secretVal) return;
    setSavingSecret(true);
    try {
      await api.putSecret(workerName, k, secretVal);
      setSecretKey('');
      setSecretVal('');
      const updated = await api.listSecrets(workerName);
      setSecrets(updated);
      onNotify('success', `Secret "${k}" saved`, 'Worker Kubernetes Secret updated.');
      onWorkerMutated();
      void fetchDetail();
    } catch (err) {
      onNotify('error', 'Failed to save secret', err instanceof Error ? err.message : String(err));
    } finally {
      setSavingSecret(false);
    }
  };

  const handleDeleteSecret = async (key: string) => {
    try {
      await api.deleteSecret(workerName, key);
      setSecrets((prev) => prev.filter((s) => s !== key));
      onNotify('info', `Secret "${key}" deleted`);
      onWorkerMutated();
      void fetchDetail();
    } catch (err) {
      onNotify('error', 'Failed to delete secret', err instanceof Error ? err.message : String(err));
    }
  };

  const handleRedeployCode = async () => {
    if (!worker) return;
    setRedeploying(true);
    try {
      const currentMod = worker.modules?.[selectedModuleIdx];
      const modName = currentMod?.name || worker.main_module || 'index.js';
      const updatedModules =
        worker.modules && worker.modules.length > 0
          ? worker.modules.map((m, idx) =>
              idx === selectedModuleIdx ? { ...m, content: editedCode } : m
            )
          : [{ name: modName, type: worker.format || 'esm', content: editedCode }];

      const saved = await api.saveWorker({
        name: worker.name,
        code: modName === worker.main_module ? editedCode : updatedModules[0].content,
        main_module: worker.main_module || modName,
        format: worker.format === 'sw' ? 'sw' : 'esm',
        compatibility_date: worker.compatibility_date,
        compatibility_flags: worker.compatibility_flags,
        bindings: worker.bindings,
        replicas: worker.replicas,
        modules: updatedModules,
      });
      setWorker(saved);
      setCodeDirty(false);
      onNotify('success', `Redeployed "${worker.name}"`, `Version ${shortVersion(saved.active_version_id)}`);
      onWorkerMutated();
    } catch (err) {
      onNotify('error', 'Redeploy failed', err instanceof Error ? err.message : String(err));
    } finally {
      setRedeploying(false);
    }
  };

  const filteredLogs = useMemo(() => {
    const q = logSearch.trim().toLowerCase();
    return logs.filter((item) => {
      const hasException = (item.exceptions?.length ?? 0) > 0 || item.outcome === 'exception';
      const itemLogs = item.logs ?? [];
      if (logLevelFilter !== 'all') {
        if (logLevelFilter === 'error') {
          if (!hasException && !itemLogs.some((l) => l.level === 'error')) return false;
        } else if (!itemLogs.some((l) => l.level === logLevelFilter)) {
          return false;
        }
      }
      if (!q) return true;
      return JSON.stringify(item).toLowerCase().includes(q);
    });
  }, [logs, logLevelFilter, logSearch]);

  if (loading && !worker) {
    return (
      <Surface className="rounded-xl px-5 py-10 text-center ring ring-kumo-line">
        <Text variant="secondary">Loading Worker {workerName}...</Text>
      </Surface>
    );
  }

  if (loadError || !worker) {
    return (
      <Surface className="rounded-xl px-5 py-8 ring ring-kumo-line">
        <Empty
          title={loadError || `Worker "${workerName}" not found`}
          contents={
            <Button variant="secondary" icon={<ArrowLeftIcon size={14} />} onClick={onBack}>
              Back to Workers
            </Button>
          }
        />
      </Surface>
    );
  }

  const publicUrl = worker.public_url || `/w/${worker.name}`;
  const formattedBody = invokeRes ? tryFormatJson(invokeRes.body) : null;
  const statusVariant =
    invokeRes && invokeRes.status >= 200 && invokeRes.status < 300
      ? 'success'
      : invokeRes && invokeRes.status >= 300 && invokeRes.status < 400
        ? 'warning'
        : 'error';

  const resHeadersLower = Object.fromEntries(
    Object.entries(invokeRes?.headers ?? {}).map(([k, v]) => [k.toLowerCase(), v])
  );
  const servedPop = resHeadersLower['x-served-by-pop'] || resHeadersLower['x-workerd-pop'];
  const servedRegion = resHeadersLower['x-pop-region'];
  const anycastIp = resHeadersLower['x-anycast-ip'];

  const standardBindings = (worker.bindings ?? []).filter((b) => isStandardBindingType(b.type));
  const customBindings = (worker.bindings ?? []).filter((b) => !isStandardBindingType(b.type));

  return (
    <div className="grid gap-6">
      {/* Worker Header & Tabs */}
      <LayerCard>
        <LayerCard.Secondary className="flex flex-wrap items-center justify-between gap-4 px-5 py-4">
          <div className="flex flex-wrap items-center gap-3">
            <Button size="sm" variant="secondary" icon={<ArrowLeftIcon size={14} />} onClick={onBack}>
              Workers
            </Button>
            <div className="grid gap-1">
              <div className="flex flex-wrap items-center gap-2">
                <Text as="h2" variant="heading" size="lg">
                  {worker.name}
                </Text>
                <Badge
                  variant={
                    worker.phase === 'Ready'
                      ? 'success'
                      : worker.phase === 'Failed'
                        ? 'error'
                        : 'warning'
                  }
                >
                  {worker.phase} ({worker.ready_replicas}/{worker.replicas})
                </Badge>
                <Badge variant="secondary" className="font-mono text-xs">
                  {(worker.format || 'esm').toUpperCase()}
                </Badge>
                {worker.origin_pop && (
                  <Badge variant="blue" className="font-mono text-xs">
                    origin: {worker.origin_pop}
                  </Badge>
                )}
              </div>
              <div className="flex flex-wrap items-center gap-3 font-mono text-xs text-kumo-subtle">
                <span>ns: {worker.namespace || 'default'}</span>
                <span>version: {shortVersion(worker.active_version_id)}</span>
                <span>compat: {worker.compatibility_date}</span>
                {worker.crons && worker.crons.length > 0 && <span>crons: {worker.crons.join(', ')}</span>}
                <span>updated {formatRelativeTime(worker.updated_at)}</span>
              </div>
            </div>
          </div>

          <div className="flex flex-wrap items-center gap-2">
            <a
              href={publicUrl}
              target="_blank"
              rel="noreferrer"
              className="inline-flex h-8 items-center gap-1.5 rounded-lg border border-kumo-line bg-kumo-base px-3 font-mono text-xs text-kumo-default hover:bg-kumo-tint"
            >
              {publicUrl.replace(/^https?:\/\/[^/]+/, '') || `/w/${worker.name}`}
              <ArrowUpRightIcon size={13} />
            </a>
            <CopyButton text={publicUrl} label="Copy URL" size="sm" />
            <Button
              size="sm"
              variant="secondary"
              shape="square"
              aria-label="Refresh worker"
              icon={<ArrowsClockwiseIcon size={14} />}
              onClick={() => void fetchDetail()}
            />
          </div>
        </LayerCard.Secondary>

        <LayerCard.Primary className="px-5 py-2.5">
          <Tabs
            variant="underline"
            value={tab}
            onValueChange={(v) => setTab(v as 'invoke' | 'bindings' | 'logs' | 'code')}
            tabs={[
              { value: 'invoke', label: 'Invoke playground' },
              { value: 'bindings', label: `Bindings & secrets (${(worker.bindings?.length ?? 0) + secrets.length})` },
              { value: 'logs', label: `Live logs${tab === 'logs' && sseState === 'open' && !logsPaused ? ' (live)' : ''}` },
              { value: 'code', label: `Code${codeDirty ? ' *' : ''}` },
            ]}
          />
        </LayerCard.Primary>
      </LayerCard>

      {/* TAB 1: INVOKE PLAYGROUND */}
      {tab === 'invoke' && (
        <div className="grid gap-6 lg:grid-cols-2">
          <LayerCard>
            <LayerCard.Secondary className="flex flex-wrap items-center justify-between gap-2 px-5 py-3.5">
              <Text as="h3" variant="heading">
                HTTP request builder
              </Text>
              <span className="font-mono text-xs text-kumo-subtle">
                POST /api/v1/workers/{worker.name}/invoke
              </span>
            </LayerCard.Secondary>

            <LayerCard.Primary className="px-5 py-4">
              <form onSubmit={handleInvoke} className="grid gap-4">
                <div className="flex flex-wrap items-center gap-2">
                  <Select
                    aria-label="HTTP method"
                    size="sm"
                    className="w-28 font-mono"
                    value={method}
                    onValueChange={(v) => setMethod(v ?? 'GET')}
                    items={{
                      GET: 'GET',
                      POST: 'POST',
                      PUT: 'PUT',
                      PATCH: 'PATCH',
                      DELETE: 'DELETE',
                    }}
                  />
                  <div className="min-w-[160px] flex-1">
                    <Input
                      aria-label="Request path"
                      size="sm"
                      className="font-mono text-[0.9em]"
                      value={path}
                      onChange={(e) => setPath(e.target.value)}
                      placeholder="/path?query=1"
                    />
                  </div>
                  <Button
                    type="submit"
                    size="sm"
                    variant="primary"
                    loading={invoking}
                    icon={<PaperPlaneRightIcon size={14} />}
                  >
                    Send request
                  </Button>
                </div>

                {/* Anycast East vs West Client Region Selector */}
                <div className="flex flex-wrap items-center justify-between gap-3 rounded-lg border border-kumo-line bg-kumo-elevated px-3.5 py-2.5">
                  <div className="flex items-center gap-2">
                    <span className="h-lh flex items-center text-kumo-brand">
                      <BroadcastIcon size={15} weight="fill" />
                    </span>
                    <div className="grid gap-0.5">
                      <Text size="xs" bold>
                        Anycast routing header (<span className="font-mono text-[0.9em]">X-Client-Region</span>)
                      </Text>
                      <Text variant="secondary" size="xs">
                        Test East Coast primary vs West Coast edge POP routing
                      </Text>
                    </div>
                  </div>
                  <Select
                    aria-label="Client region"
                    size="sm"
                    className="w-60"
                    value={clientRegion}
                    onValueChange={(v) => setClientRegion(v ?? 'auto')}
                    items={REGION_OPTIONS}
                  />
                </div>

                {/* Quick paths */}
                <div className="flex flex-wrap items-center gap-1.5">
                  <Text variant="secondary" size="xs">
                    Quick paths:
                  </Text>
                  {['/', '/health', '/bindings/all', '/echo'].map((p) => (
                    <Button key={p} type="button" size="xs" variant="outline" onClick={() => setPath(p)}>
                      <span className="font-mono text-[11px]">{p}</span>
                    </Button>
                  ))}
                </div>

                <Tabs
                  variant="segmented"
                  size="sm"
                  value={reqSubTab}
                  onValueChange={(v) => setReqSubTab(v as 'headers' | 'body' | 'curl')}
                  tabs={[
                    { value: 'headers', label: `Headers (${Object.keys(headersRecord).length})` },
                    { value: 'body', label: 'Body' },
                    { value: 'curl', label: 'cURL' },
                  ]}
                />

                {reqSubTab === 'headers' && (
                  <div className="grid gap-2">
                    {clientRegion !== 'auto' && (
                      <div className="flex items-center justify-between rounded-md border border-kumo-hairline bg-kumo-elevated px-3 py-1.5 font-mono text-xs text-kumo-subtle">
                        <span>X-Client-Region</span>
                        <Badge variant="orange" className="font-mono text-[11px]">
                          {clientRegion}
                        </Badge>
                      </div>
                    )}
                    {headers.map((h) => (
                      <div key={h.id} className="flex items-center gap-2">
                        <Input
                          aria-label="Header name"
                          size="sm"
                          className="flex-1 font-mono text-[0.9em]"
                          placeholder="Header-Name"
                          value={h.key}
                          onChange={(e) =>
                            setHeaders((prev) =>
                              prev.map((x) => (x.id === h.id ? { ...x, key: e.target.value } : x))
                            )
                          }
                        />
                        <Input
                          aria-label="Header value"
                          size="sm"
                          className="flex-1 font-mono text-[0.9em]"
                          placeholder="value"
                          value={h.value}
                          onChange={(e) =>
                            setHeaders((prev) =>
                              prev.map((x) => (x.id === h.id ? { ...x, value: e.target.value } : x))
                            )
                          }
                        />
                        <Button
                          type="button"
                          size="xs"
                          variant="ghost"
                          shape="square"
                          aria-label="Remove header"
                          icon={<TrashIcon size={13} />}
                          onClick={() => setHeaders((prev) => prev.filter((x) => x.id !== h.id))}
                        />
                      </div>
                    ))}
                    <div>
                      <Button
                        type="button"
                        size="xs"
                        variant="secondary"
                        icon={<PlusIcon size={12} />}
                        onClick={() =>
                          setHeaders((prev) => [...prev, { id: `h-${Date.now()}`, key: '', value: '' }])
                        }
                      >
                        Add header
                      </Button>
                    </div>
                  </div>
                )}

                {reqSubTab === 'body' && (
                  <div className="grid gap-2">
                    <div className="flex items-center justify-between">
                      <Text variant="secondary" size="xs">
                        Request payload ({method === 'GET' ? 'ignored on GET' : 'UTF-8 / JSON'})
                      </Text>
                      <Button
                        type="button"
                        size="xs"
                        variant="secondary"
                        onClick={() => {
                          const fmt = tryFormatJson(reqBody);
                          if (fmt.isJson) setReqBody(fmt.formatted);
                        }}
                      >
                        Format JSON
                      </Button>
                    </div>
                    <InputArea
                      aria-label="Request body"
                      className="font-mono text-[0.9em]"
                      rows={7}
                      value={reqBody}
                      onChange={(e) => setReqBody(e.target.value)}
                      placeholder='{"key": "value"}'
                    />
                  </div>
                )}

                {reqSubTab === 'curl' && (
                  <div className="overflow-hidden rounded-lg border border-kumo-line bg-kumo-recessed">
                    <div className="flex items-center justify-between border-b border-kumo-line bg-kumo-elevated px-3.5 py-2">
                      <span className="font-mono text-xs text-kumo-subtle">curl command</span>
                      <CopyButton text={curlCmd} />
                    </div>
                    <pre className="m-0 overflow-x-auto px-3.5 py-3 font-mono text-xs leading-relaxed text-kumo-default">
                      {curlCmd}
                    </pre>
                  </div>
                )}
              </form>
            </LayerCard.Primary>
          </LayerCard>

          {/* Response Inspector */}
          <LayerCard>
            <LayerCard.Secondary className="flex flex-wrap items-center justify-between gap-2 px-5 py-3.5">
              <Text as="h3" variant="heading">
                Response
              </Text>
              {invokeRes && (
                <div className="flex flex-wrap items-center gap-1.5">
                  <Badge variant={statusVariant} className="font-mono text-xs">
                    HTTP {invokeRes.status}
                  </Badge>
                  <Badge variant="blue" className="font-mono text-xs">
                    {invokeRes.duration_ms} ms
                  </Badge>
                  {servedPop && (
                    <Badge variant="orange" className="font-mono text-xs">
                      POP: {servedPop}
                      {servedRegion ? ` (${servedRegion})` : ''}
                    </Badge>
                  )}
                  {anycastIp && (
                    <Badge variant="secondary" className="font-mono text-xs">
                      VIP {anycastIp}
                    </Badge>
                  )}
                </div>
              )}
            </LayerCard.Secondary>

            <LayerCard.Primary className="grid gap-3 px-5 py-4">
              {!invokeRes ? (
                <Empty
                  size="sm"
                  icon={<PlayIcon size={32} className="text-kumo-brand" />}
                  title="Ready to invoke"
                  description={`Send an HTTP request to ${worker.name} via the Edge Gateway or Anycast router.`}
                />
              ) : (
                <>
                  <div className="flex flex-wrap items-center justify-between gap-2">
                    <Tabs
                      variant="segmented"
                      size="sm"
                      value={responseView}
                      onValueChange={(v) => setResponseView(v as 'pretty' | 'raw')}
                      tabs={[
                        { value: 'pretty', label: formattedBody?.isJson ? 'Pretty JSON' : 'Formatted' },
                        { value: 'raw', label: 'Raw' },
                      ]}
                    />
                    <div className="flex items-center gap-1.5">
                      <Button
                        size="xs"
                        variant="secondary"
                        onClick={() => setShowResHeaders((s) => !s)}
                      >
                        Headers ({Object.keys(invokeRes.headers ?? {}).length})
                      </Button>
                      <CopyButton text={invokeRes.body ?? ''} label="Copy body" />
                    </div>
                  </div>

                  {showResHeaders && (
                    <div className="overflow-x-auto rounded-lg border border-kumo-line">
                      <Table>
                        <Table.Body>
                          {Object.entries(invokeRes.headers ?? {}).map(([k, v]) => (
                            <Table.Row key={k}>
                              <Table.Cell className="font-mono text-xs font-medium text-kumo-info">
                                {k}
                              </Table.Cell>
                              <Table.Cell className="font-mono text-xs text-kumo-subtle">{v}</Table.Cell>
                            </Table.Row>
                          ))}
                        </Table.Body>
                      </Table>
                    </div>
                  )}

                  {responseView === 'pretty' && formattedBody?.isJson ? (
                    <JsonView value={invokeRes.body} maxHeight={380} />
                  ) : (
                    <div className="overflow-hidden rounded-lg border border-kumo-line bg-kumo-recessed">
                      <pre className="m-0 max-h-[380px] overflow-auto px-3.5 py-3 font-mono text-xs text-kumo-default">
                        {invokeRes.body || '(empty response body)'}
                      </pre>
                    </div>
                  )}
                </>
              )}
            </LayerCard.Primary>
          </LayerCard>
        </div>
      )}

      {/* TAB 2: BINDINGS & SECRETS */}
      {tab === 'bindings' && (
        <div className="grid gap-6 lg:grid-cols-2">
          <LayerCard>
            <LayerCard.Secondary className="flex items-center justify-between px-5 py-3.5">
              <div className="flex items-center gap-2">
                <span className="h-lh flex items-center text-kumo-subtle">
                  <StackIcon size={16} />
                </span>
                <Text as="h3" variant="heading">
                  Attached bindings ({worker.bindings?.length ?? 0})
                </Text>
              </div>
            </LayerCard.Secondary>

            <LayerCard.Primary className="grid gap-5 px-5 py-4">
              <div className="grid gap-2">
                <Text size="xs" bold>
                  Custom bindings ({customBindings.length})
                </Text>
                {customBindings.length === 0 ? (
                  <Text variant="secondary" size="xs">
                    No custom bindings attached to this Worker.
                  </Text>
                ) : (
                  <div className="grid gap-2">
                    {customBindings.map((b) => (
                      <div
                        key={`${b.name}-${b.type}`}
                        className="grid gap-1.5 rounded-lg border border-kumo-line bg-kumo-elevated px-3.5 py-2.5"
                      >
                        <div className="flex items-center justify-between gap-2">
                          <div className="flex items-center gap-2">
                            <span className="font-mono text-sm font-medium text-kumo-strong">
                              env.{b.name}
                            </span>
                            <Badge variant="purple" className="font-mono text-xs">
                              {b.type}
                            </Badge>
                          </div>
                          <Button
                            size="xs"
                            variant="secondary"
                            onClick={() => onTestBindingType(b.type)}
                          >
                            Test RPC
                          </Button>
                        </div>
                        <span className="font-mono text-xs text-kumo-subtle">
                          {summarizeBindingConfig(b)}
                        </span>
                      </div>
                    ))}
                  </div>
                )}
              </div>

              <div className="grid gap-2">
                <Text size="xs" bold>
                  Native Cloudflare bindings ({standardBindings.length})
                </Text>
                {standardBindings.length === 0 ? (
                  <Text variant="secondary" size="xs">
                    No native bindings configured.
                  </Text>
                ) : (
                  <div className="overflow-x-auto rounded-lg border border-kumo-line">
                    <Table>
                      <Table.Header>
                        <Table.Row>
                          <Table.Head>Name</Table.Head>
                          <Table.Head>Type</Table.Head>
                          <Table.Head>Target / config</Table.Head>
                        </Table.Row>
                      </Table.Header>
                      <Table.Body>
                        {standardBindings.map((b) => (
                          <Table.Row key={`${b.name}-${b.type}`}>
                            <Table.Cell className="font-mono text-xs font-medium text-kumo-strong">
                              {b.name}
                            </Table.Cell>
                            <Table.Cell>
                              <Badge
                                variant={getBindingBadgeVariant(b.type)}
                                className="font-mono text-[11px]"
                              >
                                {b.type}
                              </Badge>
                            </Table.Cell>
                            <Table.Cell className="font-mono text-xs text-kumo-subtle">
                              {summarizeBindingConfig(b)}
                            </Table.Cell>
                          </Table.Row>
                        ))}
                      </Table.Body>
                    </Table>
                  </div>
                )}
              </div>
            </LayerCard.Primary>
          </LayerCard>

          <div className="grid gap-6 self-start">
            <LayerCard>
              <LayerCard.Secondary className="flex items-center justify-between px-5 py-3.5">
                <div className="flex items-center gap-2">
                  <span className="h-lh flex items-center text-kumo-warning">
                    <KeyIcon size={16} />
                  </span>
                  <Text as="h3" variant="heading">
                    Worker secrets ({secrets.length})
                  </Text>
                </div>
              </LayerCard.Secondary>

              <LayerCard.Primary className="grid gap-4 px-5 py-4">
                <form onSubmit={handleAddSecret} className="grid gap-3">
                  <div className="grid gap-3 sm:grid-cols-2">
                    <Input
                      label="Secret key"
                      size="sm"
                      className="font-mono text-[0.9em]"
                      value={secretKey}
                      onChange={(e) => setSecretKey(e.target.value)}
                      placeholder="API_SECRET"
                      required
                    />
                    <Input
                      label="Secret value"
                      type="password"
                      size="sm"
                      className="font-mono text-[0.9em]"
                      value={secretVal}
                      onChange={(e) => setSecretVal(e.target.value)}
                      placeholder="sk_live_..."
                      required
                    />
                  </div>
                  <div className="flex justify-end">
                    <Button
                      type="submit"
                      size="sm"
                      variant="primary"
                      loading={savingSecret}
                      icon={<PlusIcon size={14} />}
                    >
                      Put secret
                    </Button>
                  </div>
                </form>

                {secrets.length === 0 ? (
                  <Text variant="secondary" size="xs">
                    No encrypted secrets configured for this Worker.
                  </Text>
                ) : (
                  <div className="grid gap-2">
                    {secrets.map((key) => (
                      <div
                        key={key}
                        className="flex items-center justify-between rounded-lg border border-kumo-line bg-kumo-elevated px-3.5 py-2"
                      >
                        <div className="flex items-center gap-2">
                          <span className="font-mono text-xs font-medium text-kumo-strong">{key}</span>
                          <Badge variant="warning" className="font-mono text-[11px]">
                            encrypted
                          </Badge>
                        </div>
                        <Button
                          size="xs"
                          variant="secondary-destructive"
                          shape="square"
                          aria-label={`Delete secret ${key}`}
                          icon={<TrashIcon size={12} />}
                          onClick={() => void handleDeleteSecret(key)}
                        />
                      </div>
                    ))}
                  </div>
                )}
              </LayerCard.Primary>
            </LayerCard>
          </div>
        </div>
      )}

      {/* TAB 3: LIVE SSE LOGS */}
      {tab === 'logs' && (
        <LayerCard>
          <LayerCard.Secondary className="flex flex-wrap items-center justify-between gap-3 px-5 py-3.5">
            <div className="flex flex-wrap items-center gap-2">
              <Text as="h3" variant="heading">
                Live tail logs ({filteredLogs.length})
              </Text>
              <Badge
                variant={
                  logsPaused
                    ? 'warning'
                    : sseState === 'open'
                      ? 'success'
                      : sseState === 'error'
                        ? 'error'
                        : 'secondary'
                }
              >
                {logsPaused ? 'Paused' : sseState === 'open' ? 'Streaming SSE' : sseState}
              </Badge>
            </div>
            <div className="flex flex-wrap items-center gap-2">
              <Input
                aria-label="Search logs"
                size="sm"
                className="w-48"
                placeholder="Search logs..."
                value={logSearch}
                onChange={(e) => setLogSearch(e.target.value)}
              />
              <Tabs
                variant="segmented"
                size="sm"
                value={logLevelFilter}
                onValueChange={(v) => setLogLevelFilter(v as typeof logLevelFilter)}
                tabs={[
                  { value: 'all', label: 'All' },
                  { value: 'log', label: 'Log' },
                  { value: 'info', label: 'Info' },
                  { value: 'warn', label: 'Warn' },
                  { value: 'error', label: 'Error' },
                ]}
              />
              <Button
                size="sm"
                variant="secondary"
                icon={logsPaused ? <PlayIcon size={13} /> : <PauseIcon size={13} />}
                onClick={() => setLogsPaused((p) => !p)}
              >
                {logsPaused ? 'Resume' : 'Pause'}
              </Button>
              <Button size="sm" variant="ghost" onClick={() => setLogs([])}>
                Clear
              </Button>
            </div>
          </LayerCard.Secondary>

          <LayerCard.Primary className="px-5 py-4">
            {filteredLogs.length === 0 ? (
              <Empty
                size="sm"
                title="Waiting for Worker trace events"
                description="Invoke the Worker or wait for live traffic to stream console logs via Erlang tail."
              />
            ) : (
              <div className="grid max-h-[460px] gap-2 overflow-y-auto font-mono text-xs">
                {filteredLogs.map((item, idx) => (
                  <div
                    key={`${item.eventTimestamp ?? idx}-${idx}`}
                    className="grid gap-1 rounded-lg border border-kumo-hairline bg-kumo-elevated px-3.5 py-2.5"
                  >
                    <div className="flex flex-wrap items-center justify-between gap-2">
                      <div className="flex flex-wrap items-center gap-2">
                        <span className="text-kumo-subtle">{formatTimeHms(item.eventTimestamp)}</span>
                        <Badge variant={item.outcome === 'ok' ? 'success' : 'error'}>
                          {item.outcome || 'ok'}
                        </Badge>
                        {item.event?.request && (
                          <span className="text-kumo-strong">
                            {item.event.request.method} {item.event.request.url}
                          </span>
                        )}
                      </div>
                      {item.event?.response?.status && (
                        <Badge variant="blue">HTTP {item.event.response.status}</Badge>
                      )}
                    </div>
                    {(item.logs ?? []).map((entry, lidx) => (
                      <div key={lidx} className="flex items-start gap-2 pl-2 text-kumo-default">
                        <Badge
                          variant={
                            entry.level === 'error'
                              ? 'error'
                              : entry.level === 'warn'
                                ? 'warning'
                                : 'secondary'
                          }
                        >
                          {entry.level}
                        </Badge>
                        <span className="break-all">
                          {(entry.message ?? [])
                            .map((m) => (typeof m === 'string' ? m : JSON.stringify(m)))
                            .join(' ')}
                        </span>
                      </div>
                    ))}
                  </div>
                ))}
              </div>
            )}
          </LayerCard.Primary>
        </LayerCard>
      )}

      {/* TAB 4: CODE EDITOR */}
      {tab === 'code' && (
        <LayerCard>
          <LayerCard.Secondary className="flex flex-wrap items-center justify-between gap-3 px-5 py-3.5">
            <div className="flex flex-wrap items-center gap-2">
              <span className="h-lh flex items-center text-kumo-info">
                <CodeIcon size={16} />
              </span>
              <Text as="h3" variant="heading">
                Worker source modules
              </Text>
              {(worker.modules ?? []).map((m, idx) => (
                <Button
                  key={m.name}
                  size="xs"
                  variant={idx === selectedModuleIdx ? 'primary' : 'secondary'}
                  onClick={() => {
                    setSelectedModuleIdx(idx);
                    setEditedCode(m.content ?? '');
                    setCodeDirty(false);
                  }}
                >
                  <span className="font-mono">{m.name}</span>
                </Button>
              ))}
            </div>
            <div className="flex items-center gap-2">
              {codeDirty && <Badge variant="warning">Unsaved changes</Badge>}
              <Button
                size="sm"
                variant="primary"
                loading={redeploying}
                disabled={!codeDirty}
                icon={<RocketLaunchIcon size={14} />}
                onClick={() => void handleRedeployCode()}
              >
                Save &amp; redeploy
              </Button>
            </div>
          </LayerCard.Secondary>
          <LayerCard.Primary className="px-5 py-4">
            <CodeEditor
              value={editedCode}
              onChange={(next) => {
                setEditedCode(next);
                setCodeDirty(true);
              }}
              minRows={18}
              allowFileUpload
            />
          </LayerCard.Primary>
        </LayerCard>
      )}
    </div>
  );
}
