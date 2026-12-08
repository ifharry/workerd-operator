package auth

import (
	"context"
	"crypto"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rsa"
	"crypto/sha256"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"math/big"
	"net/http"
	"net/url"
	"strings"
	"time"
)

type oidcDiscoveryDoc struct {
	Issuer                string `json:"issuer"`
	AuthorizationEndpoint string `json:"authorization_endpoint"`
	TokenEndpoint         string `json:"token_endpoint"`
	UserinfoEndpoint      string `json:"userinfo_endpoint"`
	JWKSURI               string `json:"jwks_uri"`
}

// HandleOIDC routes /auth/oidc/login and /auth/oidc/callback.
func (m *Manager) HandleOIDC(w http.ResponseWriter, r *http.Request) {
	if !m.cfg.OIDCEnabled || m.cfg.OIDCIssuerURL == "" || m.cfg.OIDCClientID == "" {
		writeJSON(w, http.StatusNotFound, map[string]any{"error": "OIDC SSO is not configured"})
		return
	}

	switch r.URL.Path {
	case "/auth/oidc/login":
		if r.Method == http.MethodGet {
			m.handleOIDCLogin(w, r)
			return
		}
	case "/auth/oidc/callback":
		if r.Method == http.MethodGet {
			m.handleOIDCCallback(w, r)
			return
		}
	}
	writeJSON(w, http.StatusNotFound, map[string]any{"error": "oidc route not found"})
}

func (m *Manager) handleOIDCLogin(w http.ResponseWriter, r *http.Request) {
	disc, err := m.discoverOIDC(r.Context())
	if err != nil {
		writeJSON(w, http.StatusBadGateway, map[string]any{"error": "OIDC discovery failed: " + err.Error()})
		return
	}

	state := randomBase64URL(24)
	nonce := randomBase64URL(24)
	verifier := randomBase64URL(32)
	sum := sha256.Sum256([]byte(verifier))
	challenge := base64.RawURLEncoding.EncodeToString(sum[:])

	nextURL := sanitizeNextURL(r.URL.Query().Get("next"))

	m.mu.Lock()
	m.oidcStates[state] = &oidcPendingState{
		State:        state,
		Nonce:        nonce,
		CodeVerifier: verifier,
		NextURL:      nextURL,
		ExpiresAt:    time.Now().UTC().Add(10 * time.Minute),
	}
	m.mu.Unlock()

	authURL, err := url.Parse(disc.AuthorizationEndpoint)
	if err != nil {
		writeJSON(w, http.StatusBadGateway, map[string]any{"error": "invalid OIDC authorization_endpoint"})
		return
	}
	q := authURL.Query()
	q.Set("response_type", "code")
	q.Set("client_id", m.cfg.OIDCClientID)
	q.Set("redirect_uri", m.cfg.OIDCRedirectURL)
	q.Set("scope", strings.Join(m.cfg.OIDCScopes, " "))
	q.Set("state", state)
	q.Set("nonce", nonce)
	q.Set("code_challenge", challenge)
	q.Set("code_challenge_method", "S256")
	authURL.RawQuery = q.Encode()

	http.Redirect(w, r, authURL.String(), http.StatusFound)
}

