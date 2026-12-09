package anycast

import (
	"context"
	"encoding/json"
	"fmt"
	"net"
	"net/http"
	"net/http/httputil"
	"net/url"
	"sort"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"github.com/ifharry/workerd-operator/api/internal/gateway"
	"github.com/ifharry/workerd-operator/api/internal/model"
)

const routingPolicyName = "geo-nearest-with-primary-ingress"

type popState struct {
	cfg        POPConfig
	apiURL     *url.URL
	workerdURL *url.URL
	cidrs      []*net.IPNet

	mu             sync.RWMutex
	healthy        bool
	workerdHealthy bool
	gatewayCapable bool
	rttMs          int64
	lastCheckedAt  time.Time
	lastError      string

	requests atomic.Int64
}

func (p *popState) isGatewayCapable() bool {
	p.mu.RLock()
	defer p.mu.RUnlock()
	return p.gatewayCapable
}

func (p *popState) snapshot() (healthy, workerdHealthy bool, rttMs int64, lastChecked time.Time, lastErr string) {
	p.mu.RLock()
	defer p.mu.RUnlock()
	return p.healthy, p.workerdHealthy, p.rttMs, p.lastCheckedAt, p.lastError
}

func (p *popState) isControlHealthy() bool {
	p.mu.RLock()
	defer p.mu.RUnlock()
	return p.healthy && p.apiURL != nil
}

func (p *popState) isDataPlaneHealthy() bool {
	p.mu.RLock()
	defer p.mu.RUnlock()
	if p.workerdURL != nil {
		if p.apiURL != nil {
			return p.healthy && p.workerdHealthy
		}
		return p.workerdHealthy
	}
	return p.healthy && p.apiURL != nil
}

func (p *popState) markUnhealthy(errMsg string) {
	p.mu.Lock()
	p.healthy = false
	p.workerdHealthy = false
	p.lastCheckedAt = time.Now().UTC()
	p.lastError = errMsg
	p.mu.Unlock()
}

func (p *popState) markWorkerdUnhealthy(errMsg string) {
	p.mu.Lock()
	p.workerdHealthy = false
	p.lastCheckedAt = time.Now().UTC()
	p.lastError = errMsg
	p.mu.Unlock()
}

// Router is a production-clean Go reverse proxy and Anycast VIP edge router.
// Control-plane, gRPC-Web (/grpc/*), & Web UI traffic always routes to the primary_ingress POP (East Coast)
// with automatic failover; Worker data-plane traffic (Custom Domains, Custom Routes,
// <worker>.<domain>, or /w/:worker/*) routes to the nearest healthy POP by override,
// X-Client-Region/Coast, IP CIDR, or lowest RTT.
type Router struct {
	cfg           Config
	pops          []*popState
	primaryPOP    *popState
	transport     *http.Transport
	healthClient  *http.Client
	failoverCount atomic.Int64

	routeMu         sync.RWMutex
	routeSyncMu     sync.Mutex
	customDomains   []model.CustomDomain
	customRoutes    []model.CustomRoute
	lastRouteSyncAt time.Time
}

// SetCustomRoutes configures the live Custom Domains and wildcard Custom Routes table
// used by the Anycast router to dispatch custom-domain and wildcard-route traffic to edge POPs.
func (rt *Router) SetCustomRoutes(domains []model.CustomDomain, routes []model.CustomRoute) {
	rt.routeMu.Lock()
	rt.customDomains = append([]model.CustomDomain(nil), domains...)
	rt.customRoutes = append([]model.CustomRoute(nil), routes...)
	rt.routeMu.Unlock()
}

// syncCustomRoutes fetches the latest Custom Domains and Custom Routes from the healthy
// control-plane POP's GET /api/v1/routes/table endpoint (best-effort).
func (rt *Router) syncCustomRoutes(ctx context.Context) {
	pop, _ := rt.selectControlPlanePOP(nil)
	if pop == nil || pop.apiURL == nil {
		return
	}
	syncCtx, cancel := context.WithTimeout(ctx, rt.cfg.HealthTimeout)
	defer cancel()
	req, err := http.NewRequestWithContext(syncCtx, http.MethodGet, strings.TrimRight(pop.apiURL.String(), "/")+"/api/v1/routes/table", nil)
	if err != nil {
		return
	}
	resp, err := rt.healthClient.Do(req)
	if err != nil {
		return
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		return
	}
	var payload struct {
		Domains []model.CustomDomain `json:"domains"`
		Routes  []model.CustomRoute  `json:"routes"`
	}
	if err := json.NewDecoder(resp.Body).Decode(&payload); err == nil {
		rt.routeMu.Lock()
		rt.customDomains = append([]model.CustomDomain(nil), payload.Domains...)
		rt.customRoutes = append([]model.CustomRoute(nil), payload.Routes...)
		rt.lastRouteSyncAt = time.Now()
		rt.routeMu.Unlock()
	}
}

