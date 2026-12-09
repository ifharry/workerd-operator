package config

import (
	"crypto/rand"
	"encoding/hex"
	"encoding/json"
	"os"
	"strconv"
	"strings"
)

// Config holds runtime configuration for workerd-api.
// Environment variable names follow docs/PROTOCOL.md sections 1, 8, 9, 10.
type Config struct {
	Port              int
	APIToken          string
	AccountID         string
	AccountName       string
	UserEmail         string
	Subdomain         string
	PublicBaseURL     string
	PublicDomain      string
	BackendMode       string // "k8s" or "memory"
	WorkersNamespace  string
	OperatorNamespace string
	RPCTCPAddr        string
	RPCHTTPURL        string
	RPCAuthToken      string
	UIDistDir         string
	DefaultWorkerdURL string

	// Phase 4: POP identity
	POPID       string
	POPName     string
	POPRegion   string
	POPCoast    string
	POPRole     string
	POPPriority int

	// Phase 5: Multi-Region Cluster & Anycast
	AnycastIPs       []string
	AnycastDomain    string
	ClusterPeerAPIs  map[string]string
	AnycastRouterURL string

	// Phase 5: White-Label Company Branding seed
	BrandName        string
	BrandTagline     string
	BrandLogoURL     string
	BrandLogoDarkURL string
	BrandFaviconURL  string
	BrandDomain      string
	BrandAccentColor string
	BrandSupportURL  string

	// Phase 6: 26-Binding Feature Toggle Config (BINDINGS_CONFIG_JSON + BINDING_<KEY>_ENABLED)
	BindingsEnabled map[string]bool

	// Phase 4: Authentication & OAuth 2.0
	AuthMode              string // "disabled" | "optional" | "required"
	AuthAdminUser         string
	AuthAdminEmail        string
	AuthAdminPassword     string
	AuthSessionSecret     string
	OAuthAllowedClientIDs []string

	// Phase 4: OIDC / Okta SSO
	OIDCEnabled      bool
	OIDCName         string
	OIDCIssuerURL    string
	OIDCClientID     string
	OIDCClientSecret string
	OIDCRedirectURL  string
	OIDCScopes       []string
	OIDCGroupsClaim  string
	OIDCAdminGroups  []string
	OIDCDevGroups    []string

	// Phase 4: SAML 2.0 SP
	SAMLEnabled        bool
	SAMLName           string
	SAMLEntityID       string
	SAMLACSURL         string
	SAMLIDPSSOURL      string
	SAMLIDPCertPEM     string
	SAMLIDPMetadataURL string
	SAMLGroupsAttr     string
	SAMLAdminGroups    []string
	SAMLDevGroups      []string
}

// Default Wrangler v4 OAuth client IDs (prod + staging) per docs/WRANGLER_API_SPEC.md §6.1.
var DefaultWranglerClientIDs = []string{
	"54d11594-84e4-41aa-b438-e81b8fa78ee7",
	"4b2ea6cc-9421-4761-874b-ce550e0e3def",
}

