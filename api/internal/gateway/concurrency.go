package gateway

import (
	"context"
	"errors"
	"fmt"
	"math"
	"sort"
	"sync"
	"time"

	"github.com/ifharry/workerd-operator/api/internal/model"
	"github.com/ifharry/workerd-operator/api/internal/rpcclient"
)

const (
	latencyRingSize = 1024
	scaleEventLimit = 50
	metricBucketMax = 60
)

// ErrIsolateSaturated is returned when all isolate slots up to maxIsolates are saturated
// and the request context expires while waiting in the concurrency queue.
var ErrIsolateSaturated = errors.New("worker isolate pool saturated")

// MetricPoint is a 1-minute aggregated telemetry bucket for WorkerService/GetWorkerMetrics.
type MetricPoint struct {
	Timestamp        time.Time `json:"timestamp"`
	Requests         int64     `json:"requests"`
	Errors           int64     `json:"errors"`
	P50Ms            float64   `json:"p50_ms"`
	P95Ms            float64   `json:"p95_ms"`
	P99Ms            float64   `json:"p99_ms"`
	ActiveIsolates   int       `json:"active_isolates"`
	InFlightRequests int64     `json:"in_flight_requests"`
}

// WorkerMetricsSnapshot is a point-in-time concurrency, latency, and scaling view for one Worker.
type WorkerMetricsSnapshot struct {
	WorkerName            string             `json:"worker_name"`
	Requests              int64              `json:"requests"`
	Errors                int64              `json:"errors"`
	ErrorRatePct          float64            `json:"error_rate_pct"`
	P50Ms                 float64            `json:"p50_ms"`
	P95Ms                 float64            `json:"p95_ms"`
	P99Ms                 float64            `json:"p99_ms"`
	ActiveIsolates        int                `json:"active_isolates"`
	DesiredIsolates       int                `json:"desired_isolates"`
	InFlightRequests      int64              `json:"in_flight_requests"`
	MaxRequestsPerIsolate int                `json:"max_requests_per_isolate"`
	UtilizationPct        float64            `json:"utilization_pct"`
	LastScaleTime         time.Time          `json:"last_scale_time"`
	ScaleEvents           []model.ScaleEvent `json:"scale_events"`
	Series                []MetricPoint      `json:"series"`
}

// SlotLease represents an acquired execution slot on a specific worker isolate.
// Callers must call Release(statusCode) once the proxied request finishes.
type SlotLease struct {
	limiter        *IsolateLimiter
	workerName     string
	SlotIndex      int
	ActiveIsolates int
	startedAt      time.Time
	released       bool
}

// Release frees the isolate slot and records request latency & error telemetry.
func (l *SlotLease) Release(statusCode int) {
	if l == nil || l.released || l.limiter == nil {
		return
	}
	l.released = true
	l.limiter.release(l, statusCode)
}

type metricBucket struct {
	minute    time.Time
	requests  int64
	errors    int64
	latencies []float64
	activeIso int
	maxFlight int64
}

type workerPool struct {
	policy          model.IsolateScalingConfig
	activeIsolates  int
	desiredIsolates int
	slots           []int // per-isolate in-flight request counts
	inFlight        int64
	pending         int64
	totalRequests   int64
	errorCount      int64

	latRing  [latencyRingSize]float64
	latIdx   int
	latCount int

	buckets       []*metricBucket
	scaleEvents   []model.ScaleEvent
	lastScaleTime time.Time

	notify chan struct{}
}

// IsolateLimiter enforces per-worker maxRequestsPerIsolate concurrency caps with
// least-loaded isolate slot routing, backpressure queueing, automatic scale-up/down,
// p50/p95/p99 latency ring buffers, and Erlang RPC scaling.record_request notifications.
type IsolateLimiter struct {
	rpc   *rpcclient.Client
	nowFn func() time.Time

	mu      sync.RWMutex
	workers map[string]*workerPool
}

// NewIsolateLimiter creates a new live per-worker isolate concurrency manager.
func NewIsolateLimiter(rpc *rpcclient.Client) *IsolateLimiter {
	return &IsolateLimiter{
		rpc:     rpc,
		nowFn:   func() time.Time { return time.Now().UTC() },
		workers: make(map[string]*workerPool),
	}
}

