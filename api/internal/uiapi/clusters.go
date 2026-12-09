package uiapi

import (
	"context"
	"encoding/json"
	"io"
	"net/http"
	"sort"
	"strings"
	"sync"
	"time"

	"github.com/ifharry/workerd-operator/api/internal/config"
)

const clusterFanoutTimeout = 2 * time.Second

// AnycastSummary describes the global Anycast edge routing posture returned by /api/v1/clusters.
type AnycastSummary struct {
	Enabled           bool             `json:"enabled"`
	VIPs              []string         `json:"vips"`
	SingleDomain      string           `json:"single_domain"`
	PrimaryIngressPOP string           `json:"primary_ingress_pop"`
	RouterURL         string           `json:"router_url"`
	HealthyPOPs       int              `json:"healthy_pops"`
	TotalPOPs         int              `json:"total_pops"`
	RoutingPolicy     string           `json:"routing_policy"`
	RequestsByPOP     map[string]int64 `json:"requests_by_pop"`
}

// PeerLagInfo represents one POP's live latency and replication lag telemetry toward a peer POP.
type PeerLagInfo struct {
	POPID           string `json:"pop_id"`
	Region          string `json:"region"`
	URL             string `json:"url,omitempty"`
	Status          string `json:"status"`
	RTTMs           int64  `json:"rtt_ms"`
	KVLagMs         int64  `json:"kv_lag_ms"`
	KVPendingKeys   int    `json:"kv_pending_keys"`
	VersionLagMs    int64  `json:"version_lag_ms"`
	HLCDriftMs      int64  `json:"hlc_drift_ms"`
	VersionParity   bool   `json:"version_parity"`
	MissingVersions int    `json:"missing_versions"`
	LastSyncMs      int64  `json:"last_sync_ms,omitempty"`
}

// ClusterSummary describes a single POP / cluster in the multi-region topology.
type ClusterSummary struct {
	POPID              string         `json:"pop_id"`
	Name               string         `json:"name"`
	Region             string         `json:"region"`
	Coast              string         `json:"coast"`
	Role               string         `json:"role"`
	Status             string         `json:"status"`
	PublicURL          string         `json:"public_url"`
	APIURL             string         `json:"api_url"`
	AnycastIPs         []string       `json:"anycast_ips"`
	IsGlobalLeader     bool           `json:"is_global_leader"`
	GlobalLeaderPOP    string         `json:"global_leader_pop"`
	GlobalTerm         int64          `json:"global_term"`
	IntraPOPLeader     string         `json:"intra_pop_leader"`
	ErlangNodes        []string       `json:"erlang_nodes"`
	WorkerdHealthy     bool           `json:"workerd_healthy"`
	ActiveWorkers      int            `json:"active_workers"`
	ReplicatedVersions int            `json:"replicated_versions"`
	KVKeys             int            `json:"kv_keys"`
	StorageBackends    map[string]any `json:"storage_backends"`
	LagBehindLeaderMs  int64          `json:"lag_behind_leader_ms"`
	KVLagMs            int64          `json:"kv_lag_ms"`
	VersionLagMs       int64          `json:"version_lag_ms"`
	HLCDriftMs         int64          `json:"hlc_drift_ms"`
	Peers              []PeerLagInfo  `json:"peers"`
}

// LagMatrixEntry is a directional edge (from_pop -> to_pop) in the inter-region lag matrix.
type LagMatrixEntry struct {
	FromPOP         string `json:"from_pop"`
	FromRegion      string `json:"from_region"`
	ToPOP           string `json:"to_pop"`
	ToRegion        string `json:"to_region"`
	RTTMs           int64  `json:"rtt_ms"`
	KVLagMs         int64  `json:"kv_lag_ms"`
	VersionLagMs    int64  `json:"version_lag_ms"`
	HLCDriftMs      int64  `json:"hlc_drift_ms"`
	VersionParity   bool   `json:"version_parity"`
	MissingVersions int    `json:"missing_versions"`
	KVPendingKeys   int    `json:"kv_pending_keys"`
	Status          string `json:"status"`
	LastSyncMs      int64  `json:"last_sync_ms,omitempty"`
}

// ClustersResponse is the unified multi-region cluster, Anycast, and lag matrix payload.
type ClustersResponse struct {
	PrimaryIngressPOP string           `json:"primary_ingress_pop"`
	SingleDomain      string           `json:"single_domain"`
	MeasuredAt        string           `json:"measured_at"`
	Anycast           AnycastSummary   `json:"anycast"`
	Clusters          []ClusterSummary `json:"clusters"`
	LagMatrix         []LagMatrixEntry `json:"lag_matrix"`
}