func (m *Manager) handleOIDCCallback(w http.ResponseWriter, r *http.Request) {
	q := r.URL.Query()
	if errParam := q.Get("error"); errParam != "" {
		writeJSON(w, http.StatusUnauthorized, map[string]any{
			"error":             errParam,
			"error_description": q.Get("error_description"),
		})
		return
	}

	code := q.Get("code")
	state := q.Get("state")
	if code == "" || state == "" {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": "missing code or state"})
		return
	}

	m.mu.Lock()
	pending, ok := m.oidcStates[state]
	delete(m.oidcStates, state)
	m.mu.Unlock()
	if !ok || time.Now().UTC().After(pending.ExpiresAt) {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": "invalid or expired OIDC state"})
		return
	}

	disc, err := m.discoverOIDC(r.Context())
	if err != nil {
		writeJSON(w, http.StatusBadGateway, map[string]any{"error": "OIDC discovery failed: " + err.Error()})
		return
	}

	// Exchange authorization code for tokens (with PKCE code_verifier)
	form := url.Values{}
	form.Set("grant_type", "authorization_code")
	form.Set("code", code)
	form.Set("redirect_uri", m.cfg.OIDCRedirectURL)
	form.Set("client_id", m.cfg.OIDCClientID)
	form.Set("code_verifier", pending.CodeVerifier)
	if m.cfg.OIDCClientSecret != "" {
		form.Set("client_secret", m.cfg.OIDCClientSecret)
	}

	tokenReq, err := http.NewRequestWithContext(r.Context(), http.MethodPost, disc.TokenEndpoint, strings.NewReader(form.Encode()))
	if err != nil {
		writeJSON(w, http.StatusInternalServerError, map[string]any{"error": err.Error()})
		return
	}
	tokenReq.Header.Set("Content-Type", "application/x-www-form-urlencoded")
	tokenResp, err := m.httpClient.Do(tokenReq)
	if err != nil {
		writeJSON(w, http.StatusBadGateway, map[string]any{"error": "OIDC token exchange failed: " + err.Error()})
		return
	}
	defer tokenResp.Body.Close()

	tokenBody, _ := io.ReadAll(io.LimitReader(tokenResp.Body, 1<<20))
	if tokenResp.StatusCode < 200 || tokenResp.StatusCode >= 300 {
		writeJSON(w, http.StatusUnauthorized, map[string]any{"error": "OIDC token endpoint rejected code", "detail": string(tokenBody)})
		return
	}

	var tokData struct {
		AccessToken string `json:"access_token"`
		IDToken     string `json:"id_token"`
	}
	if err := json.Unmarshal(tokenBody, &tokData); err != nil || tokData.IDToken == "" {
		writeJSON(w, http.StatusBadGateway, map[string]any{"error": "OIDC token response missing id_token"})
		return
	}

	// Verify ID token JWT signature against JWKS + validate iss/aud/exp/nonce
	claims, err := m.verifyIDToken(r.Context(), disc, tokData.IDToken, pending.Nonce)
	if err != nil {
		writeJSON(w, http.StatusUnauthorized, map[string]any{"error": "ID token verification failed: " + err.Error()})
		return
	}

	// Optionally supplement email/name/groups from UserInfo endpoint if missing
	email := claimString(claims, "email")
	name := nonEmpty(claimString(claims, "name"), claimString(claims, "preferred_username"))
	groups := claimStringSlice(claims, m.cfg.OIDCGroupsClaim)

	if (email == "" || len(groups) == 0) && disc.UserinfoEndpoint != "" && tokData.AccessToken != "" {
		if uiClaims, err := m.fetchUserInfo(r.Context(), disc.UserinfoEndpoint, tokData.AccessToken); err == nil {
			if email == "" {
				email = claimString(uiClaims, "email")
			}
			if name == "" {
				name = nonEmpty(claimString(uiClaims, "name"), claimString(uiClaims, "preferred_username"))
			}
			if len(groups) == 0 {
				groups = claimStringSlice(uiClaims, m.cfg.OIDCGroupsClaim)
			}
		}
	}

	sub := claimString(claims, "sub")
	username := nonEmpty(claimString(claims, "preferred_username"), nonEmpty(email, sub))
	role := MapGroupsToRole(groups, m.cfg.OIDCAdminGroups, m.cfg.OIDCDevGroups)
	user := m.UpsertFederatedUser("oidc", username, email, name, role, groups)
	m.CreateSession(w, r, user)

	http.Redirect(w, r, pending.NextURL, http.StatusFound)
}

func (m *Manager) discoverOIDC(ctx context.Context) (*oidcDiscoveryDoc, error) {
	m.mu.RLock()
	if m.oidcDiscovery != nil && time.Now().UTC().Before(m.oidcDiscExpiry) {
		doc := *m.oidcDiscovery
		m.mu.RUnlock()
		return &doc, nil
	}
	m.mu.RUnlock()

	wellKnown := strings.TrimRight(m.cfg.OIDCIssuerURL, "/") + "/.well-known/openid-configuration"
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, wellKnown, nil)
	if err != nil {
		return nil, err
	}
	resp, err := m.httpClient.Do(req)
	if err != nil {
		return nil, err
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		return nil, fmt.Errorf("discovery returned HTTP %d", resp.StatusCode)
	}
	var doc oidcDiscoveryDoc
	if err := json.NewDecoder(resp.Body).Decode(&doc); err != nil {
		return nil, err
	}
	if doc.AuthorizationEndpoint == "" || doc.TokenEndpoint == "" {
		return nil, errors.New("discovery document missing required endpoints")
	}

	m.mu.Lock()
	m.oidcDiscovery = &doc
	m.oidcDiscExpiry = time.Now().UTC().Add(15 * time.Minute)
	m.mu.Unlock()
	return &doc, nil
}

