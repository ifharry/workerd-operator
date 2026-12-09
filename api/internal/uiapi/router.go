package uiapi

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"os"
	"path/filepath"
	"sort"
	"strconv"
	"strings"
	"time"

	"github.com/ifharry/workerd-operator/api/internal/auth"
	"github.com/ifharry/workerd-operator/api/internal/config"
	"github.com/ifharry/workerd-operator/api/internal/gateway"
	"github.com/ifharry/workerd-operator/api/internal/model"
	"github.com/ifharry/workerd-operator/api/internal/rpcclient"
	"github.com/ifharry/workerd-operator/api/internal/store"
)

// Handler serves the Web UI REST & SSE API under /api/v1/* (docs/PROTOCOL.md section 6).
type Handler struct {
	cfg        config.Config
	store      store.Store
	rpc        *rpcclient.Client
	gw         *gateway.Gateway
	auth       *auth.Manager
	branding   *brandingStore
	httpClient *http.Client
}

// NewHandler creates a new Web UI API handler.
func NewHandler(cfg config.Config, st store.Store, rpc *rpcclient.Client, gw *gateway.Gateway, authMgr *auth.Manager) *Handler {
	return &Handler{
		cfg:      cfg,
		store:    st,
		rpc:      rpc,
		gw:       gw,
		auth:     authMgr,
		branding: newBrandingStore(cfg),
		httpClient: &http.Client{
			Timeout: 20 * time.Second,
		},
	}
}

// ServeHTTP handles all /api/v1/* routes with CORS headers for local Vite development.
func (h *Handler) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	setCORSHeaders(w)
	if r.Method == http.MethodOptions {
		w.WriteHeader(http.StatusNoContent)
		return
	}

	path := strings.TrimPrefix(r.URL.Path, "/api/v1")
	if path == "" {
		path = "/"
	}

	// Auth endpoints manage their own public/authenticated/admin checks.
	if path == "/auth" || strings.HasPrefix(path, "/auth/") {
		if h.auth != nil {
			h.auth.HandleAPI(w, r)
			return
		}
		writeJSON(w, http.StatusNotFound, map[string]any{"error": "auth not enabled"})
		return
	}

	// Public GET /api/v1/branding is ALWAYS accessible (even when AUTH_MODE=required)
	// so Login & Wrangler OAuth Consent screens can render the company logo & branding.
	if path == "/branding" {
		switch r.Method {
		case http.MethodGet, http.MethodHead:
			h.handleGetBranding(w, r)
			return
		case http.MethodPut, http.MethodPatch:
			h.handleUpdateBranding(w, r)
			return
		}
	}

	// Enforce AUTH_MODE=required and RBAC for non-health /api/v1/* routes.
	if path != "/health" && path != "/routes/table" && h.auth != nil && h.auth.AuthEnabled() {
		p, ok := h.auth.AuthenticateRequest(r)
		if !ok {
			writeJSON(w, http.StatusUnauthorized, map[string]any{"error": "authentication required"})
			return
		}
		if r.Method != http.MethodGet && r.Method != http.MethodHead && p.User.Role == auth.RoleViewer {
			writeJSON(w, http.StatusForbidden, map[string]any{"error": "insufficient role: viewer cannot mutate resources"})
			return
		}
	}

	switch {
	case path == "/health" && r.Method == http.MethodGet:
		h.handleHealth(w, r)
		return
	case path == "/routes/table" && r.Method == http.MethodGet:
		h.handleRoutesTable(w, r)
		return
	case path == "/bindings/catalog" && r.Method == http.MethodGet:
		h.handleBindingCatalog(w, r)
		return
	case path == "/cluster" && r.Method == http.MethodGet:
		h.handleCluster(w, r)
		return
	case path == "/clusters" && r.Method == http.MethodGet:
		h.handleListClusters(w, r)
		return
	case strings.HasPrefix(path, "/clusters/"):
		h.routeClusters(w, r, strings.TrimPrefix(path, "/clusters/"))
		return
	case path == "/rpc/status" && r.Method == http.MethodGet:
		h.handleRPCStatus(w, r)
		return
	case path == "/storage/backends" && r.Method == http.MethodGet:
		h.handleStorageBackends(w, r)
		return
	case strings.HasPrefix(path, "/resources/"):
		h.routeResources(w, r, strings.TrimPrefix(path, "/resources/"))
		return
	case strings.HasPrefix(path, "/pop/"):
		h.routePOP(w, r, strings.TrimPrefix(path, "/pop/"))
		return
	case path == "/workers":
		switch r.Method {
		case http.MethodGet:
			h.handleListWorkers(w, r)
			return
		case http.MethodPost:
			h.handleUpsertWorker(w, r, "")
			return
		}
	case strings.HasPrefix(path, "/workers/"):
		h.routeWorker(w, r, strings.TrimPrefix(path, "/workers/"))
		return
	case path == "/bindings":
		switch r.Method {
		case http.MethodGet:
			h.handleListBindings(w, r)
			return
		case http.MethodPost:
			h.handleUpsertBinding(w, r, "", http.StatusCreated)
			return
		}
	case strings.HasPrefix(path, "/bindings/"):
		h.routeBinding(w, r, strings.TrimPrefix(path, "/bindings/"))
		return
	}

	writeJSON(w, http.StatusNotFound, map[string]any{"error": "route not found"})
}

