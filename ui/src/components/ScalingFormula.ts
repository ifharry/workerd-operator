import type { WorkerScalingConfig } from '@/api/types';

export interface ScalingPreviewResult {
  maxReq: number;
  thresholdPct: number;
  target: number;
  capacity: number;
  utilizationPct: number;
  scaleUpInFlightAt: number;
  desiredIsolates: number;
  ceilingConcurrent: number;
  willScaleUp: boolean;
}

/**
 * Pure concurrency scaling calculation mirroring docs/PROTOCOL.md §12.2.
 */
export function computeScalingPreview(
  config: WorkerScalingConfig,
  activeIsolates: number,
  inFlightRequests: number
): ScalingPreviewResult {
  const minIso = Math.max(0, Math.floor(config.min_isolates || 0));
  const maxIso = Math.max(Math.max(1, minIso), Math.floor(config.max_isolates || 1));
  const maxReq = Math.max(1, Math.floor(config.max_requests_per_isolate || 100));
  const thresholdPct = Math.min(100, Math.max(10, Math.floor(config.scale_up_threshold_pct || 75)));
  const target =
    config.target_concurrency > 0
      ? Math.floor(config.target_concurrency)
      : Math.max(1, Math.floor((maxReq * thresholdPct) / 100));

  const effectiveActive = Math.max(1, Math.floor(activeIsolates || 1));
  const capacity = effectiveActive * maxReq;
  const inFlight = Math.max(0, Math.floor(inFlightRequests || 0));
  const utilizationPct = Number(((inFlight * 100) / capacity).toFixed(1));
  const scaleUpInFlightAt = Math.ceil((capacity * thresholdPct) / 100);
  const willScaleUp = (activeIsolates === 0 && inFlight > 0) || utilizationPct >= thresholdPct;

  const rawDesired = inFlight === 0 ? minIso : Math.ceil(inFlight / target);
  let desiredIsolates = Math.min(maxIso, Math.max(minIso, rawDesired));
  if (willScaleUp && desiredIsolates <= activeIsolates && activeIsolates < maxIso) {
    desiredIsolates = Math.min(maxIso, activeIsolates + 1);
  }

  return {
    maxReq,
    thresholdPct,
    target,
    capacity,
    utilizationPct,
    scaleUpInFlightAt,
    desiredIsolates,
    ceilingConcurrent: maxIso * maxReq,
    willScaleUp,
  };
}