// LoadFromEnv loads configuration from environment variables with sensible defaults.
func LoadFromEnv() Config {
	port := 8787
	if raw := strings.TrimSpace(os.Getenv("API_PORT")); raw != "" {
		if p, err := strconv.Atoi(raw); err == nil && p > 0 {
			port = p
		}
	}

	publicDomain := strings.TrimSpace(os.Getenv("PUBLIC_DOMAIN"))
	if publicDomain == "" {
		publicDomain = strings.TrimSpace(os.Getenv("WORKERD_DOMAIN"))
	}

	backendMode := strings.ToLower(strings.TrimSpace(os.Getenv("BACKEND_MODE")))
	if backendMode == "" {
		if os.Getenv("KUBERNETES_SERVICE_HOST") != "" {
			backendMode = "k8s"
		} else {
			backendMode = "memory"
		}
	}

	publicBase := strings.TrimRight(envOrDefault("PUBLIC_BASE_URL", "http://localhost:"+strconv.Itoa(port)), "/")

	// Auth mode: AUTH_MODE ("disabled"|"optional"|"required") takes precedence;
	// fallback to AUTH_ENABLED=true -> "required", else "optional".
	authMode := strings.ToLower(strings.TrimSpace(os.Getenv("AUTH_MODE")))
	if authMode == "" {
		if parseBoolEnv("AUTH_ENABLED") {
			authMode = "required"
		} else {
			authMode = "optional"
		}
	}
	if authMode != "disabled" && authMode != "optional" && authMode != "required" {
		authMode = "optional"
	}

	sessionSecret := strings.TrimSpace(os.Getenv("AUTH_SESSION_SECRET"))
	if sessionSecret == "" {
		var b [32]byte
		_, _ = rand.Read(b[:])
		sessionSecret = hex.EncodeToString(b[:])
	}

	allowedClients := append([]string{}, DefaultWranglerClientIDs...)
	for _, cid := range splitCSV(os.Getenv("OAUTH_ALLOWED_CLIENT_IDS")) {
		allowedClients = append(allowedClients, cid)
	}
	if cid := strings.TrimSpace(os.Getenv("WRANGLER_CLIENT_ID")); cid != "" {
		allowedClients = append(allowedClients, cid)
	}

	// OIDC / Okta shortcut
	oktaDomain := strings.TrimSpace(os.Getenv("AUTH_OKTA_DOMAIN"))
	oidcIssuer := strings.TrimRight(strings.TrimSpace(os.Getenv("OIDC_ISSUER_URL")), "/")
	if oidcIssuer == "" && oktaDomain != "" {
		domain := strings.TrimPrefix(strings.TrimPrefix(oktaDomain, "https://"), "http://")
		domain = strings.TrimRight(domain, "/")
		oidcIssuer = "https://" + domain + "/oauth2/default"
	}
	oidcName := strings.TrimSpace(os.Getenv("OIDC_NAME"))
	if oidcName == "" {
		if oktaDomain != "" {
			oidcName = "Okta"
		} else {
			oidcName = "OIDC SSO"
		}
	}
	oidcClientID := strings.TrimSpace(os.Getenv("OIDC_CLIENT_ID"))
	oidcEnabled := parseBoolEnv("OIDC_ENABLED") || (oidcIssuer != "" && oidcClientID != "")
	oidcScopes := strings.Fields(envOrDefault("OIDC_SCOPES", "openid profile email groups"))
	oidcRedirect := envOrDefault("OIDC_REDIRECT_URL", publicBase+"/auth/oidc/callback")

	// SAML 2.0
	samlIDPSSO := strings.TrimSpace(os.Getenv("SAML_IDP_SSO_URL"))
	samlEnabled := parseBoolEnv("SAML_ENABLED") || samlIDPSSO != ""

	popPriority := 100
	if raw := strings.TrimSpace(os.Getenv("POP_PRIORITY")); raw != "" {
		if v, err := strconv.Atoi(raw); err == nil {
			popPriority = v
		}
	}

	popID := envOrDefault("POP_ID", "pop-local")
	popRegion := envOrDefault("POP_REGION", "local")
	popCoast := strings.ToLower(strings.TrimSpace(os.Getenv("POP_COAST")))
	if popCoast == "" {
		popCoast = InferCoast(popID, popRegion)
	}
	popRole := strings.ToLower(strings.TrimSpace(os.Getenv("POP_ROLE")))
	if popRole == "" {
		popRole = "edge"
	}

	anycastIPs := splitCSV(os.Getenv("ANYCAST_IPS"))
	if len(anycastIPs) == 0 {
		anycastIPs = splitCSV(os.Getenv("ANYCAST_VIPS"))
	}
	anycastDomain := strings.TrimPrefix(strings.ToLower(strings.TrimSpace(os.Getenv("ANYCAST_DOMAIN"))), ".")
	if anycastDomain == "" {
		anycastDomain = strings.TrimPrefix(strings.ToLower(publicDomain), ".")
	}
	brandDomain := strings.TrimPrefix(strings.ToLower(strings.TrimSpace(os.Getenv("BRAND_DOMAIN"))), ".")
	if brandDomain == "" {
		brandDomain = anycastDomain
	}
	if brandDomain == "" {
		brandDomain = "edge.workerd.local"
	}

	return Config{
		Port:              port,
		APIToken:          envOrDefault("API_TOKEN", "dev-token"),
		AccountID:         envOrDefault("ACCOUNT_ID", "default"),
		AccountName:       envOrDefault("ACCOUNT_NAME", "workerd-operator"),
		UserEmail:         envOrDefault("USER_EMAIL", "dev@workerd.local"),
		Subdomain:         envOrDefault("SUBDOMAIN", "workerd-local"),
		PublicBaseURL:     publicBase,
		PublicDomain:      strings.TrimPrefix(strings.ToLower(publicDomain), "."),
		BackendMode:       backendMode,
		WorkersNamespace:  envOrDefault("WORKERS_NAMESPACE", "default"),
		OperatorNamespace: envOrDefault("OPERATOR_NAMESPACE", "workerd-system"),
		RPCTCPAddr:        strings.TrimSpace(os.Getenv("RPC_TCP_ADDR")),
		RPCHTTPURL:        strings.TrimRight(strings.TrimSpace(os.Getenv("RPC_HTTP_URL")), "/"),
		RPCAuthToken:      os.Getenv("RPC_AUTH_TOKEN"),
		UIDistDir:         strings.TrimSpace(os.Getenv("UI_DIST_DIR")),
		DefaultWorkerdURL: strings.TrimRight(strings.TrimSpace(os.Getenv("DEFAULT_WORKERD_URL")), "/"),

		POPID:       popID,
		POPName:     strings.TrimSpace(os.Getenv("POP_NAME")),
		POPRegion:   popRegion,
		POPCoast:    popCoast,
		POPRole:     popRole,
		POPPriority: popPriority,

		AnycastIPs:       anycastIPs,
		AnycastDomain:    anycastDomain,
		ClusterPeerAPIs:  parsePeerAPIs(os.Getenv("CLUSTER_PEER_APIS")),
		AnycastRouterURL: strings.TrimRight(strings.TrimSpace(os.Getenv("ANYCAST_ROUTER_URL")), "/"),

		BrandName:        envOrDefault("BRAND_NAME", "Workerd Operator"),
		BrandTagline:     envOrDefault("BRAND_TAGLINE", "Self-Hosted Cloudflare Workers Edge Platform"),
		BrandLogoURL:     strings.TrimSpace(os.Getenv("BRAND_LOGO_URL")),
		BrandLogoDarkURL: strings.TrimSpace(os.Getenv("BRAND_LOGO_DARK_URL")),
		BrandFaviconURL:  strings.TrimSpace(os.Getenv("BRAND_FAVICON_URL")),
		BrandDomain:      brandDomain,
		BrandAccentColor: envOrDefault("BRAND_ACCENT_COLOR", "#F6821F"),
		BrandSupportURL:  strings.TrimSpace(os.Getenv("BRAND_SUPPORT_URL")),

		BindingsEnabled: ParseBindingsConfig(os.Getenv("BINDINGS_CONFIG_JSON")),

		AuthMode:              authMode,
		AuthAdminUser:         envOrDefault("AUTH_ADMIN_USER", "admin"),
		AuthAdminEmail:        envOrDefault("AUTH_ADMIN_EMAIL", "admin@workerd.local"),
		AuthAdminPassword:     envOrDefault("AUTH_ADMIN_PASSWORD", "admin"),
		AuthSessionSecret:     sessionSecret,
		OAuthAllowedClientIDs: allowedClients,

		OIDCEnabled:      oidcEnabled,
		OIDCName:         oidcName,
		OIDCIssuerURL:    oidcIssuer,
		OIDCClientID:     oidcClientID,
		OIDCClientSecret: strings.TrimSpace(os.Getenv("OIDC_CLIENT_SECRET")),
		OIDCRedirectURL:  oidcRedirect,
		OIDCScopes:       oidcScopes,
		OIDCGroupsClaim:  envOrDefault("OIDC_GROUPS_CLAIM", "groups"),
		OIDCAdminGroups:  splitCSV(envOrDefault("OIDC_ADMIN_GROUPS", "workerd-admins")),
		OIDCDevGroups:    splitCSV(envOrDefault("OIDC_DEV_GROUPS", "workerd-devs")),

		SAMLEnabled:        samlEnabled,
		SAMLName:           envOrDefault("SAML_NAME", "Okta SAML"),
		SAMLEntityID:       envOrDefault("SAML_ENTITY_ID", publicBase+"/auth/saml/metadata"),
		SAMLACSURL:         envOrDefault("SAML_ACS_URL", publicBase+"/auth/saml/acs"),
		SAMLIDPSSOURL:      samlIDPSSO,
		SAMLIDPCertPEM:     strings.TrimSpace(os.Getenv("SAML_IDP_CERT_PEM")),
		SAMLIDPMetadataURL: strings.TrimSpace(os.Getenv("SAML_IDP_METADATA_URL")),
		SAMLGroupsAttr:     envOrDefault("SAML_GROUPS_ATTR", "groups"),
		SAMLAdminGroups:    splitCSV(envOrDefault("SAML_ADMIN_GROUPS", "workerd-admins")),
		SAMLDevGroups:      splitCSV(envOrDefault("SAML_DEV_GROUPS", "workerd-devs")),
	}
}