type anycastRouterStatus struct {
	Enabled           bool             `json:"enabled"`
	VIPs              []string         `json:"vips"`
	SingleDomain      string           `json:"single_domain"`
	PrimaryIngressPOP string           `json:"primary_ingress_pop"`
	RoutingPolicy     string           `json:"routing_policy"`
	HealthyPOPs       int              `json:"healthy_pops"`
	TotalPOPs         int              `json:"total_pops"`
	RequestsByPOP     map[string]int64 `json:"requests_by_pop"`
	POPs              []struct {
		POPID          string `json:"pop_id"`
		Name           string `json:"name"`
		Region         string `json:"region"`
		Coast          string `json:"coast"`
		Role           string `json:"role"`
		APIURL         string `json:"api_url"`
		WorkerdURL     string `json:"workerd_url"`
		Healthy        bool   `json:"healthy"`
		WorkerdHealthy bool   `json:"workerd_healthy"`
		RTTMs          int64  `json:"rtt_ms"`
	} `json:"pops"`
}

// handlePOPLag serves GET /api/v1/pop/lag for the local POP (used directly and by peer fan-out).
func (h *Handler) handlePOPLag(w http.ResponseWriter, r *http.Request) {
	local := h.collectLocalPOPSnapshot(r.Context())
	writeJSON(w, http.StatusOK, map[string]any{
		"pop_id":              local.POPID,
		"pop_name":            local.Name,
		"name":                local.Name,
		"region":              local.Region,
		"coast":               local.Coast,
		"role":                local.Role,
		"status":              local.Status,
		"public_url":          local.PublicURL,
		"api_url":             local.APIURL,
		"anycast_ips":         local.AnycastIPs,
		"single_domain":       h.defaultSingleDomain(),
		"is_global_leader":    local.IsGlobalLeader,
		"global_leader_pop":   local.GlobalLeaderPOP,
		"global_term":         local.GlobalTerm,
		"intra_pop_leader":    local.IntraPOPLeader,
		"erlang_nodes":        local.ErlangNodes,
		"workerd_healthy":     local.WorkerdHealthy,
		"active_workers":      local.ActiveWorkers,
		"replicated_versions": local.ReplicatedVersions,
		"kv_keys":             local.KVKeys,
		"storage_backends":    local.StorageBackends,
		"measured_at_ms":      time.Now().UTC().UnixMilli(),
		"peers":               local.Peers,
	})
}

// handleListClusters serves GET /api/v1/clusters aggregating local + peer POPs + Anycast router.
func (h *Handler) handleListClusters(w http.ResponseWriter, r *http.Request) {
	agg := h.aggregateClusters(r.Context(), r.Header.Get("Authorization"))
	writeJSON(w, http.StatusOK, agg)
}

// routeClusters dispatches /api/v1/clusters/:popId[/{sync,failover}].
func (h *Handler) routeClusters(w http.ResponseWriter, r *http.Request, rest string) {
	parts := splitPath(rest)
	if len(parts) == 0 {
		writeJSON(w, http.StatusNotFound, map[string]any{"error": "missing pop id"})
		return
	}
	popID := parts[0]

	if len(parts) == 1 && r.Method == http.MethodGet {
		h.handleGetCluster(w, r, popID)
		return
	}
	if len(parts) == 2 && r.Method == http.MethodPost {
		switch parts[1] {
		case "sync":
			h.handleClusterAction(w, r, popID, "sync")
			return
		case "failover":
			h.handleClusterAction(w, r, popID, "failover")
			return
		}
	}

	writeJSON(w, http.StatusNotFound, map[string]any{"error": "cluster route not found"})
}

func (h *Handler) handleGetCluster(w http.ResponseWriter, r *http.Request, popID string) {
	agg := h.aggregateClusters(r.Context(), r.Header.Get("Authorization"))
	var found *ClusterSummary
	for i := range agg.Clusters {
		if agg.Clusters[i].POPID == popID {
			cp := agg.Clusters[i]
			found = &cp
			break
		}
	}
	if found == nil {
		writeJSON(w, http.StatusNotFound, map[string]any{"error": "cluster not found: " + popID})
		return
	}

	outbound := make([]LagMatrixEntry, 0)
	inbound := make([]LagMatrixEntry, 0)
	related := make([]LagMatrixEntry, 0)
	for _, e := range agg.LagMatrix {
		if e.FromPOP == popID {
			outbound = append(outbound, e)
			related = append(related, e)
		} else if e.ToPOP == popID {
			inbound = append(inbound, e)
			related = append(related, e)
		}
	}

	writeJSON(w, http.StatusOK, map[string]any{
		"primary_ingress_pop": agg.PrimaryIngressPOP,
		"single_domain":       agg.SingleDomain,
		"measured_at":         agg.MeasuredAt,
		"anycast":             agg.Anycast,
		"cluster":             found,
		"outbound_lag":        outbound,
		"inbound_lag":         inbound,
		"lag_matrix":          related,
	})
}

