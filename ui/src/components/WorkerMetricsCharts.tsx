import type { MetricPoint } from '@/api/types';

function formatShortTime(ts: string): string {
  try {
    const d = new Date(ts);
    return d.toLocaleTimeString([], { hour: '2-digit', minute: '2-digit' });
  } catch {
    return '';
  }
}

export function WorkerMetricsCharts({ series }: { series: MetricPoint[] }) {
  if (series.length === 0) {
    return (
      <div className="rounded-lg border border-border bg-card p-6 text-center text-xs text-muted-foreground">
        No time-series data recorded in this window yet.
      </div>
    );
  }

  const maxReq = Math.max(10, ...series.map((p) => p.requests));
  const maxLat = Math.max(10, ...series.map((p) => p.p99_ms));
  const maxInFlight = Math.max(10, ...series.map((p) => p.in_flight_requests));
  const maxIso = Math.max(2, ...series.map((p) => p.active_isolates));

  const W = 520;
  const H = 132;
  const padX = 8;
  const padY = 10;
  const plotW = W - padX * 2;
  const plotH = H - padY * 2;

  const xAt = (i: number) =>
    series.length <= 1 ? padX : padX + (i / (series.length - 1)) * plotW;

  const polyline = (vals: number[], maxVal: number) =>
    vals
      .map((v, i) => {
        const y = padY + plotH - (Math.min(v, maxVal) / maxVal) * plotH;
        return `${xAt(i).toFixed(1)},${y.toFixed(1)}`;
      })
      .join(' ');

  const areaPath = (vals: number[], maxVal: number) => {
    const pts = vals.map((v, i) => {
      const y = padY + plotH - (Math.min(v, maxVal) / maxVal) * plotH;
      return `${xAt(i).toFixed(1)},${y.toFixed(1)}`;
    });
    return `M ${padX},${padY + plotH} L ${pts.join(' L ')} L ${(padX + plotW).toFixed(1)},${padY + plotH} Z`;
  };

  const startLabel = formatShortTime(series[0].timestamp);
  const midLabel = formatShortTime(series[Math.floor(series.length / 2)].timestamp);
  const endLabel = formatShortTime(series[series.length - 1].timestamp);

  return (
    <div className="grid grid-cols-1 gap-4 lg:grid-cols-3">
      {/* 1. Requests & Errors */}
      <div className="rounded-lg border border-border bg-card p-4">
        <div className="flex items-center justify-between">
          <h3 className="text-xs font-medium text-foreground">Requests &amp; errors</h3>
          <div className="flex items-center gap-3 text-[11px] text-muted-foreground">
            <span className="inline-flex items-center gap-1">
              <span className="h-2 w-2 rounded-xs bg-primary" /> Requests
            </span>
            <span className="inline-flex items-center gap-1">
              <span className="h-2 w-2 rounded-xs bg-destructive" /> Errors
            </span>
          </div>
        </div>
        <svg viewBox={`0 0 ${W} ${H}`} className="mt-3 h-32 w-full">
          {[0.25, 0.5, 0.75, 1].map((g) => (
            <line
              key={g}
              x1={padX}
              x2={W - padX}
              y1={padY + plotH * (1 - g)}
              y2={padY + plotH * (1 - g)}
              className="stroke-border"
              strokeWidth="1"
              strokeDasharray="2 3"
            />
          ))}
          {series.map((p, i) => {
            const bw = Math.max(4, plotW / series.length - 4);
            const x = padX + (i / series.length) * plotW + 2;
            const h = Math.max(2, (p.requests / maxReq) * plotH);
            const y = padY + plotH - h;
            const eh = p.errors > 0 ? Math.max(2, (p.errors / maxReq) * plotH * 4) : 0;
            return (
              <g key={i}>
                <rect x={x} y={y} width={bw} height={h} rx="1.5" className="fill-primary/85" />
                {eh > 0 && (
                  <rect
                    x={x}
                    y={padY + plotH - Math.min(plotH, eh)}
                    width={bw}
                    height={Math.min(plotH, eh)}
                    rx="1"
                    className="fill-destructive"
                  />
                )}
              </g>
            );
          })}
        </svg>
        <div className="mt-1 flex justify-between font-mono text-[10px] text-muted-foreground">
          <span>{startLabel}</span>
          <span>{midLabel}</span>
          <span>{endLabel}</span>
        </div>
      </div>

      {/* 2. Latency p50 / p95 / p99 */}
      <div className="rounded-lg border border-border bg-card p-4">
        <div className="flex items-center justify-between">
          <h3 className="text-xs font-medium text-foreground">Latency (ms)</h3>
          <div className="flex items-center gap-2.5 text-[11px] text-muted-foreground">
            <span className="inline-flex items-center gap-1">
              <span className="h-0.5 w-2.5 bg-sky-500" /> p50
            </span>
            <span className="inline-flex items-center gap-1">
              <span className="h-0.5 w-2.5 bg-foreground/75" /> p95
            </span>
            <span className="inline-flex items-center gap-1">
              <span className="h-0.5 w-2.5 bg-primary" /> p99
            </span>
          </div>
        </div>
        <svg viewBox={`0 0 ${W} ${H}`} className="mt-3 h-32 w-full">
          {[0.25, 0.5, 0.75, 1].map((g) => (
            <line
              key={g}
              x1={padX}
              x2={W - padX}
              y1={padY + plotH * (1 - g)}
              y2={padY + plotH * (1 - g)}
              className="stroke-border"
              strokeWidth="1"
              strokeDasharray="2 3"
            />
          ))}
          <polyline
            fill="none"
            className="stroke-sky-500"
            strokeWidth="1.5"
            points={polyline(series.map((s) => s.p50_ms), maxLat)}
          />
          <polyline
            fill="none"
            className="stroke-foreground/75"
            strokeWidth="1.5"
            strokeDasharray="4 2"
            points={polyline(series.map((s) => s.p95_ms), maxLat)}
          />
          <polyline
            fill="none"
            className="stroke-primary"
            strokeWidth="2"
            points={polyline(series.map((s) => s.p99_ms), maxLat)}
          />
        </svg>
        <div className="mt-1 flex justify-between font-mono text-[10px] text-muted-foreground">
          <span>{startLabel}</span>
          <span>max {maxLat.toFixed(0)} ms</span>
          <span>{endLabel}</span>
        </div>
      </div>

      {/* 3. Isolates & In-Flight Concurrency */}
      <div className="rounded-lg border border-border bg-card p-4">
        <div className="flex items-center justify-between">
          <h3 className="text-xs font-medium text-foreground">Isolates &amp; in-flight</h3>
          <div className="flex items-center gap-2.5 text-[11px] text-muted-foreground">
            <span className="inline-flex items-center gap-1">
              <span className="h-2 w-2 rounded-xs bg-muted-foreground/30" /> In-flight
            </span>
            <span className="inline-flex items-center gap-1">
              <span className="h-0.5 w-2.5 bg-primary" /> Isolates
            </span>
          </div>
        </div>
        <svg viewBox={`0 0 ${W} ${H}`} className="mt-3 h-32 w-full">
          {[0.25, 0.5, 0.75, 1].map((g) => (
            <line
              key={g}
              x1={padX}
              x2={W - padX}
              y1={padY + plotH * (1 - g)}
              y2={padY + plotH * (1 - g)}
              className="stroke-border"
              strokeWidth="1"
              strokeDasharray="2 3"
            />
          ))}
          <path
            d={areaPath(series.map((s) => s.in_flight_requests), maxInFlight)}
            className="fill-muted-foreground/15"
          />
          <polyline
            fill="none"
            className="stroke-muted-foreground/60"
            strokeWidth="1.25"
            points={polyline(series.map((s) => s.in_flight_requests), maxInFlight)}
          />
          <polyline
            fill="none"
            className="stroke-primary"
            strokeWidth="2"
            points={polyline(series.map((s) => s.active_isolates), maxIso)}
          />
        </svg>
        <div className="mt-1 flex justify-between font-mono text-[10px] text-muted-foreground">
          <span>{startLabel}</span>
          <span>peak {maxInFlight} in-flight</span>
          <span>{endLabel}</span>
        </div>
      </div>
    </div>
  );
}