func (rt *Router) invalidateRouteCache() {
	rt.routeMu.Lock()
	rt.lastRouteSyncAt = time.Time{}
	rt.routeMu.Unlock()
}

func (rt *Router) syncCustomRoutesDebounced(ctx context.Context) {
	rt.routeSyncMu.Lock()
	defer rt.routeSyncMu.Unlock()
	rt.routeMu.RLock()
	recent := !rt.lastRouteSyncAt.IsZero() && time.Since(rt.lastRouteSyncAt) < 250*time.Millisecond
	rt.routeMu.RUnlock()
	if recent {
		return
	}
	rt.syncCustomRoutes(ctx)
}

func isRouteMutationRequest(r *http.Request) bool {
	if r.Method == http.MethodGet || r.Method == http.MethodHead || r.Method == http.MethodOptions {
		return false
	}
	p := r.URL.Path
	return strings.HasPrefix(p, "/grpc/workerd.v1.TriggerService/") ||
		strings.Contains(p, "/domains") ||
		strings.Contains(p, "/routes")
}

// NewRouter constructs a Router from Config and initializes parsed POP targets.
func NewRouter(cfg Config) (*Router, error) {
	if len(cfg.VIPs) == 0 {
		cfg.VIPs = []string{"198.51.100.10", "203.0.113.10"}
	}
	if cfg.Domain == "" {
		cfg.Domain = "edge.workerd.local"
	} else {
		cfg.Domain = strings.TrimPrefix(strings.ToLower(strings.TrimSpace(cfg.Domain)), ".")
	}
	if cfg.HealthInterval <= 0 {
		cfg.HealthInterval = 2 * time.Second
	}
	if cfg.HealthTimeout <= 0 {
		cfg.HealthTimeout = 1500 * time.Millisecond
	}

	pops := make([]*popState, 0, len(cfg.POPs))
	var primary *popState

	for _, pc := range cfg.POPs {
		ps := &popState{
			cfg:            pc,
			healthy:        true,
			workerdHealthy: true,
		}
		if pc.APIURL != "" {
			u, err := url.Parse(pc.APIURL)
			if err != nil {
				return nil, fmt.Errorf("invalid api_url for %s: %w", pc.POPID, err)
			}
			ps.apiURL = u
		}
		if pc.WorkerdURL != "" {
			u, err := url.Parse(pc.WorkerdURL)
			if err != nil {
				return nil, fmt.Errorf("invalid workerd_url for %s: %w", pc.POPID, err)
			}
			ps.workerdURL = u
		}
		for _, cidrStr := range pc.CIDRs {
			_, ipNet, err := net.ParseCIDR(cidrStr)
			if err != nil {
				return nil, fmt.Errorf("invalid cidr %q for %s: %w", cidrStr, pc.POPID, err)
			}
			ps.cidrs = append(ps.cidrs, ipNet)
		}
		if pc.Role == "primary_ingress" && primary == nil {
			primary = ps
		}
		pops = append(pops, ps)
	}
	if primary == nil && len(pops) > 0 {
		primary = pops[0]
	}

	transport := &http.Transport{
		Proxy:                 http.ProxyFromEnvironment,
		DialContext:           (&net.Dialer{Timeout: 3 * time.Second, KeepAlive: 30 * time.Second}).DialContext,
		MaxIdleConns:          256,
		MaxIdleConnsPerHost:   32,
		IdleConnTimeout:       60 * time.Second,
		TLSHandshakeTimeout:   5 * time.Second,
		ResponseHeaderTimeout: 30 * time.Second,
	}

	healthClient := &http.Client{
		Timeout: cfg.HealthTimeout,
		Transport: &http.Transport{
			DialContext:         (&net.Dialer{Timeout: cfg.HealthTimeout}).DialContext,
			DisableKeepAlives:   false,
			MaxIdleConnsPerHost: 4,
		},
	}

	return &Router{
		cfg:          cfg,
		pops:         pops,
		primaryPOP:   primary,
		transport:    transport,
		healthClient: healthClient,
	}, nil
}

// Start runs an initial active health check and launches the background health checker goroutine
// until ctx is cancelled.
func (rt *Router) Start(ctx context.Context) {
	rt.CheckAll(ctx)
	go func() {
		ticker := time.NewTicker(rt.cfg.HealthInterval)
		defer ticker.Stop()
		for {
			select {
			case <-ctx.Done():
				return
			case <-ticker.C:
				rt.CheckAll(ctx)
			}
		}
	}()
}

