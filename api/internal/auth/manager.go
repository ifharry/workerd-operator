package auth

import (
	"crypto/hmac"
	"crypto/pbkdf2"
	"crypto/rand"
	"crypto/sha256"
	"crypto/subtle"
	"encoding/base64"
	"encoding/hex"
	"errors"
	"fmt"
	"net/http"
	"sort"
	"strings"
	"sync"
	"time"

	"github.com/ifharry/workerd-operator/api/internal/config"
)

const (
	SessionCookieName = "workerd_session"
	sessionTTL        = 24 * time.Hour
	pbkdf2Iterations  = 100_000
	pbkdf2KeyLen      = 32
)

// Roles supported by workerd-operator RBAC.
const (
	RoleAdmin     = "admin"
	RoleDeveloper = "developer"
	RoleViewer    = "viewer"
)

// User represents a local or federated (OIDC/SAML) user account.
type User struct {
	ID           string    `json:"id"`
	Username     string    `json:"username"`
	Email        string    `json:"email"`
	DisplayName  string    `json:"display_name"`
	Role         string    `json:"role"`
	Provider     string    `json:"provider"` // "local" | "oidc" | "saml" | "api_token"
	Groups       []string  `json:"groups,omitempty"`
	PasswordHash string    `json:"-"`
	CreatedAt    time.Time `json:"created_at"`
}

// Principal represents an authenticated caller resolved from cookie, OAuth token, PAT, or static API token.
type Principal struct {
	User     User
	AuthType string // "session" | "oauth" | "pat" | "api_token"
	TokenID  string
	Scopes   []string
}

// PersonalToken represents metadata for a user-created Personal API Token (PAT).
type PersonalToken struct {
	ID         string     `json:"id"`
	UserID     string     `json:"-"`
	Name       string     `json:"name"`
	Prefix     string     `json:"prefix"`
	Role       string     `json:"role"`
	Hash       string     `json:"-"`
	CreatedAt  time.Time  `json:"created_at"`
	ExpiresAt  *time.Time `json:"expires_at,omitempty"`
	LastUsedAt *time.Time `json:"last_used_at,omitempty"`
}

type sessionRecord struct {
	ID        string
	UserID    string
	User      User
	ExpiresAt time.Time
}

type oauthPendingRequest struct {
	RequestID           string
	ClientID            string
	ClientName          string
	RedirectURI         string
	Scope               string
	State               string
	CodeChallenge       string
	CodeChallengeMethod string
	ExpiresAt           time.Time
}

type oauthAuthCode struct {
	Code                string
	ClientID            string
	RedirectURI         string
	Scope               string
	CodeChallenge       string
	CodeChallengeMethod string
	User                User
	ExpiresAt           time.Time
	Used                bool
}

type oauthAccessToken struct {
	Token     string
	RefreshID string
	ClientID  string
	Scope     string
	User      User
	ExpiresAt time.Time
}

type oauthRefreshToken struct {
	Token     string
	ClientID  string
	Scope     string
	User      User
	ExpiresAt time.Time
}

type oidcPendingState struct {
	State        string
	Nonce        string
	CodeVerifier string
	NextURL      string
	ExpiresAt    time.Time
}

type samlPendingRequest struct {
	ID        string
	NextURL   string
	ExpiresAt time.Time
}

// Manager coordinates local password auth, sessions, PATs, OAuth2+PKCE (wrangler login),
// OIDC/Okta SSO, and SAML 2.0 SP authentication.
type Manager struct {
	cfg        config.Config
	httpClient *http.Client

	mu             sync.RWMutex
	users          map[string]*User // keyed by ID
	usersByName    map[string]string
	sessions       map[string]*sessionRecord
	pats           map[string]*PersonalToken // keyed by ID
	patsByHash     map[string]string         // sha256(secret) -> ID
	oauthPending   map[string]*oauthPendingRequest
	oauthCodes     map[string]*oauthAuthCode
	oauthAccess    map[string]*oauthAccessToken
	oauthRefresh   map[string]*oauthRefreshToken
	oidcStates     map[string]*oidcPendingState
	oidcDiscovery  *oidcDiscoveryDoc
	oidcDiscExpiry time.Time
	oidcJWKS       map[string]any // kid -> *rsa.PublicKey or *ecdsa.PublicKey
	oidcJWKSExpiry time.Time
	samlPending    map[string]*samlPendingRequest
}