func (h *Handler) routeWorker(w http.ResponseWriter, r *http.Request, rest string) {
	parts := splitPath(rest)
	if len(parts) == 0 {
		writeJSON(w, http.StatusNotFound, map[string]any{"error": "missing worker name"})
		return
	}
	name := parts[0]

	if len(parts) == 1 {
		switch r.Method {
		case http.MethodGet:
			h.handleGetWorker(w, r, name)
			return
		case http.MethodPut:
			h.handleUpsertWorker(w, r, name)
			return
		case http.MethodDelete:
			h.handleDeleteWorker(w, r, name)
			return
		}
	}

	if len(parts) == 2 {
		switch parts[1] {
		case "invoke":
			if r.Method == http.MethodPost {
				h.handleInvokeWorker(w, r, name)
				return
			}
		case "settings":
			h.handleWorkerSettings(w, r, name)
			return
		case "scaling":
			h.handleWorkerScaling(w, r, name)
			return
		case "domains":
			h.handleWorkerDomains(w, r, name, "")
			return
		case "routes":
			h.handleWorkerRoutes(w, r, name, "")
			return
		case "metrics":
			if r.Method == http.MethodGet {
				h.handleWorkerMetrics(w, r, name)
				return
			}
		case "secrets":
			switch r.Method {
			case http.MethodGet:
				h.handleListSecrets(w, r, name)
				return
			case http.MethodPut:
				h.handlePutSecretBody(w, r, name)
				return
			case http.MethodDelete:
				key := r.URL.Query().Get("key")
				if key == "" {
					key = r.URL.Query().Get("name")
				}
				if key != "" {
					h.handleDeleteSecret(w, r, name, key)
					return
				}
			}
		case "logs":
			if r.Method == http.MethodGet {
				// Support SSE directly on /logs if Accept: text/event-stream or ?stream=1,
				// otherwise return JSON history per docs/PROTOCOL.md section 6.
				if wantsSSE(r) {
					h.handleStreamLogs(w, r, name)
				} else {
					h.handleLogsHistory(w, r, name)
				}
				return
			}
		}
	}

	if len(parts) == 3 {
		switch parts[1] {
		case "secrets":
			key := parts[2]
			switch r.Method {
			case http.MethodPut:
				h.handlePutSecret(w, r, name, key)
				return
			case http.MethodDelete:
				h.handleDeleteSecret(w, r, name, key)
				return
			}
		case "logs":
			if parts[2] == "stream" && r.Method == http.MethodGet {
				h.handleStreamLogs(w, r, name)
				return
			}
		case "domains":
			if r.Method == http.MethodDelete {
				h.handleWorkerDomains(w, r, name, parts[2])
				return
			}
		case "routes":
			if r.Method == http.MethodDelete {
				h.handleWorkerRoutes(w, r, name, parts[2])
				return
			}
		}
	}

	writeJSON(w, http.StatusNotFound, map[string]any{"error": "worker route not found"})
}

func (h *Handler) routeBinding(w http.ResponseWriter, r *http.Request, rest string) {
	parts := splitPath(rest)
	if len(parts) == 0 {
		writeJSON(w, http.StatusNotFound, map[string]any{"error": "missing binding name"})
		return
	}
	id := parts[0]

	if len(parts) == 1 {
		switch r.Method {
		case http.MethodGet:
			h.handleGetBinding(w, r, id)
			return
		case http.MethodPut:
			h.handleUpsertBinding(w, r, id, http.StatusOK)
			return
		case http.MethodDelete:
			h.handleDeleteBinding(w, r, id)
			return
		}
	}

	if len(parts) == 2 && (parts[1] == "test" || parts[1] == "invoke") && r.Method == http.MethodPost {
		h.handleInvokeBinding(w, r, id)
		return
	}

	writeJSON(w, http.StatusNotFound, map[string]any{"error": "binding route not found"})
}

// --- Cluster / Health / RPC Status ---

func (h *Handler) handleHealth(w http.ResponseWriter, r *http.Request) {
	sub, _ := h.store.GetSubdomain(r.Context())
	rpcInfo := map[string]any{"connected": false}
	if h.rpc != nil && h.rpc.Configured() {
		ctx, cancel := context.WithTimeout(r.Context(), 2*time.Second)
		defer cancel()
		if ping, err := h.rpc.Ping(ctx); err == nil {
			rpcInfo = map[string]any{
				"connected":   true,
				"node":        ping.Node,
				"otp_release": ping.OTPRelease,
				"uptime_ms":   ping.UptimeMs,
			}
		}
	}

	writeJSON(w, http.StatusOK, map[string]any{
		"status":  "ok",
		"backend": h.store.BackendMode(),
		"gateway": h.cfg.DefaultWorkerdURL != "" || h.store.BackendMode() == "k8s",
		"rpc":     rpcInfo,
		"wrangler": map[string]any{
			"api_base_url": h.effectiveWranglerBaseURL(r),
			"account_id":   h.cfg.AccountID,
			"subdomain":    sub,
		},
	})
}