func (m *Manager) fetchJWKS(ctx context.Context, jwksURI string, force bool) (map[string]any, error) {
	if !force {
		m.mu.RLock()
		if len(m.oidcJWKS) > 0 && time.Now().UTC().Before(m.oidcJWKSExpiry) {
			cp := make(map[string]any, len(m.oidcJWKS))
			for k, v := range m.oidcJWKS {
				cp[k] = v
			}
			m.mu.RUnlock()
			return cp, nil
		}
		m.mu.RUnlock()
	}

	req, err := http.NewRequestWithContext(ctx, http.MethodGet, jwksURI, nil)
	if err != nil {
		return nil, err
	}
	resp, err := m.httpClient.Do(req)
	if err != nil {
		return nil, err
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		return nil, fmt.Errorf("jwks returned HTTP %d", resp.StatusCode)
	}

	var jwks struct {
		Keys []struct {
			Kty string `json:"kty"`
			Kid string `json:"kid"`
			Alg string `json:"alg"`
			N   string `json:"n"`
			E   string `json:"e"`
			Crv string `json:"crv"`
			X   string `json:"x"`
			Y   string `json:"y"`
		} `json:"keys"`
	}
	if err := json.NewDecoder(resp.Body).Decode(&jwks); err != nil {
		return nil, err
	}

	parsed := make(map[string]any, len(jwks.Keys))
	for i, k := range jwks.Keys {
		kid := k.Kid
		if kid == "" {
			kid = fmt.Sprintf("_idx_%d", i)
		}
		switch k.Kty {
		case "RSA":
			nb, err1 := base64.RawURLEncoding.DecodeString(k.N)
			eb, err2 := base64.RawURLEncoding.DecodeString(k.E)
			if err1 == nil && err2 == nil {
				pub := &rsa.PublicKey{
					N: new(big.Int).SetBytes(nb),
					E: int(new(big.Int).SetBytes(eb).Int64()),
				}
				parsed[kid] = pub
			}
		case "EC":
			xb, err1 := base64.RawURLEncoding.DecodeString(k.X)
			yb, err2 := base64.RawURLEncoding.DecodeString(k.Y)
			var curve elliptic.Curve
			switch k.Crv {
			case "P-256":
				curve = elliptic.P256()
			case "P-384":
				curve = elliptic.P384()
			case "P-521":
				curve = elliptic.P521()
			}
			if err1 == nil && err2 == nil && curve != nil {
				parsed[kid] = &ecdsa.PublicKey{
					Curve: curve,
					X:     new(big.Int).SetBytes(xb),
					Y:     new(big.Int).SetBytes(yb),
				}
			}
		}
	}

	m.mu.Lock()
	m.oidcJWKS = parsed
	m.oidcJWKSExpiry = time.Now().UTC().Add(15 * time.Minute)
	m.mu.Unlock()
	return parsed, nil
}

