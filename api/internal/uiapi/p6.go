package uiapi

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"net/http"
	"strings"
	"time"

	"github.com/ifharry/workerd-operator/api/internal/model"
	"github.com/ifharry/workerd-operator/api/internal/store"
)

// --- Shared Exported Helpers (reused by internal/grpcweb so REST & gRPC-Web stay 100% in sync) ---

// GetBranding returns the current runtime white-label branding config.
func (h *Handler) GetBranding() BrandingConfig {
	return h.branding.Get()
}

// UpdateBranding validates and applies a BrandingConfig patch, returning the saved config.
func (h *Handler) UpdateBranding(patch BrandingConfig) (BrandingConfig, error) {
	next := h.branding.Get()
	if strings.TrimSpace(patch.CompanyName) != "" {
		name := strings.TrimSpace(patch.CompanyName)
		if len(name) > 120 {
			return BrandingConfig{}, fmt.Errorf("company_name must be <= 120 characters")
		}
		next.CompanyName = name
	}
	if patch.Tagline != "" {
		tl := strings.TrimSpace(patch.Tagline)
		if len(tl) > 240 {
			return BrandingConfig{}, fmt.Errorf("tagline must be <= 240 characters")
		}
		next.Tagline = tl
	}
	if patch.LogoURL != "" {
		val := strings.TrimSpace(patch.LogoURL)
		if err := validateLogoField("logo_url", val); err != nil {
			return BrandingConfig{}, err
		}
		next.LogoURL = val
	}
	if patch.LogoDarkURL != "" {
		val := strings.TrimSpace(patch.LogoDarkURL)
		if err := validateLogoField("logo_dark_url", val); err != nil {
			return BrandingConfig{}, err
		}
		next.LogoDarkURL = val
	}
	if patch.FaviconURL != "" {
		val := strings.TrimSpace(patch.FaviconURL)
		if err := validateLogoField("favicon_url", val); err != nil {
			return BrandingConfig{}, err
		}
		next.FaviconURL = val
	}
	if patch.PrimaryDomain != "" {
		dom := strings.TrimPrefix(strings.ToLower(strings.TrimSpace(patch.PrimaryDomain)), ".")
		dom = strings.TrimRight(dom, "/")
		if len(dom) > 253 || strings.ContainsAny(dom, " \t\r\n") || strings.Contains(dom, "://") {
			return BrandingConfig{}, fmt.Errorf("primary_domain must be a valid hostname without scheme")
		}
		next.PrimaryDomain = dom
	}
	if patch.AccentColor != "" {
		col := strings.TrimSpace(patch.AccentColor)
		if !hexColorRe.MatchString(col) {
			return BrandingConfig{}, fmt.Errorf("accent_color must be a valid hex color (e.g. #F6821F)")
		}
		next.AccentColor = col
	}
	if patch.SupportURL != "" {
		su := strings.TrimSpace(patch.SupportURL)
		lower := strings.ToLower(su)
		if !strings.HasPrefix(lower, "https://") && !strings.HasPrefix(lower, "http://") && !strings.HasPrefix(lower, "mailto:") {
			return BrandingConfig{}, fmt.Errorf("support_url must start with https://, http://, or mailto:")
		}
		if len(su) > 2048 {
			return BrandingConfig{}, fmt.Errorf("support_url must be <= 2048 characters")
		}
		next.SupportURL = su
	}
	return h.branding.Set(next), nil
}

// AggregateClusters returns the unified multi-region cluster topology, Anycast summary, and lag matrix.
func (h *Handler) AggregateClusters(ctx context.Context, incomingAuth string) ClustersResponse {
	return h.aggregateClusters(ctx, incomingAuth)
}

// MergedKVNamespaces returns all local, worker-declared, and live Erlang RPC KV namespaces.
func (h *Handler) MergedKVNamespaces(ctx context.Context) []model.KVNamespace {
	return h.mergedKVNamespaces(ctx)
}

// MergedR2Buckets returns all local and live Erlang RPC R2 buckets.
func (h *Handler) MergedR2Buckets(ctx context.Context) []model.R2Bucket {
	return h.mergedR2Buckets(ctx)
}

// MergedD1Databases returns all local and live Erlang RPC D1 databases.
func (h *Handler) MergedD1Databases(ctx context.Context) []model.D1Database {
	return h.mergedD1Databases(ctx)
}