// WorkerPublicURL returns the externally reachable URL for a worker.
func (c Config) WorkerPublicURL(scriptName string) string {
	if c.PublicDomain != "" {
		scheme := "https"
		if strings.HasPrefix(c.PublicBaseURL, "http://") {
			scheme = "http"
		}
		return scheme + "://" + scriptName + "." + c.PublicDomain
	}
	base := strings.TrimRight(c.PublicBaseURL, "/")
	if base == "" {
		base = "http://localhost:" + strconv.Itoa(c.Port)
	}
	return base + "/w/" + scriptName
}

// WorkerPreviewSuffix returns the preview URL suffix for Wrangler metadata.
func (c Config) WorkerPreviewSuffix(scriptName string) string {
	if c.PublicDomain != "" {
		return "-" + scriptName + "." + c.PublicDomain
	}
	return "-" + scriptName + "." + c.Subdomain + ".workers.dev"
}

// WranglerAPIBaseURL returns the base URL developers should export as CLOUDFLARE_API_BASE_URL.
func (c Config) WranglerAPIBaseURL() string {
	base := strings.TrimRight(c.PublicBaseURL, "/")
	if base == "" {
		base = "http://localhost:" + strconv.Itoa(c.Port)
	}
	return base + "/client/v4"
}

func envOrDefault(key, fallback string) string {
	if val := strings.TrimSpace(os.Getenv(key)); val != "" {
		return val
	}
	return fallback
}

