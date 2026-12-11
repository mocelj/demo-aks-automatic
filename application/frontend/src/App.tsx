import { useCallback, useEffect, useState } from 'react';
import {
  createRequirement,
  fetchDemoEvents,
  fetchHealth,
  fetchRequirements,
} from './api/client';
import { InstanceRibbon } from './components/InstanceRibbon';
import { ProbeTimeline } from './components/ProbeTimeline';
import { RequirementDetail } from './components/RequirementDetail';
import type { DemoEvent, HealthInfo, ProbeSample, Requirement } from './types/api';

export function App() {
  const [requirements, setRequirements] = useState<Requirement[]>([]);
  const [selectedId, setSelectedId] = useState<string>('RAIL-001');
  const [health, setHealth] = useState<HealthInfo | null>(null);
  const [events, setEvents] = useState<DemoEvent[]>([]);
  const [samples, setSamples] = useState<ProbeSample[]>([]);
  const [probePaused, setProbePaused] = useState(false);
  const [lastError, setLastError] = useState<string | null>(null);

  const [showCreate, setShowCreate] = useState(false);
  const [newId, setNewId] = useState('');
  const [newTitle, setNewTitle] = useState('');
  const [newDesc, setNewDesc] = useState('');
  const [newStatus, setNewStatus] = useState('Open');
  const [newPriority, setNewPriority] = useState('High');
  const [createError, setCreateError] = useState<string | null>(null);

  const loadData = useCallback(async () => {
    try {
      const [reqs, evts] = await Promise.all([fetchRequirements(), fetchDemoEvents(40)]);
      setRequirements(reqs);
      setEvents(evts);
      if (reqs.length > 0 && !reqs.some((r) => r.id === selectedId)) {
        setSelectedId(reqs[0].id);
      }
    } catch (err) {
      setLastError(err instanceof Error ? err.message : 'Failed to fetch requirements');
    }
  }, [selectedId]);

  useEffect(() => {
    void loadData();
    const dataTimer = window.setInterval(() => {
      void loadData();
    }, 5000);
    return () => window.clearInterval(dataTimer);
  }, [loadData]);

  useEffect(() => {
    if (probePaused) return;
    let active = true;

    const tick = async () => {
      const ts = new Date().toISOString();
      const t0 = performance.now();
      try {
        const { health: h, latencyMs, statusCode } = await fetchHealth();
        if (!active) return;
        setHealth(h);
        setLastError(null);
        setSamples((prev) => [
          ...prev.slice(-119),
          {
            timestamp: ts,
            ok: h.status === 'UP',
            statusCode,
            latencyMs,
            podName: h.instance.podName,
            nodeName: h.instance.nodeName,
            instanceId: h.instance.instanceId,
          },
        ]);
      } catch (err) {
        if (!active) return;
        const latencyMs = Math.round(performance.now() - t0);
        const message = err instanceof Error ? err.message : 'Probe request failed';
        setLastError(message);
        setSamples((prev) => [
          ...prev.slice(-119),
          {
            timestamp: ts,
            ok: false,
            statusCode: 0,
            latencyMs,
            podName: '',
            nodeName: '',
            instanceId: '',
            error: message,
          },
        ]);
      }
    };

    void tick();
    const timer = window.setInterval(() => {
      void tick();
    }, 1500);

    return () => {
      active = false;
      window.clearInterval(timer);
    };
  }, [probePaused]);

  const handleCreate = async (e: React.FormEvent) => {
    e.preventDefault();
    setCreateError(null);
    try {
      const created = await createRequirement({
        id: newId.trim() || undefined,
        title: newTitle,
        description: newDesc,
        status: newStatus,
        priority: newPriority,
      });
      setNewId('');
      setNewTitle('');
      setNewDesc('');
      setShowCreate(false);
      await loadData();
      setSelectedId(created.id);
    } catch (err) {
      setCreateError(err instanceof Error ? err.message : 'Failed to create requirement');
    }
  };

  const selectedRequirement = requirements.find((r) => r.id === selectedId) ?? requirements[0] ?? null;

  return (
    <div className="app-shell">
      <InstanceRibbon health={health} lastError={lastError} samples={samples} />

      <ProbeTimeline
        samples={samples}
        paused={probePaused}
        onTogglePause={() => setProbePaused((p) => !p)}
        onClear={() => setSamples([])}
      />

      <main className="main-grid">
        <section className="card" aria-label="Rail requirements register">
          <div className="card-header">
            <h2 className="card-title">Safety &amp; Signalling Requirements ({requirements.length})</h2>
            <div style={{ display: 'flex', gap: '8px' }}>
              <button type="button" className="btn btn-secondary" onClick={() => void loadData()}>
                Refresh
              </button>
              <button type="button" className="btn" onClick={() => setShowCreate((v) => !v)}>
                {showCreate ? 'Cancel' : '+ New Requirement'}
              </button>
            </div>
          </div>

          {showCreate && (
            <form
              onSubmit={handleCreate}
              style={{
                background: 'var(--panel-alt)',
                border: '1px solid var(--border)',
                borderRadius: '8px',
                padding: '12px',
                marginBottom: '14px',
              }}
            >
              <div className="form-grid">
                <div>
                  <label className="muted" htmlFor="new-req-id">
                    ID (optional, e.g. RAIL-005)
                  </label>
                  <input
                    id="new-req-id"
                    className="input mono"
                    placeholder="Auto (RAIL-005)"
                    value={newId}
                    onChange={(e) => setNewId(e.target.value)}
                  />
                </div>
                <div>
                  <label className="muted" htmlFor="new-req-status">
                    Status
                  </label>
                  <select
                    id="new-req-status"
                    className="select"
                    value={newStatus}
                    onChange={(e) => setNewStatus(e.target.value)}
                  >
                    <option value="Open">Open</option>
                    <option value="In Review">In Review</option>
                    <option value="Approved">Approved</option>
                  </select>
                </div>
                <div>
                  <label className="muted" htmlFor="new-req-priority">
                    Priority
                  </label>
                  <select
                    id="new-req-priority"
                    className="select"
                    value={newPriority}
                    onChange={(e) => setNewPriority(e.target.value)}
                  >
                    <option value="Critical">Critical</option>
                    <option value="High">High</option>
                    <option value="Medium">Medium</option>
                    <option value="Low">Low</option>
                  </select>
                </div>
              </div>
              <div style={{ marginBottom: '8px' }}>
                <label className="muted" htmlFor="new-req-title">
                  Title
                </label>
                <input
                  id="new-req-title"
                  className="input"
                  required
                  placeholder="e.g. Trackside balise telegram verification"
                  value={newTitle}
                  onChange={(e) => setNewTitle(e.target.value)}
                />
              </div>
              <div style={{ marginBottom: '10px' }}>
                <label className="muted" htmlFor="new-req-desc">
                  Specification Details
                </label>
                <textarea
                  id="new-req-desc"
                  className="textarea"
                  rows={2}
                  value={newDesc}
                  onChange={(e) => setNewDesc(e.target.value)}
                />
              </div>
              {createError && (
                <div className="badge badge-err" style={{ marginBottom: '8px' }}>
                  {createError}
                </div>
              )}
              <button type="submit" className="btn">
                Save Requirement
              </button>
            </form>
          )}

          <table className="req-table">
            <thead>
              <tr>
                <th>ID</th>
                <th>Title</th>
                <th>Status</th>
                <th>Priority</th>
                <th>Files</th>
              </tr>
            </thead>
            <tbody>
              {requirements.map((req) => (
                <tr
                  key={req.id}
                  className={`req-row ${selectedRequirement?.id === req.id ? 'req-row-selected' : ''}`}
                  onClick={() => setSelectedId(req.id)}
                >
                  <td className="mono">{req.id}</td>
                  <td>{req.title}</td>
                  <td>
                    <span
                      className={`badge ${
                        req.status === 'Approved' || req.status === 'Verified'
                          ? 'badge-ok'
                          : req.status === 'In Review'
                            ? 'badge-warn'
                            : 'badge-info'
                      }`}
                    >
                      {req.status}
                    </span>
                  </td>
                  <td>{req.priority}</td>
                  <td className="mono">{req.attachments.length}</td>
                </tr>
              ))}
            </tbody>
          </table>
        </section>

        <div style={{ display: 'flex', flexDirection: 'column', gap: '16px' }}>
          {selectedRequirement && (
            <RequirementDetail
              requirement={selectedRequirement}
              onUpdated={(updated) =>
                setRequirements((prev) => prev.map((r) => (r.id === updated.id ? updated : r)))
              }
              onRefreshRequested={loadData}
            />
          )}

          <section className="card" aria-label="Observed application events">
            <div className="card-header">
              <h2 className="card-title">Observed Application Events ({events.length})</h2>
              <span className="muted">Persisted + local ring buffer</span>
            </div>
            <div className="event-list">
              {events.map((ev) => (
                <div key={ev.id} className="event-item">
                  <div style={{ display: 'flex', justifyContent: 'space-between', gap: '8px' }}>
                    <span className="badge badge-info">{ev.eventType}</span>
                    <span className="muted mono">{ev.createdAt.replace('T', ' ').slice(0, 19)}Z</span>
                  </div>
                  <div style={{ marginTop: '4px' }}>{ev.summary}</div>
                  <div className="muted mono" style={{ marginTop: '2px', fontSize: '0.73rem' }}>
                    pod={ev.podName} | node={ev.nodeName} | {ev.instanceId}
                  </div>
                </div>
              ))}
            </div>
          </section>

          <section className="card" aria-label="Recovery mechanism boundaries">
            <h2 className="card-title" style={{ marginBottom: '8px' }}>
              Platform Responsibility &amp; Mechanism Boundaries
            </h2>
            <ul className="muted" style={{ margin: 0, paddingLeft: '18px', display: 'grid', gap: '4px' }}>
              <li>
                <strong>Process kill (PID 1):</strong> Kubelet restarts the container inside the{' '}
                <em>same pod</em>; pod name stays constant while JVM instance ID and restart count change.
              </li>
              <li>
                <strong>Pod deletion:</strong> Kubernetes ReplicaSet creates a <em>new pod</em> while surviving
                replicas serve traffic.
              </li>
              <li>
                <strong>Controlled node drain:</strong> Planned voluntary disruption respecting{' '}
                <code>PodDisruptionBudget</code> — distinct from unplanned node auto-repair.
              </li>
              <li>
                <strong>Node Auto-Provisioning (NAP):</strong> Provisions worker VMs only when pending pods
                exceed allocatable cluster capacity.
              </li>
              <li>
                <strong>Data &amp; storage scope:</strong> AKS self-healing recovers stateless compute; database
                HA/RPO/RTO and shared file backups are governed separately.
              </li>
            </ul>
          </section>
        </div>
      </main>
    </div>
  );
}
