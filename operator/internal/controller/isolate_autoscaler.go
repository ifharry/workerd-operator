package controller

import (
	"context"
	"errors"
	"fmt"
	"math"
	"time"

	appsv1 "k8s.io/api/apps/v1"
	apierrors "k8s.io/apimachinery/pkg/api/errors"
	"k8s.io/apimachinery/pkg/types"
	"sigs.k8s.io/controller-runtime/pkg/client"
	"sigs.k8s.io/controller-runtime/pkg/log"

	"github.com/ifharry/workerd-operator/operator/api/v1alpha1"
	"github.com/ifharry/workerd-operator/operator/pkg/rpcclient"
)

const maxRecordedScaleEvents = 50

// IsolateAutoscaler is a leader-elected controller-runtime Runnable that syncs
// Worker.spec.scaling policies to Erlang RPC (scaling.set_policy), polls live
// concurrency metrics (scaling.status), patches Deployment.spec.replicas within
// [minIsolates, maxIsolates], and records ScaleEvents in Worker.status.
type IsolateAutoscaler struct {
	Client       client.Client
	Config       OperatorConfig
	RPCClient    rpcclient.Client
	PollInterval time.Duration
	Now          func() time.Time
}

// NeedLeaderElection implements manager.LeaderElectionRunnable so only the active
// Kubernetes Lease leader performs isolate autoscaling adjustments.
func (a *IsolateAutoscaler) NeedLeaderElection() bool {
	return true
}

func (a *IsolateAutoscaler) now() time.Time {
	if a.Now != nil {
		return a.Now().UTC()
	}
	return time.Now().UTC()
}

// Start runs the periodic per-Worker isolate autoscaling loop until ctx is canceled.
func (a *IsolateAutoscaler) Start(ctx context.Context) error {
	logger := log.FromContext(ctx).WithName("isolate-autoscaler")
	interval := a.PollInterval
	if interval <= 0 {
		interval = a.Config.WithDefaults().AutoscalerPollInterval
	}
	if interval <= 0 {
		interval = DefaultAutoscalerPollInterval
	}

	logger.Info("starting per-worker isolate concurrency autoscaler", "interval", interval.String())

	if err := a.ReconcileOnce(ctx); err != nil {
		logger.V(1).Info("initial isolate autoscaler pass skipped", "error", err)
	}

	ticker := time.NewTicker(interval)
	defer ticker.Stop()

	for {
		select {
		case <-ctx.Done():
			return nil
		case <-ticker.C:
			if err := a.ReconcileOnce(ctx); err != nil {
				logger.V(1).Info("isolate autoscaler pass failed", "error", err)
			}
		}
	}
}

// ReconcileOnce evaluates all Workers that define spec.scaling.
func (a *IsolateAutoscaler) ReconcileOnce(ctx context.Context) error {
	if a.RPCClient == nil {
		return nil
	}

	var listOpts []client.ListOption
	if a.Config.WorkersNamespace != "" {
		listOpts = append(listOpts, client.InNamespace(a.Config.WorkersNamespace))
	}

	var workers v1alpha1.WorkerList
	if err := a.Client.List(ctx, &workers, listOpts...); err != nil {
		return fmt.Errorf("list workers for autoscaling: %w", err)
	}

	var firstErr error
	for i := range workers.Items {
		w := &workers.Items[i]
		if w.Spec.Scaling == nil || !w.DeletionTimestamp.IsZero() {
			continue
		}
		if err := a.ReconcileWorker(ctx, w); err != nil && firstErr == nil {
			firstErr = err
		}
	}
	return firstErr
}