// MergedCustomBindings returns all store + live Erlang RPC custom bindings.
func (h *Handler) MergedCustomBindings(ctx context.Context) ([]*model.CustomBinding, error) {
	return h.mergedBindings(ctx)
}

// StorageBackendsSnapshot resolves active storage backends from Erlang RPC with defaults.
func (h *Handler) StorageBackendsSnapshot(ctx context.Context) map[string]any {
	defaults := map[string]any{
		"kv":              map[string]any{"backend": "ets"},
		"r2":              map[string]any{"backend": "memory", "require_backing_bucket": false},
		"d1":              map[string]any{"backend": "memory"},
		"durable_objects": map[string]any{"backend": "ets"},
		"queues":          map[string]any{"backend": "ets"},
	}
	if h.rpc != nil && h.rpc.Configured() {
		rpcCtx, cancel := context.WithTimeout(ctx, 2*time.Second)
		defer cancel()
		if sb, err := h.rpc.StorageBackends(rpcCtx); err == nil && len(sb) > 0 {
			for k, v := range sb {
				defaults[k] = v
			}
		}
	}
	return defaults
}

// BuildBindingCatalog returns all 26 official Cloudflare Workers bindings enriched with
// Helm enabled/disabled flags, live Erlang RPC catalog status, worker usage counts, and resource counts.
func (h *Handler) BuildBindingCatalog(ctx context.Context) []model.BindingCatalogEntry {
	catalog := model.OfficialBindingCatalog(h.cfg)
	byKey := make(map[string]int, len(catalog))
	for i := range catalog {
		byKey[catalog[i].Key] = i
	}

	// Count workers using each binding key.
	if workers, err := h.store.ListWorkers(ctx); err == nil {
		for _, wk := range workers {
			seenKeys := make(map[string]bool)
			for _, b := range wk.Bindings {
				key := model.CanonicalKeyForBindingType(b.Type)
				if key != "" && !seenKeys[key] {
					seenKeys[key] = true
					if idx, ok := byKey[key]; ok {
						catalog[idx].WorkerCount++
					}
				}
			}
		}
		if idx, ok := byKey["durable_objects"]; ok {
			catalog[idx].ResourceCount = len(store.DiscoverDONamespaces(workers))
		}
	}

	// Resource counts from local registry + live RPC discovery.
	reg := h.store.Resources()
	if idx, ok := byKey["kv"]; ok {
		catalog[idx].ResourceCount = len(h.mergedKVNamespaces(ctx))
	}
	if idx, ok := byKey["r2"]; ok {
		catalog[idx].ResourceCount = len(h.mergedR2Buckets(ctx))
	}
	if idx, ok := byKey["d1"]; ok {
		catalog[idx].ResourceCount = len(h.mergedD1Databases(ctx))
	}
	if idx, ok := byKey["queues"]; ok {
		catalog[idx].ResourceCount = len(reg.ListQueues())
	}
	if idx, ok := byKey["analytics_engine"]; ok {
		catalog[idx].ResourceCount = len(reg.ListAnalyticsDatasets())
	}

	// Merge live Erlang RPC catalog overrides (e.g. backend/enabled flags from workerd-rpc).
	if h.rpc != nil && h.rpc.Configured() {
		rpcCtx, cancel := context.WithTimeout(ctx, 1500*time.Millisecond)
		defer cancel()
		if live, err := h.rpc.BindingCatalog(rpcCtx); err == nil {
			for _, item := range live {
				k := strings.ToLower(getString(item, "key"))
				idx, ok := byKey[k]
				if !ok {
					continue
				}
				if en, ok := item["enabled"].(bool); ok {
					// Respect explicit disable from either API config or Erlang RPC.
					catalog[idx].Enabled = catalog[idx].Enabled && en
				}
				if backend := getString(item, "backend"); backend != "" {
					catalog[idx].Backend = backend
				}
				if rc, ok := getInt64(item, "resource_count"); ok && rc > 0 {
					catalog[idx].ResourceCount = int(rc)
				}
				if rd, ok := item["requires_downstream"].(bool); ok {
					catalog[idx].RequiresDownstream = rd
				}
				if dc, ok := item["downstream_configured"].(bool); ok {
					catalog[idx].DownstreamConfigured = catalog[idx].DownstreamConfigured || dc
				}
				if dp := getString(item, "downstream_provider"); dp != "" {
					catalog[idx].DownstreamProvider = dp
				}
				if dh := getString(item, "downstream_hint"); dh != "" {
					catalog[idx].DownstreamHint = dh
				}
			}
		}
	}

	return catalog
}