// CheckAll actively checks every POP's /api/v1/health endpoint (measuring live RTT) and
// workerd TCP reachability concurrently, and refreshes custom domain/route tables.
func (rt *Router) CheckAll(ctx context.Context) {
	var wg sync.WaitGroup
	for _, p := range rt.pops {
		wg.Add(1)
		go func(ps *popState) {
			defer wg.Done()
			rt.checkPOP(ctx, ps)
		}(p)
	}
	wg.Wait()
	rt.syncCustomRoutes(ctx)
}

func (rt *Router) checkPOP(ctx context.Context, p *popState) {
	checkCtx, cancel := context.WithTimeout(ctx, rt.cfg.HealthTimeout)
	defer cancel()

	var (
		apiOK          = true
		wkOK           = true
		gatewayCapable = false
		rttMs          int64
		errMsgs        []string
	)

	if p.apiURL != nil {
		healthURL := strings.TrimRight(p.apiURL.String(), "/") + "/api/v1/health"
		start := time.Now()
		req, err := http.NewRequestWithContext(checkCtx, http.MethodGet, healthURL, nil)
		if err != nil {
			apiOK = false
			errMsgs = append(errMsgs, err.Error())
		} else {
			resp, err := rt.healthClient.Do(req)
			rttMs = time.Since(start).Milliseconds()
			if err != nil {
				apiOK = false
				errMsgs = append(errMsgs, "api health: "+err.Error())
			} else {
				var healthBody struct {
					Gateway bool `json:"gateway"`
				}
				_ = json.NewDecoder(resp.Body).Decode(&healthBody)
				_ = resp.Body.Close()
				if resp.StatusCode < 200 || resp.StatusCode >= 300 {
					apiOK = false
					errMsgs = append(errMsgs, fmt.Sprintf("api health status %d", resp.StatusCode))
				} else {
					gatewayCapable = healthBody.Gateway
				}
			}
		}
	}

	if p.workerdURL != nil && (p.apiURL == nil || p.workerdURL.Host != p.apiURL.Host) {
		addr := urlHostPort(p.workerdURL)
		start := time.Now()
		dialer := &net.Dialer{Timeout: rt.cfg.HealthTimeout}
		conn, err := dialer.DialContext(checkCtx, "tcp", addr)
		if err != nil {
			wkOK = false
			errMsgs = append(errMsgs, "workerd tcp: "+err.Error())
		} else {
			_ = conn.Close()
			if p.apiURL == nil {
				rttMs = time.Since(start).Milliseconds()
			}
		}
	} else {
		wkOK = apiOK
	}

	p.mu.Lock()
	p.healthy = apiOK
	p.workerdHealthy = wkOK
	p.gatewayCapable = gatewayCapable
	if apiOK || (p.apiURL == nil && wkOK) {
		p.rttMs = rttMs
	}
	p.lastCheckedAt = time.Now().UTC()
	p.lastError = strings.Join(errMsgs, "; ")
	p.mu.Unlock()
}

// ServeHTTP dispatches incoming requests across Anycast status/health endpoints,
// Worker Data Plane geo-routing, and East Coast Main Ingress control-plane routing.
func (rt *Router) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	switch r.URL.Path {
	case "/anycast/status":
		if r.Method == http.MethodOptions {
			setAnycastCORS(w)
			w.WriteHeader(http.StatusNoContent)
			return
		}
		if r.Method == http.MethodGet {
			rt.handleStatus(w, r)
			return
		}
	case "/anycast/healthz":
		if r.Method == http.MethodGet {
			rt.handleHealthz(w, r)
			return
		}
	}

	// Explicit control-plane paths on the platform entrypoint (including gRPC-Web /grpc/*)
	// always route to East Coast Main Ingress unless matched by a dedicated Custom Domain/Route.
	if workerName, forwardPath, routeMatch, isHostRoute, ok := rt.matchDataPlane(r); ok {
		rt.serveDataPlane(w, r, workerName, forwardPath, routeMatch, isHostRoute)
		return
	}

	rt.serveControlPlane(w, r)
}

func isControlPlanePath(p string) bool {
	return p == "/grpc" || strings.HasPrefix(p, "/grpc/") ||
		p == "/api/v1" || strings.HasPrefix(p, "/api/v1/") ||
		p == "/client/v4" || strings.HasPrefix(p, "/client/v4/") ||
		strings.HasPrefix(p, "/oauth2/") ||
		strings.HasPrefix(p, "/auth/") ||
		strings.HasPrefix(p, "/ws/") ||
		strings.HasPrefix(p, "/rpc/v1/federation/") ||
		p == "/healthz" || p == "/readyz"
}