// ReconcileWorker syncs policy, polls Erlang RPC scaling.status, patches the Worker's
// Deployment replicas when desiredIsolates differs, and updates Worker.status.
func (a *IsolateAutoscaler) ReconcileWorker(ctx context.Context, w *v1alpha1.Worker) error {
	if a.RPCClient == nil || w == nil || w.Spec.Scaling == nil {
		return nil
	}

	policy := w.Spec.Scaling.Normalized()
	scriptName := w.EffectiveScriptName()

	// 1. Ensure Erlang RPC has the latest scaling policy for this Worker.
	policyCtx, cancel := context.WithTimeout(ctx, 3*time.Second)
	_, err := a.RPCClient.ScalingSetPolicy(policyCtx, rpcclient.ScalingPolicyParams{
		Worker:                   scriptName,
		Namespace:                w.Namespace,
		MinIsolates:              policy.MinIsolates,
		MaxIsolates:              policy.MaxIsolates,
		MaxRequestsPerIsolate:    policy.MaxRequestsPerIsolate,
		ScaleUpThresholdPct:      policy.ScaleUpThresholdPct,
		ScaleDownCooldownSeconds: policy.ScaleDownCooldownSeconds,
		TargetConcurrency:        policy.TargetConcurrency,
	})
	cancel()
	if err != nil {
		if isRPCMethodNotFound(err) {
			return nil
		}
		return fmt.Errorf("scaling.set_policy(%s): %w", scriptName, err)
	}

	// 2. Poll live concurrency & scaling status from Erlang RPC.
	statusCtx, statusCancel := context.WithTimeout(ctx, 3*time.Second)
	rpcStatus, err := a.RPCClient.ScalingGetStatus(statusCtx, scriptName)
	statusCancel()
	if err != nil {
		if isRPCMethodNotFound(err) {
			return nil
		}
		return fmt.Errorf("scaling.status(%s): %w", scriptName, err)
	}
	if rpcStatus == nil {
		return nil
	}

	// 3. Load current Deployment for this Worker.
	var dep appsv1.Deployment
	depKey := types.NamespacedName{Namespace: w.Namespace, Name: WorkloadName(w.Name)}
	if err := a.Client.Get(ctx, depKey, &dep); err != nil {
		if apierrors.IsNotFound(err) {
			return nil
		}
		return fmt.Errorf("get deployment %s: %w", depKey, err)
	}

	currentReplicas := int32(1)
	if dep.Spec.Replicas != nil {
		currentReplicas = *dep.Spec.Replicas
	}

	now := a.now()
	var lastScaleTime time.Time
	if w.Status.Scaling != nil && w.Status.Scaling.LastScaleTime != "" {
		if parsed, parseErr := time.Parse(time.RFC3339, w.Status.Scaling.LastScaleTime); parseErr == nil {
			lastScaleTime = parsed
		}
	} else if rpcStatus.LastScaleTime != "" {
		if parsed, parseErr := time.Parse(time.RFC3339, rpcStatus.LastScaleTime); parseErr == nil {
			lastScaleTime = parsed
		}
	}

	inFlight := rpcStatus.EffectiveInFlight()
	computedDesired, computedReason, computedUtil := ComputeDesiredIsolates(currentReplicas, inFlight, policy, lastScaleTime, now)

	desired := clampInt32(rpcStatus.DesiredIsolates, policy.MinIsolates, policy.MaxIsolates)
	reason := ""
	if rpcStatus.DesiredIsolates <= 0 {
		if inFlight > 0 {
			desired = computedDesired
			reason = computedReason
		} else if policy.MinIsolates == 0 {
			// Honor scale-to-zero respecting cooldown unless Erlang RPC already selected 0 explicitly.
			desired = computedDesired
			reason = computedReason
		} else {
			desired = policy.MinIsolates
		}
	}

	utilPct := rpcStatus.UtilizationPct
	if utilPct == 0 && computedUtil > 0 {
		utilPct = computedUtil
	}

	// 4. Patch Deployment.spec.replicas when desired isolates differs from current replicas.
	scaled := false
	var newEvent *v1alpha1.ScaleEvent
	if desired != currentReplicas {
		origDep := dep.DeepCopy()
		targetReplicas := desired
		dep.Spec.Replicas = &targetReplicas
		if err := a.Client.Patch(ctx, &dep, client.MergeFrom(origDep)); err != nil {
			return fmt.Errorf("patch deployment %s replicas %d->%d: %w", depKey, currentReplicas, desired, err)
		}
		scaled = true
		if reason == "" {
			if desired > currentReplicas {
				reason = fmt.Sprintf("scale up: inFlight=%d utilization=%.1f%% (desired=%d)", inFlight, utilPct, desired)
			} else {
				reason = fmt.Sprintf("scale down: inFlight=%d utilization=%.1f%% (desired=%d)", inFlight, utilPct, desired)
			}
		}
		newEvent = &v1alpha1.ScaleEvent{
			Timestamp:        now.Format(time.RFC3339),
			FromIsolates:     currentReplicas,
			ToIsolates:       desired,
			Reason:           reason,
			InFlightRequests: inFlight,
			UtilizationPct:   utilPct,
		}
	}

	// 5. Update Worker.status with live isolate metrics and scale events.
	activeIsolates := dep.Status.ReadyReplicas
	if activeIsolates == 0 && rpcStatus.ActiveIsolates > 0 {
		activeIsolates = rpcStatus.ActiveIsolates
	}

	events := make([]v1alpha1.ScaleEvent, 0, len(w.Status.ScaleEvents)+1)
	events = append(events, w.Status.ScaleEvents...)
	if newEvent != nil {
		events = append(events, *newEvent)
	}
	if len(events) > maxRecordedScaleEvents {
		events = events[len(events)-maxRecordedScaleEvents:]
	}

	lastScaleStr := ""
	if newEvent != nil {
		lastScaleStr = newEvent.Timestamp
	} else if w.Status.Scaling != nil && w.Status.Scaling.LastScaleTime != "" {
		lastScaleStr = w.Status.Scaling.LastScaleTime
	} else if rpcStatus.LastScaleTime != "" {
		lastScaleStr = rpcStatus.LastScaleTime
	}

	statusChanged := scaled ||
		w.Status.ActiveIsolates != activeIsolates ||
		w.Status.DesiredIsolates != desired ||
		w.Status.DesiredReplicas != desired ||
		w.Status.InFlightRequests != inFlight ||
		w.Status.Scaling == nil ||
		w.Status.Scaling.TotalRequests != rpcStatus.TotalRequests ||
		w.Status.Scaling.UtilizationPct != utilPct

	if !statusChanged {
		return nil
	}

	w.Status.ActiveIsolates = activeIsolates
	w.Status.DesiredIsolates = desired
	w.Status.DesiredReplicas = desired
	w.Status.InFlightRequests = inFlight
	w.Status.ScaleEvents = events
	w.Status.Scaling = &v1alpha1.WorkerScalingStatus{
		ActiveIsolates:   activeIsolates,
		DesiredIsolates:  desired,
		InFlightRequests: inFlight,
		TotalRequests:    rpcStatus.TotalRequests,
		ErrorCount:       rpcStatus.ErrorCount,
		P50Ms:            rpcStatus.P50Ms,
		P95Ms:            rpcStatus.P95Ms,
		P99Ms:            rpcStatus.P99Ms,
		UtilizationPct:   utilPct,
		LastScaleTime:    lastScaleStr,
		ScaleEvents:      events,
	}

	if err := a.Client.Status().Update(ctx, w); err != nil {
		return fmt.Errorf("update worker %s/%s scaling status: %w", w.Namespace, w.Name, err)
	}
	return nil
}