func (h *Handler) handleClusterAction(w http.ResponseWriter, r *http.Request, popID, action string) {
	if popID == h.cfg.POPID {
		if action == "sync" {
			h.handlePOPSync(w, r)
		} else {
			h.handlePOPFailover(w, r)
		}
		return
	}

	peerURL := h.cfg.ClusterPeerAPIs[popID]
	if peerURL == "" {
		writeJSON(w, http.StatusNotFound, map[string]any{"error": "peer api url not configured for pop: " + popID})
		return
	}

	ctx, cancel := context.WithTimeout(r.Context(), 5*time.Second)
	defer cancel()
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, peerURL+"/api/v1/pop/"+action, nil)
	if err != nil {
		writeJSON(w, http.StatusBadGateway, map[string]any{"error": err.Error()})
		return
	}
	h.attachPeerAuth(req, r.Header.Get("Authorization"))
	resp, err := h.httpClient.Do(req)
	if err != nil {
		writeJSON(w, http.StatusBadGateway, map[string]any{"error": err.Error()})
		return
	}
	defer resp.Body.Close()

	body, _ := io.ReadAll(io.LimitReader(resp.Body, 1*1024*1024))
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(resp.StatusCode)
	_, _ = w.Write(body)
}

func (h *Handler) aggregateClusters(ctx context.Context, incomingAuth string) ClustersResponse {
	// 1. Collect local snapshot first (so we also learn federation peers if CLUSTER_PEER_APIS is empty).
	local := h.collectLocalPOPSnapshot(ctx)

	clusterMap := map[string]*ClusterSummary{
		local.POPID: &local,
	}

	// Build peer fan-out targets: configured CLUSTER_PEER_APIS + discovered Erlang peers.
	peerAPITargets := make(map[string]string)
	for popID, apiURL := range h.cfg.ClusterPeerAPIs {
		if popID != "" && popID != local.POPID && apiURL != "" {
			peerAPITargets[popID] = strings.TrimRight(apiURL, "/")
		}
	}
	peerRPCTargets := make(map[string]string)
	for _, peer := range local.Peers {
		if peer.POPID == "" || peer.POPID == local.POPID {
			continue
		}
		if _, hasAPI := peerAPITargets[peer.POPID]; !hasAPI && peer.URL != "" {
			peerRPCTargets[peer.POPID] = strings.TrimRight(peer.URL, "/")
		}
	}

	// 2. Fan out concurrently (2s timeout each) to peer APIs, peer RPCs, and Anycast router.
	var (
		mu         sync.Mutex
		wg         sync.WaitGroup
		anycastSt  *anycastRouterStatus
		peerResult = make(map[string]*ClusterSummary)
	)

	for popID, apiURL := range peerAPITargets {
		wg.Add(1)
		go func(id, baseURL string) {
			defer wg.Done()
			snap := h.fetchPeerAPISnapshot(ctx, id, baseURL, incomingAuth)
			mu.Lock()
			peerResult[id] = snap
			mu.Unlock()
		}(popID, apiURL)
	}

	for popID, rpcURL := range peerRPCTargets {
		wg.Add(1)
		go func(id, baseURL string) {
			defer wg.Done()
			snap := h.fetchPeerRPCSnapshot(ctx, id, baseURL)
			if snap != nil {
				mu.Lock()
				peerResult[id] = snap
				mu.Unlock()
			}
		}(popID, rpcURL)
	}

	if h.cfg.AnycastRouterURL != "" {
		wg.Add(1)
		go func() {
			defer wg.Done()
			st := h.fetchAnycastStatus(ctx, h.cfg.AnycastRouterURL)
			mu.Lock()
			anycastSt = st
			mu.Unlock()
		}()
	}

	wg.Wait()

	for id, snap := range peerResult {
		if snap == nil {
			continue
		}
		clusterMap[id] = snap
	}

	// Ensure any peer reported by local Erlang RPC that was unreachable directly still appears in clusters[].
	for _, peer := range local.Peers {
		if peer.POPID == "" {
			continue
		}
		if _, exists := clusterMap[peer.POPID]; !exists {
			status := peer.Status
			if status == "" {
				status = "degraded"
			}
			clusterMap[peer.POPID] = &ClusterSummary{
				POPID:           peer.POPID,
				Name:            humanizePOPName(peer.POPID, peer.Region),
				Region:          peer.Region,
				Coast:           config.InferCoast(peer.POPID, peer.Region),
				Role:            "edge",
				Status:          status,
				AnycastIPs:      nonNilStrings(h.cfg.AnycastIPs),
				ErlangNodes:     []string{},
				WorkerdHealthy:  status == "healthy",
				StorageBackends: map[string]any{},
				Peers:           []PeerLagInfo{},
			}
		}
	}

	// 3. Merge Anycast router metadata & POP health if available.
	singleDomain := h.defaultSingleDomain()
	vips := nonNilStrings(h.cfg.AnycastIPs)
	primaryIngress := ""
	routingPolicy := "geo-nearest-with-primary-ingress"
	requestsByPOP := map[string]int64{}
	anycastEnabled := len(vips) > 0 || h.cfg.AnycastRouterURL != ""

	if anycastSt != nil {
		anycastEnabled = anycastSt.Enabled || true
		if len(anycastSt.VIPs) > 0 {
			vips = nonNilStrings(anycastSt.VIPs)
		}
		if anycastSt.SingleDomain != "" {
			singleDomain = anycastSt.SingleDomain
		}
		if anycastSt.PrimaryIngressPOP != "" {
			primaryIngress = anycastSt.PrimaryIngressPOP
		}
		if anycastSt.RoutingPolicy != "" {
			routingPolicy = anycastSt.RoutingPolicy
		}
		if anycastSt.RequestsByPOP != nil {
			requestsByPOP = anycastSt.RequestsByPOP
		}
		for _, ap := range anycastSt.POPs {
			c, exists := clusterMap[ap.POPID]
			if !exists {
				st := "unreachable"
				if ap.Healthy {
					st = "healthy"
				}
				c = &ClusterSummary{
					POPID:           ap.POPID,
					Name:            firstNonEmpty(ap.Name, humanizePOPName(ap.POPID, ap.Region)),
					Region:          ap.Region,
					Coast:           firstNonEmpty(ap.Coast, config.InferCoast(ap.POPID, ap.Region)),
					Role:            firstNonEmpty(ap.Role, "edge"),
					Status:          st,
					APIURL:          ap.APIURL,
					AnycastIPs:      vips,
					ErlangNodes:     []string{},
					WorkerdHealthy:  ap.WorkerdHealthy,
					StorageBackends: map[string]any{},
					Peers:           []PeerLagInfo{},
				}
				clusterMap[ap.POPID] = c
			} else {
				if c.APIURL == "" && ap.APIURL != "" {
					c.APIURL = ap.APIURL
				}
				if ap.Role == "primary_ingress" {
					c.Role = "primary_ingress"
				}
				if c.Coast == "" && ap.Coast != "" {
					c.Coast = ap.Coast
				}
				if c.Region == "" && ap.Region != "" {
					c.Region = ap.Region
				}
				if len(c.AnycastIPs) == 0 && len(vips) > 0 {
					c.AnycastIPs = vips
				}
				if !ap.Healthy {
					c.Status = "unreachable"
					c.WorkerdHealthy = false
				} else {
					c.WorkerdHealthy = ap.WorkerdHealthy
				}
			}
		}
	}

	// Determine primary_ingress_pop and global leader POP.
	globalLeaderPOP := ""
	var maxTerm int64 = -1
	for _, c := range clusterMap {
		if c.Role == "primary_ingress" && primaryIngress == "" {
			primaryIngress = c.POPID
		}
		if c.IsGlobalLeader && c.GlobalTerm >= maxTerm {
			globalLeaderPOP = c.POPID
			maxTerm = c.GlobalTerm
		}
	}
	if globalLeaderPOP == "" {
		for _, c := range clusterMap {
			if c.GlobalLeaderPOP != "" {
				globalLeaderPOP = c.GlobalLeaderPOP
				break
			}
		}
	}
	if globalLeaderPOP == "" {
		globalLeaderPOP = local.POPID
	}
	if primaryIngress == "" {
		primaryIngress = globalLeaderPOP
	}
	if c, ok := clusterMap[primaryIngress]; ok && c.Role == "" {
		c.Role = "primary_ingress"
	}

	// 4. Build full directional lag matrix across all clusters.
	type edgeKey struct{ from, to string }
	matrixMap := make(map[edgeKey]LagMatrixEntry)
	for _, c := range clusterMap {
		for _, p := range c.Peers {
			if p.POPID == "" || p.POPID == c.POPID {
				continue
			}
			toRegion := p.Region
			if target, ok := clusterMap[p.POPID]; ok && toRegion == "" {
				toRegion = target.Region
			}
			status := p.Status
			if status == "" {
				status = "healthy"
			}
			k := edgeKey{from: c.POPID, to: p.POPID}
			matrixMap[k] = LagMatrixEntry{
				FromPOP:         c.POPID,
				FromRegion:      c.Region,
				ToPOP:           p.POPID,
				ToRegion:        toRegion,
				RTTMs:           p.RTTMs,
				KVLagMs:         p.KVLagMs,
				VersionLagMs:    p.VersionLagMs,
				HLCDriftMs:      p.HLCDriftMs,
				VersionParity:   p.VersionParity,
				MissingVersions: p.MissingVersions,
				KVPendingKeys:   p.KVPendingKeys,
				Status:          status,
				LastSyncMs:      p.LastSyncMs,
			}
		}
	}

	lagMatrix := make([]LagMatrixEntry, 0, len(matrixMap))
	for _, entry := range matrixMap {
		lagMatrix = append(lagMatrix, entry)
	}
	sort.Slice(lagMatrix, func(i, j int) bool {
		if lagMatrix[i].FromPOP != lagMatrix[j].FromPOP {
			return lagMatrix[i].FromPOP < lagMatrix[j].FromPOP
		}
		return lagMatrix[i].ToPOP < lagMatrix[j].ToPOP
	})

	// 5. Compute per-cluster lag behind leader & normalize fields.
	clusters := make([]ClusterSummary, 0, len(clusterMap))
	healthyPOPs := 0
	for _, c := range clusterMap {
		if c.POPID == globalLeaderPOP {
			c.LagBehindLeaderMs = 0
			c.KVLagMs = 0
			c.VersionLagMs = 0
			c.HLCDriftMs = 0
		} else {
			var kvLag, verLag, hlcDrift int64
			if e, ok := matrixMap[edgeKey{from: globalLeaderPOP, to: c.POPID}]; ok {
				kvLag = maxInt64(kvLag, e.KVLagMs)
				verLag = maxInt64(verLag, e.VersionLagMs)
				hlcDrift = absMaxInt64(hlcDrift, e.HLCDriftMs)
			}
			if e, ok := matrixMap[edgeKey{from: c.POPID, to: globalLeaderPOP}]; ok {
				kvLag = maxInt64(kvLag, e.KVLagMs)
				verLag = maxInt64(verLag, e.VersionLagMs)
				hlcDrift = absMaxInt64(hlcDrift, e.HLCDriftMs)
			}
			c.KVLagMs = kvLag
			c.VersionLagMs = verLag
			c.HLCDriftMs = hlcDrift
			c.LagBehindLeaderMs = maxInt64(kvLag, verLag)
		}

		if c.AnycastIPs == nil {
			c.AnycastIPs = nonNilStrings(vips)
		}
		if c.ErlangNodes == nil {
			c.ErlangNodes = []string{}
		}
		if c.StorageBackends == nil {
			c.StorageBackends = map[string]any{}
		}
		if c.Peers == nil {
			c.Peers = []PeerLagInfo{}
		}
		if c.Status == "healthy" {
			healthyPOPs++
		}
		if _, ok := requestsByPOP[c.POPID]; !ok {
			requestsByPOP[c.POPID] = 0
		}
		clusters = append(clusters, *c)
	}

	sort.Slice(clusters, func(i, j int) bool {
		if clusters[i].Role != clusters[j].Role {
			if clusters[i].Role == "primary_ingress" {
				return true
			}
			if clusters[j].Role == "primary_ingress" {
				return false
			}
		}
		return clusters[i].POPID < clusters[j].POPID
	})

	totalPOPs := len(clusters)
	if anycastSt != nil && anycastSt.TotalPOPs > 0 {
		healthyPOPs = anycastSt.HealthyPOPs
		totalPOPs = anycastSt.TotalPOPs
	}

	return ClustersResponse{
		PrimaryIngressPOP: primaryIngress,
		SingleDomain:      singleDomain,
		MeasuredAt:        time.Now().UTC().Format(time.RFC3339),
		Anycast: AnycastSummary{
			Enabled:           anycastEnabled,
			VIPs:              vips,
			SingleDomain:      singleDomain,
			PrimaryIngressPOP: primaryIngress,
			RouterURL:         h.cfg.AnycastRouterURL,
			HealthyPOPs:       healthyPOPs,
			TotalPOPs:         totalPOPs,
			RoutingPolicy:     routingPolicy,
			RequestsByPOP:     requestsByPOP,
		},
		Clusters:  clusters,
		LagMatrix: lagMatrix,
	}
}