func (m *Manager) verifyIDToken(ctx context.Context, disc *oidcDiscoveryDoc, idToken, expectedNonce string) (map[string]any, error) {
	parts := strings.Split(idToken, ".")
	if len(parts) != 3 {
		return nil, errors.New("malformed JWT")
	}

	hdrBytes, err := base64.RawURLEncoding.DecodeString(parts[0])
	if err != nil {
		return nil, errors.New("invalid JWT header encoding")
	}
	var hdr struct {
		Alg string `json:"alg"`
		Kid string `json:"kid"`
	}
	if err := json.Unmarshal(hdrBytes, &hdr); err != nil {
		return nil, errors.New("invalid JWT header JSON")
	}
	if hdr.Alg != "RS256" && hdr.Alg != "ES256" {
		return nil, fmt.Errorf("unsupported JWT alg %q (expected RS256 or ES256)", hdr.Alg)
	}

	sigBytes, err := base64.RawURLEncoding.DecodeString(parts[2])
	if err != nil {
		return nil, errors.New("invalid JWT signature encoding")
	}
	signingInput := []byte(parts[0] + "." + parts[1])

	keys, err := m.fetchJWKS(ctx, disc.JWKSURI, false)
	if err != nil {
		return nil, fmt.Errorf("fetch jwks: %w", err)
	}
	pub, found := selectJWK(keys, hdr.Kid)
	if !found {
		// Retry once forcing JWKS refresh in case of key rotation.
		if keys2, err := m.fetchJWKS(ctx, disc.JWKSURI, true); err == nil {
			pub, found = selectJWK(keys2, hdr.Kid)
		}
	}
	if !found {
		return nil, fmt.Errorf("no matching JWK found for kid %q", hdr.Kid)
	}

	digest := sha256.Sum256(signingInput)
	switch hdr.Alg {
	case "RS256":
		rsaPub, ok := pub.(*rsa.PublicKey)
		if !ok {
			return nil, errors.New("JWK is not an RSA key")
		}
		if err := rsa.VerifyPKCS1v15(rsaPub, crypto.SHA256, digest[:], sigBytes); err != nil {
			return nil, errors.New("RS256 signature verification failed")
		}
	case "ES256":
		ecPub, ok := pub.(*ecdsa.PublicKey)
		if !ok {
			return nil, errors.New("JWK is not an EC key")
		}
		if len(sigBytes) != 64 {
			return nil, errors.New("invalid ES256 signature length")
		}
		rInt := new(big.Int).SetBytes(sigBytes[:32])
		sInt := new(big.Int).SetBytes(sigBytes[32:])
		if !ecdsa.Verify(ecPub, digest[:], rInt, sInt) {
			return nil, errors.New("ES256 signature verification failed")
		}
	}

	payloadBytes, err := base64.RawURLEncoding.DecodeString(parts[1])
	if err != nil {
		return nil, errors.New("invalid JWT payload encoding")
	}
	var claims map[string]any
	if err := json.Unmarshal(payloadBytes, &claims); err != nil {
		return nil, errors.New("invalid JWT payload JSON")
	}

	// Validate iss, aud, exp, nonce
	iss := strings.TrimRight(claimString(claims, "iss"), "/")
	wantIss := strings.TrimRight(nonEmpty(disc.Issuer, m.cfg.OIDCIssuerURL), "/")
	if iss == "" || iss != wantIss {
		return nil, fmt.Errorf("issuer mismatch: got %q want %q", iss, wantIss)
	}
	if !claimMatchesAudience(claims["aud"], m.cfg.OIDCClientID) {
		return nil, errors.New("audience mismatch")
	}
	if exp, ok := claimFloat(claims, "exp"); !ok || time.Now().UTC().Unix() > int64(exp)+60 {
		return nil, errors.New("ID token expired")
	}
	if expectedNonce != "" {
		if nonce := claimString(claims, "nonce"); nonce != expectedNonce {
			return nil, errors.New("nonce mismatch")
		}
	}

	return claims, nil
}

func (m *Manager) fetchUserInfo(ctx context.Context, endpoint, accessToken string) (map[string]any, error) {
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, endpoint, nil)
	if err != nil {
		return nil, err
	}
	req.Header.Set("Authorization", "Bearer "+accessToken)
	resp, err := m.httpClient.Do(req)
	if err != nil {
		return nil, err
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		return nil, fmt.Errorf("userinfo returned HTTP %d", resp.StatusCode)
	}
	var out map[string]any
	if err := json.NewDecoder(resp.Body).Decode(&out); err != nil {
		return nil, err
	}
	return out, nil
}

func selectJWK(keys map[string]any, kid string) (any, bool) {
	if kid != "" {
		if k, ok := keys[kid]; ok {
			return k, true
		}
	}
	if len(keys) == 1 {
		for _, k := range keys {
			return k, true
		}
	}
	return nil, false
}

func claimString(m map[string]any, key string) string {
	v, _ := m[key].(string)
	return v
}

func claimFloat(m map[string]any, key string) (float64, bool) {
	v, ok := m[key].(float64)
	return v, ok
}

func claimStringSlice(m map[string]any, key string) []string {
	raw, ok := m[key]
	if !ok {
		return nil
	}
	switch v := raw.(type) {
	case []any:
		out := make([]string, 0, len(v))
		for _, item := range v {
			if s, ok := item.(string); ok {
				out = append(out, s)
			}
		}
		return out
	case string:
		if v != "" {
			return []string{v}
		}
	}
	return nil
}

func claimMatchesAudience(raw any, clientID string) bool {
	switch v := raw.(type) {
	case string:
		return v == clientID
	case []any:
		for _, item := range v {
			if s, ok := item.(string); ok && s == clientID {
				return true
			}
		}
	}
	return false
}

func sanitizeNextURL(raw string) string {
	raw = strings.TrimSpace(raw)
	if raw == "" || !strings.HasPrefix(raw, "/") || strings.HasPrefix(raw, "//") {
		return "/"
	}
	return raw
}
