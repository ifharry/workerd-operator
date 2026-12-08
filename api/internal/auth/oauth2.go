package auth

import (
	"crypto/sha256"
	"crypto/subtle"
	"encoding/base64"
	"encoding/json"
	"fmt"
	"html"
	"net/http"
	"net/url"
	"os"
	"path/filepath"
	"strings"
	"time"
)

const (
	oauthPendingTTL = 10 * time.Minute
	oauthCodeTTL    = 5 * time.Minute
	oauthAccessTTL  = 1 * time.Hour
	oauthRefreshTTL = 30 * 24 * time.Hour
)

// HandleOAuth2 routes /oauth2/auth, /oauth2/consent, /oauth2/token, /oauth2/revoke.
func (m *Manager) HandleOAuth2(w http.ResponseWriter, r *http.Request) {
	setCORSHeaders(w)
	if r.Method == http.MethodOptions {
		w.WriteHeader(http.StatusNoContent)
		return
	}

	switch r.URL.Path {
	case "/oauth2/auth":
		switch r.Method {
		case http.MethodGet:
			m.handleOAuthAuthorizeGET(w, r)
			return
		case http.MethodPost:
			m.handleOAuthConsentPOST(w, r)
			return
		}
	case "/oauth2/consent":
		switch r.Method {
		case http.MethodGet:
			m.handleOAuthConsentGET(w, r)
			return
		case http.MethodPost:
			m.handleOAuthConsentPOST(w, r)
			return
		}
	case "/oauth2/token":
		if r.Method == http.MethodPost {
			m.handleOAuthToken(w, r)
			return
		}
	case "/oauth2/revoke":
		if r.Method == http.MethodPost {
			m.handleOAuthRevoke(w, r)
			return
		}
	}

	writeJSON(w, http.StatusNotFound, map[string]any{"error": "not_found"})
}

func (m *Manager) handleOAuthAuthorizeGET(w http.ResponseWriter, r *http.Request) {
	q := r.URL.Query()
	responseType := q.Get("response_type")
	clientID := q.Get("client_id")
	redirectURI := q.Get("redirect_uri")
	scope := q.Get("scope")
	state := q.Get("state")
	codeChallenge := q.Get("code_challenge")
	codeChallengeMethod := q.Get("code_challenge_method")

	if responseType != "code" {
		writeOAuthError(w, http.StatusBadRequest, "unsupported_response_type", "only response_type=code is supported")
		return
	}
	if !m.isAllowedClientID(clientID) {
		writeOAuthError(w, http.StatusBadRequest, "invalid_client", "unrecognized client_id")
		return
	}
	if !isAllowedRedirectURI(redirectURI) {
		writeOAuthError(w, http.StatusBadRequest, "invalid_request", "redirect_uri must be a localhost loopback URL")
		return
	}
	if codeChallenge == "" || (codeChallengeMethod != "" && codeChallengeMethod != "S256") {
		writeOAuthError(w, http.StatusBadRequest, "invalid_request", "PKCE S256 code_challenge is required")
		return
	}
	if codeChallengeMethod == "" {
		codeChallengeMethod = "S256"
	}

	reqID := "oar-" + randomHex(12)
	pending := &oauthPendingRequest{
		RequestID:           reqID,
		ClientID:            clientID,
		ClientName:          "Wrangler CLI",
		RedirectURI:         redirectURI,
		Scope:               scope,
		State:               state,
		CodeChallenge:       codeChallenge,
		CodeChallengeMethod: codeChallengeMethod,
		ExpiresAt:           time.Now().UTC().Add(oauthPendingTTL),
	}

	m.mu.Lock()
	m.oauthPending[reqID] = pending
	m.mu.Unlock()

	w.Header().Set("X-OAuth-Request-ID", reqID)

	// If caller prefers JSON (programmatic/test clients), return metadata directly.
	if strings.Contains(strings.ToLower(r.Header.Get("Accept")), "application/json") &&
		!strings.Contains(strings.ToLower(r.Header.Get("Accept")), "text/html") {
		writeJSON(w, http.StatusOK, map[string]any{
			"request_id":   reqID,
			"consent_url":  "/oauth/consent?request_id=" + url.QueryEscape(reqID),
			"client_id":    clientID,
			"client_name":  pending.ClientName,
			"redirect_uri": redirectURI,
			"scopes":       strings.Fields(scope),
			"state":        state,
		})
		return
	}

	// If React SPA UI is mounted, redirect browser to /oauth/consent?request_id=...
	if m.hasMountedUI() && q.Get("raw") != "1" {
		http.Redirect(w, r, "/oauth/consent?request_id="+url.QueryEscape(reqID), http.StatusFound)
		return
	}

	// Otherwise render a clean self-contained HTML login + consent form posting to /oauth2/consent.
	principal, authed := m.AuthenticateRequest(r)
	m.renderOAuthHTML(w, pending, principal, authed, "")
}