func (rt *Router) matchDataPlane(r *http.Request) (workerName, forwardPath, routeMatch string, isHostRoute, ok bool) {
	// 1 & 2. Exact Custom Domain -> Priority-sorted wildcard Custom Route (docs/PROTOCOL.md §11.2)
	rt.routeMu.RLock()
	domains := rt.customDomains
	routes := rt.customRoutes
	rt.routeMu.RUnlock()
	if len(domains) > 0 || len(routes) > 0 {
		if m, matched := gateway.MatchCustomDomainOrRoute(domains, routes, r.Host, r.URL.Path); matched {
			return m.WorkerName, m.ForwardPath, m.MatchHeader, true, true
		}
	}

	// Never treat explicit management / gRPC-Web control-plane paths on platform hosts as worker data plane.
	if isControlPlanePath(r.URL.Path) {
		return "", "", "", false, false
	}

	// If an unknown custom hostname arrives before the periodic health tick refreshes /api/v1/routes/table,
	// perform a debounced on-demand sync so newly registered Custom Domains & Wildcard Routes take effect immediately.
	if host := gateway.StripHostPort(r.Host); host != "" &&
		host != "localhost" && net.ParseIP(host) == nil &&
		host != rt.cfg.Domain && !strings.HasSuffix(host, "."+rt.cfg.Domain) {
		rt.syncCustomRoutesDebounced(r.Context())
		rt.routeMu.RLock()
		domains = rt.customDomains
		routes = rt.customRoutes
		rt.routeMu.RUnlock()
		if len(domains) > 0 || len(routes) > 0 {
			if m, matched := gateway.MatchCustomDomainOrRoute(domains, routes, r.Host, r.URL.Path); matched {
				return m.WorkerName, m.ForwardPath, m.MatchHeader, true, true
			}
		}
	}

	// 3. Host-based single global domain: <worker>.<ANYCAST_DOMAIN>
	if wName, matched := rt.MatchWorkerHost(r.Host); matched {
		p := r.URL.Path
		if p == "" {
			p = "/"
		}
		return wName, p, "subdomain:" + wName, true, true
	}

	// 4. Path-based worker data plane: /w/:worker/*
	if strings.HasPrefix(r.URL.Path, "/w/") {
		trimmed := strings.TrimPrefix(r.URL.Path, "/w/")
		if trimmed == "" {
			return "", "", "", false, false
		}
		if idx := strings.IndexByte(trimmed, '/'); idx >= 0 {
			workerName = trimmed[:idx]
			forwardPath = trimmed[idx:]
		} else {
			workerName = trimmed
			forwardPath = "/"
		}
		if workerName != "" {
			return workerName, forwardPath, "path:/w/" + workerName, false, true
		}
	}
	return "", "", "", false, false
}

// MatchWorkerHost checks whether Host matches <worker>.<ANYCAST_DOMAIN>.
func (rt *Router) MatchWorkerHost(hostHeader string) (string, bool) {
	if rt.cfg.Domain == "" {
		return "", false
	}
	host := strings.ToLower(strings.TrimSpace(hostHeader))
	if h, _, err := net.SplitHostPort(host); err == nil {
		host = h
	}
	suffix := "." + rt.cfg.Domain
	if !strings.HasSuffix(host, suffix) {
		return "", false
	}
	sub := strings.TrimSuffix(host, suffix)
	if sub == "" || strings.Contains(sub, ".") {
		return "", false
	}
	return sub, true
}

func (rt *Router) serveControlPlane(w http.ResponseWriter, r *http.Request) {
	selected, failover := rt.selectControlPlanePOP(nil)
	if selected == nil {
		rt.writeNoHealthyPOP(w, "all control-plane POPs are unreachable")
		return
	}
	rt.proxyControlPlane(w, r, selected, failover, false)
}

func (rt *Router) proxyControlPlane(w http.ResponseWriter, r *http.Request, pop *popState, failover, retried bool) {
	pop.requests.Add(1)
	if failover {
		rt.failoverCount.Add(1)
	}

	target := pop.apiURL
	vip := rt.primaryVIP()
	_, _, rttMs, _, _ := pop.snapshot()
	origHost := r.Host
	origProto := requestProto(r)

	proxy := &httputil.ReverseProxy{
		Transport:     rt.transport,
		FlushInterval: -1, // Support SSE and WebSocket upgrades cleanly.
		Director: func(outReq *http.Request) {
			outReq.URL.Scheme = target.Scheme
			outReq.URL.Host = target.Host
			outReq.URL.Path = joinURLPath(target.Path, r.URL.Path)
			outReq.URL.RawPath = ""
			outReq.URL.RawQuery = r.URL.RawQuery
			outReq.Host = target.Host
			if origHost != "" {
				outReq.Header.Set("X-Forwarded-Host", origHost)
			}
			outReq.Header.Set("X-Forwarded-Proto", origProto)
			outReq.Header.Set("X-Anycast-IP", vip)
			outReq.Header.Set("X-Served-By-POP", pop.cfg.POPID)
			outReq.Header.Set("X-POP-Region", pop.cfg.Region)
			outReq.Header.Set("X-Ingress-Role", pop.cfg.Role)
		},
		ModifyResponse: func(resp *http.Response) error {
			stampAnycastHeaders(resp.Header, vip, pop.cfg, failover, rttMs)
			return nil
		},
		ErrorHandler: func(rw http.ResponseWriter, req *http.Request, proxyErr error) {
			if req.Context().Err() != nil {
				return
			}
			pop.markUnhealthy("proxy error: " + proxyErr.Error())
			if !retried && canRetryMethod(req.Method) {
				if next, _ := rt.selectControlPlanePOP(pop); next != nil {
					rt.proxyControlPlane(rw, req, next, true, true)
					return
				}
			}
			stampAnycastHeaders(rw.Header(), vip, pop.cfg, failover, rttMs)
			writeJSON(rw, http.StatusBadGateway, map[string]any{
				"error":         "control-plane upstream error: " + proxyErr.Error(),
				"served_by_pop": pop.cfg.POPID,
			})
		},
	}

	proxy.ServeHTTP(w, r)
	if isRouteMutationRequest(r) {
		rt.invalidateRouteCache()
	}
}

