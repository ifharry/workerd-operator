import { useState } from 'react';
import type { CreateWorkerRequest } from '@/api/types';
import { CodeEditor } from '@/components/CodeEditor';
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
import {
  Sheet,
  SheetContent,
  SheetDescription,
  SheetFooter,
  SheetHeader,
  SheetTitle,
} from '@/components/ui/sheet';

const TEMPLATES: Record<string, { label: string; code: string }> = {
  hello: {
    label: 'HTTP API (ESM)',
    code: `export default {
  async fetch(request, env, ctx) {
    const url = new URL(request.url);
    return Response.json({
      ok: true,
      path: url.pathname,
      method: request.method,
      timestamp: new Date().toISOString(),
    });
  },
};
`,
  },
  kv: {
    label: 'KV + Rate Limiting',
    code: `export default {
  async fetch(request, env) {
    const key = new URL(request.url).searchParams.get("key") || "greeting";
    const value = await env.SESSION_KV?.get(key);
    return Response.json({ key, value: value ?? "not-found" });
  },
};
`,
  },
  cron: {
    label: 'Scheduled Cron Handler',
    code: `export default {
  async fetch() {
    return Response.json({ ok: true, mode: "cron-worker" });
  },
  async scheduled(controller, env, ctx) {
    console.log("Scheduled trigger fired:", controller.cron);
  },
};
`,
  },
};

export function DeployWorkerDrawer({
  open,
  onOpenChange,
  onDeploy,
}: {
  open: boolean;
  onOpenChange: (open: boolean) => void;
  onDeploy: (req: CreateWorkerRequest) => Promise<void>;
}) {
  const [name, setName] = useState('');
  const [templateKey, setTemplateKey] = useState('hello');
  const [code, setCode] = useState(TEMPLATES.hello.code);
  const [compatDate, setCompatDate] = useState('2026-10-01');
  const [minIsolates, setMinIsolates] = useState('1');
  const [maxIsolates, setMaxIsolates] = useState('10');
  const [maxReqPerIso, setMaxReqPerIso] = useState('50');
  const [submitting, setSubmitting] = useState(false);
  const [error, setError] = useState<string | null>(null);

  const handleTemplateChange = (key: string) => {
    setTemplateKey(key);
    if (TEMPLATES[key]) setCode(TEMPLATES[key].code);
  };

  const handleSubmit = async (e: React.FormEvent) => {
    e.preventDefault();
    const trimmed = name.trim().toLowerCase();
    if (!/^[a-z0-9][a-z0-9-]{0,61}[a-z0-9]?$/.test(trimmed)) {
      setError('Worker name must be lowercase alphanumeric and hyphens only.');
      return;
    }
    setSubmitting(true);
    setError(null);
    try {
      await onDeploy({
        name: trimmed,
        code,
        main_module: 'index.js',
        format: 'esm',
        compatibility_date: compatDate || '2026-10-01',
        scaling: {
          min_isolates: Math.max(0, Number(minIsolates) || 1),
          max_isolates: Math.max(1, Number(maxIsolates) || 10),
          max_requests_per_isolate: Math.max(1, Number(maxReqPerIso) || 50),
          scale_up_threshold_pct: 75,
          scale_down_cooldown_seconds: 60,
        },
        message: 'Initial deployment',
      });
      setName('');
      onOpenChange(false);
    } catch (err) {
      setError(err instanceof Error ? err.message : 'Failed to deploy worker');
    } finally {
      setSubmitting(false);
    }
  };

  return (
    <Sheet open={open} onOpenChange={onOpenChange}>
      <SheetContent side="right">
        <SheetHeader>
          <SheetTitle>Create Worker</SheetTitle>
          <SheetDescription>
            Deploy a new Cloudflare Workers ES module across connected POPs.
          </SheetDescription>
        </SheetHeader>

        <form onSubmit={handleSubmit} className="flex flex-1 flex-col overflow-hidden">
          <div className="flex-1 space-y-5 overflow-y-auto px-6 py-5">
            {error && (
              <div className="rounded-md border border-destructive/30 bg-destructive/8 px-3 py-2 text-xs text-destructive">
                {error}
              </div>
            )}

            <div className="grid grid-cols-1 gap-4 sm:grid-cols-2">
              <div className="space-y-1.5">
                <Label htmlFor="worker-name">Worker name</Label>
                <Input
                  id="worker-name"
                  value={name}
                  onChange={(e) => setName(e.target.value)}
                  placeholder="my-edge-worker"
                  className="font-mono"
                  required
                />
              </div>

              <div className="space-y-1.5">
                <Label htmlFor="worker-template">Starter template</Label>
                <Select value={templateKey} onValueChange={handleTemplateChange}>
                  <SelectTrigger id="worker-template">
                    <SelectValue />
                  </SelectTrigger>
                  <SelectContent>
                    {Object.entries(TEMPLATES).map(([k, v]) => (
                      <SelectItem key={k} value={k}>
                        {v.label}
                      </SelectItem>
                    ))}
                  </SelectContent>
                </Select>
              </div>
            </div>

            <div className="grid grid-cols-2 gap-4 sm:grid-cols-4">
              <div className="space-y-1.5">
                <Label htmlFor="worker-compat">Compatibility date</Label>
                <Input
                  id="worker-compat"
                  value={compatDate}
                  onChange={(e) => setCompatDate(e.target.value)}
                  className="font-mono text-xs"
                />
              </div>
              <div className="space-y-1.5">
                <Label htmlFor="worker-min-iso">Min isolates</Label>
                <Input
                  id="worker-min-iso"
                  type="number"
                  min={0}
                  max={100}
                  value={minIsolates}
                  onChange={(e) => setMinIsolates(e.target.value)}
                />
              </div>
              <div className="space-y-1.5">
                <Label htmlFor="worker-max-iso">Max isolates</Label>
                <Input
                  id="worker-max-iso"
                  type="number"
                  min={1}
                  max={200}
                  value={maxIsolates}
                  onChange={(e) => setMaxIsolates(e.target.value)}
                />
              </div>
              <div className="space-y-1.5">
                <Label htmlFor="worker-max-req">Max req / isolate</Label>
                <Input
                  id="worker-max-req"
                  type="number"
                  min={1}
                  max={5000}
                  value={maxReqPerIso}
                  onChange={(e) => setMaxReqPerIso(e.target.value)}
                />
              </div>
            </div>

            <div className="space-y-1.5">
              <Label>Module source (index.js)</Label>
              <CodeEditor value={code} onChange={setCode} minHeight={280} />
            </div>
          </div>

          <SheetFooter>
            <Button
              type="button"
              variant="outline"
              onClick={() => onOpenChange(false)}
              disabled={submitting}
            >
              Cancel
            </Button>
            <Button type="submit" disabled={submitting}>
              {submitting ? 'Deploying...' : 'Deploy Worker'}
            </Button>
          </SheetFooter>
        </form>
      </SheetContent>
    </Sheet>
  );
}
