package server

import (
	"encoding/json"
	"net/http"
	"net/http/httputil"
	"net/url"
	"strings"

	"github.com/ifharry/workerd-operator/api/internal/auth"
	"github.com/ifharry/workerd-operator/api/internal/config"
	"github.com/ifharry/workerd-operator/api/internal/gateway"
	"github.com/ifharry/workerd-operator/api/internal/grpcweb"
	"github.com/ifharry/workerd-operator/api/internal/rpcclient"
	"github.com/ifharry/workerd-operator/api/internal/store"
	"github.com/ifharry/workerd-operator/api/internal/uiapi"
	"github.com/ifharry/workerd-operator/api/internal/wrangler"
)

// Server combines the Zero-Envoy gRPC-Web Management API, Wrangler v4 API, OAuth 2.0 + PKCE,
// OIDC/SAML SSO, Web UI REST/SSE API, Multi-POP federation proxy, Custom Domain/Route Edge Gateway,
// unmasked-frame-tolerant Tail WebSocket, and Static UI.
type Server struct {
	cfg      config.Config
	store    store.Store
	rpc      *rpcclient.Client
	auth     *auth.Manager
	wrangler *wrangler.Handler
	ui       *uiapi.Handler
	grpc     *grpcweb.Handler
	gateway  *gateway.Gateway
	staticUI http.Handler
	fedProxy *httputil.ReverseProxy
}

// New constructs a wired Server instance with a fresh Auth Manager.
func New(cfg config.Config, st store.Store, rpc *rpcclient.Client) *Server {
	return NewWithAuth(cfg, st, rpc, auth.NewManager(cfg))
}

// NewWithAuth constructs a wired Server instance with an explicit Auth Manager.
func NewWithAuth(cfg config.Config, st store.Store, rpc *rpcclient.Client, authMgr *auth.Manager) *Server {
	gw := gateway.New(cfg, st, rpc)
	var fedProxy *httputil.ReverseProxy
	if rpc != nil && rpc.HTTPURL() != "" {
		if target, err := url.Parse(rpc.HTTPURL()); err == nil {
			fedProxy = httputil.NewSingleHostReverseProxy(target)
		}
	}
	uiHandler := uiapi.NewHandler(cfg, st, rpc, gw, authMgr)
	return &Server{
		cfg:      cfg,
		store:    st,
		rpc:      rpc,
		auth:     authMgr,
		wrangler: wrangler.NewHandler(cfg, st, rpc, authMgr),
		ui:       uiHandler,
		grpc:     grpcweb.NewHandler(cfg, st, rpc, gw, authMgr, uiHandler),
		gateway:  gw,
		staticUI: uiapi.StaticUIHandler(cfg.UIDistDir),
		fedProxy: fedProxy,
	}
}

// Gateway returns the Server's Edge HTTP Gateway (useful for tests & concurrency metrics).
func (s *Server) Gateway() *gateway.Gateway {
	return s.gateway
}

// Auth returns the Server's Auth Manager (useful for tests).
func (s *Server) Auth() *auth.Manager {
	return s.auth
}

// ServeHTTP dispatches incoming HTTP/WebSocket traffic across all subsystems.
func (s *Server) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	// 1. Edge Gateway Host & Custom Route matching (exact precedence):
	//    Custom Domain -> Priority-sorted wildcard Custom Route -> <worker>.<PUBLIC_DOMAIN>
	if match, ok := s.gateway.MatchRequest(r.Context(), r.Host, r.URL.Path); ok {
		s.gateway.ServeMatchedRoute(w, r, match)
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
			"pop_id":  s.cfg.POPID,
		})
		return
	}

	// 3. OAuth 2.0 + PKCE (wrangler login / logout)
	if strings.HasPrefix(p, "/oauth2/") {
		s.auth.HandleOAuth2(w, r)
		return
	}

	// 4. OIDC / Okta SSO & SAML 2.0 Service Provider
	if strings.HasPrefix(p, "/auth/oidc/") {
		s.auth.HandleOIDC(w, r)
		return
	}
	if strings.HasPrefix(p, "/auth/saml/") {
		s.auth.HandleSAML(w, r)
		return
	}

	// 5. Multi-POP Federation HTTP proxy (/rpc/v1/federation/* -> Erlang RPC HTTP :8081)
	if strings.HasPrefix(p, "/rpc/v1/federation/") && s.fedProxy != nil {
		s.fedProxy.ServeHTTP(w, r)
		return
	}

	// 6. Tail WebSocket endpoint (/ws/tail/:id)
	if strings.HasPrefix(p, "/ws/tail/") {
		tailID := strings.TrimPrefix(p, "/ws/tail/")
		s.wrangler.HandleTailWebSocket(w, r, tailID)
		return
	}

	// 7. Zero-Envoy gRPC-Web & Connect-Web Management API (/grpc/workerd.v1.<Service>/<Method>)
	if strings.HasPrefix(p, "/grpc/") {
		s.grpc.ServeHTTP(w, r)
		return
	}

	// 8. Wrangler v4-compatible Cloudflare API (/client/v4/*)
	if p == "/client/v4" || strings.HasPrefix(p, "/client/v4/") {
		s.wrangler.ServeHTTP(w, r)
		return
	}

	// 9. Web UI REST & SSE API (/api/v1/*)
	if p == "/api/v1" || strings.HasPrefix(p, "/api/v1/") {
		s.ui.ServeHTTP(w, r)
		return
	}

	// 10. Path-based Edge Gateway (/w/:worker/*)
	if strings.HasPrefix(p, "/w/") {
		s.gateway.ServePathRoute(w, r)
		return
	}

	// 11. Static Web UI SPA
	s.staticUI.ServeHTTP(w, r)
}