func parseBoolEnv(key string) bool {
	v := strings.ToLower(strings.TrimSpace(os.Getenv(key)))
	return v == "1" || v == "true" || v == "yes"
}

func splitCSV(raw string) []string {
	if strings.TrimSpace(raw) == "" {
		return nil
	}
	parts := strings.Split(raw, ",")
	out := make([]string, 0, len(parts))
	for _, p := range parts {
		if s := strings.TrimSpace(p); s != "" {
			out = append(out, s)
		}
	}
	return out
}

// parsePeerAPIs parses CLUSTER_PEER_APIS of the form "pop-us-west=http://api-west:8787,pop-eu=http://api-eu:8787".
func parsePeerAPIs(raw string) map[string]string {
	entries := splitCSV(raw)
	if len(entries) == 0 {
		return nil
	}
	out := make(map[string]string, len(entries))
	for _, e := range entries {
		idx := strings.IndexByte(e, '=')
		if idx <= 0 || idx >= len(e)-1 {
			continue
		}
		popID := strings.TrimSpace(e[:idx])
		u := strings.TrimRight(strings.TrimSpace(e[idx+1:]), "/")
		if popID != "" && u != "" {
			out[popID] = u
		}
	}
	return out
}

// InferCoast infers "east" or "west" from a POP ID or region string when POP_COAST is unset.
func InferCoast(popID, region string) string {
	combined := strings.ToLower(popID + " " + region)
	switch {
	case strings.Contains(combined, "west") || strings.Contains(combined, "pacific") ||
		strings.Contains(combined, "sjc") || strings.Contains(combined, "lax") ||
		strings.Contains(combined, "pdx") || strings.Contains(combined, "sea") ||
		strings.Contains(combined, "oregon"):
		return "west"
	case strings.Contains(combined, "east") || strings.Contains(combined, "atlantic") ||
		strings.Contains(combined, "iad") || strings.Contains(combined, "ewr") ||
		strings.Contains(combined, "jfk") || strings.Contains(combined, "virginia"):
		return "east"
	default:
		return ""
	}
}