// NewManager initializes the Auth Manager and seeds the bootstrap admin user.
func NewManager(cfg config.Config) *Manager {
	m := &Manager{
		cfg:          cfg,
		httpClient:   &http.Client{Timeout: 10 * time.Second},
		users:        make(map[string]*User),
		usersByName:  make(map[string]string),
		sessions:     make(map[string]*sessionRecord),
		pats:         make(map[string]*PersonalToken),
		patsByHash:   make(map[string]string),
		oauthPending: make(map[string]*oauthPendingRequest),
		oauthCodes:   make(map[string]*oauthAuthCode),
		oauthAccess:  make(map[string]*oauthAccessToken),
		oauthRefresh: make(map[string]*oauthRefreshToken),
		oidcStates:   make(map[string]*oidcPendingState),
		oidcJWKS:     make(map[string]any),
		samlPending:  make(map[string]*samlPendingRequest),
	}

	adminUser := nonEmpty(cfg.AuthAdminUser, "admin")
	adminEmail := nonEmpty(cfg.AuthAdminEmail, "admin@workerd.local")
	adminPass := nonEmpty(cfg.AuthAdminPassword, "admin")
	_, _ = m.CreateLocalUser(adminUser, adminEmail, "Cluster Admin", adminPass, RoleAdmin)
	return m
}

// AuthMode returns "disabled", "optional", or "required".
func (m *Manager) AuthMode() string {
	if m == nil || m.cfg.AuthMode == "" {
		return "optional"
	}
	return m.cfg.AuthMode
}

// AuthEnabled returns true when authentication is enforced (AUTH_MODE=required).
func (m *Manager) AuthEnabled() bool {
	return m.AuthMode() == "required"
}

// HashPassword derives a salted PBKDF2-HMAC-SHA256 hash encoded as "pbkdf2$iters$saltHex$hashHex".
func HashPassword(password string) (string, error) {
	var salt [16]byte
	if _, err := rand.Read(salt[:]); err != nil {
		return "", err
	}
	dk, err := pbkdf2.Key(sha256.New, password, salt[:], pbkdf2Iterations, pbkdf2KeyLen)
	if err != nil {
		return "", err
	}
	return fmt.Sprintf("pbkdf2$%d$%s$%s", pbkdf2Iterations, hex.EncodeToString(salt[:]), hex.EncodeToString(dk)), nil
}

// VerifyPassword verifies a plaintext password against a stored PBKDF2 hash in constant time.
func VerifyPassword(password, encoded string) bool {
	parts := strings.Split(encoded, "$")
	if len(parts) != 4 || parts[0] != "pbkdf2" {
		return false
	}
	var iters int
	if _, err := fmt.Sscanf(parts[1], "%d", &iters); err != nil || iters <= 0 {
		return false
	}
	salt, err := hex.DecodeString(parts[2])
	if err != nil {
		return false
	}
	want, err := hex.DecodeString(parts[3])
	if err != nil {
		return false
	}
	got, err := pbkdf2.Key(sha256.New, password, salt, iters, len(want))
	if err != nil {
		return false
	}
	return subtle.ConstantTimeCompare(got, want) == 1
}

// CreateLocalUser creates a local password-authenticated user.
func (m *Manager) CreateLocalUser(username, email, displayName, password, role string) (*User, error) {
	username = strings.TrimSpace(username)
	if username == "" {
		return nil, errors.New("username is required")
	}
	if password == "" {
		return nil, errors.New("password is required")
	}
	role = normalizeRole(role)
	hash, err := HashPassword(password)
	if err != nil {
		return nil, err
	}
	if email == "" {
		email = username + "@workerd.local"
	}
	if displayName == "" {
		displayName = username
	}

	m.mu.Lock()
	defer m.mu.Unlock()
	if _, exists := m.usersByName[strings.ToLower(username)]; exists {
		return nil, errors.New("user already exists")
	}
	u := &User{
		ID:           "usr-" + randomHex(8),
		Username:     username,
		Email:        email,
		DisplayName:  displayName,
		Role:         role,
		Provider:     "local",
		Groups:       []string{},
		PasswordHash: hash,
		CreatedAt:    time.Now().UTC(),
	}
	m.users[u.ID] = u
	m.usersByName[strings.ToLower(username)] = u.ID
	cp := *u
	return &cp, nil
}