func (h *Handler) collectLocalPOPSnapshot(ctx context.Context) ClusterSummary {
	workers, _ := h.store.ListWorkers(ctx)

	var (
		lagData  map[string]any
		popData  map[string]any
		backends map[string]any
		nodeName string
	)

	if h.rpc != nil && h.rpc.Configured() {
		var wg sync.WaitGroup
		wg.Add(4)

		go func() {
			defer wg.Done()
			c, cancel := context.WithTimeout(ctx, clusterFanoutTimeout)
			defer cancel()
			if m, err := h.rpc.POPLagMatrix(c); err == nil {
				lagData = m
			}
		}()

		go func() {
			defer wg.Done()
			c, cancel := context.WithTimeout(ctx, clusterFanoutTimeout)
			defer cancel()
			if m, err := h.rpc.POPStatus(c); err == nil {
				popData = m
			}
		}()

		go func() {
			defer wg.Done()
			c, cancel := context.WithTimeout(ctx, clusterFanoutTimeout)
			defer cancel()
			if m, err := h.rpc.StorageBackends(c); err == nil {
				backends = m
			}
		}()

		go func() {
			defer wg.Done()
			c, cancel := context.WithTimeout(ctx, clusterFanoutTimeout)
			defer cancel()
			if st, err := h.rpc.Status(c); err == nil && st != nil {
				nodeName = st.Node
			}
		}()

		wg.Wait()
	}

	base := map[string]any{}
	for k, v := range popData {
		base[k] = v
	}
	for k, v := range lagData {
		base[k] = v
	}

	snap := snapshotFromMap(base, ClusterSummary{
		POPID:              h.cfg.POPID,
		Name:               firstNonEmpty(h.cfg.POPName, humanizePOPName(h.cfg.POPID, h.cfg.POPRegion)),
		Region:             h.cfg.POPRegion,
		Coast:              firstNonEmpty(h.cfg.POPCoast, config.InferCoast(h.cfg.POPID, h.cfg.POPRegion)),
		Role:               firstNonEmpty(h.cfg.POPRole, "edge"),
		Status:             "healthy",
		PublicURL:          h.cfg.PublicBaseURL,
		APIURL:             h.cfg.PublicBaseURL,
		AnycastIPs:         nonNilStrings(h.cfg.AnycastIPs),
		IsGlobalLeader:     true,
		GlobalLeaderPOP:    h.cfg.POPID,
		GlobalTerm:         1,
		IntraPOPLeader:     "standalone",
		ErlangNodes:        []string{},
		WorkerdHealthy:     true,
		ActiveWorkers:      len(workers),
		ReplicatedVersions: len(workers),
		KVKeys:             0,
		StorageBackends:    defaultStorageBackends(),
		Peers:              []PeerLagInfo{},
	})

	if len(backends) > 0 {
		snap.StorageBackends = backends
	}
	if nodeName != "" && !containsString(snap.ErlangNodes, nodeName) {
		snap.ErlangNodes = append(snap.ErlangNodes, nodeName)
	}
	if snap.IntraPOPLeader == "standalone" && nodeName != "" {
		snap.IntraPOPLeader = nodeName
	}
	if snap.ActiveWorkers == 0 && len(workers) > 0 {
		snap.ActiveWorkers = len(workers)
	}
	return snap
}