func (h *Handler) handleCluster(w http.ResponseWriter, r *http.Request) {
	sub, _ := h.store.GetSubdomain(r.Context())
	workers, _ := h.store.ListWorkers(r.Context())
	bindings, _ := h.mergedBindings(r.Context())

	rpcData := map[string]any{
		"connected": false,
		"routes":    []model.Route{},
	}
	if h.rpc != nil && h.rpc.Configured() {
		ctx, cancel := context.WithTimeout(r.Context(), 2*time.Second)
		defer cancel()
		if st, err := h.rpc.Status(ctx); err == nil {
			routes, _ := h.rpc.RouteList(ctx)
			if routes == nil {
				routes = []model.Route{}
			}
			rpcData = map[string]any{
				"connected": true,
				"status":    st,
				"node":      st.Node,
				"otp_release": st.OTPRelease,
				"routes":    routes,
			}
		}
	}

	writeJSON(w, http.StatusOK, map[string]any{
		"status":        "ok",
		"backend":       h.store.BackendMode(),
		"namespace":     h.cfg.WorkersNamespace,
		"worker_count":  len(workers),
		"binding_count": len(bindings),
		"rpc":           rpcData,
		"wrangler": map[string]any{
			"api_base_url":    h.effectiveWranglerBaseURL(r),
			"account_id":      h.cfg.AccountID,
			"account_name":    h.cfg.AccountName,
			"subdomain":       sub,
			"public_base_url": h.cfg.PublicBaseURL,
			"public_domain":   h.cfg.PublicDomain,
		},
	})
}

func (h *Handler) handleRPCStatus(w http.ResponseWriter, r *http.Request) {
	if h.rpc == nil || !h.rpc.Configured() {
		writeJSON(w, http.StatusOK, map[string]any{
			"connected": false,
			"status":    nil,
			"routes":    []model.Route{},
		})
		return
	}
	ctx, cancel := context.WithTimeout(r.Context(), 3*time.Second)
	defer cancel()
	st, err := h.rpc.Status(ctx)
	if err != nil {
		writeJSON(w, http.StatusOK, map[string]any{
			"connected": false,
			"error":     err.Error(),
			"status":    nil,
			"routes":    []model.Route{},
		})
		return
	}
	routes, _ := h.rpc.RouteList(ctx)
	if routes == nil {
		routes = []model.Route{}
	}
	writeJSON(w, http.StatusOK, map[string]any{
		"connected": true,
		"status":    st,
		"routes":    routes,
	})
}

// --- Workers ---

func (h *Handler) handleListWorkers(w http.ResponseWriter, r *http.Request) {
	workers, err := h.store.ListWorkers(r.Context())
	if err != nil {
		writeJSON(w, http.StatusInternalServerError, map[string]any{"error": err.Error()})
		return
	}
	out := make([]map[string]any, 0, len(workers))
	for _, wk := range workers {
		out = append(out, formatWorkerSummary(wk))
	}
	writeJSON(w, http.StatusOK, map[string]any{"workers": out})
}

func (h *Handler) handleGetWorker(w http.ResponseWriter, r *http.Request, name string) {
	wk, err := h.store.GetWorker(r.Context(), name)
	if err != nil {
		if errors.Is(err, store.ErrNotFound) {
			writeJSON(w, http.StatusNotFound, map[string]any{"error": "worker not found"})
			return
		}
		writeJSON(w, http.StatusInternalServerError, map[string]any{"error": err.Error()})
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"worker": formatWorkerDetail(wk)})
}

