import type { HealthInfo, ProbeSample } from '../types/api';

interface Props {
  health: HealthInfo | null;
  lastError: string | null;
  samples: ProbeSample[];
}

export function InstanceRibbon({ health, lastError, samples }: Props) {
  const inst = health?.instance;
  const recentPods = Array.from(
    new Set(samples.filter((s) => s.ok && s.podName).map((s) => s.podName))
  );
  const recentNodes = Array.from(
    new Set(samples.filter((s) => s.ok && s.nodeName).map((s) => s.nodeName))
  );

  return (
    <header className="ribbon" aria-label="Live responding instance telemetry">
      <div className="ribbon-top">
        <div>
          <h1 className="brand-title">Rail Requirements Manager</h1>
          <div className="brand-subtitle">
            Application-tier resilience &amp; persistence simulator on AKS Automatic — metrics labeled by source
          </div>
        </div>
        <div style={{ display: 'flex', gap: '8px', alignItems: 'center', flexWrap: 'wrap' }}>
          {lastError ? (
            <span className="badge badge-err" role="status">
              Probe Error: {lastError}
            </span>
          ) : health?.status === 'UP' ? (
            <span className="badge badge-ok" role="status">
              API &amp; Storage Healthy (Observed)
            </span>
          ) : (
            <span className="badge badge-warn" role="status">
              Status: {health?.status ?? 'Connecting...'}
            </span>
          )}
          <span className="badge badge-info">
            Observed Pods (last {samples.length} checks): {recentPods.length || (inst ? 1 : 0)}
          </span>
          <span className="badge badge-info">
            Observed Nodes: {recentNodes.length || (inst ? 1 : 0)}
          </span>
          <a
            href="/cockpit/"
            target="_blank"
            rel="noopener noreferrer"
            className="btn btn-secondary"
            style={{ textDecoration: 'none', padding: '3px 10px', fontSize: '0.76rem' }}
          >
            SRE Operator Cockpit &rarr;
          </a>
        </div>
      </div>

      <div className="ribbon-grid">
        <div className="metric-chip">
          <div className="metric-label">Responding Pod (Observed)</div>
          <div className="metric-value">{inst?.podName ?? '—'}</div>
        </div>
        <div className="metric-chip">
          <div className="metric-label">Worker Node (Observed)</div>
          <div className="metric-value">{inst?.nodeName ?? '—'}</div>
        </div>
        <div className="metric-chip">
          <div className="metric-label">JVM Instance &amp; Uptime</div>
          <div className="metric-value">
            {inst ? `${inst.instanceId} (${inst.uptimeSeconds}s)` : '—'}
          </div>
        </div>
        <div className="metric-chip">
          <div className="metric-label">Process Start (UTC)</div>
          <div className="metric-value">
            {inst?.startTime ? inst.startTime.replace('T', ' ').slice(0, 19) : '—'}
          </div>
        </div>
        <div className="metric-chip">
          <div className="metric-label">Database ({health?.database.mode ?? '—'})</div>
          <div className="metric-value">
            {health
              ? `${health.database.status} (${health.database.latencyMs ?? 0} ms)${
                  health.database.serverEndpoint ? ` • ${health.database.serverEndpoint}` : ''
                }`
              : '—'}
          </div>
        </div>
        <div className="metric-chip">
          <div className="metric-label">Shared Volume (RWX)</div>
          <div className="metric-value">
            {health
              ? `${health.fileStorage.status} (${health.fileStorage.latencyMs ?? 0} ms)`
              : '—'}
          </div>
        </div>
      </div>
    </header>
  );
}
