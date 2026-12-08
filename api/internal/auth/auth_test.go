package auth_test

import (
	"bytes"
	"compress/flate"
	"crypto"
	"crypto/rand"
	"crypto/rsa"
	"crypto/sha256"
	"crypto/x509"
	"crypto/x509/pkix"
	"encoding/base64"
	"encoding/json"
	"encoding/pem"
	"encoding/xml"
	"fmt"
	"io"
	"math/big"
	"net/http"
	"net/http/cookiejar"
	"net/http/httptest"
	"net/url"
	"strings"
	"testing"
	"time"

	"github.com/ifharry/workerd-operator/api/internal/auth"
	"github.com/ifharry/workerd-operator/api/internal/config"
	"github.com/ifharry/workerd-operator/api/internal/server"
	"github.com/ifharry/workerd-operator/api/internal/store"
)

func TestLocalPasswordAuthRBACAndPAT(t *testing.T) {
	cfg := config.Config{
		Port:                  8787,
		APIToken:              "static-tok",
		AccountID:             "default",
		AccountName:           "workerd-operator",
		UserEmail:             "dev@workerd.local",
		Subdomain:             "local",
		PublicBaseURL:         "http://localhost:8787",
		BackendMode:           "memory",
		AuthMode:              "required",
		AuthAdminUser:         "admin",
		AuthAdminEmail:        "admin@workerd.local",
		AuthAdminPassword:     "SuperPass!123",
		AuthSessionSecret:     "test-session-secret-0123456789",
		OAuthAllowedClientIDs: config.DefaultWranglerClientIDs,
	}
	st := store.NewMemoryStore(cfg, nil)
	ts := httptest.NewServer(server.New(cfg, st, nil))
	defer ts.Close()

	// 1. Unauthenticated /api/v1/workers rejected with 401 when AUTH_MODE=required
	resp, err := http.Get(ts.URL + "/api/v1/workers")
	if err != nil || resp.StatusCode != http.StatusUnauthorized {
		t.Fatalf("expected 401 when AUTH_MODE=required, got %v %v", resp, err)
	}
	resp.Body.Close()

	// 2. /api/v1/auth/providers is public
	resp, err = http.Get(ts.URL + "/api/v1/auth/providers")
	if err != nil || resp.StatusCode != http.StatusOK {
		t.Fatalf("GET /api/v1/auth/providers failed: %v", err)
	}
	var prov map[string]any
	_ = json.NewDecoder(resp.Body).Decode(&prov)
	resp.Body.Close()
	if prov["auth_mode"] != "required" || prov["auth_enabled"] != true {
		t.Fatalf("unexpected providers response: %+v", prov)
	}

	// 3. Login with wrong password fails 401; correct password sets cookie
	jar, _ := cookiejar.New(nil)
	client := &http.Client{Jar: jar}

	resp, _ = client.Post(ts.URL+"/api/v1/auth/login", "application/json", bytes.NewBufferString(`{"username":"admin","password":"wrong"}`))
	if resp.StatusCode != http.StatusUnauthorized {
		t.Fatalf("expected 401 for wrong password, got %d", resp.StatusCode)
	}
	resp.Body.Close()

	resp, err = client.Post(ts.URL+"/api/v1/auth/login", "application/json", bytes.NewBufferString(`{"username":"admin","password":"SuperPass!123"}`))
	if err != nil || resp.StatusCode != http.StatusOK {
		t.Fatalf("admin login failed: %v", err)
	}
	resp.Body.Close()

	// 4. Session cookie authenticates /api/v1/auth/me and /api/v1/workers
	resp, _ = client.Get(ts.URL + "/api/v1/auth/me")
	var me map[string]any
	_ = json.NewDecoder(resp.Body).Decode(&me)
	resp.Body.Close()
	if me["authenticated"] != true || me["user"].(map[string]any)["email"] != "admin@workerd.local" {
		t.Fatalf("unexpected /me: %+v", me)
	}

	// 5. Create a viewer user, verify RBAC blocks POST /api/v1/workers for viewer
	resp, _ = client.Post(ts.URL+"/api/v1/auth/users", "application/json", bytes.NewBufferString(`{"username":"bob","email":"bob@workerd.local","password":"BobPass123","role":"viewer"}`))
	if resp.StatusCode != http.StatusCreated {
		t.Fatalf("create viewer user expected 201, got %d", resp.StatusCode)
	}
	resp.Body.Close()

	bobJar, _ := cookiejar.New(nil)
	bobClient := &http.Client{Jar: bobJar}
	resp, _ = bobClient.Post(ts.URL+"/api/v1/auth/login", "application/json", bytes.NewBufferString(`{"username":"bob","password":"BobPass123"}`))
	resp.Body.Close()

	resp, _ = bobClient.Get(ts.URL + "/api/v1/workers")
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("viewer GET /workers should succeed, got %d", resp.StatusCode)
	}
	resp.Body.Close()

	resp, _ = bobClient.Post(ts.URL+"/api/v1/workers", "application/json", bytes.NewBufferString(`{"name":"x","code":"export default {}"}`))
	if resp.StatusCode != http.StatusForbidden {
		t.Fatalf("viewer POST /workers should be 403, got %d", resp.StatusCode)
	}
	resp.Body.Close()

	// 6. Create Personal API Token (PAT) as admin and use it on /client/v4/user
	resp, _ = client.Post(ts.URL+"/api/v1/auth/tokens", "application/json", bytes.NewBufferString(`{"name":"ci-bot","expires_in_days":30}`))
	if resp.StatusCode != http.StatusCreated {
		t.Fatalf("create PAT expected 201, got %d", resp.StatusCode)
	}
	var patResp struct {
		Token  auth.PersonalToken `json:"token"`
		Secret string             `json:"secret"`
	}
	_ = json.NewDecoder(resp.Body).Decode(&patResp)
	resp.Body.Close()
	if !strings.HasPrefix(patResp.Secret, "wkd_pat_") {
		t.Fatalf("unexpected PAT secret prefix: %q", patResp.Secret)
	}

	req, _ := http.NewRequest("GET", ts.URL+"/client/v4/user", nil)
	req.Header.Set("Authorization", "Bearer "+patResp.Secret)
	resp, err = http.DefaultClient.Do(req)
	if err != nil || resp.StatusCode != http.StatusOK {
		t.Fatalf("PAT auth on /client/v4/user failed: %v", err)
	}
	var cfUser map[string]any
	_ = json.NewDecoder(resp.Body).Decode(&cfUser)
	resp.Body.Close()
	if cfUser["result"].(map[string]any)["email"] != "admin@workerd.local" {
		t.Fatalf("expected PAT user email admin@workerd.local, got %+v", cfUser)
	}
}

