import { useRef } from 'react';
import type { ProbeSample } from '../types/api';

interface Props {
  samples: ProbeSample[];
  paused: boolean;
  onTogglePause: () => void;
  onClear: () => void;
}

const POD_PALETTE = [
  { hex: '#22c55e', name: 'Green' },
  { hex: '#38bdf8', name: 'Blue' },
  { hex: '#a855f7', name: 'Purple' },
  { hex: '#f59e0b', name: 'Amber' },
  { hex: '#14b8a6', name: 'Teal' },
  { hex: '#ec4899', name: 'Pink' },
];

export function ProbeTimeline({ samples, paused, onTogglePause, onClear }: Props) {
  const stickyPodsRef = useRef<string[]>([]);

  const getPodColorEntry = (podName: string) => {
    if (podName && !stickyPodsRef.current.includes(podName)) {
      stickyPodsRef.current.push(podName);
    }
    const idx = stickyPodsRef.current.indexOf(podName);
    return POD_PALETTE[(idx >= 0 ? idx : 0) % POD_PALETTE.length];
  };

  const total = samples.length;
  const okCount = samples.filter((s) => s.ok).length;
  const failCount = total - okCount;
  const recentSamples = samples.slice(-80);
  for (const s of recentSamples) {
    if (s.podName) getPodColorEntry(s.podName);
  }
  const visiblePodSet = new Set(recentSamples.filter((s) => s.podName).map((s) => s.podName));
  const orderedVisiblePods = stickyPodsRef.current.filter((p) => visiblePodSet.has(p));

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
          <button
            type="button"
            className="btn btn-secondary"
            onClick={() => {
              stickyPodsRef.current = [];
              onClear();
            }}
            disabled={total === 0}
          >
            Clear
          </button>
        </div>
      </div>

      <div className="probe-bars" role="img" aria-label="Recent HTTP probe responses">
        {recentSamples.map((s, idx) => {
          const heightPct = s.ok ? Math.min(100, Math.max(28, Math.round(s.latencyMs / 3))) : 100;
          const entry = getPodColorEntry(s.podName);
          const bg = s.ok ? entry.hex : '#ef4444';
          return (
            <div
              key={`${s.timestamp}-${idx}`}
              className="probe-bar"
              style={{ height: `${heightPct}%`, backgroundColor: bg }}
              title={`${s.timestamp} | HTTP ${s.statusCode} | ${s.latencyMs}ms | pod=${s.podName || 'n/a'} (${entry.name}) | jvm=${s.instanceId || 'n/a'}${s.error ? ` | err=${s.error}` : ''}`}
            />
          );
        })}
      </div>

      <div style={{ display: 'flex', gap: '14px', flexWrap: 'wrap', marginTop: '8px' }}>
        {orderedVisiblePods.map((pod) => {
          const entry = getPodColorEntry(pod);
          return (
            <span key={pod} className="muted mono" style={{ display: 'inline-flex', alignItems: 'center', gap: '6px' }}>
              <span
                style={{
                  width: '10px',
                  height: '10px',
                  borderRadius: '2px',
                  backgroundColor: entry.hex,
                  display: 'inline-block',
                }}
              />
              {entry.name} = {pod}
            </span>
          );
        })}
        <span className="muted mono" style={{ display: 'inline-flex', alignItems: 'center', gap: '6px' }}>
          <span
            style={{
              width: '10px',
              height: '10px',
              borderRadius: '2px',
              backgroundColor: '#ef4444',
              display: 'inline-block',
            }}
          />
          Red = Failed / Degraded
        </span>
      </div>
    </section>
  );
}