func (h *Handler) handleUpsertWorker(w http.ResponseWriter, r *http.Request, pathName string) {
	var body struct {
		Name               string          `json:"name"`
		Code               string          `json:"code"`
		MainModule         string          `json:"main_module"`
		Format             string          `json:"format"`
		CompatibilityDate  string          `json:"compatibility_date"`
		CompatibilityFlags []string        `json:"compatibility_flags"`
		Bindings           []model.Binding `json:"bindings"`
		Modules            []model.Module  `json:"modules"`
		Replicas           int             `json:"replicas"`
	}
	if err := json.NewDecoder(r.Body).Decode(&body); err != nil {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": "invalid JSON: " + err.Error()})
		return
	}
	name := strings.TrimSpace(pathName)
	if name == "" {
		name = strings.TrimSpace(body.Name)
	}
	if name == "" {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": "worker name is required"})
		return
	}

	mainMod := strings.TrimSpace(body.MainModule)
	if mainMod == "" {
		mainMod = "index.js"
	}
	format := strings.TrimSpace(body.Format)
	if format == "" {
		format = "esm"
	}

	modules := body.Modules
	if len(modules) == 0 {
		if body.Code == "" {
			writeJSON(w, http.StatusBadRequest, map[string]any{"error": "worker code or modules is required"})
			return
		}
		modType := "esm"
		if format == "sw" {
			modType = "cjs"
		}
		modules = []model.Module{{
			Name:        mainMod,
			Type:        modType,
			ContentType: "application/javascript+module",
			Content:     []byte(body.Code),
			Text:        body.Code,
		}}
	} else {
		for i := range modules {
			if len(modules[i].Content) == 0 && modules[i].Text != "" {
				modules[i].Content = []byte(modules[i].Text)
			}
			if modules[i].Type == "" {
				modules[i].Type = "esm"
			}
		}
	}

	req := store.UploadRequest{
		AccountID:          h.cfg.AccountID,
		Name:               name,
		Format:             format,
		MainModule:         mainMod,
		CompatibilityDate:  body.CompatibilityDate,
		CompatibilityFlags: body.CompatibilityFlags,
		Bindings:           body.Bindings,
		KeepBindings:       []string{"secret_text", "secret_key"},
		Modules:            modules,
		Replicas:           body.Replicas,
		Source:             "ui",
		AuthorEmail:        h.cfg.UserEmail,
		Annotations:        map[string]string{"workers/triggered_by": "ui"},
	}
	wk, _, _, err := h.store.PutWorkerScript(r.Context(), req)
	if err != nil {
		writeJSON(w, http.StatusInternalServerError, map[string]any{"error": err.Error()})
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"worker": formatWorkerDetail(wk)})
}

func (h *Handler) handleDeleteWorker(w http.ResponseWriter, r *http.Request, name string) {
	if err := h.store.DeleteWorker(r.Context(), name); err != nil && !errors.Is(err, store.ErrNotFound) {
		writeJSON(w, http.StatusInternalServerError, map[string]any{"error": err.Error()})
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"deleted": true})
}

func (h *Handler) handleInvokeWorker(w http.ResponseWriter, r *http.Request, name string) {
	var body struct {
		Method       string            `json:"method"`
		Path         string            `json:"path"`
		Headers      map[string]string `json:"headers"`
		Body         string            `json:"body"`
		ClientRegion string            `json:"client_region"`
		ClientCoast  string            `json:"client_coast"`
		TargetPOP    string            `json:"target_pop"`
		ViaAnycast   bool              `json:"via_anycast"`
	}
	if err := json.NewDecoder(r.Body).Decode(&body); err != nil {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": "invalid invoke payload: " + err.Error()})
		return
	}
	method := strings.ToUpper(strings.TrimSpace(body.Method))
	if method == "" {
		method = http.MethodGet
	}
	reqPath := body.Path
	if reqPath == "" {
		reqPath = "/"
	}
	if !strings.HasPrefix(reqPath, "/") {
		reqPath = "/" + reqPath
	}

	// Collect geo/Anycast routing headers from both body fields, body.Headers, and incoming request headers.
	fwdHeaders := make(map[string]string, len(body.Headers)+4)
	for _, hdr := range []string{"X-Client-Region", "X-Client-Coast", "X-Anycast-POP"} {
		if v := strings.TrimSpace(r.Header.Get(hdr)); v != "" {
			fwdHeaders[hdr] = v
		}
	}
	for k, v := range body.Headers {
		fwdHeaders[k] = v
	}
	if strings.TrimSpace(body.ClientRegion) != "" {
		fwdHeaders["X-Client-Region"] = strings.TrimSpace(body.ClientRegion)
	}
	if strings.TrimSpace(body.ClientCoast) != "" {
		fwdHeaders["X-Client-Coast"] = strings.TrimSpace(body.ClientCoast)
	}
	if strings.TrimSpace(body.TargetPOP) != "" {
		fwdHeaders["X-Anycast-POP"] = strings.TrimSpace(body.TargetPOP)
	}

	// When ANYCAST_ROUTER_URL is configured and caller asks for geo/Anycast routing (or sets X-Client-Region / X-Client-Coast / X-Anycast-POP),
	// invoke through the Anycast Edge Router so East vs West POP routing and failover can be tested live!
	hasAnycastHint := body.ViaAnycast ||
		headerPresentCI(fwdHeaders, "X-Client-Region") ||
		headerPresentCI(fwdHeaders, "X-Client-Coast") ||
		headerPresentCI(fwdHeaders, "X-Anycast-POP")

	var targetURL string
	if h.cfg.AnycastRouterURL != "" && hasAnycastHint {
		targetURL = strings.TrimRight(h.cfg.AnycastRouterURL, "/") + "/w/" + name + reqPath
	} else {
		upstream, err := h.gw.ResolveUpstream(r.Context(), name)
		if err != nil {
			if h.cfg.AnycastRouterURL != "" {
				// Fallback to Anycast router if local worker store doesn't have an upstream yet.
				targetURL = strings.TrimRight(h.cfg.AnycastRouterURL, "/") + "/w/" + name + reqPath
			} else {
				status := http.StatusBadGateway
				if errors.Is(err, gateway.ErrWorkerNotFound) {
					status = http.StatusNotFound
				} else if errors.Is(err, gateway.ErrUpstreamUnavailable) {
					status = http.StatusServiceUnavailable
				}
				writeJSON(w, status, map[string]any{"error": err.Error()})
				return
			}
		} else {
			targetURL = strings.TrimRight(upstream, "/") + reqPath
		}
	}

	var reqBody io.Reader
	if body.Body != "" {
		reqBody = bytes.NewBufferString(body.Body)
	}
	outReq, err := http.NewRequestWithContext(r.Context(), method, targetURL, reqBody)
	if err != nil {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": err.Error()})
		return
	}
	for k, v := range fwdHeaders {
		outReq.Header.Set(k, v)
	}

	start := time.Now()
	resp, err := h.httpClient.Do(outReq)
	durationMs := time.Since(start).Milliseconds()
	if err != nil {
		writeJSON(w, http.StatusBadGateway, map[string]any{
			"error":       err.Error(),
			"duration_ms": durationMs,
		})
		return
	}
	defer resp.Body.Close()

	respBytes, _ := io.ReadAll(io.LimitReader(resp.Body, 4*1024*1024))
	respHeaders := make(map[string]string, len(resp.Header))
	for k, vals := range resp.Header {
		respHeaders[k] = strings.Join(vals, ", ")
	}
	servedByPOP := resp.Header.Get("X-Served-By-POP")
	if servedByPOP == "" {
		servedByPOP = h.cfg.POPID
	}

	writeJSON(w, http.StatusOK, map[string]any{
		"status":        resp.StatusCode,
		"headers":       respHeaders,
		"body":          string(respBytes),
		"duration_ms":   durationMs,
		"served_by_pop": servedByPOP,
	})
}