func (m *Manager) handleOAuthConsentGET(w http.ResponseWriter, r *http.Request) {
	reqID := strings.TrimSpace(r.URL.Query().Get("request_id"))
	if reqID == "" {
		writeOAuthError(w, http.StatusBadRequest, "invalid_request", "missing request_id")
		return
	}
	pending, ok := m.getPendingOAuth(reqID)
	if !ok {
		writeOAuthError(w, http.StatusNotFound, "invalid_request", "authorization request expired or not found")
		return
	}
	principal, authed := m.AuthenticateRequest(r)
	var userObj any
	if authed {
		userObj = principal.User
	}
	writeJSON(w, http.StatusOK, map[string]any{
		"request_id":    pending.RequestID,
		"client_id":     pending.ClientID,
		"client_name":   pending.ClientName,
		"scopes":        strings.Fields(pending.Scope),
		"scope":         pending.Scope,
		"redirect_uri":  pending.RedirectURI,
		"state":         pending.State,
		"authenticated": authed,
		"user":          userObj,
	})
}

func (m *Manager) handleOAuthConsentPOST(w http.ResponseWriter, r *http.Request) {
	var (
		reqID    string
		action   string
		username string
		password string
		wantsJSON bool
	)

	ct := strings.ToLower(r.Header.Get("Content-Type"))
	if strings.Contains(ct, "application/json") {
		wantsJSON = true
		var body struct {
			RequestID string `json:"request_id"`
			Action    string `json:"action"`
			Username  string `json:"username"`
			Password  string `json:"password"`
		}
		if err := json.NewDecoder(r.Body).Decode(&body); err != nil {
			writeOAuthError(w, http.StatusBadRequest, "invalid_request", "invalid JSON payload")
			return
		}
		reqID = strings.TrimSpace(body.RequestID)
		action = strings.ToLower(strings.TrimSpace(body.Action))
		username = strings.TrimSpace(body.Username)
		password = body.Password
	} else {
		_ = r.ParseForm()
		reqID = strings.TrimSpace(r.FormValue("request_id"))
		action = strings.ToLower(strings.TrimSpace(r.FormValue("action")))
		username = strings.TrimSpace(r.FormValue("username"))
		password = r.FormValue("password")
	}

	pending, ok := m.getPendingOAuth(reqID)
	if !ok {
		writeOAuthError(w, http.StatusBadRequest, "invalid_request", "authorization request expired or not found")
		return
	}

	if action == "deny" {
		m.deletePendingOAuth(reqID)
		redir := buildCallbackURL(pending.RedirectURI, map[string]string{
			"error":             "access_denied",
			"error_description": "User denied authorization",
			"state":             pending.State,
		})
		if wantsJSON {
			writeJSON(w, http.StatusOK, map[string]any{"redirect_url": redir})
			return
		}
		http.Redirect(w, r, redir, http.StatusFound)
		return
	}

	// Authenticate user: existing session/bearer OR inline username/password credentials.
	principal, authed := m.AuthenticateRequest(r)
	if !authed && username != "" {
		if u, ok := m.AuthenticateLocal(username, password); ok {
			m.CreateSession(w, r, *u)
			principal = &Principal{User: *u, AuthType: "session"}
			authed = true
		} else {
			if wantsJSON {
				writeOAuthError(w, http.StatusUnauthorized, "access_denied", "invalid username or password")
				return
			}
			m.renderOAuthHTML(w, pending, nil, false, "Invalid username or password")
			return
		}
	}
	if !authed {
		if m.AuthMode() == "disabled" {
			principal = m.staticAdminPrincipal("disabled")
			authed = true
		} else {
			if wantsJSON {
				writeOAuthError(w, http.StatusUnauthorized, "login_required", "authentication required before approving consent")
				return
			}
			m.renderOAuthHTML(w, pending, nil, false, "Please sign in to authorize Wrangler CLI")
			return
		}
	}

	// Issue single-use authorization code bound to PKCE code_challenge & user.
	code := "wkd_code_" + randomBase64URL(24)
	m.mu.Lock()
	delete(m.oauthPending, reqID)
	m.oauthCodes[code] = &oauthAuthCode{
		Code:                code,
		ClientID:            pending.ClientID,
		RedirectURI:         pending.RedirectURI,
		Scope:               pending.Scope,
		CodeChallenge:       pending.CodeChallenge,
		CodeChallengeMethod: pending.CodeChallengeMethod,
		User:                principal.User,
		ExpiresAt:           time.Now().UTC().Add(oauthCodeTTL),
	}
	m.mu.Unlock()

	redir := buildCallbackURL(pending.RedirectURI, map[string]string{
		"code":  code,
		"state": pending.State,
	})
	if wantsJSON {
		writeJSON(w, http.StatusOK, map[string]any{"redirect_url": redir})
		return
	}
	http.Redirect(w, r, redir, http.StatusFound)
}

