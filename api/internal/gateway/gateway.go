package gateway

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"net"
	"net/http"
	"net/http/httputil"
	"net/url"
	"strconv"
	"strings"
	"time"

	"github.com/ifharry/workerd-operator/api/internal/config"
	"github.com/ifharry/workerd-operator/api/internal/model"
	"github.com/ifharry/workerd-operator/api/internal/rpcclient"
	"github.com/ifharry/workerd-operator/api/internal/store"
)

var (
	// ErrWorkerNotFound indicates no worker exists for the requested route.
	ErrWorkerNotFound = errors.New("worker not found")
	// ErrUpstreamUnavailable indicates the worker exists but has no reachable upstream endpoint yet.
	ErrUpstreamUnavailable = errors.New("worker upstream unavailable")
)

// Gateway routes end-user HTTP traffic via Custom Domains, Custom Routes,
// <worker>.<PUBLIC_DOMAIN>, and /w/:worker/* to each Worker's workerd pod Service endpoint
// using httputil.ReverseProxy while enforcing per-worker isolate concurrency caps & metrics.
type Gateway struct {
	cfg       config.Config
	store     store.Store
	rpc       *rpcclient.Client
	limiter   *IsolateLimiter
	transport http.RoundTripper
}

// New creates a new Edge HTTP Gateway.
func New(cfg config.Config, st store.Store, rpc *rpcclient.Client) *Gateway {
	return &Gateway{
		cfg:     cfg,
		store:   st,
		rpc:     rpc,
		limiter: NewIsolateLimiter(rpc),
		transport: &http.Transport{
			Proxy:                 http.ProxyFromEnvironment,
			DialContext:           (&net.Dialer{Timeout: 5 * time.Second, KeepAlive: 30 * time.Second}).DialContext,
			MaxIdleConns:          256,
			MaxIdleConnsPerHost:   32,
			IdleConnTimeout:       60 * time.Second,
			TLSHandshakeTimeout:   5 * time.Second,
			ResponseHeaderTimeout: 30 * time.Second,
		},
	}
}

// Concurrency returns the gateway's live per-worker isolate concurrency & metrics limiter.
func (g *Gateway) Concurrency() *IsolateLimiter {
	return g.limiter
}

// MatchHost checks if the HTTP request Host matches <worker>.<PUBLIC_DOMAIN>.
// Returns the extracted worker name and true if matched.
func (g *Gateway) MatchHost(hostHeader string) (string, bool) {
	domain := g.cfg.PublicDomain
	if domain == "" {
		return "", false
	}
	host := strings.ToLower(strings.TrimSpace(hostHeader))
	if h, _, err := net.SplitHostPort(host); err == nil {
		host = h
	}
	suffix := "." + domain
	if !strings.HasSuffix(host, suffix) {
		return "", false
	}
	sub := strings.TrimSuffix(host, suffix)
	if sub == "" || strings.Contains(sub, ".") {
		return "", false
	}
	return sub, true
}

// ServePathRoute handles /w/:worker and /w/:worker/*.
func (g *Gateway) ServePathRoute(w http.ResponseWriter, r *http.Request) {
	trimmed := strings.TrimPrefix(r.URL.Path, "/w/")
	if trimmed == "" {
		writeGatewayError(w, http.StatusNotFound, "missing worker name in /w/<worker> path")
		return
	}
	var workerName, forwardPath string
	if idx := strings.IndexByte(trimmed, '/'); idx >= 0 {
		workerName = trimmed[:idx]
		forwardPath = trimmed[idx:]
	} else {
		workerName = trimmed
		forwardPath = "/"
	}
	if workerName == "" {
		writeGatewayError(w, http.StatusNotFound, "missing worker name")
		return
	}
	g.proxyToWorker(w, r, workerName, forwardPath, "path:/w/"+workerName)
}

// ServeHostRoute handles Host-based <worker>.<PUBLIC_DOMAIN> requests.
func (g *Gateway) ServeHostRoute(w http.ResponseWriter, r *http.Request, workerName string) {
	forwardPath := r.URL.Path
	if forwardPath == "" {
		forwardPath = "/"
	}
	g.proxyToWorker(w, r, workerName, forwardPath, "subdomain:"+workerName)
}

// ServeMatchedRoute handles a request matched by Custom Domain, Custom Route, or Subdomain.
func (g *Gateway) ServeMatchedRoute(w http.ResponseWriter, r *http.Request, match RouteMatchResult) {
	forwardPath := match.ForwardPath
	if forwardPath == "" {
		forwardPath = "/"
	}
	g.proxyToWorker(w, r, match.WorkerName, forwardPath, match.MatchHeader)
}

