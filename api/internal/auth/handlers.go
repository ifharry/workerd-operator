package auth

import (
	"encoding/json"
	"net/http"
	"strings"
)

// HandleAPI routes /api/v1/auth/* endpoints per docs/PROTOCOL.md section 9.2.
func (m *Manager) HandleAPI(w http.ResponseWriter, r *http.Request) {
	setCORSHeaders(w)
	if r.Method == http.MethodOptions {
		w.WriteHeader(http.StatusNoContent)
		return
	}

	sub := strings.TrimPrefix(r.URL.Path, "/api/v1/auth")
	switch {
	case sub == "/providers" && r.Method == http.MethodGet:
		m.handleProviders(w, r)
		return
	case sub == "/me" && r.Method == http.MethodGet:
		m.handleMe(w, r)
		return
	case sub == "/login" && r.Method == http.MethodPost:
		m.handleLocalLogin(w, r)
		return
	case sub == "/logout" && r.Method == http.MethodPost:
		m.ClearSession(w, r)
		writeJSON(w, http.StatusOK, map[string]any{"ok": true})
		return
	case sub == "/users":
		switch r.Method {
		case http.MethodGet:
			m.handleListUsers(w, r)
			return
		case http.MethodPost:
			m.handleCreateUser(w, r)
			return
		}
	case strings.HasPrefix(sub, "/users/"):
		id := strings.TrimPrefix(sub, "/users/")
		switch r.Method {
		case http.MethodPatch, http.MethodPut:
			m.handleUpdateUser(w, r, id)
			return
		case http.MethodDelete:
			m.handleDeleteUser(w, r, id)
			return
		}
	case sub == "/tokens":
		switch r.Method {
		case http.MethodGet:
			m.handleListTokens(w, r)
			return
		case http.MethodPost:
			m.handleCreateToken(w, r)
			return
		}
	case strings.HasPrefix(sub, "/tokens/"):
		id := strings.TrimPrefix(sub, "/tokens/")
		if r.Method == http.MethodDelete {
			m.handleDeleteToken(w, r, id)
			return
		}
	}

	writeJSON(w, http.StatusNotFound, map[string]any{"error": "auth route not found"})
}

func (m *Manager) handleProviders(w http.ResponseWriter, r *http.Request) {
	base := strings.TrimRight(m.cfg.PublicBaseURL, "/")
	if r != nil {
		scheme := "http"
		if r.TLS != nil || strings.EqualFold(r.Header.Get("X-Forwarded-Proto"), "https") {
			scheme = "https"
		}
		if xfh := strings.TrimSpace(r.Header.Get("X-Forwarded-Host")); xfh != "" {
			if idx := strings.IndexByte(xfh, ','); idx >= 0 {
				xfh = strings.TrimSpace(xfh[:idx])
			}
			if xfh != "" {
				base = scheme + "://" + xfh
			}
		} else if base == "" && r.Host != "" {
			base = scheme + "://" + r.Host
		}
	}

	writeJSON(w, http.StatusOK, map[string]any{
		"auth_mode":    m.AuthMode(),
		"auth_enabled": m.AuthEnabled(),
		"local":        true,
		"oidc": map[string]any{
			"enabled":   m.cfg.OIDCEnabled,
			"name":      m.cfg.OIDCName,
			"login_url": "/auth/oidc/login",
		},
		"saml": map[string]any{
			"enabled":      m.cfg.SAMLEnabled,
			"name":         m.cfg.SAMLName,
			"login_url":    "/auth/saml/login",
			"metadata_url": "/auth/saml/metadata",
		},
		"wrangler_oauth": map[string]any{
			"auth_url":   base + "/oauth2/auth",
			"token_url":  base + "/oauth2/token",
			"revoke_url": base + "/oauth2/revoke",
		},
	})
}

func (m *Manager) handleMe(w http.ResponseWriter, r *http.Request) {
	p, ok := m.AuthenticateRequest(r)
	if !ok {
		writeJSON(w, http.StatusOK, map[string]any{
			"authenticated": false,
			"auth_mode":     m.AuthMode(),
			"auth_enabled":  m.AuthEnabled(),
			"user":          nil,
		})
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{
		"authenticated": true,
		"auth_mode":     m.AuthMode(),
		"auth_enabled":  m.AuthEnabled(),
		"auth_type":     p.AuthType,
		"user":          p.User,
	})
}

func (m *Manager) handleLocalLogin(w http.ResponseWriter, r *http.Request) {
	var body struct {
		Username string `json:"username"`
		Password string `json:"password"`
	}
	if err := json.NewDecoder(r.Body).Decode(&body); err != nil {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": "invalid JSON body"})
		return
	}
	u, ok := m.AuthenticateLocal(body.Username, body.Password)
	if !ok {
		writeJSON(w, http.StatusUnauthorized, map[string]any{"error": "invalid username or password"})
		return
	}
	m.CreateSession(w, r, *u)
	writeJSON(w, http.StatusOK, map[string]any{"user": u})
}