func (rt *Router) serveDataPlane(w http.ResponseWriter, r *http.Request, workerName, forwardPath, routeMatch string, isHostRoute bool) {
	selected, failover := rt.selectDataPlanePOP(r, nil)
	if selected == nil {
		rt.writeNoHealthyPOP(w, "all edge POPs are unreachable")
		return
	}
	rt.proxyDataPlane(w, r, selected, workerName, forwardPath, routeMatch, isHostRoute, failover, false)
}

func (rt *Router) proxyDataPlane(w http.ResponseWriter, r *http.Request, pop *popState, workerName, forwardPath, routeMatch string, isHostRoute, failover, retried bool) {
	pop.requests.Add(1)
	if failover {
		rt.failoverCount.Add(1)
	}

	// Route through the POP's workerd-api Edge Gateway whenever the POP reports gateway capability
	// (e.g. DEFAULT_WORKERD_URL or k8s mode) or DataPlaneViaGateway is set, so per-worker
	// IsolateLimiter concurrency caps, slot routing, scaling events, and latency metrics run live!
	useGateway := pop.apiURL != nil && (rt.cfg.DataPlaneViaGateway || pop.isGatewayCapable() || pop.workerdURL == nil)
	useWorkerd := !useGateway && pop.workerdURL != nil
	target := pop.workerdURL
	targetPath := forwardPath
	if useGateway {
		target = pop.apiURL
		if isHostRoute {
			targetPath = "/w/" + workerName + forwardPath
		} else {
			targetPath = r.URL.Path
		}
	}

	vip := rt.primaryVIP()
	_, _, rttMs, _, _ := pop.snapshot()
	origHost := r.Host
	origProto := requestProto(r)

	proxy := &httputil.ReverseProxy{
		Transport:     rt.transport,
		FlushInterval: -1,
		Director: func(outReq *http.Request) {
			outReq.URL.Scheme = target.Scheme
			outReq.URL.Host = target.Host
			outReq.URL.Path = joinURLPath(target.Path, targetPath)
			outReq.URL.RawPath = ""
			outReq.URL.RawQuery = r.URL.RawQuery
			outReq.Host = target.Host
			if origHost != "" {
				outReq.Header.Set("X-Forwarded-Host", origHost)
			}
			outReq.Header.Set("X-Forwarded-Proto", origProto)
			outReq.Header.Set("X-Workerd-Worker", workerName)
			if routeMatch != "" {
				outReq.Header.Set("X-Workerd-Route-Match", routeMatch)
			}
			outReq.Header.Set("X-Anycast-IP", vip)
			outReq.Header.Set("X-Served-By-POP", pop.cfg.POPID)
			outReq.Header.Set("X-POP-Region", pop.cfg.Region)
			outReq.Header.Set("X-Ingress-Role", pop.cfg.Role)
		},
		ModifyResponse: func(resp *http.Response) error {
			stampAnycastHeaders(resp.Header, vip, pop.cfg, failover, rttMs)
			if routeMatch != "" && resp.Header.Get("X-Workerd-Route-Match") == "" {
				resp.Header.Set("X-Workerd-Route-Match", routeMatch)
			}
			return nil
		},
		ErrorHandler: func(rw http.ResponseWriter, req *http.Request, proxyErr error) {
			if req.Context().Err() != nil {
				return
			}
			if useWorkerd {
				pop.markWorkerdUnhealthy("workerd proxy error: " + proxyErr.Error())
			} else {
				pop.markUnhealthy("edge api proxy error: " + proxyErr.Error())
			}
			if !retried && canRetryMethod(req.Method) {
				if next, _ := rt.selectDataPlanePOP(req, pop); next != nil {
					rt.proxyDataPlane(rw, req, next, workerName, forwardPath, routeMatch, isHostRoute, true, true)
					return
				}
			}
			stampAnycastHeaders(rw.Header(), vip, pop.cfg, failover, rttMs)
			writeJSON(rw, http.StatusBadGateway, map[string]any{
				"error":         "edge worker upstream error: " + proxyErr.Error(),
				"served_by_pop": pop.cfg.POPID,
				"worker":        workerName,
			})
		},
	}

	proxy.ServeHTTP(w, r)
}