// --- Phase 6 REST Compatibility Endpoints (/api/v1/*) ---

func (h *Handler) handleBindingCatalog(w http.ResponseWriter, r *http.Request) {
	catFilter := strings.TrimSpace(r.URL.Query().Get("category"))
	onlyEnabled := strings.EqualFold(r.URL.Query().Get("only_enabled"), "true") || r.URL.Query().Get("only_enabled") == "1"

	all := h.BuildBindingCatalog(r.Context())
	enabledCount := 0
	filtered := make([]model.BindingCatalogEntry, 0, len(all))
	for _, entry := range all {
		if entry.Enabled {
			enabledCount++
		}
		if catFilter != "" && !strings.EqualFold(entry.Category, catFilter) {
			continue
		}
		if onlyEnabled && !entry.Enabled {
			continue
		}
		filtered = append(filtered, entry)
	}
	writeJSON(w, http.StatusOK, map[string]any{
		"bindings":      filtered,
		"total_count":   len(all),
		"enabled_count": enabledCount,
	})
}

func (h *Handler) handleRoutesTable(w http.ResponseWriter, r *http.Request) {
	domains, _ := h.store.ListCustomDomains(r.Context(), "")
	routes, _ := h.store.ListCustomRoutes(r.Context(), "")
	if domains == nil {
		domains = []model.CustomDomain{}
	}
	if routes == nil {
		routes = []model.CustomRoute{}
	}
	writeJSON(w, http.StatusOK, map[string]any{
		"domains": domains,
		"routes":  routes,
	})
}

func (h *Handler) handleWorkerSettings(w http.ResponseWriter, r *http.Request, name string) {
	switch r.Method {
	case http.MethodGet:
		wk, err := h.store.GetWorker(r.Context(), name)
		if err != nil {
			if errors.Is(err, store.ErrNotFound) {
				writeJSON(w, http.StatusNotFound, map[string]any{"error": "worker not found"})
				return
			}
			writeJSON(w, http.StatusInternalServerError, map[string]any{"error": err.Error()})
			return
		}
		writeJSON(w, http.StatusOK, map[string]any{
			"settings": map[string]any{
				"compatibility_date":  wk.CompatibilityDate,
				"compatibility_flags": wk.CompatibilityFlags,
				"placement":           wk.Placement,
				"usage_model":         wk.UsageModel,
				"logpush":             wk.Settings.Logpush,
				"tail_enabled":        wk.TailEnabled,
				"tail_consumers":      wk.Settings.TailConsumers,
				"subdomain_enabled":   wk.Subdomain.Enabled,
			},
		})
		return

	case http.MethodPut, http.MethodPatch:
		var body struct {
			CompatibilityDate  *string   `json:"compatibility_date"`
			CompatibilityFlags *[]string `json:"compatibility_flags"`
			Placement          *string   `json:"placement"`
			UsageModel         *string   `json:"usage_model"`
			Logpush            *bool     `json:"logpush"`
			TailEnabled        *bool     `json:"tail_enabled"`
			TailConsumers      *[]string `json:"tail_consumers"`
			SubdomainEnabled   *bool     `json:"subdomain_enabled"`
		}
		if err := json.NewDecoder(r.Body).Decode(&body); err != nil {
			writeJSON(w, http.StatusBadRequest, map[string]any{"error": "invalid settings JSON: " + err.Error()})
			return
		}
		patch := model.WorkerSettingsPatch{
			CompatibilityDate: body.CompatibilityDate,
			Placement:         body.Placement,
			UsageModel:        body.UsageModel,
			Logpush:           body.Logpush,
			TailEnabled:       body.TailEnabled,
			SubdomainEnabled:  body.SubdomainEnabled,
		}
		if body.CompatibilityFlags != nil {
			patch.CompatibilityFlags = *body.CompatibilityFlags
			patch.HasCompatFlags = true
		}
		if body.TailConsumers != nil {
			patch.TailConsumers = *body.TailConsumers
			patch.HasTailConsumers = true
		}
		wk, err := h.store.UpdateWorkerSettings(r.Context(), name, patch)
		if err != nil {
			if errors.Is(err, store.ErrNotFound) {
				writeJSON(w, http.StatusNotFound, map[string]any{"error": "worker not found"})
				return
			}
			writeJSON(w, http.StatusInternalServerError, map[string]any{"error": err.Error()})
			return
		}
		writeJSON(w, http.StatusOK, map[string]any{"worker": formatWorkerSummary(wk)})
		return
	}
	writeJSON(w, http.StatusMethodNotAllowed, map[string]any{"error": "method not allowed"})
}