// --- Secrets ---

func (h *Handler) handleListSecrets(w http.ResponseWriter, r *http.Request, name string) {
	secrets, err := h.store.ListSecrets(r.Context(), name)
	if err != nil {
		if errors.Is(err, store.ErrNotFound) {
			writeJSON(w, http.StatusNotFound, map[string]any{"error": "worker not found"})
			return
		}
		writeJSON(w, http.StatusInternalServerError, map[string]any{"error": err.Error()})
		return
	}
	if secrets == nil {
		secrets = []string{}
	}
	writeJSON(w, http.StatusOK, map[string]any{"secrets": secrets})
}

func (h *Handler) handlePutSecret(w http.ResponseWriter, r *http.Request, name, key string) {
	var body struct {
		Value string `json:"value"`
		Text  string `json:"text"`
	}
	if err := json.NewDecoder(r.Body).Decode(&body); err != nil {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": "invalid secret body"})
		return
	}
	val := body.Value
	if val == "" && body.Text != "" {
		val = body.Text
	}
	if err := h.store.PutSecret(r.Context(), name, key, val); err != nil {
		if errors.Is(err, store.ErrNotFound) {
			writeJSON(w, http.StatusNotFound, map[string]any{"error": "worker not found"})
			return
		}
		writeJSON(w, http.StatusInternalServerError, map[string]any{"error": err.Error()})
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"ok": true})
}

func (h *Handler) handlePutSecretBody(w http.ResponseWriter, r *http.Request, name string) {
	var body struct {
		Name  string `json:"name"`
		Key   string `json:"key"`
		Value string `json:"value"`
		Text  string `json:"text"`
	}
	if err := json.NewDecoder(r.Body).Decode(&body); err != nil {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": "invalid secret body"})
		return
	}
	key := strings.TrimSpace(body.Name)
	if key == "" {
		key = strings.TrimSpace(body.Key)
	}
	if key == "" {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": "secret name/key is required"})
		return
	}
	val := body.Value
	if val == "" && body.Text != "" {
		val = body.Text
	}
	if err := h.store.PutSecret(r.Context(), name, key, val); err != nil {
		if errors.Is(err, store.ErrNotFound) {
			writeJSON(w, http.StatusNotFound, map[string]any{"error": "worker not found"})
			return
		}
		writeJSON(w, http.StatusInternalServerError, map[string]any{"error": err.Error()})
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"ok": true})
}

func (h *Handler) handleDeleteSecret(w http.ResponseWriter, r *http.Request, name, key string) {
	if err := h.store.DeleteSecret(r.Context(), name, key); err != nil {
		if errors.Is(err, store.ErrNotFound) {
			writeJSON(w, http.StatusNotFound, map[string]any{"error": "worker not found"})
			return
		}
		writeJSON(w, http.StatusInternalServerError, map[string]any{"error": err.Error()})
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"deleted": true})
}

// --- Logs (History + Live SSE) ---

