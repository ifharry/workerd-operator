import { useEffect, useMemo, useState } from 'react';
import { Play, Save } from 'lucide-react';
import { api } from '@/api/client';
import type { InvokeWorkerResponse, WorkerDetail, WorkerModule } from '@/api/types';
import { CodeEditor } from '@/components/CodeEditor';
import { CopyButton } from '@/components/CopyButton';
import { JsonView } from '@/components/JsonView';
import { Badge } from '@/components/ui/badge';
import { Button } from '@/components/ui/button';
import { Input } from '@/components/ui/input';
import { Label } from '@/components/ui/label';
import {
  Select,
  SelectContent,
  SelectItem,
  SelectTrigger,
  SelectValue,
} from '@/components/ui/select';
import { Tabs, TabsContent, TabsList, TabsTrigger } from '@/components/ui/tabs';
import { Textarea } from '@/components/ui/textarea';

export function WorkerCodePlaygroundTab({
  worker,
  primaryDomain,
  onReload,
  notify,
}: {
  worker: WorkerDetail;
  primaryDomain: string;
  onReload: () => Promise<void>;
  notify: (type: 'success' | 'error' | 'info', title: string, detail?: string) => void;
}) {
  // Editor state
  const [modules, setModules] = useState<WorkerModule[]>(worker.modules);
  const [activeMod, setActiveMod] = useState<string>(worker.modules[0]?.name || 'index.js');
  const [deployMessage, setDeployMessage] = useState('');
  const [savingCode, setSavingCode] = useState(false);

  // Playground state
  const [method, setMethod] = useState('GET');
  const [hostTarget, setHostTarget] = useState('subdomain');
  const [path, setPath] = useState('/');
  const [clientRegion, setClientRegion] = useState('auto');
  const [headersText, setHeadersText] = useState('{"Accept": "application/json"}');
  const [bodyText, setBodyText] = useState('');
  const [invoking, setInvoking] = useState(false);
  const [response, setResponse] = useState<InvokeWorkerResponse | null>(null);

  useEffect(() => {
    setModules(worker.modules);
    if (!worker.modules.some((m) => m.name === activeMod)) {
      setActiveMod(worker.modules[0]?.name || 'index.js');
    }
  }, [worker, activeMod]);

  const currentModule = useMemo(
    () => modules.find((m) => m.name === activeMod) ?? modules[0],
    [modules, activeMod]
  );

  const hostOptions = useMemo(() => {
    const list: Array<{ value: string; label: string; hostOverride: string }> = [
      {
        value: 'subdomain',
        label: `${worker.name}.${primaryDomain} (subdomain)`,
        hostOverride: '',
      },
    ];
    for (const cd of worker.custom_domains) {
      list.push({
        value: `domain:${cd.hostname}`,
        label: `${cd.hostname} (custom domain)`,
        hostOverride: cd.hostname,
      });
    }
    for (const rt of worker.routes) {
      const host = rt.pattern.split('/')[0].replace(/^\*\./, 'edge.');
      list.push({
        value: `route:${rt.pattern}`,
        label: `${rt.pattern} (route)`,
        hostOverride: host,
      });
    }
    return list;
  }, [worker.name, worker.custom_domains, worker.routes, primaryDomain]);

  const selectedHost = hostOptions.find((o) => o.value === hostTarget) ?? hostOptions[0];

  const handleCodeChange = (nextContent: string) => {
    setModules((prev) =>
      prev.map((m) => (m.name === (currentModule?.name || 'index.js') ? { ...m, content: nextContent } : m))
    );
  };

  const handleSaveDeploy = async () => {
    setSavingCode(true);
    try {
      const mainMod = modules.find((m) => m.name === worker.main_module) ?? modules[0];
      await api.saveWorker({
        name: worker.name,
        code: mainMod?.content || '',
        main_module: worker.main_module || mainMod?.name || 'index.js',
        format: worker.format === 'sw' ? 'sw' : 'esm',
        compatibility_date: worker.settings.compatibility_date,
        compatibility_flags: worker.settings.compatibility_flags,
        bindings: worker.bindings,
        crons: worker.crons,
        scaling: worker.scaling,
        modules,
        message: deployMessage.trim() || 'Updated code from dashboard',
      });
      setDeployMessage('');
      await onReload();
      notify('success', 'Worker deployed', `New version published for ${worker.name}`);
    } catch (err) {
      notify('error', 'Deploy failed', err instanceof Error ? err.message : undefined);
    } finally {
      setSavingCode(false);
    }
  };

  const handleInvoke = async () => {
    setInvoking(true);
    try {
      let parsedHeaders: Record<string, string> = {};
      if (headersText.trim()) {
        try {
          parsedHeaders = JSON.parse(headersText) as Record<string, string>;
        } catch {
          notify('error', 'Invalid headers JSON');
          setInvoking(false);
          return;
        }
      }
      if (clientRegion !== 'auto') {
        parsedHeaders['X-Client-Region'] = clientRegion;
      }
      const res = await api.invokeWorker(worker.name, {
        method,
        path: path.startsWith('/') ? path : `/${path}`,
        headers: parsedHeaders,
        body: method === 'GET' || method === 'HEAD' ? '' : bodyText,
        host_override: selectedHost?.hostOverride || undefined,
      });
      setResponse(res);
    } catch (err) {
      notify('error', 'Invocation failed', err instanceof Error ? err.message : undefined);
    } finally {
      setInvoking(false);
    }
  };

  const curlSnippet = useMemo(() => {
    const host = selectedHost?.hostOverride || `${worker.name}.${primaryDomain}`;
    const p = path.startsWith('/') ? path : `/${path}`;
    const regionFlag = clientRegion !== 'auto' ? ` \\\n  -H "X-Client-Region: ${clientRegion}"` : '';
    return `curl -i -X ${method} "http://localhost:8787/w/${worker.name}${p}" \\\n  -H "Host: ${host}"${regionFlag}`;
  }, [selectedHost, worker.name, primaryDomain, path, method, clientRegion]);

  const servedPop =
    response?.headers['x-served-by-pop'] || response?.headers['X-Served-By-POP'] || '';
  const servedRegion =
    response?.headers['x-pop-region'] || response?.headers['X-POP-Region'] || '';
  const anycastIp =
    response?.headers['x-anycast-ip'] || response?.headers['X-Anycast-IP'] || '';

  return (
    <div className="grid grid-cols-1 gap-6 lg:grid-cols-2">
      {/* Left: Multi-module Code Editor */}
      <div className="space-y-3">
        <div className="flex flex-wrap items-center justify-between gap-2">
          <div className="flex items-center gap-2">
            <Select value={currentModule?.name || 'index.js'} onValueChange={setActiveMod}>
              <SelectTrigger className="h-8 w-44 font-mono text-xs">
                <SelectValue />
              </SelectTrigger>
              <SelectContent>
                {modules.map((m) => (
                  <SelectItem key={m.name} value={m.name} className="font-mono text-xs">
                    {m.name}
                  </SelectItem>
                ))}
              </SelectContent>
            </Select>
            <span className="text-xs text-muted-foreground">{modules.length} module(s)</span>
          </div>
          <Button size="sm" onClick={handleSaveDeploy} disabled={savingCode}>
            <Save className="h-3.5 w-3.5" />
            {savingCode ? 'Deploying...' : 'Save and deploy'}
          </Button>
        </div>

        <CodeEditor
          value={currentModule?.content ?? ''}
          onChange={handleCodeChange}
          minHeight={390}
        />

        <Input
          value={deployMessage}
          onChange={(e) => setDeployMessage(e.target.value)}
          placeholder="Optional deployment message..."
          className="text-xs"
        />
      </div>

      {/* Right: Anycast Invoke Playground */}
      <div className="space-y-4">
        <div className="rounded-lg border border-border bg-card p-4 space-y-3.5">
          <div className="flex items-center justify-between">
            <h3 className="text-sm font-semibold text-foreground">Invoke Playground</h3>
            <CopyButton value={curlSnippet} label="Copy curl" />
          </div>

          <div className="flex gap-2">
            <Select value={method} onValueChange={setMethod}>
              <SelectTrigger className="w-24 font-mono text-xs">
                <SelectValue />
              </SelectTrigger>
              <SelectContent>
                {['GET', 'POST', 'PUT', 'PATCH', 'DELETE', 'HEAD'].map((m) => (
                  <SelectItem key={m} value={m} className="font-mono text-xs">
                    {m}
                  </SelectItem>
                ))}
              </SelectContent>
            </Select>
            <Input
              value={path}
              onChange={(e) => setPath(e.target.value)}
              placeholder="/v1/status"
              className="flex-1 font-mono text-xs"
            />
            <Button onClick={handleInvoke} disabled={invoking}>
              <Play className="h-3.5 w-3.5" />
              {invoking ? 'Sending...' : 'Send'}
            </Button>
          </div>

          <div className="grid grid-cols-1 gap-3 sm:grid-cols-2">
            <div className="space-y-1">
              <Label>Target host / domain</Label>
              <Select value={hostTarget} onValueChange={setHostTarget}>
                <SelectTrigger className="font-mono text-xs">
                  <SelectValue />
                </SelectTrigger>
                <SelectContent>
                  {hostOptions.map((o) => (
                    <SelectItem key={o.value} value={o.value} className="font-mono text-xs">
                      {o.label}
                    </SelectItem>
                  ))}
                </SelectContent>
              </Select>
            </div>

            <div className="space-y-1">
              <Label>Client region (X-Client-Region)</Label>
              <Select value={clientRegion} onValueChange={setClientRegion}>
                <SelectTrigger className="text-xs">
                  <SelectValue />
                </SelectTrigger>
                <SelectContent>
                  <SelectItem value="auto">Auto (Anycast nearest)</SelectItem>
                  <SelectItem value="us-east">US East (pop-us-east)</SelectItem>
                  <SelectItem value="us-west">US West (pop-us-west)</SelectItem>
                </SelectContent>
              </Select>
            </div>
          </div>

          <details className="text-xs">
            <summary className="cursor-pointer text-muted-foreground hover:text-foreground select-none">
              Request headers &amp; body
            </summary>
            <div className="mt-2.5 space-y-2.5">
              <div className="space-y-1">
                <Label>Headers (JSON)</Label>
                <Textarea
                  value={headersText}
                  onChange={(e) => setHeadersText(e.target.value)}
                  className="min-h-[60px] font-mono text-xs"
                />
              </div>
              {method !== 'GET' && method !== 'HEAD' && (
                <div className="space-y-1">
                  <Label>Body</Label>
                  <Textarea
                    value={bodyText}
                    onChange={(e) => setBodyText(e.target.value)}
                    placeholder='{"hello":"world"}'
                    className="min-h-[72px] font-mono text-xs"
                  />
                </div>
              )}
            </div>
          </details>
        </div>

        {/* Response Panel */}
        <div className="rounded-lg border border-border bg-card p-4 space-y-3">
          {!response ? (
            <div className="py-10 text-center text-xs text-muted-foreground">
              Send a request to inspect status, latency, Anycast POP headers, and response body.
            </div>
          ) : (
            <>
              <div className="flex flex-wrap items-center justify-between gap-2">
                <div className="flex items-center gap-2">
                  <Badge variant={response.status < 400 ? 'success' : 'destructive'}>
                    {response.status}
                  </Badge>
                  <span className="font-mono text-xs text-muted-foreground">
                    {response.duration_ms} ms
                  </span>
                </div>
                {(servedPop || anycastIp) && (
                  <div className="font-mono text-[11px] text-muted-foreground">
                    Served by <span className="text-foreground">{servedPop || 'local'}</span>
                    {servedRegion ? ` (${servedRegion})` : ''}
                    {anycastIp ? ` · ${anycastIp}` : ''}
                  </div>
                )}
              </div>

              <Tabs defaultValue="body">
                <TabsList>
                  <TabsTrigger value="body">Body</TabsTrigger>
                  <TabsTrigger value="headers">
                    Headers ({Object.keys(response.headers).length})
                  </TabsTrigger>
                </TabsList>
                <TabsContent value="body" className="mt-3">
                  <JsonView data={response.body} />
                </TabsContent>
                <TabsContent value="headers" className="mt-3">
                  <div className="rounded-md border border-border divide-y divide-border font-mono text-xs">
                    {Object.entries(response.headers).map(([k, v]) => (
                      <div key={k} className="flex justify-between gap-4 px-3 py-1.5">
                        <span className="text-muted-foreground">{k}</span>
                        <span className="text-foreground text-right break-all">{v}</span>
                      </div>
                    ))}
                  </div>
                </TabsContent>
              </Tabs>
            </>
          )}
        </div>
      </div>
    </div>
  );
}
