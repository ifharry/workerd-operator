package wrangler

import (
	"encoding/json"
	"errors"
	"net/http"
	"strings"

	"github.com/ifharry/workerd-operator/api/internal/model"
	"github.com/ifharry/workerd-operator/api/internal/store"
)

// routeWorkerDomains handles:
//   - GET    /accounts/:a/workers/domains[ /records ]
//   - PUT    /accounts/:a/workers/domains[ /records ]
//   - DELETE /accounts/:a/workers/domains/:id
//   - DELETE /accounts/:a/workers/domains/records/:id
func (h *Handler) routeWorkerDomains(w http.ResponseWriter, r *http.Request, rest []string) {
	// Normalize optional "records" segment (Cloudflare Wrangler uses /workers/domains/records and /workers/domains).
	if len(rest) > 0 && rest[0] == "records" {
		rest = rest[1:]
	}

	if len(rest) == 0 {
		switch r.Method {
		case http.MethodGet:
			h.handleListWorkerDomains(w, r)
			return
		case http.MethodPut, http.MethodPost:
			h.handlePutWorkerDomain(w, r)
			return
		}
	}

	if len(rest) == 1 && r.Method == http.MethodDelete {
		h.handleDeleteWorkerDomain(w, r, rest[0])
		return
	}

	writeError(w, http.StatusNotFound, ErrCodeUnauthorized, "unhandled workers domains route")
}

func (h *Handler) handleListWorkerDomains(w http.ResponseWriter, r *http.Request) {
	serviceFilter := strings.TrimSpace(r.URL.Query().Get("service"))
	hostFilter := strings.ToLower(strings.TrimSpace(r.URL.Query().Get("hostname")))

	domains, err := h.store.ListCustomDomains(r.Context(), serviceFilter)
	if err != nil {
		if errors.Is(err, store.ErrNotFound) {
			writeJSON(w, http.StatusOK, []any{}, nil)
			return
		}
		writeError(w, http.StatusInternalServerError, ErrCodeUnauthorized, err.Error())
		return
	}

	out := make([]map[string]any, 0, len(domains))
	for _, d := range domains {
		if hostFilter != "" && !strings.EqualFold(d.Hostname, hostFilter) {
			continue
		}
		out = append(out, formatWranglerDomain(d))
	}
	writeJSON(w, http.StatusOK, out, nil)
}

func (h *Handler) handlePutWorkerDomain(w http.ResponseWriter, r *http.Request) {
	var body struct {
		Hostname            string `json:"hostname"`
		Service             string `json:"service"`
		WorkerName          string `json:"worker_name"`
		Environment         string `json:"environment"`
		ZoneID              string `json:"zone_id"`
		ZoneName            string `json:"zone_name"`
		TLSSecretRef        string `json:"tls_secret_ref"`
		OverrideExistingDNS bool   `json:"override_existing_dns"`
	}
	if err := json.NewDecoder(r.Body).Decode(&body); err != nil {
		writeError(w, http.StatusBadRequest, ErrCodeScriptValidation, "invalid domain JSON: "+err.Error())
		return
	}
	workerName := strings.TrimSpace(body.Service)
	if workerName == "" {
		workerName = strings.TrimSpace(body.WorkerName)
	}
	if workerName == "" || strings.TrimSpace(body.Hostname) == "" {
		writeError(w, http.StatusBadRequest, ErrCodeScriptValidation, "hostname and service are required")
		return
	}

	dom, err := h.store.AddCustomDomain(r.Context(), model.CustomDomain{
		WorkerName:          workerName,
		Hostname:            body.Hostname,
		ZoneName:            body.ZoneName,
		TLSSecretRef:        body.TLSSecretRef,
		OverrideExistingDNS: body.OverrideExistingDNS,
	})
	if err != nil {
		switch {
		case errors.Is(err, store.ErrNotFound):
			writeError(w, http.StatusNotFound, ErrCodeWorkerNotFound, "worker not found: "+workerName)
		case errors.Is(err, store.ErrAlreadyExists):
			writeError(w, http.StatusConflict, ErrCodeScriptValidation, "hostname already bound to another worker")
		case errors.Is(err, store.ErrInvalidArgument):
			writeError(w, http.StatusBadRequest, ErrCodeScriptValidation, err.Error())
		default:
			writeError(w, http.StatusInternalServerError, ErrCodeUnauthorized, err.Error())
		}
		return
	}
	writeJSON(w, http.StatusOK, formatWranglerDomain(*dom), nil)
}