func (h *Handler) handleWorkerScaling(w http.ResponseWriter, r *http.Request, name string) {
	switch r.Method {
	case http.MethodGet:
		wk, err := h.store.GetWorker(r.Context(), name)
		if err != nil {
			if errors.Is(err, store.ErrNotFound) {
				writeJSON(w, http.StatusNotFound, map[string]any{"error": "worker not found"})
				return
			}
			writeJSON(w, http.StatusInternalServerError, map[string]any{"error": err.Error()})
			return
		}
		snap := h.gw.Concurrency().Metrics(name, wk.Scaling)
		writeJSON(w, http.StatusOK, map[string]any{
			"scaling": wk.Scaling,
			"status":  snap,
		})
		return

	case http.MethodPut, http.MethodPatch:
		var raw map[string]json.RawMessage
		if err := json.NewDecoder(r.Body).Decode(&raw); err != nil {
			writeJSON(w, http.StatusBadRequest, map[string]any{"error": "invalid scaling JSON: " + err.Error()})
			return
		}
		b, _ := json.Marshal(raw)
		var sc model.IsolateScalingConfig
		if err := json.Unmarshal(b, &sc); err != nil {
			writeJSON(w, http.StatusBadRequest, map[string]any{"error": "invalid scaling config: " + err.Error()})
			return
		}
		_, hasMin := raw["min_isolates"]
		saved, err := h.store.UpdateWorkerScaling(r.Context(), name, sc, hasMin)
		if err != nil {
			if errors.Is(err, store.ErrNotFound) {
				writeJSON(w, http.StatusNotFound, map[string]any{"error": "worker not found"})
				return
			}
			writeJSON(w, http.StatusInternalServerError, map[string]any{"error": err.Error()})
			return
		}
		snap := h.gw.Concurrency().SetPolicy(name, *saved)
		writeJSON(w, http.StatusOK, map[string]any{
			"scaling": saved,
			"status":  snap,
		})
		return
	}
	writeJSON(w, http.StatusMethodNotAllowed, map[string]any{"error": "method not allowed"})
}

func (h *Handler) handleWorkerDomains(w http.ResponseWriter, r *http.Request, name, target string) {
	switch r.Method {
	case http.MethodGet:
		doms, err := h.store.ListCustomDomains(r.Context(), name)
		if err != nil {
			if errors.Is(err, store.ErrNotFound) {
				writeJSON(w, http.StatusNotFound, map[string]any{"error": "worker not found"})
				return
			}
			writeJSON(w, http.StatusInternalServerError, map[string]any{"error": err.Error()})
			return
		}
		writeJSON(w, http.StatusOK, map[string]any{"domains": doms})
		return

	case http.MethodPost, http.MethodPut:
		var body struct {
			Hostname            string `json:"hostname"`
			ZoneName            string `json:"zone_name"`
			TLSSecretRef        string `json:"tls_secret_ref"`
			OverrideExistingDNS bool   `json:"override_existing_dns"`
		}
		if err := json.NewDecoder(r.Body).Decode(&body); err != nil {
			writeJSON(w, http.StatusBadRequest, map[string]any{"error": "invalid domain JSON"})
			return
		}
		dom, err := h.store.AddCustomDomain(r.Context(), model.CustomDomain{
			WorkerName:          name,
			Hostname:            body.Hostname,
			ZoneName:            body.ZoneName,
			TLSSecretRef:        body.TLSSecretRef,
			OverrideExistingDNS: body.OverrideExistingDNS,
		})
		if err != nil {
			switch {
			case errors.Is(err, store.ErrNotFound):
				writeJSON(w, http.StatusNotFound, map[string]any{"error": "worker not found"})
			case errors.Is(err, store.ErrAlreadyExists):
				writeJSON(w, http.StatusConflict, map[string]any{"error": "hostname already attached to another worker"})
			case errors.Is(err, store.ErrInvalidArgument):
				writeJSON(w, http.StatusBadRequest, map[string]any{"error": err.Error()})
			default:
				writeJSON(w, http.StatusInternalServerError, map[string]any{"error": err.Error()})
			}
			return
		}
		writeJSON(w, http.StatusCreated, map[string]any{"domain": dom})
		return

	case http.MethodDelete:
		delTarget := target
		if delTarget == "" {
			delTarget = r.URL.Query().Get("hostname")
			if delTarget == "" {
				delTarget = r.URL.Query().Get("id")
			}
		}
		if err := h.store.DeleteCustomDomain(r.Context(), name, delTarget); err != nil {
			if errors.Is(err, store.ErrNotFound) {
				writeJSON(w, http.StatusNotFound, map[string]any{"error": "domain not found"})
				return
			}
			writeJSON(w, http.StatusInternalServerError, map[string]any{"error": err.Error()})
			return
		}
		writeJSON(w, http.StatusOK, map[string]any{"deleted": true})
		return
	}
	writeJSON(w, http.StatusMethodNotAllowed, map[string]any{"error": "method not allowed"})
}