func (h *Handler) handleLogsHistory(w http.ResponseWriter, r *http.Request, name string) {
	limit := 50
	if raw := r.URL.Query().Get("limit"); raw != "" {
		if v, err := strconv.Atoi(raw); err == nil && v > 0 {
			limit = v
		}
	}
	var events []json.RawMessage
	if h.rpc != nil && h.rpc.Configured() {
		if rpcEvents, err := h.rpc.TailHistory(r.Context(), name, limit); err == nil && len(rpcEvents) > 0 {
			events = rpcEvents
		}
	}
	if len(events) == 0 {
		events = h.store.LocalTailHistory(name, limit)
	}
	if events == nil {
		events = []json.RawMessage{}
	}
	writeJSON(w, http.StatusOK, map[string]any{"events": events})
}

func (h *Handler) handleStreamLogs(w http.ResponseWriter, r *http.Request, name string) {
	flusher, ok := w.(http.Flusher)
	if !ok {
		writeJSON(w, http.StatusInternalServerError, map[string]any{"error": "streaming not supported"})
		return
	}

	w.Header().Set("Content-Type", "text/event-stream")
	w.Header().Set("Cache-Control", "no-cache")
	w.Header().Set("Connection", "keep-alive")
	w.Header().Set("X-Accel-Buffering", "no")
	w.WriteHeader(http.StatusOK)
	_, _ = fmt.Fprint(w, ": connected\n\n")
	flusher.Flush()

	ctx := r.Context()
	merged := make(chan json.RawMessage, 64)

	localCh := h.store.SubscribeLocalTail(ctx, name)
	go func() {
		for ev := range localCh {
			select {
			case merged <- ev:
			case <-ctx.Done():
				return
			}
		}
	}()

	if h.rpc != nil && h.rpc.Configured() {
		if rpcCh, err := h.rpc.StreamTail(ctx, name); err == nil {
			go func() {
				for ev := range rpcCh {
					select {
					case merged <- ev:
					case <-ctx.Done():
						return
					}
				}
			}()
		}
	}

	heartbeat := time.NewTicker(15 * time.Second)
	defer heartbeat.Stop()

	for {
		select {
		case <-ctx.Done():
			return
		case <-heartbeat.C:
			_, _ = fmt.Fprint(w, ": keepalive\n\n")
			flusher.Flush()
		case ev := <-merged:
			_, _ = fmt.Fprintf(w, "event: tail\ndata: %s\n\n", strings.TrimSpace(string(ev)))
			flusher.Flush()
		}
	}
}

// --- Custom Bindings ---

func (h *Handler) handleListBindings(w http.ResponseWriter, r *http.Request) {
	bindings, err := h.mergedBindings(r.Context())
	if err != nil {
		writeJSON(w, http.StatusInternalServerError, map[string]any{"error": err.Error()})
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"bindings": bindings})
}

func (h *Handler) handleGetBinding(w http.ResponseWriter, r *http.Request, id string) {
	cb, err := h.store.GetCustomBinding(r.Context(), id)
	if err != nil {
		if errors.Is(err, store.ErrNotFound) {
			writeJSON(w, http.StatusNotFound, map[string]any{"error": "binding not found"})
			return
		}
		writeJSON(w, http.StatusInternalServerError, map[string]any{"error": err.Error()})
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"binding": cb})
}

func (h *Handler) handleUpsertBinding(w http.ResponseWriter, r *http.Request, pathName string, successStatus int) {
	var body struct {
		Name          string            `json:"name"`
		Namespace     string            `json:"namespace"`
		BindingType   string            `json:"binding_type"`
		Description   string            `json:"description"`
		ProviderKind  string            `json:"provider_kind"`
		Endpoint      string            `json:"endpoint"`
		Headers       map[string]string `json:"headers"`
		DefaultConfig map[string]any    `json:"default_config"`
		Methods       []string          `json:"methods"`
		ClientShim    string            `json:"client_shim"`
		TimeoutMs     int               `json:"timeout_ms"`
	}
	if err := json.NewDecoder(r.Body).Decode(&body); err != nil {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": "invalid binding JSON: " + err.Error()})
		return
	}
	name := strings.TrimSpace(pathName)
	if name == "" {
		name = strings.TrimSpace(body.Name)
	}
	if name == "" || strings.TrimSpace(body.BindingType) == "" || strings.TrimSpace(body.ProviderKind) == "" {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": "name, binding_type, and provider_kind are required"})
		return
	}

	cb := &model.CustomBinding{
		Name:          name,
		Namespace:     body.Namespace,
		BindingType:   strings.TrimSpace(body.BindingType),
		Description:   body.Description,
		ProviderKind:  strings.TrimSpace(body.ProviderKind),
		Endpoint:      strings.TrimSpace(body.Endpoint),
		Headers:       body.Headers,
		DefaultConfig: body.DefaultConfig,
		Methods:       body.Methods,
		ClientShim:    body.ClientShim,
		TimeoutMs:     body.TimeoutMs,
	}
	saved, err := h.store.UpsertCustomBinding(r.Context(), cb)
	if err != nil {
		writeJSON(w, http.StatusInternalServerError, map[string]any{"error": err.Error()})
		return
	}
	writeJSON(w, successStatus, map[string]any{"binding": saved})
}

