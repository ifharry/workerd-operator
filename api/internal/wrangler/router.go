package wrangler

import (
	"context"
	"encoding/json"
	"net/http"
	"strings"

	"github.com/ifharry/workerd-operator/api/internal/auth"
	"github.com/ifharry/workerd-operator/api/internal/config"
	"github.com/ifharry/workerd-operator/api/internal/rpcclient"
	"github.com/ifharry/workerd-operator/api/internal/store"
)

type principalCtxKey struct{}

// Cloudflare v4 numeric error codes that drive Wrangler CLI control flow
// (see docs/WRANGLER_API_SPEC.md section 2.2).
const (
	ErrCodeInvalidUserToken   = 1000
	ErrCodeUnauthorized       = 10000
	ErrCodeR2BucketNotFound   = 10006
	ErrCodeWorkerNotFound     = 10007
	ErrCodeScriptValidation   = 10021
	ErrCodeSubdomainTaken     = 10031
	ErrCodeSubdomainAvailable = 10032
)

// APIError is an individual error entry in the Cloudflare v4 JSON envelope.
type APIError struct {
	Code    int    `json:"code"`
	Message string `json:"message"`
}

// ResultInfo carries pagination metadata for Cloudflare v4 list endpoints.
type ResultInfo struct {
	Page       int `json:"page"`
	PerPage    int `json:"per_page"`
	Count      int `json:"count"`
	TotalCount int `json:"total_count"`
}

// Envelope is the exact Cloudflare v4 JSON response wrapper required by Wrangler.
type Envelope struct {
	Success    bool        `json:"success"`
	Errors     []APIError  `json:"errors"`
	Messages   []any       `json:"messages"`
	Result     any         `json:"result"`
	ResultInfo *ResultInfo `json:"result_info,omitempty"`
}

// Handler serves the Wrangler v4-compatible Cloudflare API under /client/v4/*
// and the unmasked-frame-tolerant tail WebSocket handler under /ws/tail/:id and /client/v4/tails/:id.
type Handler struct {
	cfg   config.Config
	store store.Store
	rpc   *rpcclient.Client
	auth  *auth.Manager
}

// NewHandler creates a new Wrangler API handler.
func NewHandler(cfg config.Config, st store.Store, rpc *rpcclient.Client, authMgr *auth.Manager) *Handler {
	return &Handler{
		cfg:   cfg,
		store: st,
		rpc:   rpc,
		auth:  authMgr,
	}
}

// ServeHTTP routes requests under /client/v4/* (prefix may already be stripped or present).
func (h *Handler) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	path := r.URL.Path
	if strings.HasPrefix(path, "/client/v4") {
		path = strings.TrimPrefix(path, "/client/v4")
		if path == "" {
			path = "/"
		}
	}

	// WebSocket tail upgrade endpoint (auth is in tail session ID, no Bearer header sent by Node ws)
	if strings.HasPrefix(path, "/tails/") && isWebSocketUpgrade(r) {
		tailID := strings.TrimPrefix(path, "/tails/")
		h.HandleTailWebSocket(w, r, tailID)
		return
	}

	// Authenticate HTTP API requests (supports static API_TOKEN, PATs, and OAuth tokens)
	principal, ok := h.checkAuth(w, r, path)
	if !ok {
		return
	}
	if principal != nil {
		r = r.WithContext(context.WithValue(r.Context(), principalCtxKey{}, principal))
	}

	// 1. Auth, User, Accounts, Memberships
	switch {
	case path == "/user/tokens/verify" && r.Method == http.MethodGet:
		h.handleTokenVerify(w, r)
		return
	case path == "/user" && r.Method == http.MethodGet:
		h.handleGetUser(w, r)
		return
	case path == "/accounts" && r.Method == http.MethodGet:
		h.handleListAccounts(w, r)
		return
	case path == "/memberships" && r.Method == http.MethodGet:
		h.handleListMemberships(w, r)
		return
	}

	// 2. Account-scoped routes: /accounts/:accountId/...
	if strings.HasPrefix(path, "/accounts/") {
		rest := strings.TrimPrefix(path, "/accounts/")
		parts := splitPath(rest)
		if len(parts) < 2 {
			writeError(w, http.StatusNotFound, ErrCodeUnauthorized, "unhandled route: "+path)
			return
		}
		accountID := parts[0]
		sub := parts[1:]
		h.routeAccount(w, r, accountID, sub)
		return
	}

	// 3. Zone-scoped routes: /zones/:zoneId/workers/routes...
	if strings.HasPrefix(path, "/zones/") {
		rest := strings.TrimPrefix(path, "/zones/")
		parts := splitPath(rest)
		if len(parts) < 2 {
			writeError(w, http.StatusNotFound, ErrCodeUnauthorized, "unhandled zone route: "+path)
			return
		}
		h.routeZones(w, r, parts[0], parts[1:])
		return
	}

	writeError(w, http.StatusNotFound, ErrCodeUnauthorized, "unhandled wrangler route: "+r.Method+" "+path)
}

