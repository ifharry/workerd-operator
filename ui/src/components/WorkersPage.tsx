import { useMemo, useState } from 'react';
import {
  Badge,
  Button,
  Dialog,
  Empty,
  Input,
  LayerCard,
  Table,
  Tabs,
  Text,
} from '@cloudflare/kumo';
import {
  ArrowUpRightIcon,
  CubeIcon,
  KeyIcon,
  PlayIcon,
  PlusIcon,
  TrashIcon,
  XIcon,
} from '@phosphor-icons/react';
import type { WorkerSummary } from '../api/types';
import {
  formatRelativeTime,
  getBindingBadgeVariant,
  isStandardBindingType,
  shortVersion,
} from '../utils/format';
import { CopyButton } from './CopyButton';

interface WorkersPageProps {
  workers: WorkerSummary[];
  loading: boolean;
  onSelectWorker: (name: string, initialTab?: 'invoke' | 'bindings' | 'logs' | 'code') => void;
  onOpenDeployDrawer: () => void;
  onDeleteWorker: (name: string) => Promise<void>;
}

export function WorkersPage({
  workers,
  loading,
  onSelectWorker,
  onOpenDeployDrawer,
  onDeleteWorker,
}: WorkersPageProps) {
  const [search, setSearch] = useState('');
  const [phaseFilter, setPhaseFilter] = useState<'all' | 'Ready' | 'Deploying' | 'Failed'>('all');
  const [confirmDelete, setConfirmDelete] = useState<string | null>(null);
  const [deleting, setDeleting] = useState(false);

  const filtered = useMemo(() => {
    const q = search.trim().toLowerCase();
    return workers.filter((w) => {
      if (phaseFilter !== 'all' && w.phase !== phaseFilter) return false;
      if (!q) return true;
      return (
        w.name.toLowerCase().includes(q) ||
        w.namespace.toLowerCase().includes(q) ||
        (w.bindings ?? []).some(
          (b) => b.name.toLowerCase().includes(q) || b.type.toLowerCase().includes(q)
        )
      );
    });
  }, [workers, search, phaseFilter]);

  const handleConfirmDelete = async () => {
    if (!confirmDelete) return;
    setDeleting(true);
    try {
      await onDeleteWorker(confirmDelete);
      setConfirmDelete(null);
    } finally {
      setDeleting(false);
    }
  };

  return (
    <div className="grid gap-6">
      <LayerCard>
        <LayerCard.Secondary className="flex flex-wrap items-center justify-between gap-4 px-5 py-4">
          <div className="grid gap-0.5">
            <div className="flex items-center gap-2">
              <span className="h-lh flex items-center text-kumo-brand">
                <CubeIcon size={18} />
              </span>
              <Text as="h2" variant="heading">
                Workers ({workers.length})
              </Text>
            </div>
            <Text variant="secondary" size="sm">
              Manage deployed cloudflare/workerd pods, bindings, secrets, and Anycast endpoints.
            </Text>
          </div>

          <div className="flex flex-wrap items-center gap-2.5">
            <Input
              aria-label="Filter workers"
              size="sm"
              className="w-56"
              placeholder="Filter by name or binding..."
              value={search}
              onChange={(e) => setSearch(e.target.value)}
            />

            <Tabs
              variant="segmented"
              size="sm"
              value={phaseFilter}
              onValueChange={(v) => setPhaseFilter(v as 'all' | 'Ready' | 'Deploying' | 'Failed')}
              tabs={[
                { value: 'all', label: 'All' },
                { value: 'Ready', label: 'Ready' },
                { value: 'Deploying', label: 'Deploying' },
                { value: 'Failed', label: 'Failed' },
              ]}
            />

            <Button size="sm" variant="primary" icon={<PlusIcon size={14} />} onClick={onOpenDeployDrawer}>
              Deploy Worker
            </Button>
          </div>
        </LayerCard.Secondary>

        <LayerCard.Primary className="overflow-x-auto px-0 py-0">
          {loading && workers.length === 0 ? (
            <div className="px-5 py-10 text-center">
              <Text variant="secondary">Loading Workers...</Text>
            </div>
          ) : filtered.length === 0 ? (
            <div className="px-5 py-10">
              <Empty
                icon={<CubeIcon size={40} className="text-kumo-inactive" />}
                title={workers.length === 0 ? 'No Workers deployed yet' : 'No Workers match your filter'}
                description={
                  workers.length === 0
                    ? 'Write or upload an ES Module Worker directly from the browser, or deploy via wrangler deploy.'
                    : 'Try clearing the search query or switching status filter.'
                }
                contents={
                  workers.length === 0 ? (
                    <Button variant="primary" icon={<PlusIcon size={14} />} onClick={onOpenDeployDrawer}>
                      Deploy first Worker
                    </Button>
                  ) : undefined
                }
              />
            </div>
          ) : (
            <Table>
              <Table.Header>
                <Table.Row>
                  <Table.Head>Worker</Table.Head>
                  <Table.Head>Status</Table.Head>
                  <Table.Head>Version</Table.Head>
                  <Table.Head>Compat date</Table.Head>
                  <Table.Head>Bindings</Table.Head>
                  <Table.Head>Endpoint</Table.Head>
                  <Table.Head>Updated</Table.Head>
                  <Table.Head className="text-right">Actions</Table.Head>
                </Table.Row>
              </Table.Header>
              <Table.Body>
                {filtered.map((w) => {
                  const endpoint = w.public_url || `/w/${w.name}`;
                  const secretCount = w.secret_names?.length ?? 0;

                  return (
                    <Table.Row
                      key={w.name}
                      className="cursor-pointer hover:bg-kumo-tint"
                      onClick={() => onSelectWorker(w.name)}
                    >
                      <Table.Cell className="whitespace-nowrap">
                        <div className="flex items-center gap-2">
                          <span className="font-medium text-kumo-strong">{w.name}</span>
                          <Badge variant="secondary" className="font-mono text-[11px]">
                            {(w.format || 'esm').toUpperCase()}
                          </Badge>
                        </div>
                        <div className="font-mono text-xs text-kumo-subtle">
                          {w.namespace || 'default'} · {w.main_module || 'index.js'}
                        </div>
                      </Table.Cell>

                      <Table.Cell className="whitespace-nowrap">
                        <Badge
                          variant={
                            w.phase === 'Ready'
                              ? 'success'
                              : w.phase === 'Failed'
                                ? 'error'
                                : 'warning'
                          }
                        >
                          {w.phase || 'Pending'} ({w.ready_replicas ?? 0}/{w.replicas ?? 1})
                        </Badge>
                      </Table.Cell>

                      <Table.Cell className="font-mono text-xs text-kumo-subtle" title={w.active_version_id}>
                        {shortVersion(w.active_version_id)}
                      </Table.Cell>

                      <Table.Cell className="font-mono text-xs text-kumo-subtle">
                        {w.compatibility_date || '—'}
                      </Table.Cell>

                      <Table.Cell>
                        <div className="flex flex-wrap gap-1">
                          {(w.bindings ?? []).slice(0, 3).map((b) => (
                            <Badge
                              key={`${b.name}-${b.type}`}
                              variant={
                                !isStandardBindingType(b.type)
                                  ? 'purple'
                                  : getBindingBadgeVariant(b.type)
                              }
                              className="font-mono text-[11px]"
                            >
                              {b.name}
                            </Badge>
                          ))}
                          {(w.bindings?.length ?? 0) > 3 && (
                            <Badge variant="secondary">+{(w.bindings?.length ?? 0) - 3}</Badge>
                          )}
                          {secretCount > 0 && (
                            <Badge variant="warning">
                              <span className="inline-flex items-center gap-1" title={`${secretCount} secret(s)`}>
                                <KeyIcon size={11} /> {secretCount}
                              </span>
                            </Badge>
                          )}
                          {(w.bindings?.length ?? 0) === 0 && secretCount === 0 && (
                            <Text variant="secondary" size="xs">
                              None
                            </Text>
                          )}
                        </div>
                      </Table.Cell>

                      <Table.Cell onClick={(e) => e.stopPropagation()} className="whitespace-nowrap">
                        <div className="flex items-center gap-1.5">
                          <a
                            href={endpoint}
                            target="_blank"
                            rel="noreferrer"
                            className="inline-flex items-center gap-1 font-mono text-xs text-kumo-link hover:underline"
                          >
                            /w/{w.name}
                            <ArrowUpRightIcon size={11} />
                          </a>
                          <CopyButton text={endpoint} label="" size="xs" variant="ghost" />
                        </div>
                      </Table.Cell>

                      <Table.Cell className="whitespace-nowrap text-xs text-kumo-subtle" title={w.updated_at}>
                        {formatRelativeTime(w.updated_at)}
                      </Table.Cell>

                      <Table.Cell className="text-right" onClick={(e) => e.stopPropagation()}>
                        <div className="flex items-center justify-end gap-1.5">
                          <Button
                            size="xs"
                            variant="secondary"
                            icon={<PlayIcon size={12} />}
                            onClick={() => onSelectWorker(w.name, 'invoke')}
                          >
                            Invoke
                          </Button>
                          <Button
                            size="xs"
                            variant="secondary-destructive"
                            shape="square"
                            aria-label={`Delete ${w.name}`}
                            icon={<TrashIcon size={13} />}
                            onClick={() => setConfirmDelete(w.name)}
                          />
                        </div>
                      </Table.Cell>
                    </Table.Row>
                  );
                })}
              </Table.Body>
            </Table>
          )}
        </LayerCard.Primary>
      </LayerCard>

      {/* Always-mounted Delete Confirmation Dialog (kumo-design rule) */}
      <Dialog.Root
        open={Boolean(confirmDelete)}
        onOpenChange={(next) => !deleting && !next && setConfirmDelete(null)}
      >
        <Dialog size="base" className="px-6 py-5">
          <div className="grid gap-4">
            <div className="flex items-start justify-between gap-3">
              <Dialog.Title className="text-lg font-semibold text-kumo-strong">
                Delete Worker
              </Dialog.Title>
              <Dialog.Close
                aria-label="Close"
                render={(props) => (
                  <Button {...props} variant="ghost" size="xs" shape="square" aria-label="Close" icon={<XIcon size={14} />} />
                )}
              />
            </div>
            <Dialog.Description className="text-sm text-kumo-subtle">
              Are you sure you want to delete{' '}
              <span className="font-mono text-[0.9em] font-medium text-kumo-strong">
                {confirmDelete}
              </span>
              ? This removes its Kubernetes Deployment, Service, bundle ConfigMap, and Erlang RPC route.
            </Dialog.Description>
            <div className="flex justify-end gap-2 pt-2">
              <Button variant="secondary" disabled={deleting} onClick={() => setConfirmDelete(null)}>
                Cancel
              </Button>
              <Button
                variant="destructive"
                loading={deleting}
                icon={<TrashIcon size={14} />}
                onClick={() => void handleConfirmDelete()}
              >
                Delete Worker
              </Button>
            </div>
          </div>
        </Dialog>
      </Dialog.Root>
    </div>
  );
}