// AuthenticateLocal verifies username/email + password and returns the User.
func (m *Manager) AuthenticateLocal(identifier, password string) (*User, bool) {
	idLower := strings.ToLower(strings.TrimSpace(identifier))
	m.mu.RLock()
	defer m.mu.RUnlock()

	var target *User
	if uid, ok := m.usersByName[idLower]; ok {
		target = m.users[uid]
	} else {
		for _, u := range m.users {
			if strings.EqualFold(u.Email, idLower) && u.Provider == "local" {
				target = u
				break
			}
		}
	}
	if target == nil || target.PasswordHash == "" {
		return nil, false
	}
	if !VerifyPassword(password, target.PasswordHash) {
		return nil, false
	}
	cp := *target
	return &cp, true
}

// UpsertFederatedUser records or updates a user authenticated via OIDC or SAML.
func (m *Manager) UpsertFederatedUser(provider, username, email, displayName, role string, groups []string) User {
	m.mu.Lock()
	defer m.mu.Unlock()
	if username == "" {
		username = email
	}
	if displayName == "" {
		displayName = username
	}
	role = normalizeRole(role)
	key := strings.ToLower(provider + ":" + nonEmpty(email, username))
	if uid, ok := m.usersByName[key]; ok {
		u := m.users[uid]
		u.Email = nonEmpty(email, u.Email)
		u.DisplayName = nonEmpty(displayName, u.DisplayName)
		u.Role = role
		u.Groups = groups
		return *u
	}
	u := &User{
		ID:          "usr-" + randomHex(8),
		Username:    username,
		Email:       email,
		DisplayName: displayName,
		Role:        role,
		Provider:    provider,
		Groups:      groups,
		CreatedAt:   time.Now().UTC(),
	}
	m.users[u.ID] = u
	m.usersByName[key] = u.ID
	return *u
}

func (m *Manager) ListUsers() []User {
	m.mu.RLock()
	defer m.mu.RUnlock()
	out := make([]User, 0, len(m.users))
	for _, u := range m.users {
		out = append(out, *u)
	}
	sort.Slice(out, func(i, j int) bool { return out[i].Username < out[j].Username })
	return out
}

func (m *Manager) UpdateUser(id string, displayName, role, password *string) (*User, error) {
	m.mu.Lock()
	defer m.mu.Unlock()
	u, ok := m.users[id]
	if !ok {
		return nil, errors.New("user not found")
	}
	if displayName != nil && strings.TrimSpace(*displayName) != "" {
		u.DisplayName = strings.TrimSpace(*displayName)
	}
	if role != nil && strings.TrimSpace(*role) != "" {
		u.Role = normalizeRole(*role)
	}
	if password != nil && *password != "" {
		h, err := HashPassword(*password)
		if err != nil {
			return nil, err
		}
		u.PasswordHash = h
	}
	cp := *u
	return &cp, nil
}

func (m *Manager) DeleteUser(id string) error {
	m.mu.Lock()
	defer m.mu.Unlock()
	u, ok := m.users[id]
	if !ok {
		return errors.New("user not found")
	}
	delete(m.users, id)
	delete(m.usersByName, strings.ToLower(u.Username))
	delete(m.usersByName, strings.ToLower(u.Provider+":"+nonEmpty(u.Email, u.Username)))
	return nil
}

// CreatePersonalToken generates a new Personal API Token (wkd_pat_...) for a user.
func (m *Manager) CreatePersonalToken(u User, name string, expiresInDays int) (*PersonalToken, string, error) {
	name = strings.TrimSpace(name)
	if name == "" {
		return nil, "", errors.New("token name is required")
	}
	secret := "wkd_pat_" + randomBase64URL(32)
	hash := sha256Hex(secret)
	now := time.Now().UTC()
	var exp *time.Time
	if expiresInDays > 0 {
		t := now.Add(time.Duration(expiresInDays) * 24 * time.Hour)
		exp = &t
	}
	pat := &PersonalToken{
		ID:        "pat-" + randomHex(8),
		UserID:    u.ID,
		Name:      name,
		Prefix:    secret[:14],
		Role:      normalizeRole(u.Role),
		Hash:      hash,
		CreatedAt: now,
		ExpiresAt: exp,
	}
	m.mu.Lock()
	m.pats[pat.ID] = pat
	m.patsByHash[hash] = pat.ID
	m.mu.Unlock()

	cp := *pat
	return &cp, secret, nil
}

