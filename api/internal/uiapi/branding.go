package uiapi

import (
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"regexp"
	"strings"
	"sync"
	"time"

	"github.com/ifharry/workerd-operator/api/internal/auth"
	"github.com/ifharry/workerd-operator/api/internal/config"
)

const (
	// maxLogoDataURIBytes enforces the <= 512 KiB limit for data URI logos & favicons.
	maxLogoDataURIBytes = 512 * 1024
	// maxBrandingBodyBytes caps total PUT /api/v1/branding payload size (up to 3 logos + metadata).
	maxBrandingBodyBytes = 2 * 1024 * 1024
)

var hexColorRe = regexp.MustCompile(`^#([0-9a-fA-F]{3}|[0-9a-fA-F]{6}|[0-9a-fA-F]{8})$`)

// BrandingConfig holds runtime white-label branding configuration served on GET/PUT /api/v1/branding.
type BrandingConfig struct {
	CompanyName   string `json:"company_name"`
	Tagline       string `json:"tagline"`
	LogoURL       string `json:"logo_url"`
	LogoDarkURL   string `json:"logo_dark_url"`
	FaviconURL    string `json:"favicon_url"`
	PrimaryDomain string `json:"primary_domain"`
	AccentColor   string `json:"accent_color"`
	SupportURL    string `json:"support_url"`
	UpdatedAt     string `json:"updated_at"`
}

// brandingStore provides thread-safe runtime storage for white-label branding.
type brandingStore struct {
	mu  sync.RWMutex
	cfg BrandingConfig
}

func newBrandingStore(cfg config.Config) *brandingStore {
	companyName := strings.TrimSpace(cfg.BrandName)
	if companyName == "" {
		companyName = "Workerd Operator"
	}
	tagline := strings.TrimSpace(cfg.BrandTagline)
	if tagline == "" {
		tagline = "Self-Hosted Cloudflare Workers Edge Platform"
	}
	primaryDomain := strings.TrimPrefix(strings.ToLower(strings.TrimSpace(cfg.BrandDomain)), ".")
	if primaryDomain == "" {
		primaryDomain = strings.TrimPrefix(strings.ToLower(strings.TrimSpace(cfg.AnycastDomain)), ".")
	}
	if primaryDomain == "" {
		primaryDomain = strings.TrimPrefix(strings.ToLower(strings.TrimSpace(cfg.PublicDomain)), ".")
	}
	if primaryDomain == "" {
		primaryDomain = "edge.workerd.local"
	}
	accent := strings.TrimSpace(cfg.BrandAccentColor)
	if accent == "" {
		accent = "#F6821F"
	}
	return &brandingStore{
		cfg: BrandingConfig{
			CompanyName:   companyName,
			Tagline:       tagline,
			LogoURL:       strings.TrimSpace(cfg.BrandLogoURL),
			LogoDarkURL:   strings.TrimSpace(cfg.BrandLogoDarkURL),
			FaviconURL:    strings.TrimSpace(cfg.BrandFaviconURL),
			PrimaryDomain: primaryDomain,
			AccentColor:   accent,
			SupportURL:    strings.TrimSpace(cfg.BrandSupportURL),
			UpdatedAt:     time.Now().UTC().Format(time.RFC3339),
		},
	}
}

func (b *brandingStore) Get() BrandingConfig {
	b.mu.RLock()
	defer b.mu.RUnlock()
	return b.cfg
}

func (b *brandingStore) Set(next BrandingConfig) BrandingConfig {
	b.mu.Lock()
	defer b.mu.Unlock()
	next.UpdatedAt = time.Now().UTC().Format(time.RFC3339)
	b.cfg = next
	return b.cfg
}

// handleGetBranding serves public GET /api/v1/branding (accessible even when AUTH_MODE=required).
func (h *Handler) handleGetBranding(w http.ResponseWriter, _ *http.Request) {
	w.Header().Set("Cache-Control", "no-cache")
	writeJSON(w, http.StatusOK, h.branding.Get())
}