func (h *Handler) fetchPeerAPISnapshot(ctx context.Context, popID, apiURL, incomingAuth string) *ClusterSummary {
	reqCtx, cancel := context.WithTimeout(ctx, clusterFanoutTimeout)
	defer cancel()

	// Try GET /api/v1/pop/lag first; fallback to GET /api/v1/pop/status for older peers.
	for _, path := range []string{"/api/v1/pop/lag", "/api/v1/pop/status"} {
		req, err := http.NewRequestWithContext(reqCtx, http.MethodGet, apiURL+path, nil)
		if err != nil {
			continue
		}
		h.attachPeerAuth(req, incomingAuth)
		resp, err := h.httpClient.Do(req)
		if err != nil {
			continue
		}
		data, _ := io.ReadAll(io.LimitReader(resp.Body, 2*1024*1024))
		resp.Body.Close()
		if resp.StatusCode != http.StatusOK {
			continue
		}
		var m map[string]any
		if json.Unmarshal(data, &m) != nil {
			continue
		}
		snap := snapshotFromMap(m, ClusterSummary{
			POPID:           popID,
			Name:            humanizePOPName(popID, ""),
			Coast:           config.InferCoast(popID, ""),
			Role:            "edge",
			Status:          "healthy",
			APIURL:          apiURL,
			PublicURL:       apiURL,
			AnycastIPs:      nonNilStrings(h.cfg.AnycastIPs),
			ErlangNodes:     []string{},
			WorkerdHealthy:  true,
			StorageBackends: map[string]any{},
			Peers:           []PeerLagInfo{},
		})
		if snap.APIURL == "" {
			snap.APIURL = apiURL
		}
		return &snap
	}

	return &ClusterSummary{
		POPID:           popID,
		Name:            humanizePOPName(popID, ""),
		Coast:           config.InferCoast(popID, ""),
		Role:            "edge",
		Status:          "unreachable",
		APIURL:          apiURL,
		PublicURL:       apiURL,
		AnycastIPs:      nonNilStrings(h.cfg.AnycastIPs),
		ErlangNodes:     []string{},
		WorkerdHealthy:  false,
		StorageBackends: map[string]any{},
		Peers:           []PeerLagInfo{},
	}
}