func (h *Handler) routeAccount(w http.ResponseWriter, r *http.Request, accountID string, sub []string) {
	// /accounts/:a/workers/...
	if len(sub) >= 2 && sub[0] == "workers" {
		switch sub[1] {
		case "subdomain":
			if len(sub) == 2 {
				switch r.Method {
				case http.MethodGet:
					h.handleGetAccountSubdomain(w, r)
					return
				case http.MethodPut, http.MethodPost:
					h.handleSetAccountSubdomain(w, r)
					return
				}
			}
		case "subdomains":
			if len(sub) == 3 && r.Method == http.MethodGet {
				// Report requested subdomain available (10032) if different from current.
				cur, _ := h.store.GetSubdomain(r.Context())
				if cur == sub[2] {
					writeError(w, http.StatusConflict, ErrCodeSubdomainTaken, "subdomain unavailable")
					return
				}
				writeError(w, http.StatusNotFound, ErrCodeSubdomainAvailable, "subdomain available")
				return
			}
		case "services":
			if len(sub) == 3 {
				scriptName := sub[2]
				switch r.Method {
				case http.MethodGet:
					h.handleGetService(w, r, scriptName)
					return
				case http.MethodDelete:
					h.handleDeleteWorker(w, r, scriptName)
					return
				}
			}
		case "workers":
			if len(sub) == 3 && r.Method == http.MethodGet {
				h.handleGetWorkerInfo(w, r, sub[2])
				return
			}
		case "tails":
			// GET /accounts/:a/workers/tails/by-consumer/:w
			if len(sub) == 4 && sub[2] == "by-consumer" && r.Method == http.MethodGet {
				writeJSON(w, http.StatusOK, []any{}, nil)
				return
			}
		case "durable_objects":
			if len(sub) >= 3 && sub[2] == "namespaces" {
				h.routeDurableObjects(w, r, sub[3:])
				return
			}
		case "assets":
			if len(sub) == 3 && sub[2] == "upload" && r.Method == http.MethodPost {
				h.handleAssetsUpload(w, r)
				return
			}
		case "domains":
			h.routeWorkerDomains(w, r, sub[2:])
			return
		case "scripts":
			if len(sub) == 2 && r.Method == http.MethodGet {
				h.handleListScripts(w, r)
				return
			}
			if len(sub) >= 3 {
				scriptName := sub[2]
				h.routeScript(w, r, accountID, scriptName, sub[3:])
				return
			}
		}
	}

	// /accounts/:a/storage/kv/namespaces...
	if len(sub) >= 3 && sub[0] == "storage" && sub[1] == "kv" && sub[2] == "namespaces" {
		h.routeKV(w, r, sub[3:])
		return
	}

	// /accounts/:a/r2/buckets...
	if len(sub) >= 2 && sub[0] == "r2" && sub[1] == "buckets" {
		h.routeR2(w, r, sub[2:])
		return
	}

	// /accounts/:a/d1/database...
	if len(sub) >= 2 && sub[0] == "d1" && sub[1] == "database" {
		h.routeD1(w, r, sub[2:])
		return
	}

	// /accounts/:a/queues...
	if len(sub) >= 1 && sub[0] == "queues" {
		h.routeQueues(w, r, sub[1:])
		return
	}

	writeError(w, http.StatusNotFound, ErrCodeUnauthorized, "unhandled account route: "+r.Method+" /accounts/"+accountID+"/"+strings.Join(sub, "/"))
}