func (h *Handler) handleWorkerRoutes(w http.ResponseWriter, r *http.Request, name, target string) {
	switch r.Method {
	case http.MethodGet:
		rts, err := h.store.ListCustomRoutes(r.Context(), name)
		if err != nil {
			if errors.Is(err, store.ErrNotFound) {
				writeJSON(w, http.StatusNotFound, map[string]any{"error": "worker not found"})
				return
			}
			writeJSON(w, http.StatusInternalServerError, map[string]any{"error": err.Error()})
			return
		}
		writeJSON(w, http.StatusOK, map[string]any{"routes": rts})
		return

	case http.MethodPost, http.MethodPut:
		var body struct {
			Pattern      string `json:"pattern"`
			ZoneName     string `json:"zone_name"`
			Priority     int    `json:"priority"`
			CustomDomain bool   `json:"custom_domain"`
		}
		if err := json.NewDecoder(r.Body).Decode(&body); err != nil {
			writeJSON(w, http.StatusBadRequest, map[string]any{"error": "invalid route JSON"})
			return
		}
		rt, err := h.store.AddCustomRoute(r.Context(), model.CustomRoute{
			WorkerName:   name,
			Pattern:      body.Pattern,
			ZoneName:     body.ZoneName,
			Priority:     body.Priority,
			CustomDomain: body.CustomDomain,
		})
		if err != nil {
			switch {
			case errors.Is(err, store.ErrNotFound):
				writeJSON(w, http.StatusNotFound, map[string]any{"error": "worker not found"})
			case errors.Is(err, store.ErrInvalidArgument):
				writeJSON(w, http.StatusBadRequest, map[string]any{"error": err.Error()})
			default:
				writeJSON(w, http.StatusInternalServerError, map[string]any{"error": err.Error()})
			}
			return
		}
		writeJSON(w, http.StatusCreated, map[string]any{"route": rt})
		return

	case http.MethodDelete:
		delTarget := target
		if delTarget == "" {
			delTarget = r.URL.Query().Get("id")
			if delTarget == "" {
				delTarget = r.URL.Query().Get("pattern")
			}
		}
		if err := h.store.DeleteCustomRoute(r.Context(), name, delTarget); err != nil {
			if errors.Is(err, store.ErrNotFound) {
				writeJSON(w, http.StatusNotFound, map[string]any{"error": "route not found"})
				return
			}
			writeJSON(w, http.StatusInternalServerError, map[string]any{"error": err.Error()})
			return
		}
		writeJSON(w, http.StatusOK, map[string]any{"deleted": true})
		return
	}
	writeJSON(w, http.StatusMethodNotAllowed, map[string]any{"error": "method not allowed"})
}

func (h *Handler) handleWorkerMetrics(w http.ResponseWriter, r *http.Request, name string) {
	wk, err := h.store.GetWorker(r.Context(), name)
	if err != nil {
		if errors.Is(err, store.ErrNotFound) {
			writeJSON(w, http.StatusNotFound, map[string]any{"error": "worker not found"})
			return
		}
		writeJSON(w, http.StatusInternalServerError, map[string]any{"error": err.Error()})
		return
	}
	snap := h.gw.Concurrency().Metrics(name, wk.Scaling)
	writeJSON(w, http.StatusOK, snap)
}