func TestOAuth2PKCEFlowAndRevocation(t *testing.T) {
	cfg := config.Config{
		Port:                  8787,
		APIToken:              "static-tok",
		AccountID:             "default",
		AccountName:           "workerd-operator",
		UserEmail:             "dev@workerd.local",
		Subdomain:             "local",
		PublicBaseURL:         "http://localhost:8787",
		BackendMode:           "memory",
		AuthMode:              "required",
		AuthAdminUser:         "alice",
		AuthAdminEmail:        "alice@corp.example",
		AuthAdminPassword:     "AliceSecret99",
		AuthSessionSecret:     "oauth-test-secret",
		OAuthAllowedClientIDs: config.DefaultWranglerClientIDs,
	}
	st := store.NewMemoryStore(cfg, nil)
	ts := httptest.NewServer(server.New(cfg, st, nil))
	defer ts.Close()

	verifier := "super-random-pkce-code-verifier-string-0123456789abcdef"
	sum := sha256.Sum256([]byte(verifier))
	challenge := base64.RawURLEncoding.EncodeToString(sum[:])

	clientID := config.DefaultWranglerClientIDs[0]
	redirectURI := "http://localhost:8976/oauth/callback"

	// 1. Start /oauth2/auth
	authURL := fmt.Sprintf("%s/oauth2/auth?response_type=code&client_id=%s&redirect_uri=%s&scope=%s&state=st-99&code_challenge=%s&code_challenge_method=S256",
		ts.URL, url.QueryEscape(clientID), url.QueryEscape(redirectURI), url.QueryEscape("account:read user:read workers:write offline_access"), url.QueryEscape(challenge))
	req, _ := http.NewRequest("GET", authURL, nil)
	req.Header.Set("Accept", "application/json")
	resp, err := http.DefaultClient.Do(req)
	if err != nil || resp.StatusCode != http.StatusOK {
		t.Fatalf("GET /oauth2/auth failed: %v", err)
	}
	var authMeta map[string]any
	_ = json.NewDecoder(resp.Body).Decode(&authMeta)
	resp.Body.Close()
	reqID := authMeta["request_id"].(string)

	// 2. Approve consent with inline credentials via JSON POST /oauth2/consent
	consentBody, _ := json.Marshal(map[string]any{
		"request_id": reqID,
		"action":     "approve",
		"username":   "alice",
		"password":   "AliceSecret99",
	})
	resp, err = http.Post(ts.URL+"/oauth2/consent", "application/json", bytes.NewReader(consentBody))
	if err != nil || resp.StatusCode != http.StatusOK {
		t.Fatalf("POST /oauth2/consent failed: %v", err)
	}
	var consentOut map[string]any
	_ = json.NewDecoder(resp.Body).Decode(&consentOut)
	resp.Body.Close()
	redirParsed, _ := url.Parse(consentOut["redirect_url"].(string))
	code := redirParsed.Query().Get("code")
	if code == "" || redirParsed.Query().Get("state") != "st-99" {
		t.Fatalf("unexpected consent redirect: %s", consentOut["redirect_url"])
	}

	// 3. Wrong PKCE verifier MUST be rejected (400 invalid_grant)
	badForm := url.Values{
		"grant_type":    {"authorization_code"},
		"code":          {code},
		"redirect_uri":  {redirectURI},
		"client_id":     {clientID},
		"code_verifier": {"wrong-verifier"},
	}
	resp, _ = http.PostForm(ts.URL+"/oauth2/token", badForm)
	if resp.StatusCode != http.StatusBadRequest {
		t.Fatalf("expected 400 on wrong PKCE verifier, got %d", resp.StatusCode)
	}
	resp.Body.Close()

	// 4. Correct PKCE verifier exchanges code for access_token + refresh_token
	goodForm := url.Values{
		"grant_type":    {"authorization_code"},
		"code":          {code},
		"redirect_uri":  {redirectURI},
		"client_id":     {clientID},
		"code_verifier": {verifier},
	}
	resp, err = http.PostForm(ts.URL+"/oauth2/token", goodForm)
	if err != nil || resp.StatusCode != http.StatusOK {
		t.Fatalf("token exchange failed: %v", err)
	}
	var tokResp map[string]any
	_ = json.NewDecoder(resp.Body).Decode(&tokResp)
	resp.Body.Close()
	accessToken := tokResp["access_token"].(string)
	refreshToken := tokResp["refresh_token"].(string)
	if !strings.HasPrefix(accessToken, "wkd_oa_") || !strings.HasPrefix(refreshToken, "wkd_rt_") {
		t.Fatalf("unexpected oauth tokens: %+v", tokResp)
	}

	// 5. Replaying single-use code MUST fail
	resp, _ = http.PostForm(ts.URL+"/oauth2/token", goodForm)
	if resp.StatusCode != http.StatusBadRequest {
		t.Fatalf("replaying authorization code should return 400, got %d", resp.StatusCode)
	}
	resp.Body.Close()

	// 6. Use OAuth Bearer token on /client/v4/user — returns alice@corp.example!
	uReq, _ := http.NewRequest("GET", ts.URL+"/client/v4/user", nil)
	uReq.Header.Set("Authorization", "Bearer "+accessToken)
	resp, _ = http.DefaultClient.Do(uReq)
	var uOut map[string]any
	_ = json.NewDecoder(resp.Body).Decode(&uOut)
	resp.Body.Close()
	if resp.StatusCode != 200 || uOut["result"].(map[string]any)["email"] != "alice@corp.example" {
		t.Fatalf("unexpected /client/v4/user with oauth token: %+v", uOut)
	}

	// 7. Refresh token grant rotates tokens
	resp, _ = http.PostForm(ts.URL+"/oauth2/token", url.Values{
		"grant_type":    {"refresh_token"},
		"refresh_token": {refreshToken},
		"client_id":     {clientID},
	})
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("refresh_token grant failed: %d", resp.StatusCode)
	}
	var refResp map[string]any
	_ = json.NewDecoder(resp.Body).Decode(&refResp)
	resp.Body.Close()
	newAccess := refResp["access_token"].(string)
	newRefresh := refResp["refresh_token"].(string)

	// 8. Revoke refresh token -> revokes linked access token too
	resp, _ = http.PostForm(ts.URL+"/oauth2/revoke", url.Values{
		"client_id":       {clientID},
		"token_type_hint": {"refresh_token"},
		"token":           {newRefresh},
	})
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("revoke failed: %d", resp.StatusCode)
	}
	resp.Body.Close()

	uReq2, _ := http.NewRequest("GET", ts.URL+"/client/v4/user", nil)
	uReq2.Header.Set("Authorization", "Bearer "+newAccess)
	resp, _ = http.DefaultClient.Do(uReq2)
	if resp.StatusCode != http.StatusUnauthorized {
		t.Fatalf("revoked OAuth access token should fail 401, got %d", resp.StatusCode)
	}
	resp.Body.Close()
}

