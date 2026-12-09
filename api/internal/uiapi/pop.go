package uiapi

import (
	"context"
	"encoding/json"
	"net/http"
	"strings"
	"time"
)

// routePOP handles /api/v1/pop/* endpoints per docs/PROTOCOL.md section 10.6.
func (h *Handler) routePOP(w http.ResponseWriter, r *http.Request, rest string) {
	parts := splitPath(rest)
	if len(parts) == 0 {
		writeJSON(w, http.StatusNotFound, map[string]any{"error": "pop route not found"})
		return
	}

	switch {
	case len(parts) == 1 && parts[0] == "status" && r.Method == http.MethodGet:
		h.handlePOPStatus(w, r)
		return
	case len(parts) == 1 && parts[0] == "lag" && r.Method == http.MethodGet:
		h.handlePOPLag(w, r)
		return
	case len(parts) == 1 && parts[0] == "peers":
		switch r.Method {
		case http.MethodGet:
			h.handlePOPPeers(w, r)
			return
		case http.MethodPost:
			h.handlePOPAddPeer(w, r)
			return
		}
	case len(parts) == 2 && parts[0] == "peers" && r.Method == http.MethodDelete:
		h.handlePOPDeletePeer(w, r, parts[1])
		return
	case len(parts) == 1 && parts[0] == "versions" && r.Method == http.MethodGet:
		h.handlePOPVersions(w, r)
		return
	case len(parts) == 2 && parts[0] == "kv" && parts[1] == "status" && r.Method == http.MethodGet:
		h.handlePOPKVStatus(w, r)
		return
	case len(parts) == 1 && parts[0] == "sync" && r.Method == http.MethodPost:
		h.handlePOPSync(w, r)
		return
	case len(parts) == 1 && parts[0] == "failover" && r.Method == http.MethodPost:
		h.handlePOPFailover(w, r)
		return
	}

	writeJSON(w, http.StatusNotFound, map[string]any{"error": "pop route not found"})
}

func (h *Handler) getPOPStatusData(ctx context.Context) map[string]any {
	if h.rpc != nil && h.rpc.Configured() {
		rpcCtx, cancel := context.WithTimeout(ctx, 3*time.Second)
		defer cancel()
		if st, err := h.rpc.POPStatus(rpcCtx); err == nil && st != nil {
			return st
		}
	}
	workers, _ := h.store.ListWorkers(ctx)
	return map[string]any{
		"pop_id":            h.cfg.POPID,
		"region":            h.cfg.POPRegion,
		"priority":          h.cfg.POPPriority,
		"public_url":        h.cfg.PublicBaseURL,
		"local_leader":      "standalone",
		"is_local_leader":   true,
		"local_term":        1,
		"global_leader_pop": h.cfg.POPID,
		"is_global_leader":  true,
		"global_term":       1,
		"peers":             []any{},
		"kv_stats": map[string]any{
			"entries":    0,
			"tombstones": 0,
			"sync_count": 0,
			"backend":    "ets",
		},
		"version_count": len(workers),
	}
}

func (h *Handler) handlePOPStatus(w http.ResponseWriter, r *http.Request) {
	writeJSON(w, http.StatusOK, h.getPOPStatusData(r.Context()))
}

func (h *Handler) handlePOPPeers(w http.ResponseWriter, r *http.Request) {
	st := h.getPOPStatusData(r.Context())
	peers, ok := st["peers"]
	if !ok || peers == nil {
		peers = []any{}
	}
	writeJSON(w, http.StatusOK, map[string]any{
		"pop_id":            st["pop_id"],
		"global_leader_pop": st["global_leader_pop"],
		"peers":             peers,
	})
}