func (rt *Router) selectControlPlanePOP(exclude *popState) (*popState, bool) {
	if rt.primaryPOP != nil && rt.primaryPOP != exclude && rt.primaryPOP.isControlHealthy() {
		return rt.primaryPOP, false
	}
	// Primary Ingress is unreachable: fail over to the lowest-RTT healthy POP.
	candidates := make([]*popState, 0, len(rt.pops))
	for _, p := range rt.pops {
		if p == exclude || !p.isControlHealthy() {
			continue
		}
		candidates = append(candidates, p)
	}
	if len(candidates) == 0 {
		return nil, false
	}
	sortPOPsByRTT(candidates)
	return candidates[0], true
}

func (rt *Router) selectDataPlanePOP(r *http.Request, exclude *popState) (*popState, bool) {
	// 1. Explicit override: X-Anycast-POP header or ?pop= query parameter.
	override := strings.TrimSpace(r.Header.Get("X-Anycast-POP"))
	if override == "" {
		override = strings.TrimSpace(r.URL.Query().Get("pop"))
	}
	if override != "" {
		var matched *popState
		for _, p := range rt.pops {
			if strings.EqualFold(p.cfg.POPID, override) {
				matched = p
				break
			}
		}
		if matched != nil {
			if matched != exclude && matched.isDataPlaneHealthy() {
				return matched, false
			}
			// Requested POP is unhealthy: fail over to best healthy POP.
			if fb := rt.bestHealthyDataPlanePOP(exclude); fb != nil {
				return fb, true
			}
			return nil, false
		}
	}

	// 2. X-Client-Region / X-Client-Coast geo routing.
	clientRegion := strings.ToLower(strings.TrimSpace(r.Header.Get("X-Client-Region")))
	clientCoast := strings.ToLower(strings.TrimSpace(r.Header.Get("X-Client-Coast")))
	if clientRegion != "" || clientCoast != "" {
		preferred := rt.matchGeoPOPs(clientRegion, clientCoast)
		if len(preferred) > 0 {
			healthyPreferred := make([]*popState, 0, len(preferred))
			for _, p := range preferred {
				if p != exclude && p.isDataPlaneHealthy() {
					healthyPreferred = append(healthyPreferred, p)
				}
			}
			if len(healthyPreferred) > 0 {
				sortPOPsByRTT(healthyPreferred)
				return healthyPreferred[0], false
			}
			// Preferred geo POPs are all unhealthy: fail over to another coast/region!
			if fb := rt.bestHealthyDataPlanePOP(exclude); fb != nil {
				return fb, true
			}
			return nil, false
		}
	}

	// 3. Client IP CIDR affinity.
	if clientIP := extractClientIP(r); clientIP != nil {
		cidrMatched := make([]*popState, 0)
		for _, p := range rt.pops {
			for _, ipNet := range p.cidrs {
				if ipNet.Contains(clientIP) {
					cidrMatched = append(cidrMatched, p)
					break
				}
			}
		}
		if len(cidrMatched) > 0 {
			healthyCIDR := make([]*popState, 0, len(cidrMatched))
			for _, p := range cidrMatched {
				if p != exclude && p.isDataPlaneHealthy() {
					healthyCIDR = append(healthyCIDR, p)
				}
			}
			if len(healthyCIDR) > 0 {
				sortPOPsByRTT(healthyCIDR)
				return healthyCIDR[0], false
			}
			if fb := rt.bestHealthyDataPlanePOP(exclude); fb != nil {
				return fb, true
			}
			return nil, false
		}
	}

	// 4. Default: lowest measured RTT healthy POP (tie-break: primary_ingress first).
	best := rt.bestHealthyDataPlanePOP(exclude)
	if best == nil {
		return nil, false
	}
	failover := rt.primaryPOP != nil && !rt.primaryPOP.isDataPlaneHealthy() && best != rt.primaryPOP
	return best, failover
}