func TestOIDCWithMockIdPAndRS256JWKS(t *testing.T) {
	// Generate RSA-2048 keypair for mock OIDC IdP
	privKey, err := rsa.GenerateKey(rand.Reader, 2048)
	if err != nil {
		t.Fatalf("generate rsa key: %v", err)
	}
	kid := "mock-okta-key-1"

	var capturedNonce string
	var capturedChallenge string
	var idpURL string

	signJWT := func(claims map[string]any) string {
		hdr, _ := json.Marshal(map[string]any{"alg": "RS256", "typ": "JWT", "kid": kid})
		pay, _ := json.Marshal(claims)
		signingInput := base64.RawURLEncoding.EncodeToString(hdr) + "." + base64.RawURLEncoding.EncodeToString(pay)
		h := sha256.Sum256([]byte(signingInput))
		sig, _ := rsa.SignPKCS1v15(rand.Reader, privKey, crypto.SHA256, h[:])
		return signingInput + "." + base64.RawURLEncoding.EncodeToString(sig)
	}

	idp := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/.well-known/openid-configuration":
			_ = json.NewEncoder(w).Encode(map[string]any{
				"issuer":                 idpURL,
				"authorization_endpoint": idpURL + "/authorize",
				"token_endpoint":         idpURL + "/token",
				"jwks_uri":               idpURL + "/jwks",
			})
		case "/jwks":
			nB64 := base64.RawURLEncoding.EncodeToString(privKey.PublicKey.N.Bytes())
			eBytes := big.NewInt(int64(privKey.PublicKey.E)).Bytes()
			eB64 := base64.RawURLEncoding.EncodeToString(eBytes)
			_ = json.NewEncoder(w).Encode(map[string]any{
				"keys": []map[string]any{{
					"kty": "RSA",
					"kid": kid,
					"alg": "RS256",
					"n":   nB64,
					"e":   eB64,
				}},
			})
		case "/token":
			_ = r.ParseForm()
			verifier := r.FormValue("code_verifier")
			sum := sha256.Sum256([]byte(verifier))
			if base64.RawURLEncoding.EncodeToString(sum[:]) != capturedChallenge {
				http.Error(w, "pkce mismatch", http.StatusBadRequest)
				return
			}
			idTok := signJWT(map[string]any{
				"iss":                idpURL,
				"sub":                "okta-u-42",
				"aud":                "workerd-okta-client",
				"exp":                time.Now().Add(1 * time.Hour).Unix(),
				"nonce":              capturedNonce,
				"email":              "okta.admin@corp.example",
				"name":               "Okta Admin",
				"preferred_username": "okta.admin",
				"groups":             []string{"engineering", "workerd-admins"},
			})
			_ = json.NewEncoder(w).Encode(map[string]any{
				"access_token": "idp-at-1",
				"id_token":     idTok,
				"token_type":   "Bearer",
			})
		}
	}))
	defer idp.Close()
	idpURL = idp.URL

	cfg := config.Config{
		Port:              8787,
		BackendMode:       "memory",
		AuthMode:          "required",
		AuthSessionSecret: "oidc-test-secret",
		OIDCEnabled:       true,
		OIDCName:          "Okta",
		OIDCIssuerURL:     idpURL,
		OIDCClientID:      "workerd-okta-client",
		OIDCClientSecret:  "okta-secret",
		OIDCRedirectURL:   "http://localhost:8787/auth/oidc/callback",
		OIDCScopes:        []string{"openid", "profile", "email", "groups"},
		OIDCGroupsClaim:   "groups",
		OIDCAdminGroups:   []string{"workerd-admins"},
		OIDCDevGroups:     []string{"workerd-devs"},
	}
	ts := httptest.NewServer(server.New(cfg, store.NewMemoryStore(cfg, nil), nil))
	defer ts.Close()

	// Disable redirects on client so we inspect redirect targets cleanly
	jar, _ := cookiejar.New(nil)
	client := &http.Client{
		Jar: jar,
		CheckRedirect: func(*http.Request, []*http.Request) error {
			return http.ErrUseLastResponse
		},
	}

	// 1. Start OIDC login
	resp, err := client.Get(ts.URL + "/auth/oidc/login?next=/workers")
	if err != nil || resp.StatusCode != http.StatusFound {
		t.Fatalf("GET /auth/oidc/login failed: %v", err)
	}
	loc, _ := url.Parse(resp.Header.Get("Location"))
	resp.Body.Close()

	state := loc.Query().Get("state")
	capturedNonce = loc.Query().Get("nonce")
	capturedChallenge = loc.Query().Get("code_challenge")

	// 2. Callback with authorization code -> verifies RS256 JWKS signature & maps role!
	resp, err = client.Get(ts.URL + "/auth/oidc/callback?code=okta-code-1&state=" + url.QueryEscape(state))
	if err != nil || resp.StatusCode != http.StatusFound {
		body, _ := io.ReadAll(resp.Body)
		t.Fatalf("OIDC callback failed: status=%d body=%s err=%v", resp.StatusCode, string(body), err)
	}
	if resp.Header.Get("Location") != "/workers" {
		t.Fatalf("expected redirect to /workers, got %q", resp.Header.Get("Location"))
	}
	resp.Body.Close()

	// 3. Verify authenticated session has Okta user & admin role from workerd-admins group!
	resp, _ = client.Get(ts.URL + "/api/v1/auth/me")
	var me map[string]any
	_ = json.NewDecoder(resp.Body).Decode(&me)
	resp.Body.Close()
	user := me["user"].(map[string]any)
	if me["authenticated"] != true || user["email"] != "okta.admin@corp.example" || user["role"] != "admin" || user["provider"] != "oidc" {
		t.Fatalf("unexpected OIDC user session: %+v", me)
	}
}