// ComputeDesiredIsolates implements the isolate concurrency autoscaling algorithm
// defined in docs/PROTOCOL.md §12.2.
func ComputeDesiredIsolates(
	activeIsolates int32,
	inFlight int64,
	rawPolicy v1alpha1.IsolateScalingSpec,
	lastScaleTime time.Time,
	now time.Time,
) (desired int32, reason string, utilizationPct float64) {
	p := rawPolicy.Normalized()
	maxReq := int64(p.MaxRequestsPerIsolate)
	threshold := float64(p.ScaleUpThresholdPct)

	target := int64(p.TargetConcurrency)
	if target <= 0 {
		target = int64(math.Floor(float64(maxReq) * threshold / 100.0))
		if target < 1 {
			target = 1
		}
	}

	effectiveActive := activeIsolates
	if effectiveActive < 1 {
		effectiveActive = 1
	}
	capacity := int64(effectiveActive) * maxReq
	utilizationPct = (float64(inFlight) * 100.0) / float64(capacity)

	// Scale up immediately on wake-from-zero or threshold breach.
	if (activeIsolates == 0 && inFlight > 0) || utilizationPct >= threshold {
		needed := int32(math.Ceil(float64(inFlight) / float64(target)))
		if needed < 1 {
			needed = 1
		}
		if utilizationPct >= threshold && needed <= activeIsolates {
			needed = activeIsolates + 1
		}
		minUp := p.MinIsolates
		if minUp < 1 {
			minUp = 1
		}
		desired = clampInt32(needed, minUp, p.MaxIsolates)
		if desired != activeIsolates {
			reason = fmt.Sprintf("utilization %.1f%% >= scaleUpThresholdPct %d%%", utilizationPct, p.ScaleUpThresholdPct)
		}
		return desired, reason, utilizationPct
	}

	// Enforce minimum floor immediately.
	if activeIsolates < p.MinIsolates {
		return p.MinIsolates, fmt.Sprintf("below minIsolates %d", p.MinIsolates), utilizationPct
	}
	// Enforce maximum ceiling immediately.
	if activeIsolates > p.MaxIsolates {
		return p.MaxIsolates, fmt.Sprintf("above maxIsolates %d", p.MaxIsolates), utilizationPct
	}

	// Evaluate cooldown-protected scale-down.
	candidate := int32(math.Ceil(float64(inFlight) / float64(target)))
	if inFlight == 0 {
		candidate = p.MinIsolates
	}
	candidate = clampInt32(candidate, p.MinIsolates, p.MaxIsolates)
	if candidate < activeIsolates {
		cooldown := time.Duration(p.ScaleDownCooldownSeconds) * time.Second
		if !lastScaleTime.IsZero() && now.Sub(lastScaleTime) < cooldown {
			return activeIsolates, "", utilizationPct
		}
		return candidate, fmt.Sprintf("scale down after cooldown (utilization %.1f%%, inFlight=%d)", utilizationPct, inFlight), utilizationPct
	}

	return activeIsolates, "", utilizationPct
}

func clampInt32(val, minVal, maxVal int32) int32 {
	if val < minVal {
		return minVal
	}
	if val > maxVal {
		return maxVal
	}
	return val
}

func isRPCMethodNotFound(err error) bool {
	if err == nil {
		return false
	}
	var rpcErr *rpcclient.RPCError
	return errors.As(err, &rpcErr) && rpcErr.Code == "method_not_found"
}