func (m *Manager) ListPersonalTokens(userID string, includeAll bool) []PersonalToken {
	m.mu.RLock()
	defer m.mu.RUnlock()
	out := make([]PersonalToken, 0, len(m.pats))
	for _, p := range m.pats {
		if includeAll || p.UserID == userID {
			out = append(out, *p)
		}
	}
	sort.Slice(out, func(i, j int) bool { return out[i].CreatedAt.After(out[j].CreatedAt) })
	return out
}

func (m *Manager) DeletePersonalToken(id, userID string, isAdmin bool) error {
	m.mu.Lock()
	defer m.mu.Unlock()
	p, ok := m.pats[id]
	if !ok {
		return errors.New("token not found")
	}
	if !isAdmin && p.UserID != userID {
		return errors.New("forbidden")
	}
	delete(m.pats, id)
	delete(m.patsByHash, p.Hash)
	return nil
}

// CreateSession creates a signed server-side session and sets the HttpOnly cookie.
func (m *Manager) CreateSession(w http.ResponseWriter, r *http.Request, u User) string {
	sid := randomBase64URL(24)
	rec := &sessionRecord{
		ID:        sid,
		UserID:    u.ID,
		User:      u,
		ExpiresAt: time.Now().UTC().Add(sessionTTL),
	}
	m.mu.Lock()
	m.sessions[sid] = rec
	m.mu.Unlock()

	signed := m.signCookieValue(sid)
	http.SetCookie(w, &http.Cookie{
		Name:     SessionCookieName,
		Value:    signed,
		Path:     "/",
		HttpOnly: true,
		SameSite: http.SameSiteLaxMode,
		Secure:   r != nil && (r.TLS != nil || strings.EqualFold(r.Header.Get("X-Forwarded-Proto"), "https")),
		MaxAge:   int(sessionTTL.Seconds()),
	})
	return sid
}

// ClearSession invalidates the session cookie if present.
func (m *Manager) ClearSession(w http.ResponseWriter, r *http.Request) {
	if c, err := r.Cookie(SessionCookieName); err == nil {
		if sid, ok := m.verifyCookieValue(c.Value); ok {
			m.mu.Lock()
			delete(m.sessions, sid)
			m.mu.Unlock()
		}
	}
	http.SetCookie(w, &http.Cookie{
		Name:     SessionCookieName,
		Value:    "",
		Path:     "/",
		HttpOnly: true,
		SameSite: http.SameSiteLaxMode,
		MaxAge:   -1,
	})
}

// AuthenticateRequest resolves a Principal from Bearer token, X-Auth-Key, or workerd_session cookie.
func (m *Manager) AuthenticateRequest(r *http.Request) (*Principal, bool) {
	if m == nil {
		return nil, false
	}

	// 1. Authorization: Bearer <token>
	authHdr := strings.TrimSpace(r.Header.Get("Authorization"))
	if strings.HasPrefix(strings.ToLower(authHdr), "bearer ") {
		tok := strings.TrimSpace(authHdr[len("bearer "):])
		if p, ok := m.AuthenticateBearerToken(tok); ok {
			return p, true
		}
		return nil, false
	}

	// 2. Legacy X-Auth-Key header
	if key := strings.TrimSpace(r.Header.Get("X-Auth-Key")); key != "" {
		if m.cfg.APIToken != "" && subtle.ConstantTimeCompare([]byte(key), []byte(m.cfg.APIToken)) == 1 {
			return m.staticAdminPrincipal("api_key"), true
		}
		return nil, false
	}

	// 3. Signed HttpOnly session cookie
	if c, err := r.Cookie(SessionCookieName); err == nil {
		if sid, ok := m.verifyCookieValue(c.Value); ok {
			m.mu.RLock()
			rec, exists := m.sessions[sid]
			m.mu.RUnlock()
			if exists && time.Now().UTC().Before(rec.ExpiresAt) {
				return &Principal{
					User:     rec.User,
					AuthType: "session",
					TokenID:  sid,
				}, true
			}
		}
	}

	return nil, false
}