func TestSAML2SPMetadataLoginAndRealXMLSignatureVerification(t *testing.T) {
	// Generate real self-signed RSA-2048 X.509 IdP certificate
	idpKey, err := rsa.GenerateKey(rand.Reader, 2048)
	if err != nil {
		t.Fatalf("generate rsa key: %v", err)
	}
	certTmpl := &x509.Certificate{
		SerialNumber: big.NewInt(1001),
		Subject:      pkix.Name{CommonName: "mock-okta-saml-idp"},
		NotBefore:    time.Now().Add(-1 * time.Hour),
		NotAfter:     time.Now().Add(24 * time.Hour),
		KeyUsage:     x509.KeyUsageDigitalSignature,
	}
	certDER, err := x509.CreateCertificate(rand.Reader, certTmpl, certTmpl, &idpKey.PublicKey, idpKey)
	if err != nil {
		t.Fatalf("create x509 cert: %v", err)
	}
	certPEM := string(pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: certDER}))

	entityID := "https://workerd.example.com/auth/saml/metadata"
	acsURL := "https://workerd.example.com/auth/saml/acs"

	cfg := config.Config{
		Port:              8787,
		BackendMode:       "memory",
		AuthMode:          "required",
		AuthSessionSecret: "saml-test-secret",
		SAMLEnabled:       true,
		SAMLName:          "Okta SAML",
		SAMLEntityID:      entityID,
		SAMLACSURL:        acsURL,
		SAMLIDPSSOURL:     "https://idp.example.com/sso/saml",
		SAMLIDPCertPEM:    certPEM,
		SAMLGroupsAttr:    "groups",
		SAMLAdminGroups:   []string{"workerd-admins"},
		SAMLDevGroups:     []string{"workerd-devs"},
	}
	ts := httptest.NewServer(server.New(cfg, store.NewMemoryStore(cfg, nil), nil))
	defer ts.Close()

	// 1. Verify SAML SP Metadata XML
	resp, err := http.Get(ts.URL + "/auth/saml/metadata")
	if err != nil || resp.StatusCode != http.StatusOK {
		t.Fatalf("GET /auth/saml/metadata failed: %v", err)
	}
	metaBytes, _ := io.ReadAll(resp.Body)
	resp.Body.Close()
	if !strings.Contains(string(metaBytes), entityID) || !strings.Contains(string(metaBytes), acsURL) {
		t.Fatalf("unexpected SAML metadata XML: %s", string(metaBytes))
	}

	// 2. Initiate SAML Login -> extract deflated AuthnRequest ID
	jar, _ := cookiejar.New(nil)
	client := &http.Client{
		Jar: jar,
		CheckRedirect: func(*http.Request, []*http.Request) error {
			return http.ErrUseLastResponse
		},
	}
	resp, err = client.Get(ts.URL + "/auth/saml/login?next=/pops")
	if err != nil || resp.StatusCode != http.StatusFound {
		t.Fatalf("GET /auth/saml/login failed: %v", err)
	}
	loc, _ := url.Parse(resp.Header.Get("Location"))
	resp.Body.Close()

	rawDeflated, _ := base64.StdEncoding.DecodeString(loc.Query().Get("SAMLRequest"))
	fr := flate.NewReader(bytes.NewReader(rawDeflated))
	authnReqXML, _ := io.ReadAll(fr)
	_ = fr.Close()
	var parsedReq struct {
		ID string `xml:"ID,attr"`
	}
	if err := xml.Unmarshal(authnReqXML, &parsedReq); err != nil || parsedReq.ID == "" {
		t.Fatalf("failed to parse deflated AuthnRequest: %s", string(authnReqXML))
	}

	// 3. Build a REAL XMLDSig RSA-SHA256 signed SAML 2.0 Response
	now := time.Now().UTC()
	signedXML := buildSignedSAMLResponse(t, idpKey, parsedReq.ID, entityID, "saml.dev@corp.example", "workerd-devs", now.Add(-1*time.Minute), now.Add(5*time.Minute))

	resp, err = client.PostForm(ts.URL+"/auth/saml/acs", url.Values{
		"SAMLResponse": {base64.StdEncoding.EncodeToString([]byte(signedXML))},
		"RelayState":   {"/pops"},
	})
	if err != nil || resp.StatusCode != http.StatusFound {
		body, _ := io.ReadAll(resp.Body)
		t.Fatalf("POST /auth/saml/acs failed: status=%d body=%s err=%v", resp.StatusCode, string(body), err)
	}
	if resp.Header.Get("Location") != "/pops" {
		t.Fatalf("expected redirect to /pops, got %q", resp.Header.Get("Location"))
	}
	resp.Body.Close()

	// Verify session cookie has SAML developer user!
	resp, _ = client.Get(ts.URL + "/api/v1/auth/me")
	var me map[string]any
	_ = json.NewDecoder(resp.Body).Decode(&me)
	resp.Body.Close()
	user := me["user"].(map[string]any)
	if me["authenticated"] != true || user["email"] != "saml.dev@corp.example" || user["role"] != "developer" || user["provider"] != "saml" {
		t.Fatalf("unexpected SAML user session: %+v", me)
	}

	// 4. Negative security tests: tampered XML MUST be rejected 401!
	tampered := strings.Replace(signedXML, "workerd-devs", "workerd-admins", 1)
	resp, _ = client.PostForm(ts.URL+"/auth/saml/acs", url.Values{
		"SAMLResponse": {base64.StdEncoding.EncodeToString([]byte(tampered))},
	})
	if resp.StatusCode != http.StatusUnauthorized {
		t.Fatalf("tampered SAML assertion MUST be rejected with 401, got %d", resp.StatusCode)
	}
	resp.Body.Close()

	// 5. Expired assertion MUST be rejected 401!
	expiredXML := buildSignedSAMLResponse(t, idpKey, "", entityID, "saml.dev@corp.example", "workerd-devs", now.Add(-10*time.Minute), now.Add(-5*time.Minute))
	resp, _ = client.PostForm(ts.URL+"/auth/saml/acs", url.Values{
		"SAMLResponse": {base64.StdEncoding.EncodeToString([]byte(expiredXML))},
	})
	if resp.StatusCode != http.StatusUnauthorized {
		t.Fatalf("expired SAML assertion MUST be rejected with 401, got %d", resp.StatusCode)
	}
	resp.Body.Close()

	// 6. Wrong audience MUST be rejected 401!
	wrongAudXML := buildSignedSAMLResponse(t, idpKey, "", "https://other.example.com/sp", "saml.dev@corp.example", "workerd-devs", now.Add(-1*time.Minute), now.Add(5*time.Minute))
	resp, _ = client.PostForm(ts.URL+"/auth/saml/acs", url.Values{
		"SAMLResponse": {base64.StdEncoding.EncodeToString([]byte(wrongAudXML))},
	})
	if resp.StatusCode != http.StatusUnauthorized {
		t.Fatalf("wrong audience SAML assertion MUST be rejected with 401, got %d", resp.StatusCode)
	}
	resp.Body.Close()
}