func (rt *Router) matchGeoPOPs(clientRegion, clientCoast string) []*popState {
	// First check exact / prefix matches on POP region or pop_id.
	if clientRegion != "" {
		exact := make([]*popState, 0)
		for _, p := range rt.pops {
			reg := strings.ToLower(p.cfg.Region)
			id := strings.ToLower(p.cfg.POPID)
			if reg == clientRegion || id == clientRegion ||
				(reg != "" && (strings.HasPrefix(reg, clientRegion) || strings.HasPrefix(clientRegion, reg))) {
				exact = append(exact, p)
			}
		}
		if len(exact) > 0 {
			return exact
		}
	}

	// Next normalize coast from X-Client-Coast or X-Client-Region.
	coast := normalizeCoast(clientCoast)
	if coast == "" {
		coast = normalizeCoast(clientRegion)
	}
	if coast != "" {
		byCoast := make([]*popState, 0)
		for _, p := range rt.pops {
			if strings.EqualFold(p.cfg.Coast, coast) {
				byCoast = append(byCoast, p)
			}
		}
		if len(byCoast) > 0 {
			return byCoast
		}
	}
	return nil
}

func (rt *Router) bestHealthyDataPlanePOP(exclude *popState) *popState {
	candidates := make([]*popState, 0, len(rt.pops))
	for _, p := range rt.pops {
		if p == exclude || !p.isDataPlaneHealthy() {
			continue
		}
		candidates = append(candidates, p)
	}
	if len(candidates) == 0 {
		return nil
	}
	sortPOPsByRTT(candidates)
	return candidates[0]
}

func sortPOPsByRTT(pops []*popState) {
	sort.Slice(pops, func(i, j int) bool {
		_, _, rttI, _, _ := pops[i].snapshot()
		_, _, rttJ, _, _ := pops[j].snapshot()
		if rttI != rttJ {
			return rttI < rttJ
		}
		if pops[i].cfg.Role != pops[j].cfg.Role {
			if pops[i].cfg.Role == "primary_ingress" {
				return true
			}
			if pops[j].cfg.Role == "primary_ingress" {
				return false
			}
		}
		return pops[i].cfg.POPID < pops[j].cfg.POPID
	})
}

func (rt *Router) handleStatus(w http.ResponseWriter, _ *http.Request) {
	setAnycastCORS(w)
	primaryID := ""
	if rt.primaryPOP != nil {
		primaryID = rt.primaryPOP.cfg.POPID
	}

	healthyCount := 0
	requestsByPOP := make(map[string]int64, len(rt.pops))
	popItems := make([]map[string]any, 0, len(rt.pops))

	for _, p := range rt.pops {
		healthy, wkHealthy, rttMs, lastChecked, lastErr := p.snapshot()
		if healthy {
			healthyCount++
		}
		reqs := p.requests.Load()
		requestsByPOP[p.cfg.POPID] = reqs

		checkedStr := ""
		if !lastChecked.IsZero() {
			checkedStr = lastChecked.UTC().Format(time.RFC3339)
		}
		cidrs := p.cfg.CIDRs
		if cidrs == nil {
			cidrs = []string{}
		}
		item := map[string]any{
			"pop_id":          p.cfg.POPID,
			"name":            p.cfg.Name,
			"region":          p.cfg.Region,
			"coast":           p.cfg.Coast,
			"role":            p.cfg.Role,
			"api_url":         p.cfg.APIURL,
			"workerd_url":     p.cfg.WorkerdURL,
			"healthy":         healthy,
			"workerd_healthy": wkHealthy,
			"rtt_ms":          rttMs,
			"last_checked_at": checkedStr,
			"requests":        reqs,
			"cidrs":           cidrs,
		}
		if lastErr != "" {
			item["last_error"] = lastErr
		}
		popItems = append(popItems, item)
	}

	rt.routeMu.RLock()
	domCount := len(rt.customDomains)
	rtCount := len(rt.customRoutes)
	rt.routeMu.RUnlock()

	w.Header().Set("X-Anycast-IP", rt.primaryVIP())
	writeJSON(w, http.StatusOK, map[string]any{
		"enabled":              true,
		"vips":                 rt.cfg.VIPs,
		"single_domain":        rt.cfg.Domain,
		"primary_ingress_pop":  primaryID,
		"routing_policy":       routingPolicyName,
		"healthy_pops":         healthyCount,
		"total_pops":           len(rt.pops),
		"requests_by_pop":      requestsByPOP,
		"failover_count":       rt.failoverCount.Load(),
		"custom_domains_count": domCount,
		"custom_routes_count":  rtCount,
		"pops":                 popItems,
	})
}

func (rt *Router) handleHealthz(w http.ResponseWriter, _ *http.Request) {
	setAnycastCORS(w)
	healthyCount := 0
	for _, p := range rt.pops {
		if p.isControlHealthy() || p.isDataPlaneHealthy() {
			healthyCount++
		}
	}
	primaryID := ""
	if rt.primaryPOP != nil {
		primaryID = rt.primaryPOP.cfg.POPID
	}
	w.Header().Set("X-Anycast-IP", rt.primaryVIP())
	writeJSON(w, http.StatusOK, map[string]any{
		"ok":                  true,
		"vips":                rt.cfg.VIPs,
		"single_domain":       rt.cfg.Domain,
		"primary_ingress_pop": primaryID,
		"healthy_pops":        healthyCount,
		"total_pops":          len(rt.pops),
	})
}