// SetClock overrides the clock used for timestamps and cooldown calculations (used in tests).
func (l *IsolateLimiter) SetClock(fn func() time.Time) {
	l.mu.Lock()
	defer l.mu.Unlock()
	if fn != nil {
		l.nowFn = fn
	}
}

func (l *IsolateLimiter) now() time.Time {
	if l.nowFn != nil {
		return l.nowFn()
	}
	return time.Now().UTC()
}

func (l *IsolateLimiter) getOrCreateLocked(workerName string, policy model.IsolateScalingConfig) *workerPool {
	norm := normalizePolicy(policy)
	p, ok := l.workers[workerName]
	if !ok {
		initIso := norm.MinIsolates
		if initIso < 0 {
			initIso = 0
		}
		p = &workerPool{
			policy:          norm,
			activeIsolates:  initIso,
			desiredIsolates: initIso,
			slots:           make([]int, initIso),
			notify:          make(chan struct{}),
		}
		l.workers[workerName] = p
		return p
	}
	p.policy = norm
	return p
}

// SetPolicy updates a worker's isolate scaling policy and clamps active isolates cleanly.
func (l *IsolateLimiter) SetPolicy(workerName string, policy model.IsolateScalingConfig) WorkerMetricsSnapshot {
	l.mu.Lock()
	p := l.getOrCreateLocked(workerName, policy)
	now := l.now()
	prev := p.activeIsolates
	if p.activeIsolates < p.policy.MinIsolates {
		p.activeIsolates = p.policy.MinIsolates
		p.desiredIsolates = p.policy.MinIsolates
		p.resizeSlotsLocked(p.activeIsolates)
		p.recordScaleEventLocked(now, prev, p.activeIsolates, "policy minIsolates updated", p.inFlight)
		p.broadcastLocked()
	} else if p.activeIsolates > p.policy.MaxIsolates && p.inFlight == 0 {
		p.activeIsolates = p.policy.MaxIsolates
		p.desiredIsolates = p.policy.MaxIsolates
		p.resizeSlotsLocked(p.activeIsolates)
		p.recordScaleEventLocked(now, prev, p.activeIsolates, "policy maxIsolates updated", p.inFlight)
	}
	snap := l.snapshotLocked(workerName, p)
	l.mu.Unlock()
	return snap
}

// Acquire assigns the least-loaded isolate slot for workerName, automatically scaling up
// isolates within [minIsolates, maxIsolates] as demand exceeds effective capacity, and
// applying queueing/backpressure when all maxIsolates slots are saturated.
func (l *IsolateLimiter) Acquire(ctx context.Context, workerName string, policy model.IsolateScalingConfig) (*SlotLease, error) {
	started := l.now()
	waited := false

	l.mu.Lock()
	p := l.getOrCreateLocked(workerName, policy)

	for {
		now := l.now()
		demand := p.inFlight + p.pending
		if !waited {
			demand++
		}
		l.evaluateScaleUpLocked(workerName, p, demand, now)

		// Find least-loaded isolate slot strictly under maxRequestsPerIsolate.
		slotIdx := p.leastLoadedFreeSlotLocked()
		if slotIdx >= 0 {
			if waited && p.pending > 0 {
				p.pending--
			}
			p.slots[slotIdx]++
			p.inFlight++
			active := p.activeIsolates
			desired := p.desiredIsolates
			inFlight := p.inFlight
			maxReq := p.policy.MaxRequestsPerIsolate
			l.mu.Unlock()

			l.notifyRPCRecordAsync(workerName, map[string]any{
				"event":                    "acquire",
				"in_flight":                inFlight,
				"active_isolates":          active,
				"desired_isolates":         desired,
				"max_requests_per_isolate": maxReq,
				"slot":                     slotIdx,
			})
			return &SlotLease{
				limiter:        l,
				workerName:     workerName,
				SlotIndex:      slotIdx,
				ActiveIsolates: active,
				startedAt:      started,
			}, nil
		}

		// All isolates up to maxIsolates are saturated: queue and wait for a slot release.
		if !waited {
			p.pending++
			waited = true
		}
		waitCh := p.notify
		l.mu.Unlock()

		select {
		case <-waitCh:
			l.mu.Lock()
			p = l.getOrCreateLocked(workerName, policy)
		case <-ctx.Done():
			l.mu.Lock()
			if pool, ok := l.workers[workerName]; ok && pool.pending > 0 {
				pool.pending--
			}
			l.mu.Unlock()
			return nil, fmt.Errorf("%w: %v", ErrIsolateSaturated, ctx.Err())
		}
	}
}