func (h *Handler) fetchPeerRPCSnapshot(ctx context.Context, popID, rpcURL string) *ClusterSummary {
	reqCtx, cancel := context.WithTimeout(ctx, clusterFanoutTimeout)
	defer cancel()

	for _, path := range []string{"/rpc/v1/pop/lag", "/rpc/v1/pop/status"} {
		req, err := http.NewRequestWithContext(reqCtx, http.MethodGet, rpcURL+path, nil)
		if err != nil {
			continue
		}
		if h.cfg.RPCAuthToken != "" {
			req.Header.Set("X-Workerd-Operator-Token", h.cfg.RPCAuthToken)
		}
		resp, err := h.httpClient.Do(req)
		if err != nil {
			continue
		}
		data, _ := io.ReadAll(io.LimitReader(resp.Body, 2*1024*1024))
		resp.Body.Close()
		if resp.StatusCode != http.StatusOK {
			continue
		}
		var m map[string]any
		if json.Unmarshal(data, &m) != nil {
			continue
		}
		snap := snapshotFromMap(m, ClusterSummary{
			POPID:           popID,
			Name:            humanizePOPName(popID, ""),
			Coast:           config.InferCoast(popID, ""),
			Role:            "edge",
			Status:          "healthy",
			AnycastIPs:      nonNilStrings(h.cfg.AnycastIPs),
			ErlangNodes:     []string{},
			WorkerdHealthy:  true,
			StorageBackends: map[string]any{},
			Peers:           []PeerLagInfo{},
		})
		return &snap
	}
	return nil
}