func (rt *Router) writeNoHealthyPOP(w http.ResponseWriter, msg string) {
	w.Header().Set("X-Anycast-IP", rt.primaryVIP())
	w.Header().Set("X-Anycast-Failover", "true")
	writeJSON(w, http.StatusServiceUnavailable, map[string]any{
		"error": msg,
	})
}

func (rt *Router) primaryVIP() string {
	if len(rt.cfg.VIPs) > 0 {
		return rt.cfg.VIPs[0]
	}
	return "198.51.100.10"
}

func stampAnycastHeaders(h http.Header, vip string, pop POPConfig, failover bool, rttMs int64) {
	h.Set("X-Anycast-IP", vip)
	h.Set("X-Served-By-POP", pop.POPID)
	h.Set("X-POP-Region", pop.Region)
	h.Set("X-Ingress-Role", pop.Role)
	h.Set("X-Anycast-Failover", strconv.FormatBool(failover))
	h.Set("X-Edge-RTT-Ms", strconv.FormatInt(rttMs, 10))
}

func normalizeCoast(val string) string {
	v := strings.ToLower(strings.TrimSpace(val))
	if v == "" {
		return ""
	}
	switch {
	case v == "west" || strings.HasPrefix(v, "us-west") || strings.HasPrefix(v, "ca-west") ||
		strings.HasPrefix(v, "ap-") || strings.Contains(v, "west") ||
		strings.Contains(v, "pacific") || strings.Contains(v, "oregon") ||
		strings.Contains(v, "sjc") || strings.Contains(v, "lax") ||
		strings.Contains(v, "sea") || strings.Contains(v, "pdx"):
		return "west"
	case v == "east" || strings.HasPrefix(v, "us-east") || strings.HasPrefix(v, "ca-east") ||
		strings.HasPrefix(v, "eu-") || strings.Contains(v, "east") ||
		strings.Contains(v, "atlantic") || strings.Contains(v, "virginia") ||
		strings.Contains(v, "iad") || strings.Contains(v, "ewr") ||
		strings.Contains(v, "jfk") || strings.Contains(v, "bos") || strings.Contains(v, "atl"):
		return "east"
	default:
		return ""
	}
}

func extractClientIP(r *http.Request) net.IP {
	if xff := strings.TrimSpace(r.Header.Get("X-Forwarded-For")); xff != "" {
		first := strings.TrimSpace(strings.Split(xff, ",")[0])
		if ip := net.ParseIP(first); ip != nil {
			return ip
		}
	}
	if xri := strings.TrimSpace(r.Header.Get("X-Real-IP")); xri != "" {
		if ip := net.ParseIP(xri); ip != nil {
			return ip
		}
	}
	host, _, err := net.SplitHostPort(strings.TrimSpace(r.RemoteAddr))
	if err != nil {
		host = strings.TrimSpace(r.RemoteAddr)
	}
	return net.ParseIP(host)
}

func urlHostPort(u *url.URL) string {
	if u.Port() != "" {
		return u.Host
	}
	if strings.EqualFold(u.Scheme, "https") {
		return net.JoinHostPort(u.Hostname(), "443")
	}
	return net.JoinHostPort(u.Hostname(), "80")
}

func requestProto(r *http.Request) string {
	if r.TLS != nil || strings.EqualFold(r.Header.Get("X-Forwarded-Proto"), "https") {
		return "https"
	}
	return "http"
}

func canRetryMethod(method string) bool {
	switch method {
	case http.MethodGet, http.MethodHead, http.MethodOptions, http.MethodDelete, http.MethodPut:
		return true
	default:
		return false
	}
}

func joinURLPath(base, sub string) string {
	if base == "" || base == "/" {
		if sub == "" {
			return "/"
		}
		if !strings.HasPrefix(sub, "/") {
			return "/" + sub
		}
		return sub
	}
	return strings.TrimRight(base, "/") + "/" + strings.TrimLeft(sub, "/")
}

func setAnycastCORS(w http.ResponseWriter) {
	w.Header().Set("Access-Control-Allow-Origin", "*")
	w.Header().Set("Access-Control-Allow-Methods", "GET, OPTIONS")
	w.Header().Set("Access-Control-Allow-Headers", "Authorization, Content-Type, Accept, X-Client-Region, X-Client-Coast, X-Anycast-POP")
	w.Header().Set("Access-Control-Expose-Headers", "X-Anycast-IP, X-Served-By-POP, X-POP-Region, X-Ingress-Role, X-Anycast-Failover, X-Edge-RTT-Ms")
}

func writeJSON(w http.ResponseWriter, status int, payload any) {
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(status)
	_ = json.NewEncoder(w).Encode(payload)
}