func (l *IsolateLimiter) release(lease *SlotLease, statusCode int) {
	now := l.now()
	latencyMs := float64(now.Sub(lease.startedAt).Microseconds()) / 1000.0
	if latencyMs < 0 {
		latencyMs = 0
	}
	isErr := statusCode == 0 || statusCode >= 500

	l.mu.Lock()
	p, ok := l.workers[lease.workerName]
	if !ok {
		l.mu.Unlock()
		return
	}
	if lease.SlotIndex >= 0 && lease.SlotIndex < len(p.slots) && p.slots[lease.SlotIndex] > 0 {
		p.slots[lease.SlotIndex]--
	}
	if p.inFlight > 0 {
		p.inFlight--
	}
	p.totalRequests++
	if isErr {
		p.errorCount++
	}
	p.recordLatencyLocked(now, latencyMs, isErr)
	l.evaluateScaleDownLocked(p, now)
	p.broadcastLocked()

	inFlight := p.inFlight
	active := p.activeIsolates
	desired := p.desiredIsolates
	totalReqs := p.totalRequests
	errCount := p.errorCount
	l.mu.Unlock()

	l.notifyRPCRecordAsync(lease.workerName, map[string]any{
		"event":            "release",
		"in_flight":        inFlight,
		"active_isolates":  active,
		"desired_isolates": desired,
		"total_requests":   totalReqs,
		"error_count":      errCount,
		"latency_ms":       latencyMs,
		"error":            isErr,
	})
}

// EvaluateScaleDown runs a cooldown-checked scale-down pass for workerName.
func (l *IsolateLimiter) EvaluateScaleDown(workerName string) {
	l.mu.Lock()
	defer l.mu.Unlock()
	if p, ok := l.workers[workerName]; ok {
		l.evaluateScaleDownLocked(p, l.now())
	}
}

// Metrics returns the live WorkerMetricsSnapshot for workerName.
func (l *IsolateLimiter) Metrics(workerName string, fallbackPolicy model.IsolateScalingConfig) WorkerMetricsSnapshot {
	l.mu.RLock()
	p, ok := l.workers[workerName]
	if !ok {
		l.mu.RUnlock()
		norm := normalizePolicy(fallbackPolicy)
		return WorkerMetricsSnapshot{
			WorkerName:            workerName,
			ActiveIsolates:        norm.MinIsolates,
			DesiredIsolates:       norm.MinIsolates,
			MaxRequestsPerIsolate: norm.MaxRequestsPerIsolate,
			ScaleEvents:           []model.ScaleEvent{},
			Series:                []MetricPoint{},
		}
	}
	snap := l.snapshotLocked(workerName, p)
	l.mu.RUnlock()
	return snap
}

func (l *IsolateLimiter) evaluateScaleUpLocked(workerName string, p *workerPool, demand int64, now time.Time) {
	maxReq := p.policy.MaxRequestsPerIsolate
	if maxReq <= 0 {
		maxReq = 100
	}
	effPerIso := effectivePerIsolate(p.policy)

	// Wake-up from scale-to-zero
	if p.activeIsolates == 0 && demand > 0 {
		next := maxInt(1, p.policy.MinIsolates)
		if next > p.policy.MaxIsolates {
			next = p.policy.MaxIsolates
		}
		p.activeIsolates = next
		p.desiredIsolates = next
		p.resizeSlotsLocked(next)
		p.recordScaleEventLocked(now, 0, next, "scale-from-zero wake-up on incoming request", demand)
		p.broadcastLocked()
		return
	}

	needed := int(math.Ceil(float64(demand) / float64(effPerIso)))
	if needed < maxInt(1, p.policy.MinIsolates) {
		needed = maxInt(1, p.policy.MinIsolates)
	}
	if needed > p.policy.MaxIsolates {
		needed = p.policy.MaxIsolates
	}

	if needed > p.activeIsolates {
		prev := p.activeIsolates
		capBefore := maxInt(1, prev) * maxReq
		util := float64(demand) * 100.0 / float64(capBefore)
		p.activeIsolates = needed
		p.desiredIsolates = needed
		p.resizeSlotsLocked(needed)
		reason := fmt.Sprintf("concurrency %d exceeded capacity (%d isolates x %d req/isolate, util %.1f%%)",
			demand, prev, maxReq, util)
		p.recordScaleEventLocked(now, prev, needed, reason, demand)
		p.broadcastLocked()
	}
}