// buildSignedSAMLResponse constructs a canonical SAML 2.0 Response with an enveloped RSA-SHA256 XMLDSig on <Assertion>.
func buildSignedSAMLResponse(t *testing.T, key *rsa.PrivateKey, inResponseTo, audience, email, group string, notBefore, notOnOrAfter time.Time) string {
	t.Helper()
	assertID := "assert-12345"
	// Canonical form of <saml:Assertion> without <ds:Signature> (attributes sorted alphabetically)
	assertionBody := fmt.Sprintf(
		`<saml:Assertion xmlns:saml="urn:oasis:names:tc:SAML:2.0:assertion" ID="%s" IssueInstant="%s" Version="2.0">`+
			`<saml:Issuer>https://idp.example.com</saml:Issuer>`+
			`<saml:Subject><saml:NameID>%s</saml:NameID></saml:Subject>`+
			`<saml:Conditions NotBefore="%s" NotOnOrAfter="%s"><saml:AudienceRestriction><saml:Audience>%s</saml:Audience></saml:AudienceRestriction></saml:Conditions>`+
			`<saml:AttributeStatement>`+
			`<saml:Attribute Name="email"><saml:AttributeValue>%s</saml:AttributeValue></saml:Attribute>`+
			`<saml:Attribute Name="groups"><saml:AttributeValue>%s</saml:AttributeValue></saml:Attribute>`+
			`</saml:AttributeStatement>`+
			`</saml:Assertion>`,
		assertID, time.Now().UTC().Format(time.RFC3339), email,
		notBefore.Format(time.RFC3339), notOnOrAfter.Format(time.RFC3339), audience,
		email, group,
	)

	digest := sha256.Sum256([]byte(assertionBody))
	digestB64 := base64.StdEncoding.EncodeToString(digest[:])

	signedInfo := fmt.Sprintf(
		`<ds:SignedInfo xmlns:ds="http://www.w3.org/2000/09/xmldsig#">`+
			`<ds:CanonicalizationMethod Algorithm="http://www.w3.org/2001/10/xml-exc-c14n#"></ds:CanonicalizationMethod>`+
			`<ds:SignatureMethod Algorithm="http://www.w3.org/2001/04/xmldsig-more#rsa-sha256"></ds:SignatureMethod>`+
			`<ds:Reference URI="#%s">`+
			`<ds:Transforms><ds:Transform Algorithm="http://www.w3.org/2000/09/xmldsig#enveloped-signature"></ds:Transform><ds:Transform Algorithm="http://www.w3.org/2001/10/xml-exc-c14n#"></ds:Transform></ds:Transforms>`+
			`<ds:DigestMethod Algorithm="http://www.w3.org/2001/04/xmlenc#sha256"></ds:DigestMethod>`+
			`<ds:DigestValue>%s</ds:DigestValue>`+
			`</ds:Reference>`+
			`</ds:SignedInfo>`,
		assertID, digestB64,
	)

	siDigest := sha256.Sum256([]byte(signedInfo))
	sigBytes, err := rsa.SignPKCS1v15(rand.Reader, key, crypto.SHA256, siDigest[:])
	if err != nil {
		t.Fatalf("sign SignedInfo: %v", err)
	}
	sigB64 := base64.StdEncoding.EncodeToString(sigBytes)

	sigElem := fmt.Sprintf(`<ds:Signature xmlns:ds="http://www.w3.org/2000/09/xmldsig#">%s<ds:SignatureValue>%s</ds:SignatureValue></ds:Signature>`, signedInfo, sigB64)
	signedAssertion := strings.Replace(assertionBody, "<saml:Subject>", sigElem+"<saml:Subject>", 1)

	inRespAttr := ""
	if inResponseTo != "" {
		inRespAttr = fmt.Sprintf(` InResponseTo="%s"`, inResponseTo)
	}
	return fmt.Sprintf(
		`<samlp:Response xmlns:samlp="urn:oasis:names:tc:SAML:2.0:protocol" ID="resp-1"%s Version="2.0">`+
			`<samlp:Status><samlp:StatusCode Value="urn:oasis:names:tc:SAML:2.0:status:Success"/></samlp:Status>`+
			`%s</samlp:Response>`,
		inRespAttr, signedAssertion,
	)
}