func (h *Handler) handleDeleteWorkerDomain(w http.ResponseWriter, r *http.Request, idOrHost string) {
	if err := h.store.DeleteCustomDomain(r.Context(), "", idOrHost); err != nil {
		if errors.Is(err, store.ErrNotFound) {
			writeError(w, http.StatusNotFound, ErrCodeWorkerNotFound, "custom domain not found")
			return
		}
		writeError(w, http.StatusInternalServerError, ErrCodeUnauthorized, err.Error())
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"id": idOrHost, "deleted": true}, nil)
}

func formatWranglerDomain(d model.CustomDomain) map[string]any {
	return map[string]any{
		"id":             d.ID,
		"hostname":       d.Hostname,
		"service":        d.WorkerName,
		"environment":    "production",
		"zone_name":      d.ZoneName,
		"zone_id":        "zone-" + d.ZoneName,
		"tls_secret_ref": d.TLSSecretRef,
		"status":         d.Status,
	}
}

// routeZones handles /zones/:zoneId/workers/routes[/:routeId].
func (h *Handler) routeZones(w http.ResponseWriter, r *http.Request, zoneID string, sub []string) {
	if len(sub) >= 2 && sub[0] == "workers" && sub[1] == "routes" {
		rest := sub[2:]
		if len(rest) == 0 {
			switch r.Method {
			case http.MethodGet:
				h.handleListZoneRoutes(w, r, zoneID)
				return
			case http.MethodPost:
				h.handleCreateZoneRoute(w, r, zoneID)
				return
			}
		}
		if len(rest) == 1 {
			switch r.Method {
			case http.MethodPut:
				h.handleUpdateZoneRoute(w, r, zoneID, rest[0])
				return
			case http.MethodDelete:
				h.handleDeleteZoneRoute(w, r, rest[0])
				return
			}
		}
	}
	writeError(w, http.StatusNotFound, ErrCodeUnauthorized, "unhandled zone route: "+r.Method+" /zones/"+zoneID+"/"+strings.Join(sub, "/"))
}

func (h *Handler) handleListZoneRoutes(w http.ResponseWriter, r *http.Request, zoneID string) {
	routes, err := h.store.ListCustomRoutes(r.Context(), "")
	if err != nil {
		writeError(w, http.StatusInternalServerError, ErrCodeUnauthorized, err.Error())
		return
	}
	out := make([]map[string]any, 0, len(routes))
	for _, rt := range routes {
		if zoneID != "" && zoneID != "default" && rt.ZoneName != "" &&
			!strings.EqualFold(rt.ZoneName, zoneID) && !strings.EqualFold("zone-"+rt.ZoneName, zoneID) {
			// Still include if zoneID looks like a generic ID or matches pattern.
			if !strings.Contains(strings.ToLower(rt.Pattern), strings.ToLower(zoneID)) {
				continue
			}
		}
		out = append(out, formatWranglerRoute(rt))
	}
	writeJSON(w, http.StatusOK, out, nil)
}

