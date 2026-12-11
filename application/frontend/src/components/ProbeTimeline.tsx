import type { ProbeSample } from '../types/api';

interface Props {
  samples: ProbeSample[];
  paused: boolean;
  onTogglePause: () => void;
  onClear: () => void;
}

const POD_COLORS = ['#22c55e', '#38bdf8', '#a855f7', '#f59e0b', '#14b8a6'];

function colorForPod(podName: string, knownPods: string[]): string {
  const idx = knownPods.indexOf(podName);
  return POD_COLORS[(idx >= 0 ? idx : 0) % POD_COLORS.length];
}

export function ProbeTimeline({ samples, paused, onTogglePause, onClear }: Props) {
  const total = samples.length;
  const okCount = samples.filter((s) => s.ok).length;
  const failCount = total - okCount;
  const knownPods = Array.from(new Set(samples.filter((s) => s.podName).map((s) => s.podName)));

  const exportJson = () => {
    const blob = new Blob([JSON.stringify(samples, null, 2)], { type: 'application/json' });
    const url = URL.createObjectURL(blob);
    const a = document.createElement('a');
    a.href = url;
    a.download = `rail-browser-probe-${new Date().toISOString().replace(/[:.]/g, '-')}.json`;
    a.click();
    URL.revokeObjectURL(url);
  };

  const exportCsv = () => {
    const header = 'timestamp,ok,statusCode,latencyMs,podName,nodeName,instanceId,error\n';
    const rows = samples
      .map((s) =>
        [
          s.timestamp,
          s.ok,
          s.statusCode,
          s.latencyMs,
          s.podName,
          s.nodeName,
          s.instanceId,
          (s.error || '').replace(/,/g, ';'),
        ].join(',')
      )
      .join('\n');
    const blob = new Blob([header + rows], { type: 'text/csv' });
    const url = URL.createObjectURL(blob);
    const a = document.createElement('a');
    a.href = url;
    a.download = `rail-browser-probe-${new Date().toISOString().replace(/[:.]/g, '-')}.csv`;
    a.click();
    URL.revokeObjectURL(url);
  };

  return (
    <section className="card" aria-label="Browser HTTP availability sampling">
      <div className="card-header">
        <div>
          <h2 className="card-title">Client HTTP Availability Sampler (1.5s Interval)</h2>
          <div className="muted">
            Observed browser-to-API checks ({okCount}/{total} HTTP 200, {failCount} failed). Colors
            indicate distinct responding pods; sampling may miss sub-interval outages.
          </div>
        </div>
        <div style={{ display: 'flex', gap: '6px', flexWrap: 'wrap' }}>
          <button type="button" className="btn btn-secondary" onClick={onTogglePause}>
            {paused ? 'Resume Probe' : 'Pause Probe'}
          </button>
          <button type="button" className="btn btn-secondary" onClick={exportJson} disabled={total === 0}>
            Export JSON
          </button>
          <button type="button" className="btn btn-secondary" onClick={exportCsv} disabled={total === 0}>
            Export CSV
          </button>
          <button type="button" className="btn btn-secondary" onClick={onClear} disabled={total === 0}>
            Clear
          </button>
        </div>
      </div>

      <div className="probe-bars" role="img" aria-label="Recent HTTP probe responses">
        {samples.slice(-80).map((s, idx) => {
          const heightPct = s.ok ? Math.min(100, Math.max(28, Math.round(s.latencyMs / 3))) : 100;
          const bg = s.ok ? colorForPod(s.podName, knownPods) : '#ef4444';
          return (
            <div
              key={`${s.timestamp}-${idx}`}
              className="probe-bar"
              style={{ height: `${heightPct}%`, backgroundColor: bg }}
              title={`${s.timestamp} | HTTP ${s.statusCode} | ${s.latencyMs}ms | pod=${s.podName || 'n/a'} | jvm=${s.instanceId || 'n/a'}${s.error ? ` | err=${s.error}` : ''}`}
            />
          );
        })}
      </div>

      {knownPods.length > 0 && (
        <div style={{ display: 'flex', gap: '12px', flexWrap: 'wrap', marginTop: '8px' }}>
          {knownPods.map((pod) => (
            <span key={pod} className="muted mono" style={{ display: 'inline-flex', alignItems: 'center', gap: '6px' }}>
              <span
                style={{
                  width: '10px',
                  height: '10px',
                  borderRadius: '50%',
                  backgroundColor: colorForPod(pod, knownPods),
                  display: 'inline-block',
                }}
              />
              {pod}
            </span>
          ))}
        </div>
      )}
    </section>
  );
}
