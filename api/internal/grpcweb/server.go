package grpcweb

import (
	"context"
	"net/http"
	"strings"
	"time"

	"google.golang.org/protobuf/proto"

	"github.com/ifharry/workerd-operator/api/internal/auth"
	"github.com/ifharry/workerd-operator/api/internal/config"
	"github.com/ifharry/workerd-operator/api/internal/gateway"
	"github.com/ifharry/workerd-operator/api/internal/rpcclient"
	"github.com/ifharry/workerd-operator/api/internal/store"
	"github.com/ifharry/workerd-operator/api/internal/uiapi"
)

type rpcContext struct {
	ctx       context.Context
	w         http.ResponseWriter
	r         *http.Request
	principal *auth.Principal
}

type rpcEntry struct {
	public    bool
	adminOnly bool
	mutating  bool
	newReq    func() proto.Message
	invoke    func(rc *rpcContext, req proto.Message) (proto.Message, error)
}

// Handler is the Zero-Envoy gRPC-Web + Connect-Web management server mounted at
// /grpc/workerd.v1.<Service>/<Method> directly inside workerd-api (:8787).
type Handler struct {
	cfg        config.Config
	store      store.Store
	rpc        *rpcclient.Client
	gw         *gateway.Gateway
	auth       *auth.Manager
	ui         *uiapi.Handler
	httpClient *http.Client
	methods    map[string]rpcEntry
}

// NewHandler constructs a fully wired gRPC-Web management server mounting all 6 services
// from proto/workerd/v1/management.proto.
func NewHandler(
	cfg config.Config,
	st store.Store,
	rpc *rpcclient.Client,
	gw *gateway.Gateway,
	authMgr *auth.Manager,
	ui *uiapi.Handler,
) *Handler {
	h := &Handler{
		cfg:   cfg,
		store: st,
		rpc:   rpc,
		gw:    gw,
		auth:  authMgr,
		ui:    ui,
		httpClient: &http.Client{
			Timeout: 20 * time.Second,
		},
		methods: make(map[string]rpcEntry),
	}
	h.registerWorkerService()
	h.registerTriggerService()
	h.registerBindingService()
	h.registerResourceService()
	h.registerClusterService()
	h.registerPlatformService()
	return h
}

func (h *Handler) register(service, method string, entry rpcEntry) {
	key := "workerd.v1." + service + "/" + method
	h.methods[key] = entry
}

// ServeHTTP handles POST/OPTIONS /grpc/workerd.v1.<Service>/<Method>.
func (h *Handler) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	setGRPCWebCORS(w, r)
	if r.Method == http.MethodOptions {
		w.WriteHeader(http.StatusNoContent)
		return
	}

	format := NegotiateWireFormat(r.Header.Get("Content-Type"))

	if r.Method != http.MethodPost {
		WriteResponse(w, format, nil, NewStatusError(CodeInvalidArgument, "gRPC-Web requires HTTP POST"))
		return
	}

	methodPath := strings.TrimPrefix(r.URL.Path, "/grpc/")
	methodPath = strings.TrimPrefix(methodPath, "/")
	entry, ok := h.methods[methodPath]
	if !ok {
		WriteResponse(w, format, nil, NewStatusError(CodeUnimplemented, "unknown RPC method: "+methodPath))
		return
	}

	// Authenticate & enforce RBAC (docs/GRPC_WEB.md §4).
	var principal *auth.Principal
	if h.auth != nil {
		p, authed := h.auth.AuthenticateRequest(r)
		if authed {
			principal = p
		}
		if !entry.public {
			if !authed && h.auth.AuthEnabled() {
				WriteResponse(w, format, nil, NewStatusError(CodeUnauthenticated, "authentication required"))
				return
			}
			if entry.adminOnly {
				if authed && p.User.Role != auth.RoleAdmin {
					WriteResponse(w, format, nil, NewStatusError(CodePermissionDenied, "admin role required"))
					return
				}
			} else if entry.mutating {
				if authed && p.User.Role == auth.RoleViewer {
					WriteResponse(w, format, nil, NewStatusError(CodePermissionDenied, "viewer role cannot mutate resources"))
					return
				}
			}
		}
	}

	req := entry.newReq()
	if err := DecodeRequest(r.Body, format, req); err != nil {
		WriteResponse(w, format, nil, err)
		return
	}

	rc := &rpcContext{
		ctx:       r.Context(),
		w:         w,
		r:         r,
		principal: principal,
	}
	resp, err := entry.invoke(rc, req)
	WriteResponse(w, format, resp, err)
}

func setGRPCWebCORS(w http.ResponseWriter, r *http.Request) {
	origin := strings.TrimSpace(r.Header.Get("Origin"))
	if origin != "" {
		w.Header().Set("Access-Control-Allow-Origin", origin)
		w.Header().Set("Access-Control-Allow-Credentials", "true")
		w.Header().Set("Vary", "Origin")
	} else {
		w.Header().Set("Access-Control-Allow-Origin", "*")
	}
	w.Header().Set("Access-Control-Allow-Methods", "POST, OPTIONS")
	w.Header().Set("Access-Control-Allow-Headers", "Content-Type, Authorization, X-Grpc-Web, X-User-Agent, Grpc-Timeout, Connect-Protocol-Version, Accept")
	w.Header().Set("Access-Control-Expose-Headers", "grpc-status, grpc-message, grpc-status-details-bin, x-grpc-web")
}

func (h *Handler) effectivePrincipal(rc *rpcContext) *auth.Principal {
	if rc.principal != nil {
		return rc.principal
	}
	return &auth.Principal{
		User: auth.User{
			ID:          "usr-workerd",
			Username:    nonEmpty(h.cfg.AuthAdminUser, "admin"),
			Email:       nonEmpty(h.cfg.UserEmail, "dev@workerd.local"),
			DisplayName: "Cluster Admin",
			Role:        auth.RoleAdmin,
			Provider:    "local",
		},
		AuthType: "optional",
	}
}

func nonEmpty(a, b string) string {
	if strings.TrimSpace(a) != "" {
		return a
	}
	return b
}