func (l *IsolateLimiter) evaluateScaleDownLocked(p *workerPool, now time.Time) {
	if p.pending > 0 || p.activeIsolates <= p.policy.MinIsolates {
		return
	}
	cooldown := time.Duration(p.policy.ScaleDownCooldownSeconds) * time.Second
	if !p.lastScaleTime.IsZero() && now.Sub(p.lastScaleTime) < cooldown {
		return
	}

	effPerIso := effectivePerIsolate(p.policy)
	desired := p.policy.MinIsolates
	if p.inFlight > 0 {
		calc := int(math.Ceil(float64(p.inFlight) / float64(effPerIso)))
		if calc > desired {
			desired = calc
		}
	}
	if desired > p.policy.MaxIsolates {
		desired = p.policy.MaxIsolates
	}
	p.desiredIsolates = desired
	if desired >= p.activeIsolates {
		return
	}

	// Only drop trailing idle slots so active leases keep valid slot indices.
	newActive := p.activeIsolates
	for newActive > desired && newActive > 0 && p.slots[newActive-1] == 0 {
		newActive--
	}
	if newActive < p.activeIsolates {
		prev := p.activeIsolates
		p.activeIsolates = newActive
		p.resizeSlotsLocked(newActive)
		p.recordScaleEventLocked(now, prev, newActive,
			fmt.Sprintf("scale-down after %ds cooldown (inFlight=%d)", p.policy.ScaleDownCooldownSeconds, p.inFlight),
			p.inFlight)
	}
}

func (p *workerPool) leastLoadedFreeSlotLocked() int {
	maxReq := p.policy.MaxRequestsPerIsolate
	if maxReq <= 0 {
		maxReq = 100
	}
	bestIdx := -1
	bestLoad := math.MaxInt
	for i := 0; i < p.activeIsolates && i < len(p.slots); i++ {
		if p.slots[i] < maxReq && p.slots[i] < bestLoad {
			bestLoad = p.slots[i]
			bestIdx = i
		}
	}
	return bestIdx
}

func (p *workerPool) resizeSlotsLocked(n int) {
	if n < 0 {
		n = 0
	}
	if len(p.slots) < n {
		extra := make([]int, n-len(p.slots))
		p.slots = append(p.slots, extra...)
	} else if len(p.slots) > n {
		p.slots = p.slots[:n]
	}
}

func (p *workerPool) broadcastLocked() {
	close(p.notify)
	p.notify = make(chan struct{})
}

func (p *workerPool) recordScaleEventLocked(now time.Time, from, to int, reason string, inFlight int64) {
	maxReq := maxInt(1, p.policy.MaxRequestsPerIsolate)
	denom := maxInt(1, from) * maxReq
	util := float64(inFlight) * 100.0 / float64(denom)
	ev := model.ScaleEvent{
		Timestamp:        now,
		FromIsolates:     from,
		ToIsolates:       to,
		Reason:           reason,
		InFlightRequests: inFlight,
		UtilizationPct:   round1(util),
	}
	p.scaleEvents = append(p.scaleEvents, ev)
	if len(p.scaleEvents) > scaleEventLimit {
		p.scaleEvents = p.scaleEvents[len(p.scaleEvents)-scaleEventLimit:]
	}
	p.lastScaleTime = now
}

func (p *workerPool) recordLatencyLocked(now time.Time, latencyMs float64, isErr bool) {
	p.latRing[p.latIdx] = latencyMs
	p.latIdx = (p.latIdx + 1) % latencyRingSize
	if p.latCount < latencyRingSize {
		p.latCount++
	}

	minute := now.Truncate(time.Minute)
	var b *metricBucket
	if len(p.buckets) > 0 && p.buckets[len(p.buckets)-1].minute.Equal(minute) {
		b = p.buckets[len(p.buckets)-1]
	} else {
		b = &metricBucket{minute: minute}
		p.buckets = append(p.buckets, b)
		if len(p.buckets) > metricBucketMax {
			p.buckets = p.buckets[len(p.buckets)-metricBucketMax:]
		}
	}
	b.requests++
	if isErr {
		b.errors++
	}
	if len(b.latencies) < 256 {
		b.latencies = append(b.latencies, latencyMs)
	}
	b.activeIso = p.activeIsolates
	if p.inFlight+1 > b.maxFlight {
		b.maxFlight = p.inFlight + 1
	}
}

