import { useMemo, useState } from 'react';
import {
  Boxes,
  ExternalLink,
  KeyRound,
  Play,
  Plus,
  Search,
  Trash2,
} from 'lucide-react';
import type { WorkerSummary } from '../api/types';
import { formatRelativeTime, isStandardBindingType, shortVersion } from '../utils/format';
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
    <>
      <div className="card">
        <div className="card-header" style={{ flexWrap: 'wrap' }}>
          <div>
            <h2 className="card-title">
              <Boxes size={16} color="#f6821f" />
              Workers ({workers.length})
            </h2>
            <p className="card-subtitle">
              Manage deployed cloudflare/workerd pods, bindings, secrets, and live endpoints
            </p>
          </div>
          <div className="flex-row" style={{ flexWrap: 'wrap' }}>
            <div style={{ position: 'relative', minWidth: 220 }}>
              <Search
                size={14}
                style={{
                  position: 'absolute',
                  left: 10,
                  top: '50%',
                  transform: 'translateY(-50%)',
                  color: 'var(--text-muted)',
                }}
              />
              <input
                type="text"
                className="input"
                style={{ paddingLeft: 32 }}
                placeholder="Filter by name or binding..."
                value={search}
                onChange={(e) => setSearch(e.target.value)}
              />
            </div>

            <div className="pill-tabs">
              {(['all', 'Ready', 'Deploying', 'Failed'] as const).map((phase) => (
                <button
                  key={phase}
                  type="button"
                  className={`pill-tab ${phaseFilter === phase ? 'active' : ''}`}
                  onClick={() => setPhaseFilter(phase)}
                >
                  {phase === 'all' ? 'All' : phase}
                </button>
              ))}
            </div>

            <button type="button" className="btn btn-primary" onClick={onOpenDeployDrawer}>
              <Plus size={15} />
              Upload / Deploy Worker
            </button>
          </div>
        </div>

        {loading && workers.length === 0 ? (
          <div className="empty-state">
            <span className="text-sm">Loading Workers...</span>
          </div>
        ) : filtered.length === 0 ? (
          <div className="empty-state">
            <Boxes size={28} color="#64748b" />
            <div style={{ fontWeight: 600, color: 'var(--text-primary)' }}>
              {workers.length === 0 ? 'No Workers deployed yet' : 'No Workers match your filter'}
            </div>
            <p className="text-sm text-muted" style={{ maxWidth: 420, margin: 0 }}>
              {workers.length === 0
                ? 'Write or upload an ES Module Worker directly from the browser, or deploy via `wrangler deploy`.'
                : 'Try clearing the search query or switching status filter.'}
            </p>
            {workers.length === 0 && (
              <button type="button" className="btn btn-primary" onClick={onOpenDeployDrawer}>
                <Plus size={15} /> Deploy First Worker
              </button>
            )}
          </div>
        ) : (
          <div className="table-wrap">
            <table className="data-table">
              <thead>
                <tr>
                  <th>Worker</th>
                  <th>Status</th>
                  <th>Version</th>
                  <th>Compat Date</th>
                  <th>Bindings</th>
                  <th>Endpoint</th>
                  <th>Updated</th>
                  <th style={{ textAlign: 'right' }}>Actions</th>
                </tr>
              </thead>
              <tbody>
                {filtered.map((w) => {
                  const endpoint = w.public_url || `/w/${w.name}`;
                  const customCount = (w.bindings ?? []).filter(
                    (b) => !isStandardBindingType(b.type)
                  ).length;
                  const secretCount = w.secret_names?.length ?? 0;

                  return (
                    <tr
                      key={w.name}
                      className="clickable"
                      onClick={() => onSelectWorker(w.name)}
                    >
                      <td style={{ whiteSpace: 'nowrap' }}>
                        <div className="flex-row">
                          <span style={{ fontWeight: 600, color: 'var(--text-primary)' }}>
                            {w.name}
                          </span>
                          <span className="badge badge-slate mono">
                            {(w.format || 'esm').toUpperCase()}
                          </span>
                        </div>
                        <div className="text-xs text-muted mono">
                          {w.namespace || 'default'} • {w.main_module || 'index.js'}
                        </div>
                      </td>

                      <td>
                        <span
                          className={`badge ${
                            w.phase === 'Ready'
                              ? 'badge-green'
                              : w.phase === 'Failed'
                                ? 'badge-red'
                                : 'badge-amber'
                          }`}
                        >
                          <span
                            className={`dot ${
                              w.phase === 'Ready'
                                ? 'dot-green'
                                : w.phase === 'Failed'
                                  ? 'dot-red'
                                  : 'dot-amber dot-pulse'
                            }`}
                          />
                          {w.phase || 'Pending'} ({w.ready_replicas ?? 0}/{w.replicas ?? 1})
                        </span>
                      </td>

                      <td className="mono text-xs text-secondary" title={w.active_version_id}>
                        {shortVersion(w.active_version_id)}
                      </td>

                      <td className="mono text-xs text-secondary">
                        {w.compatibility_date || '—'}
                      </td>

                      <td>
                        <div className="flex-wrap">
                          {(w.bindings ?? []).slice(0, 3).map((b) => (
                            <span
                              key={`${b.name}-${b.type}`}
                              className={`badge mono ${
                                !isStandardBindingType(b.type)
                                  ? 'badge-purple'
                                  : b.type === 'secret_text'
                                    ? 'badge-amber'
                                    : 'badge-slate'
                              }`}
                              title={`${b.name}: ${b.type}`}
                            >
                              {b.name}
                            </span>
                          ))}
                          {(w.bindings?.length ?? 0) > 3 && (
                            <span className="badge badge-slate">
                              +{w.bindings.length - 3}
                            </span>
                          )}
                          {secretCount > 0 && (
                            <span className="badge badge-amber" title={`${secretCount} secret(s)`}>
                              <KeyRound size={10} /> {secretCount}
                            </span>
                          )}
                          {customCount === 0 && (w.bindings?.length ?? 0) === 0 && (
                            <span className="text-xs text-muted">None</span>
                          )}
                        </div>
                      </td>

                      <td onClick={(e) => e.stopPropagation()} style={{ whiteSpace: 'nowrap' }}>
                        <div className="flex-row" style={{ gap: 6 }}>
                          <a
                            href={endpoint}
                            target="_blank"
                            rel="noreferrer"
                            className="mono text-xs flex-row"
                            style={{ gap: 4, whiteSpace: 'nowrap' }}
                          >
                            /w/{w.name}
                            <ExternalLink size={11} />
                          </a>
                          <CopyButton text={endpoint} label="" size="xs" />
                        </div>
                      </td>

                      <td className="text-xs text-secondary" title={w.updated_at}>
                        {formatRelativeTime(w.updated_at)}
                      </td>

                      <td
                        style={{ textAlign: 'right' }}
                        onClick={(e) => e.stopPropagation()}
                      >
                        <div className="flex-row" style={{ justifyContent: 'flex-end', gap: 6 }}>
                          <button
                            type="button"
                            className="btn btn-xs"
                            title="Open Invoke Playground"
                            onClick={() => onSelectWorker(w.name, 'invoke')}
                          >
                            <Play size={12} color="#f6821f" />
                            Invoke
                          </button>
                          <button
                            type="button"
                            className="btn btn-xs btn-danger"
                            title="Delete Worker"
                            onClick={() => setConfirmDelete(w.name)}
                          >
                            <Trash2 size={12} />
                          </button>
                        </div>
                      </td>
                    </tr>
                  );
                })}
              </tbody>
            </table>
          </div>
        )}
      </div>

      {/* Delete confirmation modal */}
      {confirmDelete && (
        <div className="modal-center" onClick={() => !deleting && setConfirmDelete(null)}>
          <div className="modal-box" onClick={(e) => e.stopPropagation()}>
            <div className="card-header">
              <h3 className="card-title">Delete Worker</h3>
            </div>
            <div className="card-body">
              <p style={{ marginTop: 0 }}>
                Are you sure you want to delete Worker{' '}
                <code className="badge badge-orange mono">{confirmDelete}</code>? This will remove
                its Kubernetes Deployment, Service, bundle ConfigMap, and Erlang RPC route.
              </p>
              <div className="flex-row" style={{ justifyContent: 'flex-end', marginTop: 18 }}>
                <button
                  type="button"
                  className="btn"
                  disabled={deleting}
                  onClick={() => setConfirmDelete(null)}
                >
                  Cancel
                </button>
                <button
                  type="button"
                  className="btn btn-danger"
                  disabled={deleting}
                  onClick={handleConfirmDelete}
                >
                  <Trash2 size={14} />
                  {deleting ? 'Deleting...' : 'Delete Worker'}
                </button>
              </div>
            </div>
          </div>
        </div>
      )}
    </>
  );
}