func (h *Handler) fetchAnycastStatus(ctx context.Context, routerURL string) *anycastRouterStatus {
	reqCtx, cancel := context.WithTimeout(ctx, clusterFanoutTimeout)
	defer cancel()

	req, err := http.NewRequestWithContext(reqCtx, http.MethodGet, routerURL+"/anycast/status", nil)
	if err != nil {
		return nil
	}
	resp, err := h.httpClient.Do(req)
	if err != nil {
		return nil
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		return nil
	}
	var st anycastRouterStatus
	if err := json.NewDecoder(io.LimitReader(resp.Body, 2*1024*1024)).Decode(&st); err != nil {
		return nil
	}
	return &st
}

func (h *Handler) attachPeerAuth(req *http.Request, incomingAuth string) {
	if incomingAuth != "" {
		req.Header.Set("Authorization", incomingAuth)
	} else if h.cfg.APIToken != "" {
		req.Header.Set("Authorization", "Bearer "+h.cfg.APIToken)
	}
}

func (h *Handler) defaultSingleDomain() string {
	b := h.branding.Get()
	if h.cfg.AnycastDomain != "" {
		return h.cfg.AnycastDomain
	}
	if b.PrimaryDomain != "" {
		return b.PrimaryDomain
	}
	if h.cfg.PublicDomain != "" {
		return h.cfg.PublicDomain
	}
	return "edge.workerd.local"
}

func defaultStorageBackends() map[string]any {
	return map[string]any{
		"kv":              map[string]any{"backend": "ets"},
		"r2":              map[string]any{"backend": "memory", "require_backing_bucket": false},
		"d1":              map[string]any{"backend": "memory"},
		"durable_objects": map[string]any{"backend": "ets"},
		"queues":          map[string]any{"backend": "ets"},
	}
}

func snapshotFromMap(m map[string]any, fallback ClusterSummary) ClusterSummary {
	out := fallback
	if len(m) == 0 {
		return out
	}

	if v := getString(m, "pop_id"); v != "" {
		out.POPID = v
	}
	if v := firstNonEmpty(getString(m, "pop_name"), getString(m, "name")); v != "" {
		out.Name = v
	} else if out.Name == "" {
		out.Name = humanizePOPName(out.POPID, out.Region)
	}
	if v := getString(m, "region"); v != "" {
		out.Region = v
	}
	if v := getString(m, "coast"); v != "" {
		out.Coast = strings.ToLower(v)
	} else if out.Coast == "" {
		out.Coast = config.InferCoast(out.POPID, out.Region)
	}
	if v := getString(m, "role"); v != "" {
		out.Role = strings.ToLower(v)
	}
	if v := getString(m, "status"); v != "" {
		out.Status = strings.ToLower(v)
	}
	if v := getString(m, "public_url"); v != "" {
		out.PublicURL = v
	}
	if v := getString(m, "api_url"); v != "" {
		out.APIURL = v
	}
	if ips := getStringSlice(m, "anycast_ips"); len(ips) > 0 {
		out.AnycastIPs = ips
	}
	if v, ok := m["is_global_leader"].(bool); ok {
		out.IsGlobalLeader = v
	}
	if v := getString(m, "global_leader_pop"); v != "" {
		out.GlobalLeaderPOP = v
	}
	if v, ok := getInt64(m, "global_term"); ok {
		out.GlobalTerm = v
	}
	if v := firstNonEmpty(getString(m, "intra_pop_leader"), getString(m, "local_leader")); v != "" {
		out.IntraPOPLeader = v
	}
	if nodes := getStringSlice(m, "erlang_nodes"); len(nodes) > 0 {
		out.ErlangNodes = nodes
	} else if nodes := getStringSlice(m, "nodes"); len(nodes) > 0 {
		out.ErlangNodes = nodes
	} else if node := getString(m, "node"); node != "" && !containsString(out.ErlangNodes, node) {
		out.ErlangNodes = append(out.ErlangNodes, node)
	}
	if v, ok := m["workerd_healthy"].(bool); ok {
		out.WorkerdHealthy = v
	}
	if v, ok := getInt64(m, "active_workers"); ok {
		out.ActiveWorkers = int(v)
	}
	if v, ok := getInt64(m, "replicated_versions"); ok {
		out.ReplicatedVersions = int(v)
	} else if v, ok := getInt64(m, "version_count"); ok {
		out.ReplicatedVersions = int(v)
	}
	if v, ok := getInt64(m, "kv_keys"); ok {
		out.KVKeys = int(v)
	} else if kvStats, ok := m["kv_stats"].(map[string]any); ok {
		if entries, ok := getInt64(kvStats, "entries"); ok {
			out.KVKeys = int(entries)
		}
	}
	if sb, ok := m["storage_backends"].(map[string]any); ok && len(sb) > 0 {
		out.StorageBackends = sb
	} else if sb, ok := m["storage"].(map[string]any); ok && len(sb) > 0 {
		out.StorageBackends = sb
	}
	if peers := parsePeers(m["peers"]); len(peers) > 0 {
		out.Peers = peers
	}
	if out.Name == "" || out.Name == out.POPID {
		out.Name = humanizePOPName(out.POPID, out.Region)
	}
	return out
}

