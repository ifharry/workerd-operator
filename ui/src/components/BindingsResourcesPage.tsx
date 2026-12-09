import { useCallback, useEffect, useState } from 'react';
import { Play, Plus, RefreshCw, Send, Trash2 } from 'lucide-react';
import { api } from '@/api/client';
import type {
  AnalyticsDataPoint,
  BindingCatalogEntry,
  D1DatabaseInfo,
  D1QueryResult,
  DurableObjectNamespaceInfo,
  KvKeyEntry,
  KvNamespaceInfo,
  QueueInfo,
  R2BackingConfig,
  R2BucketInfo,
  R2ObjectEntry,
  SecretsStoreSecretInfo,
  VectorizeIndexInfo,
  WorkflowSummaryInfo,
} from '@/api/types';
import { BindingCatalogTable } from '@/components/BindingCatalogPicker';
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
import { Tabs, TabsContent, TabsList, TabsTrigger } from '@/components/ui/tabs';
import { Textarea } from '@/components/ui/textarea';
import { formatBytes, formatRelativeTime } from '@/lib/utils';

export function BindingsResourcesPage({
  catalog,
  initialTab = 'catalog',
  notify,
}: {
  catalog: BindingCatalogEntry[];
  initialTab?: string;
  notify: (type: 'success' | 'error' | 'info', title: string, detail?: string) => void;
}) {
  const [tab, setTab] = useState(initialTab);

  // KV state
  const [kvNamespaces, setKvNamespaces] = useState<KvNamespaceInfo[]>([]);
  const [selectedKv, setSelectedKv] = useState('');
  const [kvKeys, setKvKeys] = useState<KvKeyEntry[]>([]);
  const [kvDialogOpen, setKvDialogOpen] = useState(false);
  const [kvKeyInput, setKvKeyInput] = useState('');
  const [kvValInput, setKvValInput] = useState('');
  const [kvTtlInput, setKvTtlInput] = useState('');

  // R2 state
  const [r2Buckets, setR2Buckets] = useState<R2BucketInfo[]>([]);
  const [selectedR2, setSelectedR2] = useState('');
  const [r2Objects, setR2Objects] = useState<R2ObjectEntry[]>([]);
  const [r2ObjOpen, setR2ObjOpen] = useState(false);
  const [r2ObjKey, setR2ObjKey] = useState('');
  const [r2ObjBody, setR2ObjBody] = useState('');
  const [r2BackingOpen, setR2BackingOpen] = useState(false);
  const [backingCfg, setBackingCfg] = useState<R2BackingConfig>({
    provider: 's3',
    endpoint: 'http://minio.workerd-system.svc:9000',
    region: 'us-east-1',
    backing_bucket: '',
    prefix: '',
    access_key_id: '',
    secret_access_key: '',
    path: '/data/r2',
  });

  // D1 state
  const [d1Databases, setD1Databases] = useState<D1DatabaseInfo[]>([]);
  const [selectedD1, setSelectedD1] = useState('');
  const [d1Sql, setD1Sql] = useState("SELECT name, type FROM sqlite_master WHERE type='table';");
  const [d1Result, setD1Result] = useState<D1QueryResult | null>(null);
  const [runningSql, setRunningSql] = useState(false);

  // DO & Queues state
  const [doNamespaces, setDoNamespaces] = useState<DurableObjectNamespaceInfo[]>([]);
  const [queues, setQueues] = useState<QueueInfo[]>([]);
  const [queueMsgOpen, setQueueMsgOpen] = useState<string | null>(null);
  const [queueMsgBody, setQueueMsgBody] = useState('{"event":"order.created","id":"ord_101"}');

  // Analytics, AI, Vectorize, Workflows, Secrets Store
  const [datasets, setDatasets] = useState<string[]>([]);
  const [selectedDataset, setSelectedDataset] = useState('edge_requests');
  const [analyticsPoints, setAnalyticsPoints] = useState<AnalyticsDataPoint[]>([]);
  const [vectorizeIndexes, setVectorizeIndexes] = useState<VectorizeIndexInfo[]>([]);
  const [workflows, setWorkflows] = useState<WorkflowSummaryInfo[]>([]);
  const [secretsStore, setSecretsStore] = useState<SecretsStoreSecretInfo[]>([]);

  // Native Binding runner
  const [nativeKey, setNativeKey] = useState('ai');
  const [nativeOp, setNativeOp] = useState('run');
  const [nativePayload, setNativePayload] = useState(
    '{\n  "model": "@cf/meta/llama-3.1-8b-instruct",\n  "prompt": "Summarize edge isolate scaling in one sentence."\n}'
  );
  const [nativeResult, setNativeResult] = useState<{
    ok: boolean;
    result: unknown;
    error?: string;
    duration_ms: number;
  } | null>(null);
  const [runningNative, setRunningNative] = useState(false);

  const loadExplorers = useCallback(async () => {
    const [kvs, r2s, d1s, dos, qs, ds, vecs, wfs, secs] = await Promise.all([
      api.listKvNamespaces().catch(() => []),
      api.listR2Buckets().catch(() => []),
      api.listD1Databases().catch(() => []),
      api.listDoNamespaces().catch(() => []),
      api.listQueues().catch(() => []),
      api.listAnalyticsDatasets().catch(() => ['edge_requests']),
      api.listVectorizeIndexes().catch(() => []),
      api.listWorkflows().catch(() => []),
      api.listSecretsStore().catch(() => []),
    ]);
    setKvNamespaces(kvs);
    if (!selectedKv && kvs[0]) setSelectedKv(kvs[0].id);
    setR2Buckets(r2s);
    if (!selectedR2 && r2s[0]) setSelectedR2(r2s[0].name);
    setD1Databases(d1s);
    if (!selectedD1 && d1s[0]) setSelectedD1(d1s[0].uuid);
    setDoNamespaces(dos);
    setQueues(qs);
    setDatasets(ds);
    if (ds[0]) setSelectedDataset(ds[0]);
    setVectorizeIndexes(vecs);
    setWorkflows(wfs);
    setSecretsStore(secs);
  }, [selectedKv, selectedR2, selectedD1]);

  useEffect(() => {
    if (tab !== 'catalog') {
      void loadExplorers();
    }
  }, [tab, loadExplorers]);

  useEffect(() => {
    if (tab === 'kv' && selectedKv) {
      api.listKvKeys(selectedKv).then(setKvKeys).catch(() => setKvKeys([]));
    }
  }, [tab, selectedKv]);

  useEffect(() => {
    if (tab === 'r2' && selectedR2) {
      api.listR2Objects(selectedR2).then(setR2Objects).catch(() => setR2Objects([]));
    }
  }, [tab, selectedR2]);

  useEffect(() => {
    if (tab === 'native' && selectedDataset) {
      api.queryAnalytics(selectedDataset).then(setAnalyticsPoints).catch(() => setAnalyticsPoints([]));
    }
  }, [tab, selectedDataset]);

  const enabledCount = catalog.filter((b) => b.enabled).length;
  const downstreamConfiguredCount = catalog.filter(
    (b) => b.requires_downstream && b.downstream_configured
  ).length;
  const downstreamTotalCount = catalog.filter((b) => b.requires_downstream).length;

  const handleCatalogExplore = (entry: BindingCatalogEntry) => {
    if (entry.key === 'kv') setTab('kv');
    else if (entry.key === 'r2') setTab('r2');
    else if (entry.key === 'd1') setTab('d1');
    else if (entry.key === 'durable_objects' || entry.key === 'queues') setTab('state');
    else {
      setNativeKey(entry.key);
      setNativeOp(entry.methods[0] || 'inspect');
      setTab('native');
    }
  };

  const handlePutKv = async (e: React.FormEvent) => {
    e.preventDefault();
    if (!selectedKv || !kvKeyInput.trim()) return;
    try {
      await api.putKvValue(
        selectedKv,
        kvKeyInput.trim(),
        kvValInput,
        kvTtlInput ? Number(kvTtlInput) : undefined
      );
      setKvDialogOpen(false);
      setKvKeyInput('');
      setKvValInput('');
      setKvTtlInput('');
      setKvKeys(await api.listKvKeys(selectedKv));
      notify('success', 'KV entry saved', kvKeyInput.trim());
    } catch (err) {
      notify('error', 'Failed to put KV entry', err instanceof Error ? err.message : undefined);
    }
  };

  const handleDeleteKv = async (key: string) => {
    try {
      await api.deleteKvValue(selectedKv, key);
      setKvKeys(await api.listKvKeys(selectedKv));
      notify('success', 'KV key deleted', key);
    } catch (err) {
      notify('error', 'Failed to delete key', err instanceof Error ? err.message : undefined);
    }
  };

  const handleSaveR2Backing = async (e: React.FormEvent) => {
    e.preventDefault();
    if (!selectedR2) return;
    try {
      await api.configureR2Backing(selectedR2, backingCfg);
      setR2BackingOpen(false);
      setR2Buckets(await api.listR2Buckets());
      notify('success', 'R2 backing bucket attached', `${selectedR2} → ${backingCfg.provider}`);
    } catch (err) {
      notify('error', 'Failed to configure R2 backing', err instanceof Error ? err.message : undefined);
    }
  };

  const handlePutR2Object = async (e: React.FormEvent) => {
    e.preventDefault();
    if (!selectedR2 || !r2ObjKey.trim()) return;
    try {
      await api.putR2Object(selectedR2, r2ObjKey.trim(), r2ObjBody, 'application/json');
      setR2ObjOpen(false);
      setR2ObjKey('');
      setR2ObjBody('');
      setR2Objects(await api.listR2Objects(selectedR2));
      notify('success', 'R2 object uploaded', r2ObjKey.trim());
    } catch (err) {
      notify('error', 'Failed to upload object', err instanceof Error ? err.message : undefined);
    }
  };

  const handleRunD1 = async () => {
    if (!selectedD1 || !d1Sql.trim()) return;
    setRunningSql(true);
    try {
      const res = await api.queryD1(selectedD1, d1Sql);
      setD1Result(res);
    } catch (err) {
      notify('error', 'SQL query failed', err instanceof Error ? err.message : undefined);
    } finally {
      setRunningSql(false);
    }
  };

  const handleSendQueue = async (e: React.FormEvent) => {
    e.preventDefault();
    if (!queueMsgOpen) return;
    try {
      let body: unknown = queueMsgBody;
      try {
        body = JSON.parse(queueMsgBody);
      } catch {
        // send as string
      }
      await api.enqueueMessage(queueMsgOpen, body);
      setQueueMsgOpen(null);
      setQueues(await api.listQueues());
      notify('success', 'Message enqueued', queueMsgOpen);
    } catch (err) {
      notify('error', 'Failed to send message', err instanceof Error ? err.message : undefined);
    }
  };

  const handleRunNative = async () => {
    setRunningNative(true);
    try {
      let parsed: Record<string, unknown> = {};
      if (nativePayload.trim()) parsed = JSON.parse(nativePayload) as Record<string, unknown>;
      const res = await api.invokeNativeBinding(nativeKey, nativeOp, parsed);
      setNativeResult(res);
    } catch (err) {
      notify('error', 'Binding invocation failed', err instanceof Error ? err.message : undefined);
    } finally {
      setRunningNative(false);
    }
  };

  const currentR2Bucket = r2Buckets.find((b) => b.name === selectedR2);

  return (
    <div className="space-y-6">
      <div className="flex flex-wrap items-center justify-between gap-4">
        <div>
          <h1 className="text-xl font-semibold tracking-tight text-foreground">
            Bindings &amp; Resources
          </h1>
          <p className="mt-0.5 text-xs text-muted-foreground">
            {enabledCount} of {catalog.length} official Cloudflare bindings enabled ·{' '}
            {downstreamConfiguredCount} of {downstreamTotalCount} downstream connectors configured
          </p>
        </div>
        {tab !== 'catalog' && (
          <Button variant="outline" size="sm" onClick={() => void loadExplorers()}>
            <RefreshCw className="h-3.5 w-3.5" />
            Refresh
          </Button>
        )}
      </div>

      <Tabs value={tab} onValueChange={setTab}>
        <TabsList>
          <TabsTrigger value="catalog">Bindings Catalog ({catalog.length})</TabsTrigger>
          <TabsTrigger value="kv">KV</TabsTrigger>
          <TabsTrigger value="r2">R2</TabsTrigger>
          <TabsTrigger value="d1">D1 SQL</TabsTrigger>
          <TabsTrigger value="state">Durable Objects &amp; Queues</TabsTrigger>
          <TabsTrigger value="native">Analytics, AI &amp; Native</TabsTrigger>
        </TabsList>

        {/* 1. 26 Official Bindings Catalog */}
        <TabsContent value="catalog">
          <BindingCatalogTable
            catalog={catalog}
            mode="browse"
            onSelect={handleCatalogExplore}
          />
        </TabsContent>

        {/* 2. KV Explorer (HLC CRDT) */}
        <TabsContent value="kv" className="space-y-4">
          <div className="flex flex-wrap items-center justify-between gap-3">
            <Select value={selectedKv} onValueChange={setSelectedKv}>
              <SelectTrigger className="w-64 font-mono text-xs">
                <SelectValue placeholder="Select KV namespace" />
              </SelectTrigger>
              <SelectContent>
                {kvNamespaces.map((ns) => (
                  <SelectItem key={ns.id} value={ns.id} className="font-mono text-xs">
                    {ns.title} ({ns.id})
                  </SelectItem>
                ))}
              </SelectContent>
            </Select>
            <Button size="sm" onClick={() => setKvDialogOpen(true)} disabled={!selectedKv}>
              <Plus className="h-3.5 w-3.5" />
              Put key
            </Button>
          </div>

          <div className="rounded-lg border border-border bg-card overflow-hidden">
            <Table>
              <TableHeader>
                <TableRow className="hover:bg-transparent">
                  <TableHead>Key</TableHead>
                  <TableHead>Value</TableHead>
                  <TableHead>Origin POP</TableHead>
                  <TableHead>HLC version</TableHead>
                  <TableHead className="w-12" />
                </TableRow>
              </TableHeader>
              <TableBody>
                {kvKeys.map((k) => (
                  <TableRow key={k.name}>
                    <TableCell className="font-mono text-xs font-medium">{k.name}</TableCell>
                    <TableCell className="font-mono text-xs text-muted-foreground max-w-md truncate">
                      {k.value ?? '—'}
                    </TableCell>
                    <TableCell className="font-mono text-xs text-muted-foreground">
                      {k.origin_pop || k.hlc?.pop_id || 'local'}
                    </TableCell>
                    <TableCell className="font-mono text-xs text-muted-foreground">
                      {k.hlc ? `${k.hlc.wall_ms} · ${k.hlc.logical}` : '—'}
                    </TableCell>
                    <TableCell>
                      <Button
                        variant="ghost"
                        size="icon"
                        className="h-7 w-7 text-muted-foreground hover:text-destructive"
                        onClick={() => handleDeleteKv(k.name)}
                      >
                        <Trash2 className="h-3.5 w-3.5" />
                      </Button>
                    </TableCell>
                  </TableRow>
                ))}
                {kvKeys.length === 0 && (
                  <TableRow>
                    <TableCell colSpan={5} className="py-8 text-center text-xs text-muted-foreground">
                      No keys in this namespace.
                    </TableCell>
                  </TableRow>
                )}
              </TableBody>
            </Table>
          </div>
        </TabsContent>

        {/* 3. R2 Explorer with Backing Bucket Attachment */}
        <TabsContent value="r2" className="space-y-4">
          <div className="flex flex-wrap items-center justify-between gap-3">
            <div className="flex items-center gap-3">
              <Select value={selectedR2} onValueChange={setSelectedR2}>
                <SelectTrigger className="w-56 font-mono text-xs">
                  <SelectValue placeholder="Select R2 bucket" />
                </SelectTrigger>
                <SelectContent>
                  {r2Buckets.map((b) => (
                    <SelectItem key={b.name} value={b.name} className="font-mono text-xs">
                      {b.name}
                    </SelectItem>
                  ))}
                </SelectContent>
              </Select>
              {currentR2Bucket && (
                currentR2Bucket.backing?.configured ? (
                  <Badge variant="success">
                    Connected: {currentR2Bucket.backing.provider.toUpperCase()} ({currentR2Bucket.backing.backing_bucket || currentR2Bucket.backing.path})
                  </Badge>
                ) : (
                  <Badge variant="warning">Backing bucket required</Badge>
                )
              )}
            </div>
            <div className="flex items-center gap-2">
              <Button variant="outline" size="sm" onClick={() => setR2BackingOpen(true)} disabled={!selectedR2}>
                Attach backing bucket
              </Button>
              <Button size="sm" onClick={() => setR2ObjOpen(true)} disabled={!selectedR2}>
                <Plus className="h-3.5 w-3.5" />
                Upload object
              </Button>
            </div>
          </div>

          <div className="rounded-lg border border-border bg-card overflow-hidden">
            <Table>
              <TableHeader>
                <TableRow className="hover:bg-transparent">
                  <TableHead>Object key</TableHead>
                  <TableHead>Content-Type</TableHead>
                  <TableHead className="text-right">Size</TableHead>
                  <TableHead>ETag</TableHead>
                  <TableHead>Uploaded</TableHead>
                  <TableHead className="w-12" />
                </TableRow>
              </TableHeader>
              <TableBody>
                {r2Objects.map((o) => (
                  <TableRow key={o.key}>
                    <TableCell className="font-mono text-xs font-medium">{o.key}</TableCell>
                    <TableCell className="font-mono text-xs text-muted-foreground">
                      {o.content_type || 'application/octet-stream'}
                    </TableCell>
                    <TableCell className="text-right font-mono text-xs">
                      {formatBytes(o.size)}
                    </TableCell>
                    <TableCell className="font-mono text-xs text-muted-foreground">
                      {o.etag || '—'}
                    </TableCell>
                    <TableCell className="text-xs text-muted-foreground">
                      {formatRelativeTime(o.uploaded)}
                    </TableCell>
                    <TableCell>
                      <Button
                        variant="ghost"
                        size="icon"
                        className="h-7 w-7 text-muted-foreground hover:text-destructive"
                        onClick={async () => {
                          await api.deleteR2Object(selectedR2, o.key);
                          setR2Objects(await api.listR2Objects(selectedR2));
                          notify('success', 'Object deleted', o.key);
                        }}
                      >
                        <Trash2 className="h-3.5 w-3.5" />
                      </Button>
                    </TableCell>
                  </TableRow>
                ))}
                {r2Objects.length === 0 && (
                  <TableRow>
                    <TableCell colSpan={6} className="py-8 text-center text-xs text-muted-foreground">
                      No objects stored in this R2 bucket.
                    </TableCell>
                  </TableRow>
                )}
              </TableBody>
            </Table>
          </div>
        </TabsContent>

        {/* 4. D1 SQL Console */}
        <TabsContent value="d1" className="space-y-4">
          <div className="flex flex-wrap items-center justify-between gap-3">
            <Select value={selectedD1} onValueChange={setSelectedD1}>
              <SelectTrigger className="w-64 font-mono text-xs">
                <SelectValue placeholder="Select D1 database" />
              </SelectTrigger>
              <SelectContent>
                {d1Databases.map((db) => (
                  <SelectItem key={db.uuid} value={db.uuid} className="font-mono text-xs">
                    {db.name} ({db.uuid})
                  </SelectItem>
                ))}
              </SelectContent>
            </Select>
            <Button onClick={handleRunD1} disabled={runningSql || !selectedD1}>
              <Play className="h-3.5 w-3.5" />
              {runningSql ? 'Running...' : 'Execute SQL'}
            </Button>
          </div>

          <Textarea
            value={d1Sql}
            onChange={(e) => setD1Sql(e.target.value)}
            className="min-h-[100px] font-mono text-xs"
            placeholder="SELECT * FROM users LIMIT 20;"
          />

          {d1Result && (
            <div className="rounded-lg border border-border bg-card overflow-hidden">
              <div className="flex items-center justify-between border-b border-border px-4 py-2.5 text-xs text-muted-foreground">
                <span>
                  {d1Result.results.length} row(s) returned
                  {d1Result.meta?.duration_ms ? ` · ${d1Result.meta.duration_ms} ms` : ''}
                </span>
                <StatusDot
                  status={d1Result.success ? 'healthy' : 'error'}
                  label={d1Result.success ? 'Success' : d1Result.error || 'Error'}
                />
              </div>
              {d1Result.results.length > 0 && (
                <Table>
                  <TableHeader>
                    <TableRow className="hover:bg-transparent">
                      {Object.keys(d1Result.results[0]).map((col) => (
                        <TableHead key={col} className="font-mono">
                          {col}
                        </TableHead>
                      ))}
                    </TableRow>
                  </TableHeader>
                  <TableBody>
                    {d1Result.results.map((row, idx) => (
                      <TableRow key={idx}>
                        {Object.values(row).map((val, cIdx) => (
                          <TableCell key={cIdx} className="font-mono text-xs">
                            {val === null ? 'NULL' : String(val)}
                          </TableCell>
                        ))}
                      </TableRow>
                    ))}
                  </TableBody>
                </Table>
              )}
            </div>
          )}
        </TabsContent>

        {/* 5. Durable Objects & Queues */}
        <TabsContent value="state" className="grid grid-cols-1 gap-6 lg:grid-cols-2">
          <div className="space-y-3">
            <h3 className="text-sm font-semibold text-foreground">Durable Objects</h3>
            <div className="rounded-lg border border-border bg-card overflow-hidden">
              <Table>
                <TableHeader>
                  <TableRow className="hover:bg-transparent">
                    <TableHead>Namespace</TableHead>
                    <TableHead>Class</TableHead>
                    <TableHead>Worker</TableHead>
                    <TableHead className="text-right">Instances</TableHead>
                  </TableRow>
                </TableHeader>
                <TableBody>
                  {doNamespaces.map((ns) => (
                    <TableRow key={ns.id}>
                      <TableCell className="font-mono text-xs font-medium">{ns.name}</TableCell>
                      <TableCell className="font-mono text-xs">{ns.class_name}</TableCell>
                      <TableCell className="text-xs text-muted-foreground">{ns.script_name}</TableCell>
                      <TableCell className="text-right font-mono text-xs">
                        {ns.active_objects ?? 0}
                      </TableCell>
                    </TableRow>
                  ))}
                  {doNamespaces.length === 0 && (
                    <TableRow>
                      <TableCell colSpan={4} className="py-6 text-center text-xs text-muted-foreground">
                        No Durable Object namespaces registered.
                      </TableCell>
                    </TableRow>
                  )}
                </TableBody>
              </Table>
            </div>
          </div>

          <div className="space-y-3">
            <h3 className="text-sm font-semibold text-foreground">Queues</h3>
            <div className="rounded-lg border border-border bg-card overflow-hidden">
              <Table>
                <TableHeader>
                  <TableRow className="hover:bg-transparent">
                    <TableHead>Queue</TableHead>
                    <TableHead className="text-right">Pending</TableHead>
                    <TableHead className="text-right">Delivered</TableHead>
                    <TableHead className="text-right">DLQ</TableHead>
                    <TableHead className="w-20" />
                  </TableRow>
                </TableHeader>
                <TableBody>
                  {queues.map((q) => (
                    <TableRow key={q.name}>
                      <TableCell className="font-mono text-xs font-medium">{q.name}</TableCell>
                      <TableCell className="text-right font-mono text-xs">{q.depth}</TableCell>
                      <TableCell className="text-right font-mono text-xs text-muted-foreground">
                        {q.delivered ?? 0}
                      </TableCell>
                      <TableCell className="text-right font-mono text-xs text-muted-foreground">
                        {q.dead_letter ?? 0}
                      </TableCell>
                      <TableCell className="text-right">
                        <Button
                          variant="ghost"
                          size="sm"
                          onClick={() => setQueueMsgOpen(q.name)}
                        >
                          <Send className="h-3 w-3" />
                          Send
                        </Button>
                      </TableCell>
                    </TableRow>
                  ))}
                  {queues.length === 0 && (
                    <TableRow>
                      <TableCell colSpan={5} className="py-6 text-center text-xs text-muted-foreground">
                        No queues configured.
                      </TableCell>
                    </TableRow>
                  )}
                </TableBody>
              </Table>
            </div>
          </div>
        </TabsContent>

        {/* 6. Analytics, Vectorize, Workflows, Secrets Store & Native Binding Runner */}
        <TabsContent value="native" className="space-y-6">
          <div className="grid grid-cols-1 gap-6 lg:grid-cols-3">
            <div className="rounded-lg border border-border bg-card overflow-hidden">
              <div className="border-b border-border px-4 py-3 text-xs font-semibold">
                Vectorize indexes
              </div>
              <div className="divide-y divide-border text-xs">
                {vectorizeIndexes.map((idx) => (
                  <div key={idx.name} className="flex items-center justify-between px-4 py-2.5">
                    <div>
                      <div className="font-mono font-medium">{idx.name}</div>
                      <div className="text-muted-foreground">
                        {idx.dimensions}d · {idx.metric}
                      </div>
                    </div>
                    <span className="font-mono text-muted-foreground">
                      {idx.vector_count.toLocaleString()} vecs
                    </span>
                  </div>
                ))}
              </div>
            </div>

            <div className="rounded-lg border border-border bg-card overflow-hidden">
              <div className="border-b border-border px-4 py-3 text-xs font-semibold">
                Workflows
              </div>
              <div className="divide-y divide-border text-xs">
                {workflows.map((wf) => (
                  <div key={wf.name} className="flex items-center justify-between px-4 py-2.5">
                    <div>
                      <div className="font-mono font-medium">{wf.name}</div>
                      <div className="text-muted-foreground">
                        {wf.class_name} ({wf.script_name})
                      </div>
                    </div>
                    <span className="font-mono text-muted-foreground">{wf.instance_count} runs</span>
                  </div>
                ))}
              </div>
            </div>

            <div className="rounded-lg border border-border bg-card overflow-hidden">
              <div className="border-b border-border px-4 py-3 text-xs font-semibold">
                Secrets Store
              </div>
              <div className="divide-y divide-border text-xs">
                {secretsStore.map((s) => (
                  <div key={s.name} className="flex items-center justify-between px-4 py-2.5">
                    <span className="font-mono font-medium truncate">{s.name}</span>
                    <span className="text-muted-foreground">{formatRelativeTime(s.updated_at)}</span>
                  </div>
                ))}
              </div>
            </div>
          </div>

          <div className="grid grid-cols-1 gap-6 lg:grid-cols-2">
            {/* Native Binding RPC Console */}
            <div className="rounded-lg border border-border bg-card p-4 space-y-3.5">
              <div className="flex items-center justify-between">
                <h3 className="text-sm font-semibold text-foreground">
                  Native Binding Console (gRPC-Web)
                </h3>
                <Button size="sm" onClick={handleRunNative} disabled={runningNative}>
                  <Play className="h-3.5 w-3.5" />
                  {runningNative ? 'Running...' : 'Invoke'}
                </Button>
              </div>
              <div className="grid grid-cols-2 gap-3">
                <div className="space-y-1">
                  <Label>Binding</Label>
                  <Select value={nativeKey} onValueChange={setNativeKey}>
                    <SelectTrigger className="font-mono text-xs">
                      <SelectValue />
                    </SelectTrigger>
                    <SelectContent>
                      {catalog
                        .filter((c) => c.enabled)
                        .map((c) => (
                          <SelectItem key={c.key} value={c.key} className="font-mono text-xs">
                            {c.name} ({c.key})
                          </SelectItem>
                        ))}
                    </SelectContent>
                  </Select>
                </div>
                <div className="space-y-1">
                  <Label>Operation</Label>
                  <Input
                    value={nativeOp}
                    onChange={(e) => setNativeOp(e.target.value)}
                    className="font-mono text-xs"
                  />
                </div>
              </div>
              <Textarea
                value={nativePayload}
                onChange={(e) => setNativePayload(e.target.value)}
                className="min-h-[110px] font-mono text-xs"
              />
              {nativeResult && (
                <div className="space-y-1.5">
                  <div className="flex items-center justify-between text-xs">
                    <StatusDot
                      status={nativeResult.ok ? 'healthy' : 'error'}
                      label={nativeResult.ok ? 'OK' : nativeResult.error || 'Failed'}
                    />
                    <span className="font-mono text-muted-foreground">
                      {nativeResult.duration_ms} ms
                    </span>
                  </div>
                  <JsonView data={nativeResult.result ?? nativeResult.error} />
                </div>
              )}
            </div>

            {/* Analytics Engine Datapoints */}
            <div className="rounded-lg border border-border bg-card overflow-hidden">
              <div className="flex items-center justify-between border-b border-border px-4 py-3">
                <h3 className="text-sm font-semibold text-foreground">Analytics Engine</h3>
                <Select value={selectedDataset} onValueChange={setSelectedDataset}>
                  <SelectTrigger className="h-7 w-40 font-mono text-xs">
                    <SelectValue />
                  </SelectTrigger>
                  <SelectContent>
                    {datasets.map((d) => (
                      <SelectItem key={d} value={d} className="font-mono text-xs">
                        {d}
                      </SelectItem>
                    ))}
                  </SelectContent>
                </Select>
              </div>
              <Table>
                <TableHeader>
                  <TableRow className="hover:bg-transparent">
                    <TableHead>Time</TableHead>
                    <TableHead>Index</TableHead>
                    <TableHead>Blobs</TableHead>
                    <TableHead className="text-right">Doubles</TableHead>
                  </TableRow>
                </TableHeader>
                <TableBody>
                  {analyticsPoints.map((pt, i) => (
                    <TableRow key={i}>
                      <TableCell className="text-xs text-muted-foreground">
                        {formatRelativeTime(pt.timestamp_ms)}
                      </TableCell>
                      <TableCell className="font-mono text-xs">{pt.indexes.join(', ')}</TableCell>
                      <TableCell className="font-mono text-xs text-muted-foreground">
                        {pt.blobs.join(' · ')}
                      </TableCell>
                      <TableCell className="text-right font-mono text-xs">
                        {pt.doubles.join(', ')}
                      </TableCell>
                    </TableRow>
                  ))}
                  {analyticsPoints.length === 0 && (
                    <TableRow>
                      <TableCell colSpan={4} className="py-8 text-center text-xs text-muted-foreground">
                        No datapoints in this dataset.
                      </TableCell>
                    </TableRow>
                  )}
                </TableBody>
              </Table>
            </div>
          </div>
        </TabsContent>
      </Tabs>

      {/* Put KV Dialog */}
      <Dialog open={kvDialogOpen} onOpenChange={setKvDialogOpen}>
        <DialogContent>
          <DialogHeader>
            <DialogTitle>Put KV key</DialogTitle>
            <DialogDescription>
              Replicates across federated POPs using HLC LWW-CRDT timestamps.
            </DialogDescription>
          </DialogHeader>
          <form onSubmit={handlePutKv} className="space-y-4">
            <div className="space-y-1.5">
              <Label>Key</Label>
              <Input
                value={kvKeyInput}
                onChange={(e) => setKvKeyInput(e.target.value)}
                placeholder="config:feature-flags"
                className="font-mono"
                required
              />
            </div>
            <div className="space-y-1.5">
              <Label>Value</Label>
              <Textarea
                value={kvValInput}
                onChange={(e) => setKvValInput(e.target.value)}
                className="font-mono text-xs"
                required
              />
            </div>
            <div className="space-y-1.5">
              <Label>Expiration TTL seconds (optional)</Label>
              <Input
                type="number"
                min={60}
                value={kvTtlInput}
                onChange={(e) => setKvTtlInput(e.target.value)}
                placeholder="3600"
              />
            </div>
            <DialogFooter>
              <Button type="button" variant="outline" onClick={() => setKvDialogOpen(false)}>
                Cancel
              </Button>
              <Button type="submit">Save key</Button>
            </DialogFooter>
          </form>
        </DialogContent>
      </Dialog>

      {/* R2 Backing Bucket Dialog */}
      <Dialog open={r2BackingOpen} onOpenChange={setR2BackingOpen}>
        <DialogContent>
          <DialogHeader>
            <DialogTitle>Attach backing bucket to {selectedR2}</DialogTitle>
            <DialogDescription>
              Connect an S3/MinIO bucket or persistent filesystem volume to back this R2 bucket.
            </DialogDescription>
          </DialogHeader>
          <form onSubmit={handleSaveR2Backing} className="space-y-3.5">
            <div className="space-y-1.5">
              <Label>Provider</Label>
              <Select
                value={backingCfg.provider}
                onValueChange={(v) => setBackingCfg((c) => ({ ...c, provider: v }))}
              >
                <SelectTrigger>
                  <SelectValue />
                </SelectTrigger>
                <SelectContent>
                  <SelectItem value="s3">S3 / MinIO</SelectItem>
                  <SelectItem value="filesystem">Persistent Volume (PVC)</SelectItem>
                  <SelectItem value="memory">In-memory (dev only)</SelectItem>
                </SelectContent>
              </Select>
            </div>
            {backingCfg.provider === 's3' && (
              <>
                <div className="space-y-1.5">
                  <Label>S3 Endpoint</Label>
                  <Input
                    value={backingCfg.endpoint || ''}
                    onChange={(e) => setBackingCfg((c) => ({ ...c, endpoint: e.target.value }))}
                    className="font-mono text-xs"
                  />
                </div>
                <div className="grid grid-cols-2 gap-3">
                  <div className="space-y-1.5">
                    <Label>Backing bucket</Label>
                    <Input
                      value={backingCfg.backing_bucket || ''}
                      onChange={(e) =>
                        setBackingCfg((c) => ({ ...c, backing_bucket: e.target.value }))
                      }
                      placeholder="acme-r2-backing"
                      className="font-mono text-xs"
                      required
                    />
                  </div>
                  <div className="space-y-1.5">
                    <Label>Region</Label>
                    <Input
                      value={backingCfg.region || ''}
                      onChange={(e) => setBackingCfg((c) => ({ ...c, region: e.target.value }))}
                      className="font-mono text-xs"
                    />
                  </div>
                </div>
              </>
            )}
            {backingCfg.provider === 'filesystem' && (
              <div className="space-y-1.5">
                <Label>Mount path</Label>
                <Input
                  value={backingCfg.path || ''}
                  onChange={(e) => setBackingCfg((c) => ({ ...c, path: e.target.value }))}
                  className="font-mono text-xs"
                />
              </div>
            )}
            <DialogFooter>
              <Button type="button" variant="outline" onClick={() => setR2BackingOpen(false)}>
                Cancel
              </Button>
              <Button type="submit">Save backing</Button>
            </DialogFooter>
          </form>
        </DialogContent>
      </Dialog>

      {/* R2 Upload Object Dialog */}
      <Dialog open={r2ObjOpen} onOpenChange={setR2ObjOpen}>
        <DialogContent>
          <DialogHeader>
            <DialogTitle>Upload object to {selectedR2}</DialogTitle>
          </DialogHeader>
          <form onSubmit={handlePutR2Object} className="space-y-4">
            <div className="space-y-1.5">
              <Label>Object key</Label>
              <Input
                value={r2ObjKey}
                onChange={(e) => setR2ObjKey(e.target.value)}
                placeholder="manifests/config.json"
                className="font-mono"
                required
              />
            </div>
            <div className="space-y-1.5">
              <Label>Content</Label>
              <Textarea
                value={r2ObjBody}
                onChange={(e) => setR2ObjBody(e.target.value)}
                className="font-mono text-xs"
                required
              />
            </div>
            <DialogFooter>
              <Button type="button" variant="outline" onClick={() => setR2ObjOpen(false)}>
                Cancel
              </Button>
              <Button type="submit">Upload</Button>
            </DialogFooter>
          </form>
        </DialogContent>
      </Dialog>

      {/* Queue Send Message Dialog */}
      <Dialog open={Boolean(queueMsgOpen)} onOpenChange={(o) => !o && setQueueMsgOpen(null)}>
        <DialogContent>
          <DialogHeader>
            <DialogTitle>Send message to {queueMsgOpen}</DialogTitle>
          </DialogHeader>
          <form onSubmit={handleSendQueue} className="space-y-4">
            <Textarea
              value={queueMsgBody}
              onChange={(e) => setQueueMsgBody(e.target.value)}
              className="font-mono text-xs"
              required
            />
            <DialogFooter>
              <Button type="button" variant="outline" onClick={() => setQueueMsgOpen(null)}>
                Cancel
              </Button>
              <Button type="submit">Enqueue</Button>
            </DialogFooter>
          </form>
        </DialogContent>
      </Dialog>
    </div>
  );
}