// ParseBindingsConfig parses BINDINGS_CONFIG_JSON of the form
// {"ai":{"enabled":true},"stream":{"enabled":false}} or {"stream":false}.
func ParseBindingsConfig(raw string) map[string]bool {
	raw = strings.TrimSpace(raw)
	if raw == "" {
		return nil
	}
	var parsed map[string]json.RawMessage
	if err := json.Unmarshal([]byte(raw), &parsed); err != nil {
		return nil
	}
	out := make(map[string]bool, len(parsed))
	for k, v := range parsed {
		key := strings.ToLower(strings.TrimSpace(k))
		if key == "" {
			continue
		}
		var b bool
		if err := json.Unmarshal(v, &b); err == nil {
			out[key] = b
			continue
		}
		var obj struct {
			Enabled *bool `json:"enabled"`
		}
		if err := json.Unmarshal(v, &obj); err == nil && obj.Enabled != nil {
			out[key] = *obj.Enabled
		}
	}
	return out
}

// IsBindingEnabled reports whether the given canonical Cloudflare binding key (e.g. "ai", "vectorize")
// is enabled according to per-binding env override (BINDING_<KEY_UPPER>_ENABLED),
// BINDINGS_CONFIG_JSON, and Config.BindingsEnabled. Defaults to true when unspecified.
func (c Config) IsBindingEnabled(key string) bool {
	norm := strings.ToLower(strings.TrimSpace(key))
	if norm == "" {
		return true
	}
	// 1. Highest precedence: per-binding env var BINDING_<KEY_UPPER>_ENABLED=true|false
	envKey := "BINDING_" + strings.ToUpper(strings.ReplaceAll(norm, "-", "_")) + "_ENABLED"
	if raw, ok := os.LookupEnv(envKey); ok {
		v := strings.ToLower(strings.TrimSpace(raw))
		if v == "false" || v == "0" || v == "no" || v == "off" {
			return false
		}
		if v == "true" || v == "1" || v == "yes" || v == "on" {
			return true
		}
	}
	// 2. Explicit map on Config
	if c.BindingsEnabled != nil {
		if enabled, ok := c.BindingsEnabled[norm]; ok {
			return enabled
		}
	}
	// 3. Fallback dynamic lookup of BINDINGS_CONFIG_JSON if Config wasn't loaded via LoadFromEnv
	if raw := strings.TrimSpace(os.Getenv("BINDINGS_CONFIG_JSON")); raw != "" {
		if m := ParseBindingsConfig(raw); m != nil {
			if enabled, ok := m[norm]; ok {
				return enabled
			}
		}
	}
	return true
}