func parsePeers(raw any) []PeerLagInfo {
	arr, ok := raw.([]any)
	if !ok || len(arr) == 0 {
		return []PeerLagInfo{}
	}
	out := make([]PeerLagInfo, 0, len(arr))
	for _, item := range arr {
		pm, ok := item.(map[string]any)
		if !ok {
			continue
		}
		popID := firstNonEmpty(getString(pm, "pop_id"), getString(pm, "id"))
		if popID == "" {
			continue
		}
		status := strings.ToLower(getString(pm, "status"))
		if status == "" {
			status = "healthy"
		}
		parity := true
		if v, ok := pm["version_parity"].(bool); ok {
			parity = v
		}
		rtt, _ := getInt64(pm, "rtt_ms")
		kvLag, _ := getInt64(pm, "kv_lag_ms")
		kvPending, _ := getInt64(pm, "kv_pending_keys")
		verLag, _ := getInt64(pm, "version_lag_ms")
		hlcDrift, _ := getInt64(pm, "hlc_drift_ms")
		missingVers, _ := getInt64(pm, "missing_versions")
		lastSync, _ := getInt64(pm, "last_sync_ms")

		out = append(out, PeerLagInfo{
			POPID:           popID,
			Region:          getString(pm, "region"),
			URL:             firstNonEmpty(getString(pm, "url"), getString(pm, "endpoint")),
			Status:          status,
			RTTMs:           rtt,
			KVLagMs:         kvLag,
			KVPendingKeys:   int(kvPending),
			VersionLagMs:    verLag,
			HLCDriftMs:      hlcDrift,
			VersionParity:   parity,
			MissingVersions: int(missingVers),
			LastSyncMs:      lastSync,
		})
	}
	return out
}

func humanizePOPName(popID, region string) string {
	lower := strings.ToLower(popID + " " + region)
	switch {
	case strings.Contains(lower, "us-east") || strings.Contains(lower, "iad"):
		return "US East (Virginia)"
	case strings.Contains(lower, "us-west") || strings.Contains(lower, "pdx") || strings.Contains(lower, "sjc"):
		return "US West (Oregon)"
	case strings.Contains(lower, "eu-west") || strings.Contains(lower, "lhr"):
		return "EU West (London)"
	case strings.Contains(lower, "eu-central") || strings.Contains(lower, "fra"):
		return "EU Central (Frankfurt)"
	case strings.Contains(lower, "ap-northeast") || strings.Contains(lower, "nrt"):
		return "AP Northeast (Tokyo)"
	case popID != "":
		return popID
	default:
		return "Local POP"
	}
}

func getString(m map[string]any, key string) string {
	if m == nil {
		return ""
	}
	if v, ok := m[key].(string); ok {
		return strings.TrimSpace(v)
	}
	return ""
}

func getInt64(m map[string]any, key string) (int64, bool) {
	if m == nil {
		return 0, false
	}
	switch v := m[key].(type) {
	case float64:
		return int64(v), true
	case int64:
		return v, true
	case int:
		return int64(v), true
	case json.Number:
		if n, err := v.Int64(); err == nil {
			return n, true
		}
	}
	return 0, false
}

func getStringSlice(m map[string]any, key string) []string {
	if m == nil {
		return nil
	}
	switch v := m[key].(type) {
	case []string:
		return nonNilStrings(v)
	case []any:
		out := make([]string, 0, len(v))
		for _, item := range v {
			if s, ok := item.(string); ok && strings.TrimSpace(s) != "" {
				out = append(out, strings.TrimSpace(s))
			}
		}
		return out
	}
	return nil
}

func firstNonEmpty(vals ...string) string {
	for _, v := range vals {
		if strings.TrimSpace(v) != "" {
			return strings.TrimSpace(v)
		}
	}
	return ""
}

func nonNilStrings(s []string) []string {
	if len(s) == 0 {
		return []string{}
	}
	cp := make([]string, len(s))
	copy(cp, s)
	return cp
}

func containsString(list []string, target string) bool {
	for _, s := range list {
		if s == target {
			return true
		}
	}
	return false
}

func maxInt64(a, b int64) int64 {
	if a > b {
		return a
	}
	return b
}

func absMaxInt64(a, b int64) int64 {
	abs := func(x int64) int64 {
		if x < 0 {
			return -x
		}
		return x
	}
	if abs(b) > abs(a) {
		return b
	}
	return a
}