// handleUpdateBranding handles PUT /api/v1/branding with validation and admin RBAC enforcement.
func (h *Handler) handleUpdateBranding(w http.ResponseWriter, r *http.Request) {
	// Enforce admin role when AUTH_MODE=required, or whenever a caller presents credentials.
	if h.auth != nil {
		p, ok := h.auth.AuthenticateRequest(r)
		if !ok {
			if h.auth.AuthEnabled() {
				writeJSON(w, http.StatusUnauthorized, map[string]any{"error": "authentication required"})
				return
			}
		} else if p.User.Role != auth.RoleAdmin {
			writeJSON(w, http.StatusForbidden, map[string]any{"error": "admin role required to update branding"})
			return
		}
	}

	raw, err := io.ReadAll(io.LimitReader(r.Body, maxBrandingBodyBytes+1))
	if err != nil {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": "failed to read request body"})
		return
	}
	if len(raw) > maxBrandingBodyBytes {
		writeJSON(w, http.StatusRequestEntityTooLarge, map[string]any{"error": "branding payload exceeds 2 MiB limit"})
		return
	}

	var patch struct {
		CompanyName   *string `json:"company_name"`
		Tagline       *string `json:"tagline"`
		LogoURL       *string `json:"logo_url"`
		LogoDarkURL   *string `json:"logo_dark_url"`
		FaviconURL    *string `json:"favicon_url"`
		PrimaryDomain *string `json:"primary_domain"`
		AccentColor   *string `json:"accent_color"`
		SupportURL    *string `json:"support_url"`
	}
	if err := json.Unmarshal(raw, &patch); err != nil {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": "invalid branding JSON: " + err.Error()})
		return
	}

	next := h.branding.Get()

	if patch.CompanyName != nil {
		name := strings.TrimSpace(*patch.CompanyName)
		if name == "" {
			writeJSON(w, http.StatusBadRequest, map[string]any{"error": "company_name cannot be empty"})
			return
		}
		if len(name) > 120 {
			writeJSON(w, http.StatusBadRequest, map[string]any{"error": "company_name must be <= 120 characters"})
			return
		}
		next.CompanyName = name
	}

	if patch.Tagline != nil {
		tl := strings.TrimSpace(*patch.Tagline)
		if len(tl) > 240 {
			writeJSON(w, http.StatusBadRequest, map[string]any{"error": "tagline must be <= 240 characters"})
			return
		}
		next.Tagline = tl
	}

	if patch.LogoURL != nil {
		val := strings.TrimSpace(*patch.LogoURL)
		if err := validateLogoField("logo_url", val); err != nil {
			writeJSON(w, http.StatusBadRequest, map[string]any{"error": err.Error()})
			return
		}
		next.LogoURL = val
	}

	if patch.LogoDarkURL != nil {
		val := strings.TrimSpace(*patch.LogoDarkURL)
		if err := validateLogoField("logo_dark_url", val); err != nil {
			writeJSON(w, http.StatusBadRequest, map[string]any{"error": err.Error()})
			return
		}
		next.LogoDarkURL = val
	}

	if patch.FaviconURL != nil {
		val := strings.TrimSpace(*patch.FaviconURL)
		if err := validateLogoField("favicon_url", val); err != nil {
			writeJSON(w, http.StatusBadRequest, map[string]any{"error": err.Error()})
			return
		}
		next.FaviconURL = val
	}

	if patch.PrimaryDomain != nil {
		dom := strings.TrimPrefix(strings.ToLower(strings.TrimSpace(*patch.PrimaryDomain)), ".")
		dom = strings.TrimRight(dom, "/")
		if len(dom) > 253 || strings.ContainsAny(dom, " \t\r\n") || strings.Contains(dom, "://") {
			writeJSON(w, http.StatusBadRequest, map[string]any{"error": "primary_domain must be a valid hostname without scheme"})
			return
		}
		next.PrimaryDomain = dom
	}

	if patch.AccentColor != nil {
		col := strings.TrimSpace(*patch.AccentColor)
		if col != "" && !hexColorRe.MatchString(col) {
			writeJSON(w, http.StatusBadRequest, map[string]any{"error": "accent_color must be a valid hex color (e.g. #F6821F)"})
			return
		}
		next.AccentColor = col
	}

	if patch.SupportURL != nil {
		su := strings.TrimSpace(*patch.SupportURL)
		if su != "" {
			lower := strings.ToLower(su)
			if !strings.HasPrefix(lower, "https://") && !strings.HasPrefix(lower, "http://") && !strings.HasPrefix(lower, "mailto:") {
				writeJSON(w, http.StatusBadRequest, map[string]any{"error": "support_url must start with https://, http://, or mailto:"})
				return
			}
			if len(su) > 2048 {
				writeJSON(w, http.StatusBadRequest, map[string]any{"error": "support_url must be <= 2048 characters"})
				return
			}
		}
		next.SupportURL = su
	}

	saved := h.branding.Set(next)
	writeJSON(w, http.StatusOK, saved)
}

func validateLogoField(field, val string) error {
	if val == "" {
		return nil
	}
	lower := strings.ToLower(val)
	if strings.HasPrefix(lower, "data:") {
		if !strings.HasPrefix(lower, "data:image/") {
			return fmt.Errorf("%s data URI must use an image/* MIME type", field)
		}
		if len(val) > maxLogoDataURIBytes {
			return fmt.Errorf("%s data URI exceeds maximum size of 512 KiB (%d bytes)", field, len(val))
		}
		return nil
	}
	if strings.HasPrefix(lower, "https://") || strings.HasPrefix(lower, "http://") || strings.HasPrefix(val, "/") {
		if len(val) > 4096 {
			return fmt.Errorf("%s URL exceeds 4096 characters", field)
		}
		return nil
	}
	return fmt.Errorf("%s must be an https://, http://, relative / path, or data:image/* URI", field)
}