func (m *Manager) handleOAuthToken(w http.ResponseWriter, r *http.Request) {
	var grantType, code, redirectURI, clientID, codeVerifier, refreshToken string
	ct := strings.ToLower(r.Header.Get("Content-Type"))
	if strings.Contains(ct, "application/json") {
		var body map[string]string
		_ = json.NewDecoder(r.Body).Decode(&body)
		grantType = body["grant_type"]
		code = body["code"]
		redirectURI = body["redirect_uri"]
		clientID = body["client_id"]
		codeVerifier = body["code_verifier"]
		refreshToken = body["refresh_token"]
	} else {
		_ = r.ParseForm()
		grantType = r.FormValue("grant_type")
		code = r.FormValue("code")
		redirectURI = r.FormValue("redirect_uri")
		clientID = r.FormValue("client_id")
		codeVerifier = r.FormValue("code_verifier")
		refreshToken = r.FormValue("refresh_token")
	}

	switch grantType {
	case "authorization_code":
		m.mu.Lock()
		rec, ok := m.oauthCodes[code]
		if !ok || rec.Used || time.Now().UTC().After(rec.ExpiresAt) {
			m.mu.Unlock()
			writeOAuthError(w, http.StatusBadRequest, "invalid_grant", "Authorization code expired or invalid")
			return
		}
		if clientID != "" && rec.ClientID != clientID {
			m.mu.Unlock()
			writeOAuthError(w, http.StatusBadRequest, "invalid_grant", "client_id mismatch")
			return
		}
		if redirectURI != "" && rec.RedirectURI != redirectURI {
			m.mu.Unlock()
			writeOAuthError(w, http.StatusBadRequest, "invalid_grant", "redirect_uri mismatch")
			return
		}
		if !verifyPKCES256(codeVerifier, rec.CodeChallenge) {
			m.mu.Unlock()
			writeOAuthError(w, http.StatusBadRequest, "invalid_grant", "PKCE code_verifier verification failed")
			return
		}
		rec.Used = true
		delete(m.oauthCodes, code)

		accessTok, refreshTok := m.issueOAuthTokenPairLocked(rec.ClientID, rec.Scope, rec.User)
		m.mu.Unlock()

		writeJSON(w, http.StatusOK, map[string]any{
			"access_token":  accessTok,
			"token_type":    "Bearer",
			"expires_in":    int(oauthAccessTTL.Seconds()),
			"refresh_token": refreshTok,
			"scope":         rec.Scope,
		})
		return

	case "refresh_token":
		m.mu.Lock()
		rec, ok := m.oauthRefresh[refreshToken]
		if !ok || time.Now().UTC().After(rec.ExpiresAt) {
			m.mu.Unlock()
			writeOAuthError(w, http.StatusBadRequest, "invalid_grant", "Refresh token expired or revoked")
			return
		}
		if clientID != "" && rec.ClientID != clientID {
			m.mu.Unlock()
			writeOAuthError(w, http.StatusBadRequest, "invalid_grant", "client_id mismatch")
			return
		}
		// Rotate refresh token cleanly
		delete(m.oauthRefresh, refreshToken)
		accessTok, newRefreshTok := m.issueOAuthTokenPairLocked(rec.ClientID, rec.Scope, rec.User)
		m.mu.Unlock()

		writeJSON(w, http.StatusOK, map[string]any{
			"access_token":  accessTok,
			"token_type":    "Bearer",
			"expires_in":    int(oauthAccessTTL.Seconds()),
			"refresh_token": newRefreshTok,
			"scope":         rec.Scope,
		})
		return

	default:
		writeOAuthError(w, http.StatusBadRequest, "unsupported_grant_type", "unsupported grant_type: "+grantType)
	}
}