func (l *IsolateLimiter) snapshotLocked(workerName string, p *workerPool) WorkerMetricsSnapshot {
	samples := make([]float64, p.latCount)
	copy(samples, p.latRing[:p.latCount])
	p50, p95, p99 := computePercentiles(samples)

	var errRate float64
	if p.totalRequests > 0 {
		errRate = round2(float64(p.errorCount) * 100.0 / float64(p.totalRequests))
	}
	maxReq := maxInt(1, p.policy.MaxRequestsPerIsolate)
	capTotal := maxInt(1, p.activeIsolates) * maxReq
	util := round1(float64(p.inFlight) * 100.0 / float64(capTotal))

	events := make([]model.ScaleEvent, len(p.scaleEvents))
	copy(events, p.scaleEvents)

	series := make([]MetricPoint, 0, len(p.buckets))
	for _, b := range p.buckets {
		bp50, bp95, bp99 := computePercentiles(b.latencies)
		series = append(series, MetricPoint{
			Timestamp:        b.minute,
			Requests:         b.requests,
			Errors:           b.errors,
			P50Ms:            bp50,
			P95Ms:            bp95,
			P99Ms:            bp99,
			ActiveIsolates:   b.activeIso,
			InFlightRequests: b.maxFlight,
		})
	}

	return WorkerMetricsSnapshot{
		WorkerName:            workerName,
		Requests:              p.totalRequests,
		Errors:                p.errorCount,
		ErrorRatePct:          errRate,
		P50Ms:                 p50,
		P95Ms:                 p95,
		P99Ms:                 p99,
		ActiveIsolates:        p.activeIsolates,
		DesiredIsolates:       p.desiredIsolates,
		InFlightRequests:      p.inFlight,
		MaxRequestsPerIsolate: maxReq,
		UtilizationPct:        util,
		LastScaleTime:         p.lastScaleTime,
		ScaleEvents:           events,
		Series:                series,
	}
}

func (l *IsolateLimiter) notifyRPCRecordAsync(workerName string, payload map[string]any) {
	if l.rpc == nil || !l.rpc.Configured() {
		return
	}
	go func() {
		ctx, cancel := context.WithTimeout(context.Background(), 1500*time.Millisecond)
		defer cancel()
		_, _ = l.rpc.ScalingRecordRequest(ctx, workerName, payload)
	}()
}

func normalizePolicy(c model.IsolateScalingConfig) model.IsolateScalingConfig {
	if c.MaxIsolates == 0 && c.MaxRequestsPerIsolate == 0 && c.MinIsolates == 0 {
		return model.DefaultIsolateScalingConfig()
	}
	return c.Normalized(true)
}

func effectivePerIsolate(p model.IsolateScalingConfig) int {
	maxReq := maxInt(1, p.MaxRequestsPerIsolate)
	if p.TargetConcurrency > 0 {
		if p.TargetConcurrency > maxReq {
			return maxReq
		}
		return p.TargetConcurrency
	}
	thresh := p.ScaleUpThresholdPct
	if thresh <= 0 {
		thresh = 75
	}
	eff := int(math.Ceil(float64(maxReq) * float64(thresh) / 100.0))
	if eff < 1 {
		eff = 1
	}
	if eff > maxReq {
		eff = maxReq
	}
	return eff
}

func computePercentiles(samples []float64) (p50, p95, p99 float64) {
	n := len(samples)
	if n == 0 {
		return 0, 0, 0
	}
	cp := make([]float64, n)
	copy(cp, samples)
	sort.Float64s(cp)
	pct := func(q float64) float64 {
		idx := int(math.Ceil(q*float64(n))) - 1
		if idx < 0 {
			idx = 0
		}
		if idx >= n {
			idx = n - 1
		}
		return round2(cp[idx])
	}
	return pct(0.50), pct(0.95), pct(0.99)
}

func round1(v float64) float64 { return math.Round(v*10) / 10 }
func round2(v float64) float64 { return math.Round(v*100) / 100 }

func maxInt(a, b int) int {
	if a > b {
		return a
	}
	return b
}
