package config

import (
	"os"
	"strconv"
	"strings"
)

// Config holds runtime configuration for workerd-api.
// Environment variable names follow docs/PROTOCOL.md section 1.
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
		// Auto-detect in-cluster Kubernetes environment; default to memory locally.
		if os.Getenv("KUBERNETES_SERVICE_HOST") != "" {
			backendMode = "k8s"
		} else {
			backendMode = "memory"
		}
	}

	return Config{
		Port:              port,
		APIToken:          envOrDefault("API_TOKEN", "dev-token"),
		AccountID:         envOrDefault("ACCOUNT_ID", "default"),
		AccountName:       envOrDefault("ACCOUNT_NAME", "workerd-operator"),
		UserEmail:         envOrDefault("USER_EMAIL", "dev@workerd.local"),
		Subdomain:         envOrDefault("SUBDOMAIN", "workerd-local"),
		PublicBaseURL:     strings.TrimRight(envOrDefault("PUBLIC_BASE_URL", "http://localhost:8787"), "/"),
		PublicDomain:      strings.TrimPrefix(strings.ToLower(publicDomain), "."),
		BackendMode:       backendMode,
		WorkersNamespace:  envOrDefault("WORKERS_NAMESPACE", "default"),
		OperatorNamespace: envOrDefault("OPERATOR_NAMESPACE", "workerd-system"),
		RPCTCPAddr:        strings.TrimSpace(os.Getenv("RPC_TCP_ADDR")),
		RPCHTTPURL:        strings.TrimRight(strings.TrimSpace(os.Getenv("RPC_HTTP_URL")), "/"),
		RPCAuthToken:      os.Getenv("RPC_AUTH_TOKEN"),
		UIDistDir:         strings.TrimSpace(os.Getenv("UI_DIST_DIR")),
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