func (m *Manager) handleOAuthRevoke(w http.ResponseWriter, r *http.Request) {
	_ = r.ParseForm()
	tok := strings.TrimSpace(r.FormValue("token"))
	if tok != "" {
		m.mu.Lock()
		// If revoking refresh token, also revoke all access tokens linked to it.
		if _, ok := m.oauthRefresh[tok]; ok {
			delete(m.oauthRefresh, tok)
			for atKey, at := range m.oauthAccess {
				if at.RefreshID == tok {
					delete(m.oauthAccess, atKey)
				}
			}
		}
		// If revoking access token directly
		delete(m.oauthAccess, tok)
		m.mu.Unlock()
	}
	writeJSON(w, http.StatusOK, map[string]any{})
}

func (m *Manager) issueOAuthTokenPairLocked(clientID, scope string, user User) (string, string) {
	now := time.Now().UTC()
	refreshTok := "wkd_rt_" + randomBase64URL(32)
	accessTok := "wkd_oa_" + randomBase64URL(32)
	m.oauthRefresh[refreshTok] = &oauthRefreshToken{
		Token:     refreshTok,
		ClientID:  clientID,
		Scope:     scope,
		User:      user,
		ExpiresAt: now.Add(oauthRefreshTTL),
	}
	m.oauthAccess[accessTok] = &oauthAccessToken{
		Token:     accessTok,
		RefreshID: refreshTok,
		ClientID:  clientID,
		Scope:     scope,
		User:      user,
		ExpiresAt: now.Add(oauthAccessTTL),
	}
	return accessTok, refreshTok
}

func (m *Manager) getPendingOAuth(reqID string) (*oauthPendingRequest, bool) {
	m.mu.RLock()
	defer m.mu.RUnlock()
	p, ok := m.oauthPending[reqID]
	if !ok || time.Now().UTC().After(p.ExpiresAt) {
		return nil, false
	}
	cp := *p
	return &cp, true
}

func (m *Manager) deletePendingOAuth(reqID string) {
	m.mu.Lock()
	delete(m.oauthPending, reqID)
	m.mu.Unlock()
}

func (m *Manager) isAllowedClientID(clientID string) bool {
	if clientID == "" {
		return false
	}
	for _, allowed := range m.cfg.OAuthAllowedClientIDs {
		if allowed == clientID {
			return true
		}
	}
	return false
}

func (m *Manager) hasMountedUI() bool {
	if m.cfg.UIDistDir == "" {
		return false
	}
	_, err := os.Stat(filepath.Join(m.cfg.UIDistDir, "index.html"))
	return err == nil
}

func isAllowedRedirectURI(raw string) bool {
	u, err := url.Parse(raw)
	if err != nil || u.Scheme != "http" {
		return false
	}
	host := strings.ToLower(u.Hostname())
	return host == "localhost" || host == "127.0.0.1" || host == "::1"
}

func verifyPKCES256(verifier, challenge string) bool {
	if verifier == "" || challenge == "" {
		return false
	}
	sum := sha256.Sum256([]byte(verifier))
	computed := base64.RawURLEncoding.EncodeToString(sum[:])
	return subtle.ConstantTimeCompare([]byte(computed), []byte(challenge)) == 1
}

func buildCallbackURL(base string, params map[string]string) string {
	u, err := url.Parse(base)
	if err != nil {
		return base
	}
	q := u.Query()
	for k, v := range params {
		if v != "" {
			q.Set(k, v)
		}
	}
	u.RawQuery = q.Encode()
	return u.String()
}

