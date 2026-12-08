package server

import (
	"encoding/json"
	"net/http"
	"strings"

	"github.com/ifharry/workerd-operator/api/internal/config"
	"github.com/ifharry/workerd-operator/api/internal/gateway"
	"github.com/ifharry/workerd-operator/api/internal/rpcclient"
	"github.com/ifharry/workerd-operator/api/internal/store"
	"github.com/ifharry/workerd-operator/api/internal/uiapi"
	"github.com/ifharry/workerd-operator/api/internal/wrangler"
)

// Server combines the Wrangler v4 API, Web UI REST/SSE API, Edge HTTP Gateway,
// unmasked-frame-tolerant Tail WebSocket handler, and Static UI file server.
type Server struct {
	cfg      config.Config
	store    store.Store
	rpc      *rpcclient.Client
	wrangler *wrangler.Handler
	ui       *uiapi.Handler
	gateway  *gateway.Gateway
	staticUI http.Handler
}

// New constructs a wired Server instance.
func New(cfg config.Config, st store.Store, rpc *rpcclient.Client) *Server {
	gw := gateway.New(cfg, st, rpc)
	return &Server{
		cfg:      cfg,
		store:    st,
		rpc:      rpc,
		wrangler: wrangler.NewHandler(cfg, st, rpc),
		ui:       uiapi.NewHandler(cfg, st, rpc, gw),
		gateway:  gw,
		staticUI: uiapi.StaticUIHandler(cfg.UIDistDir),
	}
}

// ServeHTTP dispatches incoming HTTP/WebSocket traffic across all subsystems.
func (s *Server) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	// 1. Host-based Edge Gateway: <worker>.<PUBLIC_DOMAIN>
	if workerName, ok := s.gateway.MatchHost(r.Host); ok {
		s.gateway.ServeHostRoute(w, r, workerName)
		return
	}

	p := r.URL.Path

	// 2. Kubernetes liveness/readiness probes
	if p == "/healthz" || p == "/readyz" {
		w.Header().Set("Content-Type", "application/json")
		w.WriteHeader(http.StatusOK)
		_ = json.NewEncoder(w).Encode(map[string]any{
			"ok":      true,
			"backend": s.store.BackendMode(),
		})
		return
	}

	// 3. Tail WebSocket endpoint (/ws/tail/:id)
	if strings.HasPrefix(p, "/ws/tail/") {
		tailID := strings.TrimPrefix(p, "/ws/tail/")
		s.wrangler.HandleTailWebSocket(w, r, tailID)
		return
	}

	// 4. Wrangler v4-compatible Cloudflare API (/client/v4/*)
	if p == "/client/v4" || strings.HasPrefix(p, "/client/v4/") {
		s.wrangler.ServeHTTP(w, r)
		return
	}

	// 5. Web UI REST & SSE API (/api/v1/*)
	if p == "/api/v1" || strings.HasPrefix(p, "/api/v1/") {
		s.ui.ServeHTTP(w, r)
		return
	}

	// 6. Path-based Edge Gateway (/w/:worker/*)
	if strings.HasPrefix(p, "/w/") {
		s.gateway.ServePathRoute(w, r)
		return
	}

	// 7. Static Web UI SPA
	s.staticUI.ServeHTTP(w, r)
}