func (h *Handler) routeScript(w http.ResponseWriter, r *http.Request, accountID, scriptName string, rest []string) {
	// /scripts/:w
	if len(rest) == 0 {
		switch r.Method {
		case http.MethodPut:
			h.handlePutScript(w, r, accountID, scriptName)
			return
		case http.MethodDelete:
			h.handleDeleteWorker(w, r, scriptName)
			return
		}
	}

	if len(rest) == 1 {
		switch rest[0] {
		case "versions":
			switch r.Method {
			case http.MethodGet:
				h.handleListVersions(w, r, scriptName)
				return
			case http.MethodPost:
				h.handleCreateVersion(w, r, accountID, scriptName)
				return
			}
		case "deployments":
			switch r.Method {
			case http.MethodGet:
				h.handleListDeployments(w, r, scriptName)
				return
			case http.MethodPost:
				h.handleCreateDeployment(w, r, scriptName)
				return
			}
		case "script-settings":
			if r.Method == http.MethodPatch {
				h.handlePatchScriptSettings(w, r, scriptName)
				return
			}
		case "settings":
			if r.Method == http.MethodGet {
				h.handleGetScriptSettings(w, r, scriptName)
				return
			}
		case "subdomain":
			switch r.Method {
			case http.MethodGet:
				h.handleGetWorkerSubdomain(w, r, scriptName)
				return
			case http.MethodPost:
				h.handleSetWorkerSubdomain(w, r, scriptName)
				return
			}
		case "secrets":
			switch r.Method {
			case http.MethodGet:
				h.handleListSecrets(w, r, scriptName)
				return
			case http.MethodPut:
				h.handlePutSecret(w, r, scriptName)
				return
			}
		case "secrets-bulk":
			if r.Method == http.MethodPatch {
				h.handlePatchSecretsBulk(w, r, scriptName)
				return
			}
		case "references":
			if r.Method == http.MethodGet {
				h.handleGetReferences(w, r, scriptName)
				return
			}
		case "tails":
			if r.Method == http.MethodPost {
				h.handleCreateTail(w, r, accountID, scriptName)
				return
			}
		case "schedules":
			switch r.Method {
			case http.MethodGet:
				h.handleGetSchedules(w, r, scriptName)
				return
			case http.MethodPut:
				h.handlePutSchedules(w, r, scriptName)
				return
			}
		case "assets-upload-session":
			if r.Method == http.MethodPost {
				h.handleAssetsUploadSession(w, r, scriptName)
				return
			}
		}
	}

	if len(rest) == 2 {
		switch rest[0] {
		case "versions":
			if r.Method == http.MethodGet {
				h.handleGetVersion(w, r, scriptName, rest[1])
				return
			}
		case "secrets":
			if r.Method == http.MethodDelete {
				h.handleDeleteSecret(w, r, scriptName, rest[1])
				return
			}
		case "tails":
			if r.Method == http.MethodDelete {
				h.handleDeleteTail(w, r, scriptName, rest[1])
				return
			}
		}
	}

	writeError(w, http.StatusNotFound, ErrCodeUnauthorized, "unhandled script route: "+r.Method+" /scripts/"+scriptName+"/"+strings.Join(rest, "/"))
}

func (h *Handler) checkAuth(w http.ResponseWriter, r *http.Request, path string) (*auth.Principal, bool) {
	if h.auth != nil {
		if p, ok := h.auth.AuthenticateRequest(r); ok {
			return p, true
		}
	}
	if h.cfg.APIToken == "" && (h.auth == nil || h.auth.AuthMode() == "disabled") {
		return nil, true
	}
	// Fallback direct API_TOKEN check if auth manager wasn't wired
	if h.auth == nil {
		authHeader := strings.TrimSpace(r.Header.Get("Authorization"))
		if strings.HasPrefix(strings.ToLower(authHeader), "bearer ") {
			tok := strings.TrimSpace(authHeader[len("bearer "):])
			if tok == h.cfg.APIToken {
				return nil, true
			}
		}
		if key := strings.TrimSpace(r.Header.Get("X-Auth-Key")); key != "" && key == h.cfg.APIToken {
			return nil, true
		}
	}
	if path == "/user/tokens/verify" {
		writeError(w, http.StatusUnauthorized, ErrCodeInvalidUserToken, "Invalid API Token")
		return nil, false
	}
	writeError(w, http.StatusUnauthorized, ErrCodeUnauthorized, "Authentication error")
	return nil, false
}

func principalFromRequest(r *http.Request) *auth.Principal {
	p, _ := r.Context().Value(principalCtxKey{}).(*auth.Principal)
	return p
}

func writeJSON(w http.ResponseWriter, status int, result any, info *ResultInfo) {
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(status)
	_ = json.NewEncoder(w).Encode(Envelope{
		Success:    status >= 200 && status < 300,
		Errors:     []APIError{},
		Messages:   []any{},
		Result:     result,
		ResultInfo: info,
	})
}

func writeError(w http.ResponseWriter, status int, code int, message string) {
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(status)
	_ = json.NewEncoder(w).Encode(Envelope{
		Success:  false,
		Errors:   []APIError{{Code: code, Message: message}},
		Messages: []any{},
		Result:   nil,
	})
}

func splitPath(p string) []string {
	trimmed := strings.Trim(p, "/")
	if trimmed == "" {
		return nil
	}
	return strings.Split(trimmed, "/")
}