func (m *Manager) requireAdminOrOptional(w http.ResponseWriter, r *http.Request) (*Principal, bool) {
	p, ok := m.AuthenticateRequest(r)
	if !ok {
		if m.AuthMode() == "disabled" || m.AuthMode() == "optional" {
			return m.staticAdminPrincipal("optional"), true
		}
		writeJSON(w, http.StatusUnauthorized, map[string]any{"error": "authentication required"})
		return nil, false
	}
	if p.User.Role != RoleAdmin {
		writeJSON(w, http.StatusForbidden, map[string]any{"error": "admin role required"})
		return nil, false
	}
	return p, true
}

func (m *Manager) requireAuthenticatedOrOptional(w http.ResponseWriter, r *http.Request) (*Principal, bool) {
	p, ok := m.AuthenticateRequest(r)
	if !ok {
		if m.AuthMode() == "disabled" || m.AuthMode() == "optional" {
			return m.staticAdminPrincipal("optional"), true
		}
		writeJSON(w, http.StatusUnauthorized, map[string]any{"error": "authentication required"})
		return nil, false
	}
	return p, true
}

func (m *Manager) handleListUsers(w http.ResponseWriter, r *http.Request) {
	if _, ok := m.requireAdminOrOptional(w, r); !ok {
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"users": m.ListUsers()})
}

func (m *Manager) handleCreateUser(w http.ResponseWriter, r *http.Request) {
	if _, ok := m.requireAdminOrOptional(w, r); !ok {
		return
	}
	var body struct {
		Username    string `json:"username"`
		Email       string `json:"email"`
		DisplayName string `json:"display_name"`
		Password    string `json:"password"`
		Role        string `json:"role"`
	}
	if err := json.NewDecoder(r.Body).Decode(&body); err != nil {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": "invalid JSON body"})
		return
	}
	u, err := m.CreateLocalUser(body.Username, body.Email, body.DisplayName, body.Password, body.Role)
	if err != nil {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": err.Error()})
		return
	}
	writeJSON(w, http.StatusCreated, map[string]any{"user": u})
}

func (m *Manager) handleUpdateUser(w http.ResponseWriter, r *http.Request, id string) {
	if _, ok := m.requireAdminOrOptional(w, r); !ok {
		return
	}
	var body struct {
		DisplayName *string `json:"display_name"`
		Role        *string `json:"role"`
		Password    *string `json:"password"`
	}
	if err := json.NewDecoder(r.Body).Decode(&body); err != nil {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": "invalid JSON body"})
		return
	}
	u, err := m.UpdateUser(id, body.DisplayName, body.Role, body.Password)
	if err != nil {
		writeJSON(w, http.StatusNotFound, map[string]any{"error": err.Error()})
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"user": u})
}

func (m *Manager) handleDeleteUser(w http.ResponseWriter, r *http.Request, id string) {
	if _, ok := m.requireAdminOrOptional(w, r); !ok {
		return
	}
	if err := m.DeleteUser(id); err != nil {
		writeJSON(w, http.StatusNotFound, map[string]any{"error": err.Error()})
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"deleted": true})
}

func (m *Manager) handleListTokens(w http.ResponseWriter, r *http.Request) {
	p, ok := m.requireAuthenticatedOrOptional(w, r)
	if !ok {
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{
		"tokens": m.ListPersonalTokens(p.User.ID, p.User.Role == RoleAdmin),
	})
}

func (m *Manager) handleCreateToken(w http.ResponseWriter, r *http.Request) {
	p, ok := m.requireAuthenticatedOrOptional(w, r)
	if !ok {
		return
	}
	var body struct {
		Name          string `json:"name"`
		ExpiresInDays int    `json:"expires_in_days"`
	}
	if err := json.NewDecoder(r.Body).Decode(&body); err != nil {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": "invalid JSON body"})
		return
	}
	pat, secret, err := m.CreatePersonalToken(p.User, body.Name, body.ExpiresInDays)
	if err != nil {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": err.Error()})
		return
	}
	writeJSON(w, http.StatusCreated, map[string]any{
		"token":  pat,
		"secret": secret,
	})
}

func (m *Manager) handleDeleteToken(w http.ResponseWriter, r *http.Request, id string) {
	p, ok := m.requireAuthenticatedOrOptional(w, r)
	if !ok {
		return
	}
	if err := m.DeletePersonalToken(id, p.User.ID, p.User.Role == RoleAdmin); err != nil {
		status := http.StatusNotFound
		if err.Error() == "forbidden" {
			status = http.StatusForbidden
		}
		writeJSON(w, status, map[string]any{"error": err.Error()})
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"deleted": true})
}

func setCORSHeaders(w http.ResponseWriter) {
	w.Header().Set("Access-Control-Allow-Origin", "*")
	w.Header().Set("Access-Control-Allow-Methods", "GET, POST, PUT, PATCH, DELETE, OPTIONS")
	w.Header().Set("Access-Control-Allow-Headers", "Authorization, Content-Type, Accept")
}

func writeJSON(w http.ResponseWriter, status int, payload any) {
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(status)
	_ = json.NewEncoder(w).Encode(payload)
}