func (h *Handler) handlePOPAddPeer(w http.ResponseWriter, r *http.Request) {
	var peer struct {
		ID       string `json:"id"`
		Region   string `json:"region"`
		Endpoint string `json:"endpoint"`
		Priority int    `json:"priority"`
	}
	if err := json.NewDecoder(r.Body).Decode(&peer); err != nil || strings.TrimSpace(peer.ID) == "" || strings.TrimSpace(peer.Endpoint) == "" {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": "peer id and endpoint are required"})
		return
	}
	if h.rpc == nil || !h.rpc.Configured() {
		writeJSON(w, http.StatusServiceUnavailable, map[string]any{"error": "erlang rpc is not configured"})
		return
	}
	st := h.getPOPStatusData(r.Context())
	existing, _ := st["peers"].([]any)
	updated := make([]map[string]any, 0, len(existing)+1)
	replaced := false
	for _, raw := range existing {
		pm, ok := raw.(map[string]any)
		if !ok {
			continue
		}
		if pm["id"] == peer.ID {
			updated = append(updated, map[string]any{
				"id":       peer.ID,
				"region":   peer.Region,
				"endpoint": peer.Endpoint,
				"priority": peer.Priority,
			})
			replaced = true
		} else {
			updated = append(updated, pm)
		}
	}
	if !replaced {
		updated = append(updated, map[string]any{
			"id":       peer.ID,
			"region":   peer.Region,
			"endpoint": peer.Endpoint,
			"priority": peer.Priority,
		})
	}
	res, err := h.rpc.POPConfigure(r.Context(), map[string]any{"peers": updated})
	if err != nil {
		writeJSON(w, http.StatusBadGateway, map[string]any{"error": err.Error()})
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"ok": true, "peers": updated, "result": res})
}

func (h *Handler) handlePOPDeletePeer(w http.ResponseWriter, r *http.Request, peerID string) {
	if h.rpc == nil || !h.rpc.Configured() {
		writeJSON(w, http.StatusServiceUnavailable, map[string]any{"error": "erlang rpc is not configured"})
		return
	}
	st := h.getPOPStatusData(r.Context())
	existing, _ := st["peers"].([]any)
	updated := make([]map[string]any, 0, len(existing))
	for _, raw := range existing {
		pm, ok := raw.(map[string]any)
		if !ok || pm["id"] == peerID {
			continue
		}
		updated = append(updated, pm)
	}
	_, err := h.rpc.POPConfigure(r.Context(), map[string]any{"peers": updated})
	if err != nil {
		writeJSON(w, http.StatusBadGateway, map[string]any{"error": err.Error()})
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"deleted": true, "peers": updated})
}

func (h *Handler) handlePOPVersions(w http.ResponseWriter, r *http.Request) {
	if h.rpc != nil && h.rpc.Configured() {
		ctx, cancel := context.WithTimeout(r.Context(), 3*time.Second)
		defer cancel()
		if vers, err := h.rpc.VersionListReplicated(ctx); err == nil {
			writeJSON(w, http.StatusOK, map[string]any{"versions": vers})
			return
		}
	}
	workers, _ := h.store.ListWorkers(r.Context())
	out := make([]map[string]any, 0, len(workers))
	for _, wk := range workers {
		out = append(out, map[string]any{
			"script_name": wk.Name,
			"namespace":   wk.Namespace,
			"version_id":  wk.ActiveVersionID,
			"origin_pop":  h.cfg.POPID,
			"updated_at":  wk.UpdatedAt.UTC().Format(time.RFC3339),
		})
	}
	writeJSON(w, http.StatusOK, map[string]any{"versions": out})
}

func (h *Handler) handlePOPKVStatus(w http.ResponseWriter, r *http.Request) {
	st := h.getPOPStatusData(r.Context())
	kvStats, ok := st["kv_stats"]
	if !ok || kvStats == nil {
		kvStats = map[string]any{"entries": 0, "tombstones": 0, "sync_count": 0}
	}
	writeJSON(w, http.StatusOK, map[string]any{
		"pop_id":   st["pop_id"],
		"kv_stats": kvStats,
	})
}

func (h *Handler) handlePOPSync(w http.ResponseWriter, r *http.Request) {
	if h.rpc == nil || !h.rpc.Configured() {
		writeJSON(w, http.StatusOK, map[string]any{"ok": true, "synced": false, "message": "standalone mode (no RPC peers)"})
		return
	}
	res, err := h.rpc.POPSync(r.Context())
	if err != nil {
		writeJSON(w, http.StatusBadGateway, map[string]any{"ok": false, "error": err.Error()})
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"ok": true, "synced": true, "result": res})
}

func (h *Handler) handlePOPFailover(w http.ResponseWriter, r *http.Request) {
	if h.rpc == nil || !h.rpc.Configured() {
		writeJSON(w, http.StatusServiceUnavailable, map[string]any{"ok": false, "error": "erlang rpc is not configured"})
		return
	}
	res, err := h.rpc.LeaderStepDown(r.Context())
	if err != nil {
		writeJSON(w, http.StatusBadGateway, map[string]any{"ok": false, "error": err.Error()})
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"ok": true, "result": res})
}