func (m *Manager) renderOAuthHTML(w http.ResponseWriter, p *oauthPendingRequest, principal *Principal, authed bool, errMsg string) {
	w.Header().Set("Content-Type", "text/html; charset=utf-8")
	w.WriteHeader(http.StatusOK)

	var errBanner string
	if errMsg != "" {
		errBanner = `<div style="background:#7f1d1d;color:#fecaca;padding:10px 14px;border-radius:8px;margin-bottom:16px;font-size:14px;">` + html.EscapeString(errMsg) + `</div>`
	}

	var authSection string
	if authed && principal != nil {
		authSection = fmt.Sprintf(`<p style="color:#94a3b8;font-size:14px;">Signed in as <strong style="color:#f8fafc;">%s</strong> (%s)</p>`,
			html.EscapeString(principal.User.Email), html.EscapeString(principal.User.Role))
	} else {
		var ssoLinks strings.Builder
		nextParam := url.QueryEscape("/oauth2/auth?response_type=code&client_id=" + p.ClientID + "&redirect_uri=" + p.RedirectURI + "&scope=" + p.Scope + "&state=" + p.State + "&code_challenge=" + p.CodeChallenge + "&code_challenge_method=" + p.CodeChallengeMethod)
		if m.cfg.OIDCEnabled {
			ssoLinks.WriteString(`<a href="/auth/oidc/login?next=` + nextParam + `" style="display:block;text-align:center;background:#1e293b;border:1px solid #334155;color:#f8fafc;padding:10px;border-radius:8px;text-decoration:none;margin-bottom:8px;">Sign in with ` + html.EscapeString(m.cfg.OIDCName) + `</a>`)
		}
		if m.cfg.SAMLEnabled {
			ssoLinks.WriteString(`<a href="/auth/saml/login?next=` + nextParam + `" style="display:block;text-align:center;background:#1e293b;border:1px solid #334155;color:#f8fafc;padding:10px;border-radius:8px;text-decoration:none;margin-bottom:8px;">Sign in with ` + html.EscapeString(m.cfg.SAMLName) + `</a>`)
		}
		authSection = ssoLinks.String() + `
<label style="display:block;font-size:13px;color:#cbd5e1;margin-bottom:4px;">Username or Email</label>
<input name="username" required style="width:100%;box-sizing:border-box;padding:10px;border-radius:8px;border:1px solid #334155;background:#0f172a;color:#f8fafc;margin-bottom:12px;" />
<label style="display:block;font-size:13px;color:#cbd5e1;margin-bottom:4px;">Password</label>
<input name="password" type="password" required style="width:100%;box-sizing:border-box;padding:10px;border-radius:8px;border:1px solid #334155;background:#0f172a;color:#f8fafc;margin-bottom:16px;" />`
	}

	scopes := strings.Fields(p.Scope)
	var scopeItems strings.Builder
	for _, sc := range scopes {
		scopeItems.WriteString(`<span style="display:inline-block;background:#1e293b;color:#fdba74;padding:3px 8px;border-radius:6px;font-size:12px;margin:2px;">` + html.EscapeString(sc) + `</span>`)
	}

	page := fmt.Sprintf(`<!doctype html>
<html><head><meta charset="utf-8"><title>Authorize Wrangler CLI — workerd-operator</title></head>
<body style="margin:0;min-height:100vh;display:flex;align-items:center;justify-content:center;background:#0b1120;color:#f8fafc;font-family:system-ui,-apple-system,sans-serif;">
  <div style="width:100%%;max-width:440px;background:#111827;border:1px solid #1f2937;border-radius:14px;padding:28px;box-shadow:0 20px 50px rgba(0,0,0,0.5);">
    <h1 style="margin:0 0 8px 0;font-size:20px;color:#fb923c;">Authorize Wrangler CLI</h1>
    <p style="margin:0 0 16px 0;color:#94a3b8;font-size:14px;"><strong>%s</strong> requests access to your <code>workerd-operator</code> cluster.</p>
    %s
    <div style="margin-bottom:16px;">%s</div>
    <form method="POST" action="/oauth2/consent">
      <input type="hidden" name="request_id" value="%s" />
      %s
      <div style="display:flex;gap:10px;margin-top:12px;">
        <button type="submit" name="action" value="approve" style="flex:1;background:#f97316;color:#fff;border:none;padding:11px;border-radius:8px;font-weight:600;cursor:pointer;">Approve Access</button>
        <button type="submit" name="action" value="deny" formnovalidate style="background:#1f2937;color:#cbd5e1;border:1px solid #374151;padding:11px 16px;border-radius:8px;cursor:pointer;">Deny</button>
      </div>
    </form>
  </div>
</body></html>`, html.EscapeString(p.ClientName), errBanner, scopeItems.String(), html.EscapeString(p.RequestID), authSection)
	_, _ = w.Write([]byte(page))
}

func writeOAuthError(w http.ResponseWriter, status int, code, desc string) {
	writeJSON(w, status, map[string]any{
		"error":             code,
		"error_description": desc,
	})
}