func (h *Handler) handleCreateZoneRoute(w http.ResponseWriter, r *http.Request, zoneID string) {
	var body struct {
		Pattern      string `json:"pattern"`
		Script       string `json:"script"`
		WorkerName   string `json:"worker_name"`
		ZoneName     string `json:"zone_name"`
		Priority     int    `json:"priority"`
		CustomDomain bool   `json:"custom_domain"`
	}
	if err := json.NewDecoder(r.Body).Decode(&body); err != nil {
		writeError(w, http.StatusBadRequest, ErrCodeScriptValidation, "invalid route JSON: "+err.Error())
		return
	}
	workerName := strings.TrimSpace(body.Script)
	if workerName == "" {
		workerName = strings.TrimSpace(body.WorkerName)
	}
	if workerName == "" || strings.TrimSpace(body.Pattern) == "" {
		writeError(w, http.StatusBadRequest, ErrCodeScriptValidation, "pattern and script are required")
		return
	}
	zoneName := strings.TrimSpace(body.ZoneName)
	if zoneName == "" && zoneID != "" && zoneID != "default" {
		zoneName = strings.TrimPrefix(zoneID, "zone-")
	}
	rt, err := h.store.AddCustomRoute(r.Context(), model.CustomRoute{
		WorkerName:   workerName,
		Pattern:      body.Pattern,
		ZoneName:     zoneName,
		Priority:     body.Priority,
		CustomDomain: body.CustomDomain,
	})
	if err != nil {
		switch {
		case errors.Is(err, store.ErrNotFound):
			writeError(w, http.StatusNotFound, ErrCodeWorkerNotFound, "worker not found: "+workerName)
		case errors.Is(err, store.ErrInvalidArgument):
			writeError(w, http.StatusBadRequest, ErrCodeScriptValidation, err.Error())
		default:
			writeError(w, http.StatusInternalServerError, ErrCodeUnauthorized, err.Error())
		}
		return
	}
	writeJSON(w, http.StatusOK, formatWranglerRoute(*rt), nil)
}

func (h *Handler) handleUpdateZoneRoute(w http.ResponseWriter, r *http.Request, zoneID, routeID string) {
	var body struct {
		Pattern  string `json:"pattern"`
		Script   string `json:"script"`
		ZoneName string `json:"zone_name"`
		Priority int    `json:"priority"`
	}
	if err := json.NewDecoder(r.Body).Decode(&body); err != nil {
		writeError(w, http.StatusBadRequest, ErrCodeScriptValidation, "invalid route JSON: "+err.Error())
		return
	}
	if strings.TrimSpace(body.Script) == "" || strings.TrimSpace(body.Pattern) == "" {
		writeError(w, http.StatusBadRequest, ErrCodeScriptValidation, "pattern and script are required")
		return
	}
	zoneName := strings.TrimSpace(body.ZoneName)
	if zoneName == "" && zoneID != "" && zoneID != "default" {
		zoneName = strings.TrimPrefix(zoneID, "zone-")
	}
	rt, err := h.store.AddCustomRoute(r.Context(), model.CustomRoute{
		ID:         routeID,
		WorkerName: strings.TrimSpace(body.Script),
		Pattern:    body.Pattern,
		ZoneName:   zoneName,
		Priority:   body.Priority,
	})
	if err != nil {
		if errors.Is(err, store.ErrNotFound) {
			writeError(w, http.StatusNotFound, ErrCodeWorkerNotFound, "worker not found")
			return
		}
		writeError(w, http.StatusBadRequest, ErrCodeScriptValidation, err.Error())
		return
	}
	writeJSON(w, http.StatusOK, formatWranglerRoute(*rt), nil)
}

func (h *Handler) handleDeleteZoneRoute(w http.ResponseWriter, r *http.Request, routeID string) {
	if err := h.store.DeleteCustomRoute(r.Context(), "", routeID); err != nil {
		if errors.Is(err, store.ErrNotFound) {
			writeError(w, http.StatusNotFound, ErrCodeWorkerNotFound, "route not found")
			return
		}
		writeError(w, http.StatusInternalServerError, ErrCodeUnauthorized, err.Error())
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"id": routeID}, nil)
}

func formatWranglerRoute(rt model.CustomRoute) map[string]any {
	return map[string]any{
		"id":            rt.ID,
		"pattern":       rt.Pattern,
		"script":        rt.WorkerName,
		"zone_name":     rt.ZoneName,
		"priority":      rt.Priority,
		"custom_domain": rt.CustomDomain,
	}
}