func (h *Handler) handleDeleteBinding(w http.ResponseWriter, r *http.Request, name string) {
	if err := h.store.DeleteCustomBinding(r.Context(), name); err != nil {
		if errors.Is(err, store.ErrNotFound) {
			writeJSON(w, http.StatusNotFound, map[string]any{"error": "binding not found"})
			return
		}
		writeJSON(w, http.StatusInternalServerError, map[string]any{"error": err.Error()})
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"deleted": true})
}

func (h *Handler) handleInvokeBinding(w http.ResponseWriter, r *http.Request, id string) {
	var body struct {
		Method string         `json:"method"`
		Args   []any          `json:"args"`
		Config map[string]any `json:"config"`
		Worker string         `json:"worker"`
	}
	if err := json.NewDecoder(r.Body).Decode(&body); err != nil {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": "invalid invoke JSON: " + err.Error()})
		return
	}
	if strings.TrimSpace(body.Method) == "" {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": "method is required"})
		return
	}

	bindingType := id
	namespace := h.cfg.WorkersNamespace
	mergedCfg := map[string]any{}
	if cb, err := h.store.GetCustomBinding(r.Context(), id); err == nil && cb != nil {
		bindingType = cb.BindingType
		if cb.Namespace != "" {
			namespace = cb.Namespace
		}
		for k, v := range cb.DefaultConfig {
			mergedCfg[k] = v
		}
	}
	for k, v := range body.Config {
		mergedCfg[k] = v
	}

	if h.rpc == nil || !h.rpc.Configured() {
		writeJSON(w, http.StatusServiceUnavailable, map[string]any{
			"ok":    false,
			"error": "erlang rpc is not configured",
		})
		return
	}

	worker := body.Worker
	if worker == "" {
		worker = "ui-tester"
	}

	start := time.Now()
	res, err := h.rpc.BindingInvoke(r.Context(), rpcclient.BindingInvokeRequest{
		Worker:      worker,
		Namespace:   namespace,
		BindingType: bindingType,
		BindingName: strings.ToUpper(strings.ReplaceAll(bindingType, "-", "_")),
		Config:      mergedCfg,
		Method:      body.Method,
		Args:        body.Args,
	})
	durationMs := time.Since(start).Milliseconds()
	if err != nil {
		writeJSON(w, http.StatusOK, map[string]any{
			"ok":          false,
			"error":       err.Error(),
			"duration_ms": durationMs,
		})
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{
		"ok":          true,
		"result":      res,
		"duration_ms": durationMs,
	})
}

func (h *Handler) mergedBindings(ctx context.Context) ([]*model.CustomBinding, error) {
	stored, err := h.store.ListCustomBindings(ctx)
	if err != nil {
		return nil, err
	}
	byType := make(map[string]*model.CustomBinding, len(stored))
	for _, b := range stored {
		cp := *b
		byType[cp.BindingType] = &cp
	}

	if h.rpc != nil && h.rpc.Configured() {
		rpcCtx, cancel := context.WithTimeout(ctx, 2*time.Second)
		defer cancel()
		if rpcList, err := h.rpc.BindingList(rpcCtx, ""); err == nil {
			for _, rb := range rpcList {
				if existing, ok := byType[rb.BindingType]; ok {
					existing.Registered = true
					if len(existing.Methods) == 0 && len(rb.Methods) > 0 {
						existing.Methods = rb.Methods
					}
					continue
				}
				byType[rb.BindingType] = &model.CustomBinding{
					Name:         strings.ReplaceAll(rb.BindingType, "_", "-"),
					Namespace:    rb.Namespace,
					BindingType:  rb.BindingType,
					Description:  rb.Description,
					ProviderKind: rb.ProviderKind,
					Endpoint:     rb.Endpoint,
					Methods:      rb.Methods,
					Registered:   true,
					Builtin:      rb.Builtin,
					Phase:        "Ready",
				}
			}
		}
	}

	out := make([]*model.CustomBinding, 0, len(byType))
	for _, b := range byType {
		if b.Methods == nil {
			b.Methods = []string{}
		}
		out = append(out, b)
	}
	sort.Slice(out, func(i, j int) bool { return out[i].Name < out[j].Name })
	return out, nil
}

// --- Static UI SPA Handler ---

// StaticUIHandler serves built React/Vite assets from distDir with SPA index.html fallback.
func StaticUIHandler(distDir string) http.Handler {
	if distDir == "" {
		return http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
			writeJSON(w, http.StatusOK, map[string]any{
				"service": "workerd-api",
				"message": "UI_DIST_DIR is not configured; API is available at /client/v4/* and /api/v1/*",
			})
		})
	}
	cleanRoot := filepath.Clean(distDir)
	fsHandler := http.FileServer(http.Dir(cleanRoot))
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		reqPath := filepath.Clean("/" + r.URL.Path)
		fullPath := filepath.Join(cleanRoot, strings.TrimPrefix(reqPath, "/"))
		if info, err := os.Stat(fullPath); err == nil && !info.IsDir() {
			fsHandler.ServeHTTP(w, r)
			return
		}
		// SPA fallback to index.html
		indexPath := filepath.Join(cleanRoot, "index.html")
		if _, err := os.Stat(indexPath); err == nil {
			http.ServeFile(w, r, indexPath)
			return
		}
		writeJSON(w, http.StatusNotFound, map[string]any{"error": "UI assets not found in " + distDir})
	})
}

