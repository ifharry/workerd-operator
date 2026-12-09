import { useEffect, useMemo, useState } from 'react';
import { Pause, Play, Plus, RefreshCw, Trash2 } from 'lucide-react';
import { api } from '@/api/client';
import type {
  BindingCatalogEntry,
  CustomBinding,
  TraceItem,
  WorkerBinding,
  WorkerDetail,
  WorkerScalingConfig,
} from '@/api/types';
import { BindingCatalogTable } from '@/components/BindingCatalogPicker';
import { CopyButton } from '@/components/CopyButton';
import { JsonView } from '@/components/JsonView';
import { computeScalingPreview } from '@/components/ScalingFormula';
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
import { Switch } from '@/components/ui/switch';
import {
  Table,
  TableBody,
  TableCell,
  TableHead,
  TableHeader,
  TableRow,
} from '@/components/ui/table';
import { Textarea } from '@/components/ui/textarea';
import { cn } from '@/lib/utils';

type SettingsSection = 'general' | 'scaling' | 'variables' | 'bindings' | 'observability' | 'danger';

const NAV_ITEMS: Array<{ id: SettingsSection; label: string }> = [
  { id: 'general', label: 'General' },
  { id: 'scaling', label: 'Scaling & Isolates' },
  { id: 'variables', label: 'Variables & Secrets' },
  { id: 'bindings', label: 'Bindings' },
  { id: 'observability', label: 'Observability & Logs' },
  { id: 'danger', label: 'Delete Worker' },
];

function bindingResourceSummary(b: WorkerBinding): string {
  return (
    b.namespace_id ||
    b.bucket_name ||
    b.database_name ||
    b.database_id ||
    b.class_name ||
    b.queue_name ||
    b.service ||
    b.dataset ||
    b.index_name ||
    b.instance_name ||
    b.store_id ||
    b.certificate_id ||
    b.directory ||
    (b.simple ? `${b.simple.limit} req / ${b.simple.period}s` : '') ||
    (b.config ? JSON.stringify(b.config) : 'Built-in')
  );
}