// AuthenticateBearerToken validates static API_TOKEN, Personal API Token, or OAuth Access Token.
func (m *Manager) AuthenticateBearerToken(tok string) (*Principal, bool) {
	if tok == "" {
		return nil, false
	}

	// Static API token
	if m.cfg.APIToken != "" && subtle.ConstantTimeCompare([]byte(tok), []byte(m.cfg.APIToken)) == 1 {
		return m.staticAdminPrincipal("api_token"), true
	}

	// OAuth Access Token (wkd_oa_...)
	if strings.HasPrefix(tok, "wkd_oa_") {
		m.mu.RLock()
		at, ok := m.oauthAccess[tok]
		m.mu.RUnlock()
		if ok && time.Now().UTC().Before(at.ExpiresAt) {
			return &Principal{
				User:     at.User,
				AuthType: "oauth",
				TokenID:  "oauth-" + sha256Hex(tok)[:12],
				Scopes:   strings.Fields(at.Scope),
			}, true
		}
		return nil, false
	}

	// Personal API Token (wkd_pat_...)
	if strings.HasPrefix(tok, "wkd_pat_") {
		h := sha256Hex(tok)
		m.mu.Lock()
		defer m.mu.Unlock()
		patID, ok := m.patsByHash[h]
		if !ok {
			return nil, false
		}
		pat := m.pats[patID]
		if pat == nil {
			return nil, false
		}
		now := time.Now().UTC()
		if pat.ExpiresAt != nil && now.After(*pat.ExpiresAt) {
			return nil, false
		}
		pat.LastUsedAt = &now
		u := User{
			ID:          pat.UserID,
			Username:    pat.Name,
			Email:       m.cfg.UserEmail,
			DisplayName: pat.Name,
			Role:        pat.Role,
			Provider:    "pat",
		}
		if stored, ok := m.users[pat.UserID]; ok {
			u = *stored
			u.Role = pat.Role
		}
		return &Principal{
			User:     u,
			AuthType: "pat",
			TokenID:  pat.ID,
		}, true
	}

	return nil, false
}

func (m *Manager) staticAdminPrincipal(authType string) *Principal {
	return &Principal{
		User: User{
			ID:          "usr-workerd",
			Username:    nonEmpty(m.cfg.AuthAdminUser, "admin"),
			Email:       nonEmpty(m.cfg.UserEmail, "dev@workerd.local"),
			DisplayName: "API Token Admin",
			Role:        RoleAdmin,
			Provider:    "api_token",
		},
		AuthType: authType,
		TokenID:  "tok-workerd",
	}
}

func (m *Manager) signCookieValue(sid string) string {
	mac := hmac.New(sha256.New, []byte(m.cfg.AuthSessionSecret))
	_, _ = mac.Write([]byte(sid))
	sig := base64.RawURLEncoding.EncodeToString(mac.Sum(nil))
	return sid + "." + sig
}

func (m *Manager) verifyCookieValue(val string) (string, bool) {
	parts := strings.Split(val, ".")
	if len(parts) != 2 {
		return "", false
	}
	expected := m.signCookieValue(parts[0])
	if subtle.ConstantTimeCompare([]byte(val), []byte(expected)) != 1 {
		return "", false
	}
	return parts[0], true
}

// MapGroupsToRole resolves RBAC role from IdP group claims using configured admin/dev group lists.
func MapGroupsToRole(groups, adminGroups, devGroups []string) string {
	for _, g := range groups {
		for _, ag := range adminGroups {
			if strings.EqualFold(strings.TrimSpace(g), strings.TrimSpace(ag)) {
				return RoleAdmin
			}
		}
	}
	for _, g := range groups {
		for _, dg := range devGroups {
			if strings.EqualFold(strings.TrimSpace(g), strings.TrimSpace(dg)) {
				return RoleDeveloper
			}
		}
	}
	return RoleViewer
}

func normalizeRole(role string) string {
	switch strings.ToLower(strings.TrimSpace(role)) {
	case RoleAdmin:
		return RoleAdmin
	case RoleDeveloper:
		return RoleDeveloper
	default:
		return RoleViewer
	}
}

func randomHex(nBytes int) string {
	b := make([]byte, nBytes)
	_, _ = rand.Read(b)
	return hex.EncodeToString(b)
}

func randomBase64URL(nBytes int) string {
	b := make([]byte, nBytes)
	_, _ = rand.Read(b)
	return base64.RawURLEncoding.EncodeToString(b)
}

func sha256Hex(s string) string {
	sum := sha256.Sum256([]byte(s))
	return hex.EncodeToString(sum[:])
}

func nonEmpty(a, b string) string {
	if strings.TrimSpace(a) != "" {
		return a
	}
	return b
}