// --- Helpers ---

func formatWorkerSummary(wk *model.Worker) map[string]any {
	bindings := wk.Bindings
	if bindings == nil {
		bindings = []model.Binding{}
	}
	secrets := wk.SecretNames
	if secrets == nil {
		secrets = []string{}
	}
	customDomains := wk.CustomDomains
	if customDomains == nil {
		customDomains = []model.CustomDomain{}
	}
	routes := wk.Routes
	if routes == nil {
		routes = []model.CustomRoute{}
	}
	return map[string]any{
		"name":                wk.Name,
		"namespace":           wk.Namespace,
		"format":              wk.Format,
		"main_module":         wk.MainModule,
		"compatibility_date":  wk.CompatibilityDate,
		"compatibility_flags": wk.CompatibilityFlags,
		"placement":           wk.Placement,
		"usage_model":         wk.UsageModel,
		"scaling":             wk.Scaling,
		"phase":               wk.Phase,
		"replicas":            wk.Replicas,
		"ready_replicas":      wk.ReadyReplicas,
		"active_version_id":   wk.ActiveVersionID,
		"service_url":         wk.ServiceURL,
		"public_url":          wk.PublicURL,
		"bindings":            bindings,
		"secret_names":        secrets,
		"custom_domains":      customDomains,
		"routes":              routes,
		"updated_at":          wk.UpdatedAt.UTC().Format(time.RFC3339),
	}
}

func formatWorkerDetail(wk *model.Worker) map[string]any {
	out := formatWorkerSummary(wk)
	mods := make([]map[string]any, 0, len(wk.Modules))
	for _, m := range wk.Modules {
		content := m.Text
		if content == "" && !m.IsBinary() {
			content = string(m.Content)
		}
		mods = append(mods, map[string]any{
			"name":    m.Name,
			"type":    m.Type,
			"content": content,
		})
	}
	out["modules"] = mods
	if wk.Versions == nil {
		out["versions"] = []model.WorkerVersion{}
	} else {
		out["versions"] = wk.Versions
	}
	if wk.Deployments == nil {
		out["deployments"] = []model.WorkerDeployment{}
	} else {
		out["deployments"] = wk.Deployments
	}
	return out
}

func (h *Handler) effectiveWranglerBaseURL(r *http.Request) string {
	if r != nil {
		if xfh := strings.TrimSpace(r.Header.Get("X-Forwarded-Host")); xfh != "" {
			if idx := strings.IndexByte(xfh, ','); idx >= 0 {
				xfh = strings.TrimSpace(xfh[:idx])
			}
			if xfh != "" {
				scheme := "http"
				if r.TLS != nil || strings.EqualFold(r.Header.Get("X-Forwarded-Proto"), "https") {
					scheme = "https"
				}
				return scheme + "://" + xfh + "/client/v4"
			}
		}
	}
	if strings.TrimSpace(h.cfg.PublicBaseURL) != "" {
		return h.cfg.WranglerAPIBaseURL()
	}
	if r != nil && r.Host != "" {
		scheme := "http"
		if r.TLS != nil || strings.EqualFold(r.Header.Get("X-Forwarded-Proto"), "https") {
			scheme = "https"
		}
		return scheme + "://" + r.Host + "/client/v4"
	}
	return h.cfg.WranglerAPIBaseURL()
}

func wantsSSE(r *http.Request) bool {
	if strings.Contains(strings.ToLower(r.Header.Get("Accept")), "text/event-stream") {
		return true
	}
	q := strings.ToLower(r.URL.Query().Get("stream"))
	return q == "1" || q == "true"
}

func headerPresentCI(m map[string]string, key string) bool {
	for k, v := range m {
		if strings.EqualFold(k, key) && strings.TrimSpace(v) != "" {
			return true
		}
	}
	return false
}

func setCORSHeaders(w http.ResponseWriter) {
	w.Header().Set("Access-Control-Allow-Origin", "*")
	w.Header().Set("Access-Control-Allow-Methods", "GET, POST, PUT, PATCH, DELETE, OPTIONS")
	w.Header().Set("Access-Control-Allow-Headers", "Authorization, Content-Type, Accept, X-Client-Region, X-Client-Coast, X-Anycast-POP")
	w.Header().Set("Access-Control-Expose-Headers", "X-Anycast-IP, X-Served-By-POP, X-POP-Region, X-Ingress-Role, X-Anycast-Failover, X-Edge-RTT-Ms")
}

func writeJSON(w http.ResponseWriter, status int, payload any) {
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(status)
	_ = json.NewEncoder(w).Encode(payload)
}

func splitPath(p string) []string {
	trimmed := strings.Trim(p, "/")
	if trimmed == "" {
		return nil
	}
	return strings.Split(trimmed, "/")
}