// ResolveUpstream resolves the upstream HTTP base URL for a worker using
// Erlang RPC route.resolve first, then the local/K8s Store.
func (g *Gateway) ResolveUpstream(ctx context.Context, workerName string) (string, error) {
	if g.rpc != nil && g.rpc.Configured() {
		if route, found, err := g.rpc.RouteResolve(ctx, workerName); err == nil && found && route != nil && route.ServiceURL != "" {
			return route.ServiceURL, nil
		}
	}

	wk, err := g.store.GetWorker(ctx, workerName)
	if err != nil {
		if errors.Is(err, store.ErrNotFound) {
			if g.cfg.DefaultWorkerdURL != "" {
				return g.cfg.DefaultWorkerdURL, nil
			}
			return "", ErrWorkerNotFound
		}
		return "", err
	}
	if wk.ServiceURL != "" {
		return wk.ServiceURL, nil
	}
	if g.cfg.DefaultWorkerdURL != "" {
		return g.cfg.DefaultWorkerdURL, nil
	}
	if g.store.BackendMode() == "k8s" {
		ns := wk.Namespace
		if ns == "" {
			ns = g.cfg.WorkersNamespace
		}
		return fmt.Sprintf("http://worker-%s.%s.svc.cluster.local:8080", wk.Name, ns), nil
	}
	return "", ErrUpstreamUnavailable
}

func (g *Gateway) proxyToWorker(w http.ResponseWriter, r *http.Request, workerName, forwardPath, routeMatch string) {
	upstreamRaw, err := g.ResolveUpstream(r.Context(), workerName)
	if err != nil {
		switch {
		case errors.Is(err, ErrWorkerNotFound):
			writeGatewayError(w, http.StatusNotFound, "worker not found: "+workerName)
		case errors.Is(err, ErrUpstreamUnavailable):
			writeGatewayError(w, http.StatusServiceUnavailable, "worker upstream not ready: "+workerName)
		default:
			writeGatewayError(w, http.StatusBadGateway, "failed to resolve worker upstream: "+err.Error())
		}
		return
	}

	target, err := url.Parse(upstreamRaw)
	if err != nil {
		writeGatewayError(w, http.StatusBadGateway, "invalid worker upstream URL")
		return
	}

	// Look up per-worker isolate scaling policy & acquire least-loaded isolate slot.
	policy := model.DefaultIsolateScalingConfig()
	if g.store != nil {
		if wk, err := g.store.GetWorker(r.Context(), workerName); err == nil && wk != nil {
			if wk.Scaling.MaxIsolates > 0 || wk.Scaling.MaxRequestsPerIsolate > 0 {
				policy = wk.Scaling
			}
		}
	}

	var lease *SlotLease
	if g.limiter != nil {
		var acqErr error
		lease, acqErr = g.limiter.Acquire(r.Context(), workerName, policy)
		if acqErr != nil {
			w.Header().Set("Retry-After", "1")
			writeGatewayError(w, http.StatusTooManyRequests, "worker isolate concurrency limit reached: "+acqErr.Error())
			return
		}
	}

	rec := &statusRecorder{ResponseWriter: w, status: http.StatusOK}
	if lease != nil {
		defer func() {
			lease.Release(rec.status)
		}()
	}

	origHost := r.Host
	origProto := "http"
	if r.TLS != nil || strings.EqualFold(r.Header.Get("X-Forwarded-Proto"), "https") {
		origProto = "https"
	}

	if incomingMatch := strings.TrimSpace(r.Header.Get("X-Workerd-Route-Match")); incomingMatch != "" {
		routeMatch = incomingMatch
	}
	if routeMatch != "" {
		rec.Header().Set("X-Workerd-Route-Match", routeMatch)
	}
	if lease != nil {
		rec.Header().Set("X-Workerd-Isolate-Slot", strconv.Itoa(lease.SlotIndex))
		rec.Header().Set("X-Workerd-Active-Isolates", strconv.Itoa(lease.ActiveIsolates))
	}

	proxy := &httputil.ReverseProxy{
		Transport:     g.transport,
		FlushInterval: -1, // Support streaming / SSE responses from Workers without buffering
		Director: func(outReq *http.Request) {
			outReq.URL.Scheme = target.Scheme
			outReq.URL.Host = target.Host
			outReq.URL.Path = joinURLPath(target.Path, forwardPath)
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
			if lease != nil {
				outReq.Header.Set("X-Workerd-Isolate-Slot", strconv.Itoa(lease.SlotIndex))
			}
		},
		ErrorHandler: func(rw http.ResponseWriter, _ *http.Request, proxyErr error) {
			writeGatewayError(rw, http.StatusBadGateway, "upstream workerd error: "+proxyErr.Error())
		},
	}

	proxy.ServeHTTP(rec, r)
}

type statusRecorder struct {
	http.ResponseWriter
	status int
}

func (s *statusRecorder) WriteHeader(code int) {
	s.status = code
	s.ResponseWriter.WriteHeader(code)
}

func (s *statusRecorder) Flush() {
	if f, ok := s.ResponseWriter.(http.Flusher); ok {
		f.Flush()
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

func writeGatewayError(w http.ResponseWriter, status int, msg string) {
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(status)
	_ = json.NewEncoder(w).Encode(map[string]any{
		"error":  msg,
		"status": status,
	})
}
