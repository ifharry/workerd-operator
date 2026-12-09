package store

import (
	"fmt"
	"strings"
	"time"

	"github.com/ifharry/workerd-operator/api/internal/model"
)

// NormalizeHostname cleans and validates a Custom Domain hostname (lowercase FQDN, no scheme/port/path).
func NormalizeHostname(raw string) (string, error) {
	h := strings.ToLower(strings.TrimSpace(raw))
	h = strings.TrimPrefix(h, "https://")
	h = strings.TrimPrefix(h, "http://")
	h = strings.TrimSuffix(h, "/")
	if h == "" || len(h) > 253 {
		return "", fmt.Errorf("%w: invalid custom domain hostname %q", ErrInvalidArgument, raw)
	}
	if strings.ContainsAny(h, " \t\r\n/:*?") {
		return "", fmt.Errorf("%w: hostname %q must be a plain FQDN without scheme, port, path, or wildcards", ErrInvalidArgument, raw)
	}
	return h, nil
}

// NormalizeRoutePattern cleans and validates a Cloudflare-style wildcard route pattern
// (e.g., "api.example.com/v1/*", "*.example.com/app/*", "*/health").
func NormalizeRoutePattern(raw string) (string, error) {
	p := strings.TrimSpace(raw)
	p = strings.TrimPrefix(p, "https://")
	p = strings.TrimPrefix(p, "http://")
	if p == "" || len(p) > 512 || strings.ContainsAny(p, " \t\r\n") {
		return "", fmt.Errorf("%w: invalid route pattern %q", ErrInvalidArgument, raw)
	}
	// Lowercase the host segment while preserving path case.
	if idx := strings.IndexByte(p, '/'); idx >= 0 {
		host := strings.ToLower(p[:idx])
		pathPart := p[idx:]
		if host == "" {
			return "", fmt.Errorf("%w: route pattern %q missing host segment", ErrInvalidArgument, raw)
		}
		return host + pathPart, nil
	}
	return strings.ToLower(p) + "/*", nil
}

func inferZoneFromHostOrPattern(s string) string {
	host := s
	if idx := strings.IndexByte(host, '/'); idx >= 0 {
		host = host[:idx]
	}
	host = strings.TrimPrefix(strings.ToLower(host), "*.")
	host = strings.TrimPrefix(host, "*")
	host = strings.TrimPrefix(host, ".")
	parts := strings.Split(host, ".")
	if len(parts) >= 2 {
		return parts[len(parts)-2] + "." + parts[len(parts)-1]
	}
	return host
}

func applyWorkerSettingsPatch(w *model.Worker, patch model.WorkerSettingsPatch) {
	if patch.CompatibilityDate != nil && strings.TrimSpace(*patch.CompatibilityDate) != "" {
		w.CompatibilityDate = strings.TrimSpace(*patch.CompatibilityDate)
	}
	if patch.HasCompatFlags {
		w.CompatibilityFlags = nonNilStrings(patch.CompatibilityFlags)
	}
	if patch.Placement != nil {
		pl := strings.ToLower(strings.TrimSpace(*patch.Placement))
		if pl == "" || pl == "off" {
			w.Placement = "off"
		} else {
			w.Placement = pl
		}
	}
	if patch.UsageModel != nil && strings.TrimSpace(*patch.UsageModel) != "" {
		w.UsageModel = strings.ToLower(strings.TrimSpace(*patch.UsageModel))
	}
	if patch.Logpush != nil {
		w.Settings.Logpush = *patch.Logpush
	}
	if patch.TailEnabled != nil {
		w.TailEnabled = *patch.TailEnabled
	}
	if patch.HasTailConsumers {
		consumers := make([]map[string]any, 0, len(patch.TailConsumers))
		for _, c := range patch.TailConsumers {
			c = strings.TrimSpace(c)
			if c != "" {
				consumers = append(consumers, map[string]any{"service": c})
			}
		}
		w.Settings.TailConsumers = consumers
	}
	if patch.SubdomainEnabled != nil {
		w.Subdomain.Enabled = *patch.SubdomainEnabled
	}
	w.UpdatedAt = time.Now().UTC()
}