export function WorkerSettingsTab({
  worker,
  catalog,
  customBindings,
  onReload,
  onDeleted,
  notify,
}: {
  worker: WorkerDetail;
  catalog: BindingCatalogEntry[];
  customBindings: CustomBinding[];
  onReload: () => Promise<void>;
  onDeleted: () => void;
  notify: (type: 'success' | 'error' | 'info', title: string, detail?: string) => void;
}) {
  const [section, setSection] = useState<SettingsSection>('general');

  // General settings state
  const [compatDate, setCompatDate] = useState(worker.settings.compatibility_date);
  const [compatFlags, setCompatFlags] = useState(worker.settings.compatibility_flags.join(', '));
  const [placement, setPlacement] = useState(worker.settings.placement || 'off');
  const [usageModel, setUsageModel] = useState(worker.settings.usage_model || 'standard');
  const [savingGeneral, setSavingGeneral] = useState(false);

  // Scaling state (keep string draft while typing to avoid snapping mid-keystroke)
  const [scalingDraft, setScalingDraft] = useState({
    min_isolates: String(worker.scaling.min_isolates),
    max_isolates: String(worker.scaling.max_isolates),
    max_requests_per_isolate: String(worker.scaling.max_requests_per_isolate),
    scale_up_threshold_pct: worker.scaling.scale_up_threshold_pct,
    scale_down_cooldown_seconds: String(worker.scaling.scale_down_cooldown_seconds),
  });
  const [whatIfInFlight, setWhatIfInFlight] = useState<string>(
    String(worker.scaling_status.in_flight_requests || 45)
  );
  const [savingScaling, setSavingScaling] = useState(false);

  const scaling: WorkerScalingConfig = useMemo(
    () => ({
      min_isolates: Math.max(0, Number(scalingDraft.min_isolates) || 0),
      max_isolates: Math.max(1, Number(scalingDraft.max_isolates) || 1),
      max_requests_per_isolate: Math.max(1, Number(scalingDraft.max_requests_per_isolate) || 1),
      scale_up_threshold_pct: Math.min(100, Math.max(10, scalingDraft.scale_up_threshold_pct || 75)),
      scale_down_cooldown_seconds: Math.min(
        3600,
        Math.max(5, Number(scalingDraft.scale_down_cooldown_seconds) || 60)
      ),
      target_concurrency: 0,
    }),
    [scalingDraft]
  );

  // Confirm secret delete
  const [confirmDeleteSecret, setConfirmDeleteSecret] = useState<string | null>(null);

  // Variables & Secrets state
  const [varDialogOpen, setVarDialogOpen] = useState(false);
  const [varKind, setVarKind] = useState<'plain_text' | 'json' | 'secret'>('plain_text');
  const [varName, setVarName] = useState('');
  const [varValue, setVarValue] = useState('');
  const [savingVar, setSavingVar] = useState(false);

  // Bindings picker state
  const [addBindingOpen, setAddBindingOpen] = useState(false);
  const [pickedCatalog, setPickedCatalog] = useState<BindingCatalogEntry | null>(null);
  const [pickedCustom, setPickedCustom] = useState<CustomBinding | null>(null);
  const [bindingVarName, setBindingVarName] = useState('');
  const [bindingResourceVal, setBindingResourceVal] = useState('');
  const [bindingExtraJson, setBindingExtraJson] = useState('{}');
  const [savingBinding, setSavingBinding] = useState(false);

  // Observability / Logs state
  const [tailEnabled, setTailEnabled] = useState(worker.settings.tail_enabled);
  const [logpush, setLogpush] = useState(worker.settings.logpush);
  const [logs, setLogs] = useState<TraceItem[]>([]);
  const [logsPaused, setLogsPaused] = useState(false);
  const [logFilter, setLogFilter] = useState('all');
  const [expandedLogIdx, setExpandedLogIdx] = useState<number | null>(null);
  const [sseStatus, setSseStatus] = useState<'open' | 'error'>('open');

  // Danger Zone state
  const [deleteDialogOpen, setDeleteDialogOpen] = useState(false);
  const [confirmName, setConfirmName] = useState('');
  const [deleting, setDeleting] = useState(false);

  useEffect(() => {
    setCompatDate(worker.settings.compatibility_date);
    setCompatFlags(worker.settings.compatibility_flags.join(', '));
    setPlacement(worker.settings.placement || 'off');
    setUsageModel(worker.settings.usage_model || 'standard');
    setScalingDraft({
      min_isolates: String(worker.scaling.min_isolates),
      max_isolates: String(worker.scaling.max_isolates),
      max_requests_per_isolate: String(worker.scaling.max_requests_per_isolate),
      scale_up_threshold_pct: worker.scaling.scale_up_threshold_pct,
      scale_down_cooldown_seconds: String(worker.scaling.scale_down_cooldown_seconds),
    });
    setWhatIfInFlight(String(worker.scaling_status.in_flight_requests || 45));
    setTailEnabled(worker.settings.tail_enabled);
    setLogpush(worker.settings.logpush);
  }, [worker]);

  useEffect(() => {
    if (section !== 'observability') return;
    let active = true;
    api.getLogs(worker.name).then((initial) => {
      if (active) setLogs(initial);
    });
    const unsub = api.subscribeLogs(
      worker.name,
      (ev) => {
        if (!active || logsPaused) return;
        setLogs((prev) => [ev, ...prev].slice(0, 120));
      },
      (st) => {
        if (active) setSseStatus(st);
      }
    );
    return () => {
      active = false;
      unsub();
    };
  }, [section, worker.name, logsPaused]);

  const scalingPreview = useMemo(
    () =>
      computeScalingPreview(
        scaling,
        worker.scaling_status.active_isolates || 1,
        Math.max(0, Number(whatIfInFlight) || 0)
      ),
    [scaling, worker.scaling_status.active_isolates, whatIfInFlight]
  );

  const envVars = useMemo(
    () => worker.bindings.filter((b) => b.type === 'plain_text' || b.type === 'json'),
    [worker.bindings]
  );
  const serviceBindings = useMemo(
    () => worker.bindings.filter((b) => b.type !== 'plain_text' && b.type !== 'json'),
    [worker.bindings]
  );

  const handleSaveGeneral = async () => {
    setSavingGeneral(true);
    try {
      const flags = compatFlags
        .split(',')
        .map((s) => s.trim())
        .filter(Boolean);
      await api.updateWorkerSettings(worker.name, {
        ...worker.settings,
        compatibility_date: compatDate.trim() || '2026-10-01',
        compatibility_flags: flags,
        placement,
        usage_model: usageModel,
      });
      await onReload();
      notify('success', 'General settings saved');
    } catch (err) {
      notify('error', 'Failed to save settings', err instanceof Error ? err.message : undefined);
    } finally {
      setSavingGeneral(false);
    }
  };

  const handleSaveScaling = async () => {
    const minIso = Number(scalingDraft.min_isolates);
    const maxIso = Number(scalingDraft.max_isolates);
    const maxReq = Number(scalingDraft.max_requests_per_isolate);
    const cooldown = Number(scalingDraft.scale_down_cooldown_seconds);

    if (Number.isNaN(minIso) || minIso < 0 || Number.isNaN(maxIso) || maxIso < 1) {
      notify('error', 'Invalid isolate bounds', 'Min must be >= 0 and max must be >= 1.');
      return;
    }
    if (minIso > maxIso) {
      notify('error', 'Invalid scaling bounds', 'Min isolates cannot exceed max isolates.');
      return;
    }
    if (Number.isNaN(maxReq) || maxReq < 1 || maxReq > 10000) {
      notify('error', 'Invalid concurrency limit', 'Max requests per isolate must be 1–10,000.');
      return;
    }
    if (Number.isNaN(cooldown) || cooldown < 5 || cooldown > 3600) {
      notify('error', 'Invalid cooldown', 'Scale-down cooldown must be 5–3600 seconds.');
      return;
    }

    setSavingScaling(true);
    try {
      await api.updateWorkerScaling(worker.name, scaling);
      await onReload();
      notify(
        'success',
        'Isolate scaling policy saved',
        `${scaling.min_isolates}–${scaling.max_isolates} isolates · max ${scaling.max_requests_per_isolate} req/isolate`
      );
    } catch (err) {
      notify('error', 'Failed to update scaling', err instanceof Error ? err.message : undefined);
    } finally {
      setSavingScaling(false);
    }
  };

  const handleAddVarOrSecret = async (e: React.FormEvent) => {
    e.preventDefault();
    const k = varName.trim();
    if (!k) return;
    setSavingVar(true);
    try {
      if (varKind === 'secret') {
        await api.putSecret(worker.name, k, varValue);
      } else {
        const nextBindings: WorkerBinding[] = [
          ...worker.bindings.filter((b) => b.name !== k),
          varKind === 'json'
            ? { name: k, type: 'json', json: varValue }
            : { name: k, type: 'plain_text', text: varValue },
        ];
        await api.updateWorkerBindings(worker.name, nextBindings);
      }
      setVarName('');
      setVarValue('');
      setVarDialogOpen(false);
      await onReload();
      notify('success', varKind === 'secret' ? 'Secret encrypted and saved' : 'Variable saved', k);
    } catch (err) {
      notify('error', 'Failed to save variable', err instanceof Error ? err.message : undefined);
    } finally {
      setSavingVar(false);
    }
  };

  const handleDeleteVar = async (name: string) => {
    try {
      await api.updateWorkerBindings(
        worker.name,
        worker.bindings.filter((b) => b.name !== name)
      );
      await onReload();
      notify('success', 'Removed binding', name);
    } catch (err) {
      notify('error', 'Failed to remove binding', err instanceof Error ? err.message : undefined);
    }
  };

  const handleDeleteSecret = async (key: string) => {
    try {
      await api.deleteSecret(worker.name, key);
      await onReload();
      notify('success', 'Secret deleted', key);
    } catch (err) {
      notify('error', 'Failed to delete secret', err instanceof Error ? err.message : undefined);
    }
  };

  const handleAttachBinding = async (e: React.FormEvent) => {
    e.preventDefault();
    const vName = bindingVarName.trim();
    if (!vName) return;
    setSavingBinding(true);
    try {
      let newBinding: WorkerBinding;
      if (pickedCustom) {
        let cfg: Record<string, unknown> | undefined;
        if (bindingExtraJson.trim()) {
          try {
            cfg = JSON.parse(bindingExtraJson) as Record<string, unknown>;
          } catch {
            notify('error', 'Invalid config JSON', 'Fix JSON syntax before attaching binding.');
            setSavingBinding(false);
            return;
          }
        }
        newBinding = { name: vName, type: pickedCustom.binding_type, config: cfg };
      } else if (pickedCatalog) {
        const wType = pickedCatalog.wrangler_types[0] || pickedCatalog.key;
        const val = bindingResourceVal.trim();
        newBinding = { name: vName, type: wType };
        switch (pickedCatalog.key) {
          case 'kv':
            newBinding.namespace_id = val || 'kv-default';
            break;
          case 'r2':
            newBinding.bucket_name = val || 'default-bucket';
            break;
          case 'd1':
            newBinding.database_id = val || 'd1-default';
            newBinding.database_name = val || 'default';
            break;
          case 'durable_objects':
            newBinding.class_name = val || 'MyDurableObject';
            break;
          case 'queues':
            newBinding.queue_name = val || 'default-queue';
            break;
          case 'services':
            newBinding.service = val || 'target-worker';
            break;
          case 'analytics_engine':
            newBinding.dataset = val || 'edge_events';
            break;
          case 'vectorize':
            newBinding.index_name = val || 'docs-index';
            break;
          case 'workflows':
            newBinding.class_name = val || 'MyWorkflow';
            break;
          case 'secrets_store':
            newBinding.store_id = val || 'default';
            newBinding.secret_name = vName;
            break;
          case 'mtls':
            newBinding.certificate_id = val || 'default-cert';
            break;
          case 'assets':
            newBinding.directory = val || './public';
            break;
          case 'rate_limiting':
            newBinding.simple = { limit: Number(val) || 100, period: 60 };
            break;
          default:
            if (val) newBinding.config = { target: val };
            break;
        }
      } else {
        return;
      }

      const next = [...worker.bindings.filter((b) => b.name !== vName), newBinding];
      await api.updateWorkerBindings(worker.name, next);
      setAddBindingOpen(false);
      setPickedCatalog(null);
      setPickedCustom(null);
      setBindingVarName('');
      setBindingResourceVal('');
      await onReload();
      notify('success', 'Binding attached', `env.${vName}`);
    } catch (err) {
      notify('error', 'Failed to attach binding', err instanceof Error ? err.message : undefined);
    } finally {
      setSavingBinding(false);
    }
  };

  const handleSaveObservability = async (nextTail: boolean, nextLogpush: boolean) => {
    const prevTail = tailEnabled;
    const prevLogpush = logpush;
    setTailEnabled(nextTail);
    setLogpush(nextLogpush);
    try {
      await api.updateWorkerSettings(worker.name, {
        ...worker.settings,
        tail_enabled: nextTail,
        logpush: nextLogpush,
      });
      notify('success', 'Observability settings updated');
    } catch (err) {
      setTailEnabled(prevTail);
      setLogpush(prevLogpush);
      notify('error', 'Failed to update observability', err instanceof Error ? err.message : undefined);
    }
  };

  const handleDeleteWorker = async () => {
    if (confirmName.trim() !== worker.name) return;
    setDeleting(true);
    try {
      await api.deleteWorker(worker.name);
      setDeleteDialogOpen(false);
      onDeleted();
    } catch (err) {
      notify('error', 'Failed to delete worker', err instanceof Error ? err.message : undefined);
    } finally {
      setDeleting(false);
    }
  };

  const filteredLogs = useMemo(() => {
    if (logFilter === 'all') return logs;
    return logs.filter((item) => {
      if (logFilter === 'error') {
        return item.outcome === 'exception' || (item.logs ?? []).some((l) => l.level === 'error');
      }
      return (item.logs ?? []).some((l) => l.level === logFilter);
    });
  }, [logs, logFilter]);

  return (
    <div className="flex flex-col gap-6 md:flex-row">
      {/* Left 180px Settings Sub-Nav (Authentic Cloudflare Worker Settings layout) */}
      <nav className="w-full shrink-0 md:w-48">
        <ul className="flex flex-row gap-1 overflow-x-auto md:flex-col">
          {NAV_ITEMS.map((item) => {
            const active = section === item.id;
            return (
              <li key={item.id}>
                <button
                  type="button"
                  onClick={() => setSection(item.id)}
                  className={cn(
                    'w-full rounded-md px-3 py-2 text-left text-sm transition-colors whitespace-nowrap cursor-pointer',
                    active
                      ? 'bg-accent font-medium text-foreground'
                      : 'text-muted-foreground hover:bg-accent/60 hover:text-foreground',
                    item.id === 'danger' && !active && 'text-destructive/80 hover:text-destructive'
                  )}
                >
                  {item.label}
                </button>
              </li>
            );
          })}
        </ul>
      </nav>

      {/* Right Settings Content */}
      <div className="min-w-0 flex-1 max-w-3xl space-y-6">
        {section === 'general' && (
          <div className="space-y-4">
            <div>
              <h3 className="text-sm font-semibold text-foreground">General</h3>
              <p className="text-xs text-muted-foreground">
                Runtime compatibility, placement mode, and execution model.
              </p>
            </div>

            <div className="rounded-lg border border-border bg-card divide-y divide-border">
              <div className="grid grid-cols-1 gap-2 px-4 py-3.5 sm:grid-cols-3 sm:items-center">
                <div>
                  <div className="text-xs font-medium text-foreground">Worker name</div>
                  <div className="text-xs text-muted-foreground">Immutable identifier</div>
                </div>
                <div className="sm:col-span-2 flex items-center justify-between gap-2">
                  <code className="font-mono text-sm text-foreground">{worker.name}</code>
                  <CopyButton value={worker.name} />
                </div>
              </div>

              <div className="grid grid-cols-1 gap-2 px-4 py-3.5 sm:grid-cols-3 sm:items-center">
                <div>
                  <div className="text-xs font-medium text-foreground">Compatibility date</div>
                  <div className="text-xs text-muted-foreground">workerd runtime API date</div>
                </div>
                <div className="sm:col-span-2">
                  <Input
                    value={compatDate}
                    onChange={(e) => setCompatDate(e.target.value)}
                    placeholder="2026-10-01"
                    className="max-w-xs font-mono text-xs"
                  />
                </div>
              </div>

              <div className="grid grid-cols-1 gap-2 px-4 py-3.5 sm:grid-cols-3 sm:items-center">
                <div>
                  <div className="text-xs font-medium text-foreground">Compatibility flags</div>
                  <div className="text-xs text-muted-foreground">Comma-separated runtime flags</div>
                </div>
                <div className="sm:col-span-2">
                  <Input
                    value={compatFlags}
                    onChange={(e) => setCompatFlags(e.target.value)}
                    placeholder="nodejs_compat, streams_enable_constructors"
                    className="font-mono text-xs"
                  />
                </div>
              </div>

              <div className="grid grid-cols-1 gap-2 px-4 py-3.5 sm:grid-cols-3 sm:items-center">
                <div>
                  <div className="text-xs font-medium text-foreground">Placement</div>
                  <div className="text-xs text-muted-foreground">Smart placement near backend origins</div>
                </div>
                <div className="sm:col-span-2 max-w-xs">
                  <Select value={placement} onValueChange={setPlacement}>
                    <SelectTrigger>
                      <SelectValue />
                    </SelectTrigger>
                    <SelectContent>
                      <SelectItem value="off">Default (nearest edge POP)</SelectItem>
                      <SelectItem value="smart">Smart Placement</SelectItem>
                    </SelectContent>
                  </Select>
                </div>
              </div>

              <div className="grid grid-cols-1 gap-2 px-4 py-3.5 sm:grid-cols-3 sm:items-center">
                <div>
                  <div className="text-xs font-medium text-foreground">Usage model</div>
                  <div className="text-xs text-muted-foreground">CPU and memory execution profile</div>
                </div>
                <div className="sm:col-span-2 max-w-xs">
                  <Select value={usageModel} onValueChange={setUsageModel}>
                    <SelectTrigger>
                      <SelectValue />
                    </SelectTrigger>
                    <SelectContent>
                      <SelectItem value="standard">Standard</SelectItem>
                      <SelectItem value="unbound">Unbound</SelectItem>
                    </SelectContent>
                  </Select>
                </div>
              </div>
            </div>

            <div className="flex justify-end">
              <Button onClick={handleSaveGeneral} disabled={savingGeneral}>
                {savingGeneral ? 'Saving...' : 'Save changes'}
              </Button>
            </div>
          </div>
        )}

        {section === 'scaling' && (
          <div className="space-y-4">
            <div>
              <h3 className="text-sm font-semibold text-foreground">Scaling &amp; Isolates</h3>
              <p className="text-xs text-muted-foreground">
                Scale up automatically when concurrent requests per isolate exceed your target threshold.
              </p>
            </div>

            <div className="rounded-lg border border-border bg-card divide-y divide-border">
              <div className="grid grid-cols-1 gap-3 px-4 py-3.5 sm:grid-cols-3 sm:items-center">
                <div>
                  <div className="text-xs font-medium text-foreground">Isolate bounds</div>
                  <div className="text-xs text-muted-foreground">Min (0 = scale to zero) and max replicas</div>
                </div>
                <div className="sm:col-span-2 grid grid-cols-2 gap-3 max-w-sm">
                  <div className="space-y-1">
                    <Label htmlFor="sc-min">Min isolates</Label>
                    <Input
                      id="sc-min"
                      type="number"
                      min={0}
                      max={200}
                      value={scalingDraft.min_isolates}
                      onChange={(e) =>
                        setScalingDraft((s) => ({ ...s, min_isolates: e.target.value }))
                      }
                    />
                  </div>
                  <div className="space-y-1">
                    <Label htmlFor="sc-max">Max isolates</Label>
                    <Input
                      id="sc-max"
                      type="number"
                      min={1}
                      max={500}
                      value={scalingDraft.max_isolates}
                      onChange={(e) =>
                        setScalingDraft((s) => ({ ...s, max_isolates: e.target.value }))
                      }
                    />
                  </div>
                </div>
              </div>

              <div className="grid grid-cols-1 gap-3 px-4 py-3.5 sm:grid-cols-3 sm:items-center">
                <div>
                  <Label htmlFor="sc-max-req" className="text-xs font-medium text-foreground">
                    Max requests per isolate
                  </Label>
                  <div className="text-xs text-muted-foreground">
                    Scale up when each isolate reaches N concurrent requests
                  </div>
                </div>
                <div className="sm:col-span-2 max-w-xs">
                  <Input
                    id="sc-max-req"
                    type="number"
                    min={1}
                    max={10000}
                    value={scalingDraft.max_requests_per_isolate}
                    onChange={(e) =>
                      setScalingDraft((s) => ({ ...s, max_requests_per_isolate: e.target.value }))
                    }
                    className="font-mono"
                  />
                </div>
              </div>

              <div className="grid grid-cols-1 gap-3 px-4 py-3.5 sm:grid-cols-3 sm:items-center">
                <div>
                  <Label htmlFor="sc-threshold" className="text-xs font-medium text-foreground">
                    Scale-up threshold (%)
                  </Label>
                  <div className="text-xs text-muted-foreground">
                    Utilization percentage triggering immediate scale-up (10–100%)
                  </div>
                </div>
                <div className="sm:col-span-2 flex items-center gap-3 max-w-sm">
                  <input
                    id="sc-threshold"
                    type="range"
                    min={10}
                    max={100}
                    step={5}
                    value={scalingDraft.scale_up_threshold_pct}
                    onChange={(e) =>
                      setScalingDraft((s) => ({
                        ...s,
                        scale_up_threshold_pct: Number(e.target.value),
                      }))
                    }
                    className="flex-1 accent-primary"
                  />
                  <span className="w-12 text-right font-mono text-xs font-medium tabular-nums">
                    {scalingDraft.scale_up_threshold_pct}%
                  </span>
                </div>
              </div>

              <div className="grid grid-cols-1 gap-3 px-4 py-3.5 sm:grid-cols-3 sm:items-center">
                <div>
                  <Label htmlFor="sc-cooldown" className="text-xs font-medium text-foreground">
                    Scale-down cooldown
                  </Label>
                  <div className="text-xs text-muted-foreground">
                    Seconds to wait before removing idle isolates
                  </div>
                </div>
                <div className="sm:col-span-2 flex items-center gap-2 max-w-xs">
                  <Input
                    id="sc-cooldown"
                    type="number"
                    min={5}
                    max={3600}
                    value={scalingDraft.scale_down_cooldown_seconds}
                    onChange={(e) =>
                      setScalingDraft((s) => ({
                        ...s,
                        scale_down_cooldown_seconds: e.target.value,
                      }))
                    }
                    className="font-mono"
                  />
                  <span className="text-xs text-muted-foreground">seconds</span>
                </div>
              </div>
            </div>

            {/* Live Scaling Formula Preview (PROTOCOL.md §12.2) */}
            <div className="rounded-lg border border-border bg-muted/35 p-4 space-y-3">
              <div className="flex flex-wrap items-center justify-between gap-2">
                <div className="text-xs font-medium text-foreground">
                  Live concurrency scaling preview
                </div>
                <div className="flex items-center gap-2">
                  <Label htmlFor="what-if-flight" className="text-muted-foreground">
                    Simulate in-flight requests:
                  </Label>
                  <Input
                    id="what-if-flight"
                    type="number"
                    min={0}
                    max={50000}
                    value={whatIfInFlight}
                    onChange={(e) => setWhatIfInFlight(e.target.value)}
                    className="h-7 w-24 font-mono text-xs"
                  />
                </div>
              </div>
              <pre className="overflow-x-auto font-mono text-xs leading-relaxed text-muted-foreground">
{`target_concurrency = floor(${scalingPreview.maxReq} × ${scalingPreview.thresholdPct}%) = ${scalingPreview.target} req/isolate
current_capacity   = ${worker.scaling_status.active_isolates || 1} active × ${scalingPreview.maxReq} = ${scalingPreview.capacity} concurrent
utilization        = ${whatIfInFlight} / ${scalingPreview.capacity} = ${scalingPreview.utilizationPct}% (scales up at ≥ ${scalingPreview.scaleUpInFlightAt} in-flight)
desired_isolates   = ${scalingPreview.desiredIsolates} ${scalingPreview.willScaleUp ? '→ SCALE UP triggered' : '(within steady state)'}
cluster_ceiling    = ${scaling.max_isolates} max × ${scalingPreview.maxReq} = ${scalingPreview.ceilingConcurrent.toLocaleString()} concurrent requests`}
              </pre>
            </div>

            <div className="flex justify-end">
              <Button onClick={handleSaveScaling} disabled={savingScaling}>
                {savingScaling ? 'Saving policy...' : 'Save scaling policy'}
              </Button>
            </div>
          </div>
        )}

        {section === 'variables' && (
          <div className="space-y-4">
            <div className="flex items-center justify-between gap-4">
              <div>
                <h3 className="text-sm font-semibold text-foreground">Variables &amp; Secrets</h3>
                <p className="text-xs text-muted-foreground">
                  Environment variables and encrypted Kubernetes Secrets exposed on <code className="font-mono">env</code>.
                </p>
              </div>
              <Button variant="outline" size="sm" onClick={() => setVarDialogOpen(true)}>
                <Plus className="h-3.5 w-3.5" />
                Add variable
              </Button>
            </div>

            <div className="rounded-lg border border-border bg-card overflow-hidden">
              <Table>
                <TableHeader>
                  <TableRow className="hover:bg-transparent">
                    <TableHead>Type</TableHead>
                    <TableHead>Variable name</TableHead>
                    <TableHead>Value</TableHead>
                    <TableHead className="w-12" />
                  </TableRow>
                </TableHeader>
                <TableBody>
                  {envVars.map((v) => (
                    <TableRow key={v.name}>
                      <TableCell>
                        <Badge variant="outline">{v.type === 'json' ? 'JSON' : 'Text'}</Badge>
                      </TableCell>
                      <TableCell className="font-mono text-xs font-medium">{v.name}</TableCell>
                      <TableCell className="font-mono text-xs text-muted-foreground max-w-xs truncate">
                        {v.text ?? v.json ?? ''}
                      </TableCell>
                      <TableCell>
                        <Button
                          variant="ghost"
                          size="icon"
                          className="h-7 w-7 text-muted-foreground hover:text-destructive"
                          onClick={() => handleDeleteVar(v.name)}
                          title={`Delete variable ${v.name}`}
                          aria-label={`Delete variable ${v.name}`}
                        >
                          <Trash2 className="h-3.5 w-3.5" />
                        </Button>
                      </TableCell>
                    </TableRow>
                  ))}
                  {worker.secret_names.map((sec) => (
                    <TableRow key={`secret-${sec}`}>
                      <TableCell>
                        <Badge variant="secondary">Secret</Badge>
                      </TableCell>
                      <TableCell className="font-mono text-xs font-medium">{sec}</TableCell>
                      <TableCell className="text-xs text-muted-foreground italic">
                        Encrypted value (hidden)
                      </TableCell>
                      <TableCell>
                        <Button
                          variant="ghost"
                          size="icon"
                          className="h-7 w-7 text-muted-foreground hover:text-destructive"
                          onClick={() => setConfirmDeleteSecret(sec)}
                          title={`Delete secret ${sec}`}
                          aria-label={`Delete secret ${sec}`}
                        >
                          <Trash2 className="h-3.5 w-3.5" />
                        </Button>
                      </TableCell>
                    </TableRow>
                  ))}
                  {envVars.length === 0 && worker.secret_names.length === 0 && (
                    <TableRow>
                      <TableCell colSpan={4} className="py-8 text-center text-xs text-muted-foreground">
                        No environment variables or secrets configured.
                      </TableCell>
                    </TableRow>
                  )}
                </TableBody>
              </Table>
            </div>
          </div>
        )}

        {section === 'bindings' && (
          <div className="space-y-4">
            <div className="flex items-center justify-between gap-4">
              <div>
                <h3 className="text-sm font-semibold text-foreground">Bindings</h3>
                <p className="text-xs text-muted-foreground">
                  Attach any enabled official Cloudflare binding or custom Erlang RPC binding.
                </p>
              </div>
              <Button
                variant="outline"
                size="sm"
                onClick={() => {
                  setPickedCatalog(null);
                  setPickedCustom(null);
                  setAddBindingOpen(true);
                }}
              >
                <Plus className="h-3.5 w-3.5" />
                Add binding
              </Button>
            </div>

            <div className="rounded-lg border border-border bg-card overflow-hidden">
              <Table>
                <TableHeader>
                  <TableRow className="hover:bg-transparent">
                    <TableHead>Variable</TableHead>
                    <TableHead>Binding type</TableHead>
                    <TableHead>Resource</TableHead>
                    <TableHead className="w-12" />
                  </TableRow>
                </TableHeader>
                <TableBody>
                  {serviceBindings.map((b) => (
                    <TableRow key={b.name}>
                      <TableCell className="font-mono text-xs font-medium">env.{b.name}</TableCell>
                      <TableCell>
                        <Badge variant="outline" className="font-mono text-[11px]">
                          {b.type}
                        </Badge>
                      </TableCell>
                      <TableCell className="font-mono text-xs text-muted-foreground max-w-xs truncate">
                        {bindingResourceSummary(b)}
                      </TableCell>
                      <TableCell>
                        <Button
                          variant="ghost"
                          size="icon"
                          className="h-7 w-7 text-muted-foreground hover:text-destructive"
                          onClick={() => handleDeleteVar(b.name)}
                          title={`Detach binding ${b.name}`}
                          aria-label={`Detach binding ${b.name}`}
                        >
                          <Trash2 className="h-3.5 w-3.5" />
                        </Button>
                      </TableCell>
                    </TableRow>
                  ))}
                  {serviceBindings.length === 0 && (
                    <TableRow>
                      <TableCell colSpan={4} className="py-8 text-center text-xs text-muted-foreground">
                        No bindings attached to this Worker yet.
                      </TableCell>
                    </TableRow>
                  )}
                </TableBody>
              </Table>
            </div>
          </div>
        )}

        {section === 'observability' && (
          <div className="space-y-5">
            <div>
              <h3 className="text-sm font-semibold text-foreground">Observability &amp; Logs</h3>
              <p className="text-xs text-muted-foreground">
                Configure Workers tail streaming and inspect real-time SSE execution logs.
              </p>
            </div>

            <div className="rounded-lg border border-border bg-card divide-y divide-border">
              <div className="flex items-center justify-between px-4 py-3.5">
                <div>
                  <div className="text-xs font-medium text-foreground">Real-time tail logs</div>
                  <div className="text-xs text-muted-foreground">
                    Stream console output and request outcomes over SSE
                  </div>
                </div>
                <Switch
                  checked={tailEnabled}
                  onCheckedChange={(v) => handleSaveObservability(v, logpush)}
                />
              </div>
              <div className="flex items-center justify-between px-4 py-3.5">
                <div>
                  <div className="text-xs font-medium text-foreground">Logpush</div>
                  <div className="text-xs text-muted-foreground">
                    Export structured request traces to configured log sink
                  </div>
                </div>
                <Switch
                  checked={logpush}
                  onCheckedChange={(v) => handleSaveObservability(tailEnabled, v)}
                />
              </div>
            </div>

            <div className="space-y-3">
              <div className="flex flex-wrap items-center justify-between gap-2">
                <div className="flex items-center gap-2.5">
                  <StatusDot
                    status={logsPaused ? 'warning' : sseStatus === 'open' ? 'healthy' : 'error'}
                    label={logsPaused ? 'Paused' : sseStatus === 'open' ? 'Tail connected' : 'Reconnecting'}
                  />
                  <span className="text-xs text-muted-foreground">{filteredLogs.length} events</span>
                </div>
                <div className="flex items-center gap-2">
                  <Select value={logFilter} onValueChange={setLogFilter}>
                    <SelectTrigger className="h-8 w-28 text-xs">
                      <SelectValue />
                    </SelectTrigger>
                    <SelectContent>
                      <SelectItem value="all">All levels</SelectItem>
                      <SelectItem value="info">Info</SelectItem>
                      <SelectItem value="warn">Warn</SelectItem>
                      <SelectItem value="error">Errors</SelectItem>
                    </SelectContent>
                  </Select>
                  <Button
                    variant="outline"
                    size="sm"
                    onClick={() => setLogsPaused((p) => !p)}
                  >
                    {logsPaused ? <Play className="h-3.5 w-3.5" /> : <Pause className="h-3.5 w-3.5" />}
                    {logsPaused ? 'Resume' : 'Pause'}
                  </Button>
                  <Button variant="outline" size="sm" onClick={() => setLogs([])}>
                    Clear
                  </Button>
                  <Button
                    variant="ghost"
                    size="icon"
                    className="h-8 w-8"
                    onClick={() => api.getLogs(worker.name).then(setLogs)}
                  >
                    <RefreshCw className="h-3.5 w-3.5" />
                  </Button>
                </div>
              </div>

              <div className="rounded-lg border border-border bg-card divide-y divide-border max-h-[380px] overflow-y-auto">
                {filteredLogs.length === 0 ? (
                  <div className="px-4 py-8 text-center text-xs text-muted-foreground">
                    Waiting for request traces. Invoke the worker in Code &amp; Playground to see logs.
                  </div>
                ) : (
                  filteredLogs.map((ev, idx) => {
                    const firstMsg =
                      ev.logs?.[0]?.message?.map(String).join(' ') ||
                      ev.exceptions?.[0]?.message ||
                      `${ev.event?.request?.method || 'REQ'} ${ev.event?.request?.url || ''}`;
                    const ts = ev.eventTimestamp
                      ? new Date(ev.eventTimestamp).toLocaleTimeString()
                      : '';
                    const isErr = ev.outcome === 'exception';
                    return (
                      <div key={idx} className="px-3.5 py-2.5 text-xs">
                        <button
                          type="button"
                          onClick={() => setExpandedLogIdx(expandedLogIdx === idx ? null : idx)}
                          className="flex w-full items-center gap-3 text-left cursor-pointer"
                        >
                          <span className="font-mono text-muted-foreground shrink-0">{ts}</span>
                          <Badge variant={isErr ? 'destructive' : 'outline'} className="text-[10px]">
                            {ev.outcome || 'ok'}
                          </Badge>
                          <span className="font-mono text-foreground truncate flex-1">{firstMsg}</span>
                          {ev.event?.response?.status && (
                            <span className="font-mono text-muted-foreground">
                              {ev.event.response.status}
                            </span>
                          )}
                        </button>
                        {expandedLogIdx === idx && (
                          <div className="mt-2">
                            <JsonView data={ev} />
                          </div>
                        )}
                      </div>
                    );
                  })
                )}
              </div>
            </div>
          </div>
        )}

        {section === 'danger' && (
          <div className="space-y-4">
            <div>
              <h3 className="text-sm font-semibold text-foreground">Delete Worker</h3>
              <p className="text-xs text-muted-foreground">
                Permanently remove this Worker, its deployments, and attached routes from all POPs.
              </p>
            </div>
            <div className="flex flex-wrap items-center justify-between gap-4 rounded-lg border border-destructive/40 bg-card px-4 py-4">
              <div>
                <div className="text-sm font-medium text-foreground">Delete {worker.name}</div>
                <div className="text-xs text-muted-foreground">
                  This action cannot be undone. Bound KV namespaces, R2 buckets, and D1 databases are preserved.
                </div>
              </div>
              <Button variant="destructive" onClick={() => setDeleteDialogOpen(true)}>
                Delete Worker
              </Button>
            </div>
          </div>
        )}
      </div>

      {/* Add Variable / Secret Dialog */}
      <Dialog open={varDialogOpen} onOpenChange={setVarDialogOpen}>
        <DialogContent>
          <DialogHeader>
            <DialogTitle>Add variable or secret</DialogTitle>
            <DialogDescription>
              Secrets are encrypted at rest and never returned in plaintext.
            </DialogDescription>
          </DialogHeader>
          <form onSubmit={handleAddVarOrSecret} className="space-y-4">
            <div className="space-y-1.5">
              <Label>Type</Label>
              <Select
                value={varKind}
                onValueChange={(v) => setVarKind(v as 'plain_text' | 'json' | 'secret')}
              >
                <SelectTrigger>
                  <SelectValue />
                </SelectTrigger>
                <SelectContent>
                  <SelectItem value="plain_text">Text variable</SelectItem>
                  <SelectItem value="json">JSON variable</SelectItem>
                  <SelectItem value="secret">Secret (encrypted)</SelectItem>
                </SelectContent>
              </Select>
            </div>
            <div className="space-y-1.5">
              <Label htmlFor="var-name">Variable name</Label>
              <Input
                id="var-name"
                value={varName}
                onChange={(e) => setVarName(e.target.value)}
                placeholder="API_BASE_URL"
                className="font-mono"
                required
              />
            </div>
            <div className="space-y-1.5">
              <Label htmlFor="var-val">Value</Label>
              {varKind === 'json' ? (
                <Textarea
                  id="var-val"
                  value={varValue}
                  onChange={(e) => setVarValue(e.target.value)}
                  placeholder='{"enabled": true}'
                  className="font-mono text-xs"
                  required
                />
              ) : (
                <Input
                  id="var-val"
                  type={varKind === 'secret' ? 'password' : 'text'}
                  value={varValue}
                  onChange={(e) => setVarValue(e.target.value)}
                  placeholder={varKind === 'secret' ? '••••••••••••' : 'production'}
                  className="font-mono"
                  required
                />
              )}
            </div>
            <DialogFooter>
              <Button type="button" variant="outline" onClick={() => setVarDialogOpen(false)}>
                Cancel
              </Button>
              <Button type="submit" disabled={savingVar}>
                {savingVar ? 'Saving...' : 'Save'}
              </Button>
            </DialogFooter>
          </form>
        </DialogContent>
      </Dialog>

      {/* Add Binding Picker Dialog */}
      <Dialog open={addBindingOpen} onOpenChange={setAddBindingOpen}>
        <DialogContent className="max-w-3xl">
          <DialogHeader>
            <DialogTitle>
              {pickedCatalog
                ? `Configure ${pickedCatalog.name} binding`
                : pickedCustom
                  ? `Configure custom binding (${pickedCustom.binding_type})`
                  : 'Add binding to worker'}
            </DialogTitle>
            <DialogDescription>
              {pickedCatalog || pickedCustom
                ? 'Choose the env variable name and resource identifier.'
                : 'Select from all 26 official Cloudflare bindings or custom Erlang RPC bindings.'}
            </DialogDescription>
          </DialogHeader>

          {!pickedCatalog && !pickedCustom ? (
            <div className="space-y-5">
              <BindingCatalogTable
                catalog={catalog}
                mode="pick"
                excludeKeys={['vars', 'secrets']}
                onSelect={(entry) => {
                  setPickedCatalog(entry);
                  setBindingVarName(entry.key.toUpperCase());
                  setBindingResourceVal('');
                }}
              />
              {customBindings.length > 0 && (
                <div className="space-y-2">
                  <div className="text-xs font-medium text-muted-foreground">
                    Custom Erlang RPC Bindings
                  </div>
                  <div className="grid grid-cols-1 gap-2 sm:grid-cols-2">
                    {customBindings.map((cb) => (
                      <button
                        key={cb.name}
                        type="button"
                        onClick={() => {
                          setPickedCustom(cb);
                          setBindingVarName(cb.binding_type.toUpperCase());
                        }}
                        className="flex items-center justify-between rounded-md border border-border px-3 py-2 text-left hover:bg-accent cursor-pointer"
                      >
                        <div>
                          <div className="text-xs font-medium text-foreground">{cb.name}</div>
                          <div className="font-mono text-[11px] text-muted-foreground">
                            {cb.binding_type} · {cb.provider_kind}
                          </div>
                        </div>
                        <Badge variant="outline">Custom</Badge>
                      </button>
                    ))}
                  </div>
                </div>
              )}
            </div>
          ) : (
            <form onSubmit={handleAttachBinding} className="space-y-4">
              <div className="space-y-1.5">
                <Label htmlFor="bind-var">Variable name (accessed as env.NAME)</Label>
                <Input
                  id="bind-var"
                  value={bindingVarName}
                  onChange={(e) => setBindingVarName(e.target.value)}
                  className="font-mono"
                  required
                />
              </div>

              {pickedCatalog && (
                <div className="space-y-1.5">
                  <Label htmlFor="bind-res">
                    Resource identifier (namespace / bucket / database / class / index)
                  </Label>
                  <Input
                    id="bind-res"
                    value={bindingResourceVal}
                    onChange={(e) => setBindingResourceVal(e.target.value)}
                    placeholder={`e.g. my-${pickedCatalog.key}-resource`}
                    className="font-mono"
                  />
                </div>
              )}

              {pickedCustom && (
                <div className="space-y-1.5">
                  <Label htmlFor="bind-cfg">Binding config JSON</Label>
                  <Textarea
                    id="bind-cfg"
                    value={bindingExtraJson}
                    onChange={(e) => setBindingExtraJson(e.target.value)}
                    className="font-mono text-xs"
                  />
                </div>
              )}

              <DialogFooter>
                <Button
                  type="button"
                  variant="outline"
                  onClick={() => {
                    setPickedCatalog(null);
                    setPickedCustom(null);
                  }}
                >
                  Back
                </Button>
                <Button type="submit" disabled={savingBinding}>
                  {savingBinding ? 'Attaching...' : 'Attach binding'}
                </Button>
              </DialogFooter>
            </form>
          )}
        </DialogContent>
      </Dialog>

      {/* Confirm Secret Deletion Dialog */}
      <Dialog
        open={Boolean(confirmDeleteSecret)}
        onOpenChange={(o) => !o && setConfirmDeleteSecret(null)}
      >
        <DialogContent>
          <DialogHeader>
            <DialogTitle>Delete secret {confirmDeleteSecret}?</DialogTitle>
            <DialogDescription>
              Encrypted values cannot be recovered after deletion.
            </DialogDescription>
          </DialogHeader>
          <DialogFooter>
            <Button variant="outline" onClick={() => setConfirmDeleteSecret(null)}>
              Cancel
            </Button>
            <Button
              variant="destructive"
              onClick={async () => {
                if (!confirmDeleteSecret) return;
                await handleDeleteSecret(confirmDeleteSecret);
                setConfirmDeleteSecret(null);
              }}
            >
              Delete secret
            </Button>
          </DialogFooter>
        </DialogContent>
      </Dialog>

      {/* Delete Confirmation Dialog */}
      <Dialog open={deleteDialogOpen} onOpenChange={setDeleteDialogOpen}>
        <DialogContent>
          <DialogHeader>
            <DialogTitle>Delete {worker.name}?</DialogTitle>
            <DialogDescription>
              Type <code className="font-mono text-foreground">{worker.name}</code> to confirm permanent deletion.
            </DialogDescription>
          </DialogHeader>
          <Input
            value={confirmName}
            onChange={(e) => setConfirmName(e.target.value)}
            placeholder={worker.name}
            className="font-mono"
          />
          <DialogFooter>
            <Button variant="outline" onClick={() => setDeleteDialogOpen(false)}>
              Cancel
            </Button>
            <Button
              variant="destructive"
              disabled={confirmName.trim() !== worker.name || deleting}
              onClick={handleDeleteWorker}
            >
              {deleting ? 'Deleting...' : 'Delete permanently'}
            </Button>
          </DialogFooter>
        </DialogContent>
      </Dialog>
    </div>
  );
}
