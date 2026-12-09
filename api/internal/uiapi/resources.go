package uiapi

import (
	"context"
	"encoding/json"
	"errors"
	"io"
	"net/http"
	"net/url"
	"sort"
	"strconv"
	"strings"
	"time"

	"github.com/ifharry/workerd-operator/api/internal/model"
	"github.com/ifharry/workerd-operator/api/internal/store"
)

// handleStorageBackends returns active storage backends (KV, R2, D1, DO, Queues) from Erlang RPC.
func (h *Handler) handleStorageBackends(w http.ResponseWriter, r *http.Request) {
	defaults := map[string]any{
		"kv":              map[string]any{"backend": "ets"},
		"r2":              map[string]any{"backend": "memory", "require_backing_bucket": false},
		"d1":              map[string]any{"backend": "memory"},
		"durable_objects": map[string]any{"backend": "ets"},
		"queues":          map[string]any{"backend": "ets"},
	}

	mergeStorage := func(src map[string]any) bool {
		if len(src) == 0 {
			return false
		}
		if nested, ok := src["storage_backends"].(map[string]any); ok && len(nested) > 0 {
			src = nested
		} else if nested, ok := src["storage"].(map[string]any); ok && len(nested) > 0 {
			src = nested
		}
		merged := false
		for k, v := range src {
			switch k {
			case "kv", "r2", "d1", "durable_objects", "queues":
				defaults[k] = v
				merged = true
			}
		}
		return merged
	}

	rpcConnected := false
	if h.rpc != nil && h.rpc.Configured() {
		ctx, cancel := context.WithTimeout(r.Context(), 2*time.Second)
		defer cancel()
		if sb, err := h.rpc.StorageBackends(ctx); err == nil && len(sb) > 0 {
			rpcConnected = true
			mergeStorage(sb)
		} else if st, err := h.rpc.POPStatus(ctx); err == nil && st != nil {
			rpcConnected = true
			mergeStorage(st)
		} else if raw, err := h.rpc.Call(ctx, "system.status", map[string]any{}); err == nil {
			rpcConnected = true
			var m map[string]any
			if json.Unmarshal(raw, &m) == nil {
				mergeStorage(m)
			}
		}
	}

	writeJSON(w, http.StatusOK, map[string]any{
		"rpc_connected": rpcConnected,
		"backends":      defaults,
	})
}

// routeResources handles /api/v1/resources/{kv,r2,d1,do,durable-objects,queues,analytics}...
func (h *Handler) routeResources(w http.ResponseWriter, r *http.Request, rest string) {
	parts := splitPath(rest)
	if len(parts) == 0 {
		writeJSON(w, http.StatusNotFound, map[string]any{"error": "missing resource type"})
		return
	}
	switch parts[0] {
	case "kv":
		h.routeResourceKV(w, r, parts[1:])
	case "r2":
		h.routeResourceR2(w, r, parts[1:])
	case "d1":
		h.routeResourceD1(w, r, parts[1:])
	case "do", "durable-objects":
		h.routeResourceDO(w, r, parts[1:])
	case "queues":
		h.routeResourceQueues(w, r, parts[1:])
	case "analytics":
		h.routeResourceAnalytics(w, r, parts[1:])
	default:
		writeJSON(w, http.StatusNotFound, map[string]any{"error": "unknown resource type: " + parts[0]})
	}
}

// --- KV ---

func (h *Handler) routeResourceKV(w http.ResponseWriter, r *http.Request, parts []string) {
	reg := h.store.Resources()
	if len(parts) == 0 {
		switch r.Method {
		case http.MethodGet:
			writeJSON(w, http.StatusOK, map[string]any{"namespaces": h.mergedKVNamespaces(r.Context())})
			return
		case http.MethodPost:
			var body struct {
				ID    string `json:"id"`
				Title string `json:"title"`
			}
			_ = json.NewDecoder(r.Body).Decode(&body)
			ns := reg.CreateKVNamespaceWithID(body.ID, body.Title)
			writeJSON(w, http.StatusCreated, map[string]any{"namespace": ns})
			return
		}
	}

	ns := parts[0]
	if len(parts) == 1 && r.Method == http.MethodDelete {
		if err := reg.DeleteKVNamespace(ns); err != nil && !errors.Is(err, store.ErrNotFound) {
			writeJSON(w, http.StatusInternalServerError, map[string]any{"error": err.Error()})
			return
		}
		writeJSON(w, http.StatusOK, map[string]any{"deleted": true})
		return
	}

	if len(parts) == 2 && parts[1] == "keys" && r.Method == http.MethodGet {
		prefix := r.URL.Query().Get("prefix")
		cursor := r.URL.Query().Get("cursor")
		limit, _ := strconv.Atoi(r.URL.Query().Get("limit"))
		if h.rpc != nil && h.rpc.Configured() {
			if res, err := h.rpc.KVList(r.Context(), ns, prefix, cursor, limit); err == nil {
				writeJSON(w, http.StatusOK, res)
				return
			}
		}
		writeJSON(w, http.StatusOK, map[string]any{
			"keys":          reg.LocalKVList(ns, prefix),
			"list_complete": true,
		})
		return
	}

	if len(parts) >= 3 && parts[1] == "values" {
		rawKey := strings.Join(parts[2:], "/")
		key, err := url.PathUnescape(rawKey)
		if err != nil {
			key = rawKey
		}
		switch r.Method {
		case http.MethodGet:
			if h.rpc != nil && h.rpc.Configured() {
				if val, found, err := h.rpc.KVGet(r.Context(), ns, key); err == nil {
					if !found {
						writeJSON(w, http.StatusNotFound, map[string]any{"error": "key not found"})
						return
					}
					writeJSON(w, http.StatusOK, map[string]any{"key": key, "value": string(val)})
					return
				}
			}
			val, found := reg.LocalKVGet(ns, key)
			if !found {
				writeJSON(w, http.StatusNotFound, map[string]any{"error": "key not found"})
				return
			}
			writeJSON(w, http.StatusOK, map[string]any{"key": key, "value": string(val)})
			return

		case http.MethodPut:
			var valBytes []byte
			var ttl int
			ct := strings.ToLower(r.Header.Get("Content-Type"))
			if strings.Contains(ct, "application/json") {
				var body struct {
					Value         string `json:"value"`
					ExpirationTTL int    `json:"expiration_ttl"`
				}
				if err := json.NewDecoder(r.Body).Decode(&body); err != nil {
					writeJSON(w, http.StatusBadRequest, map[string]any{"error": "invalid JSON"})
					return
				}
				valBytes = []byte(body.Value)
				ttl = body.ExpirationTTL
			} else {
				valBytes, _ = io.ReadAll(io.LimitReader(r.Body, 10*1024*1024))
				ttl, _ = strconv.Atoi(r.URL.Query().Get("expiration_ttl"))
			}
			if h.rpc != nil && h.rpc.Configured() {
				if err := h.rpc.KVPut(r.Context(), ns, key, valBytes, ttl); err != nil {
					writeJSON(w, http.StatusBadGateway, map[string]any{"error": err.Error()})
					return
				}
			}
			reg.LocalKVPut(ns, key, valBytes)
			writeJSON(w, http.StatusOK, map[string]any{"ok": true, "key": key})
			return

		case http.MethodDelete:
			if h.rpc != nil && h.rpc.Configured() {
				_ = h.rpc.KVDelete(r.Context(), ns, key)
			}
			reg.LocalKVDelete(ns, key)
			writeJSON(w, http.StatusOK, map[string]any{"deleted": true})
			return
		}
	}

	writeJSON(w, http.StatusNotFound, map[string]any{"error": "kv resource route not found"})
}

// --- R2 (including Backing Bucket Configuration) ---

func (h *Handler) routeResourceR2(w http.ResponseWriter, r *http.Request, parts []string) {
	reg := h.store.Resources()
	if len(parts) == 0 {
		switch r.Method {
		case http.MethodGet:
			writeJSON(w, http.StatusOK, map[string]any{"buckets": h.mergedR2Buckets(r.Context())})
			return
		case http.MethodPost:
			var body struct {
				Name     string                 `json:"name"`
				Location string                 `json:"location"`
				Backing  *model.R2BackingConfig `json:"backing"`
			}
			if err := json.NewDecoder(r.Body).Decode(&body); err != nil || strings.TrimSpace(body.Name) == "" {
				writeJSON(w, http.StatusBadRequest, map[string]any{"error": "bucket name is required"})
				return
			}
			bucketName := strings.TrimSpace(body.Name)
			b := reg.CreateR2Bucket(bucketName, body.Location)
			if body.Backing != nil && body.Backing.Provider != "" {
				if h.rpc != nil && h.rpc.Configured() {
					if _, err := h.rpc.R2ConfigureBucket(r.Context(), bucketName, *body.Backing); err != nil {
						writeJSON(w, http.StatusBadGateway, map[string]any{"error": "failed to configure backing bucket in RPC: " + err.Error()})
						return
					}
				}
				san := reg.SetR2BucketBacking(bucketName, *body.Backing)
				b.Backing = &san
			}
			writeJSON(w, http.StatusCreated, map[string]any{"bucket": b})
			return
		}
	}

	bucket := parts[0]
	if len(parts) == 1 && r.Method == http.MethodDelete {
		_ = reg.DeleteR2Bucket(bucket)
		writeJSON(w, http.StatusOK, map[string]any{"deleted": true})
		return
	}

	// GET / POST / PUT /api/v1/resources/r2/:bucket/backing
	if len(parts) == 2 && parts[1] == "backing" {
		switch r.Method {
		case http.MethodGet:
			backing := reg.GetR2BucketBacking(bucket)
			if (backing.Provider == "" || backing.Provider == "unconfigured") && h.rpc != nil && h.rpc.Configured() {
				ctx, cancel := context.WithTimeout(r.Context(), 2*time.Second)
				defer cancel()
				if raw, err := h.rpc.R2GetBacking(ctx, bucket); err == nil && len(raw) > 0 {
					backing = r2BackingFromMap(raw)
				}
			}
			writeJSON(w, http.StatusOK, map[string]any{
				"bucket":  bucket,
				"backing": backing,
			})
			return
		case http.MethodPost, http.MethodPut:
			var cfg model.R2BackingConfig
			if err := json.NewDecoder(r.Body).Decode(&cfg); err != nil {
				writeJSON(w, http.StatusBadRequest, map[string]any{"error": "invalid backing config JSON"})
				return
			}
			cfg.Provider = strings.ToLower(strings.TrimSpace(cfg.Provider))
			if cfg.Provider != "s3" && cfg.Provider != "filesystem" && cfg.Provider != "memory" {
				writeJSON(w, http.StatusBadRequest, map[string]any{"error": "provider must be 's3', 'filesystem', or 'memory'"})
				return
			}
			if cfg.Provider == "s3" && strings.TrimSpace(cfg.BackingBucket) == "" {
				writeJSON(w, http.StatusBadRequest, map[string]any{"error": "backing_bucket is required for s3 provider"})
				return
			}
			if cfg.Provider == "filesystem" && strings.TrimSpace(cfg.Path) == "" {
				writeJSON(w, http.StatusBadRequest, map[string]any{"error": "path is required for filesystem provider"})
				return
			}

			var rpcRes map[string]any
			if h.rpc != nil && h.rpc.Configured() {
				res, err := h.rpc.R2ConfigureBucket(r.Context(), bucket, cfg)
				if err != nil {
					writeJSON(w, http.StatusBadGateway, map[string]any{"error": "rpc r2.configure_bucket failed: " + err.Error()})
					return
				}
				rpcRes = res
			}
			san := reg.SetR2BucketBacking(bucket, cfg)
			writeJSON(w, http.StatusOK, map[string]any{
				"ok":      true,
				"bucket":  bucket,
				"backing": san,
				"rpc":     rpcRes,
			})
			return
		}
	}

	if len(parts) == 2 && parts[1] == "objects" && r.Method == http.MethodGet {
		prefix := r.URL.Query().Get("prefix")
		cursor := r.URL.Query().Get("cursor")
		limit, _ := strconv.Atoi(r.URL.Query().Get("limit"))
		if h.rpc != nil && h.rpc.Configured() {
			res, err := h.rpc.R2ListObjects(r.Context(), bucket, prefix, cursor, limit)
			if err != nil {
				writeJSON(w, http.StatusBadRequest, map[string]any{"error": err.Error()})
				return
			}
			writeJSON(w, http.StatusOK, res)
			return
		}
		writeJSON(w, http.StatusOK, map[string]any{
			"objects":   reg.LocalR2ListObjects(bucket, prefix),
			"truncated": false,
		})
		return
	}

	if len(parts) >= 3 && parts[1] == "objects" {
		rawKey := strings.Join(parts[2:], "/")
		key, err := url.PathUnescape(rawKey)
		if err != nil {
			key = rawKey
		}
		switch r.Method {
		case http.MethodGet:
			if h.rpc != nil && h.rpc.Configured() {
				data, ct, found, err := h.rpc.R2GetObject(r.Context(), bucket, key)
				if err != nil {
					writeJSON(w, http.StatusBadRequest, map[string]any{"error": err.Error()})
					return
				}
				if !found {
					writeJSON(w, http.StatusNotFound, map[string]any{"error": "object not found"})
					return
				}
				writeJSON(w, http.StatusOK, map[string]any{"key": key, "content_type": ct, "body": string(data), "size": len(data)})
				return
			}
			data, ct, found := reg.LocalR2GetObject(bucket, key)
			if !found {
				writeJSON(w, http.StatusNotFound, map[string]any{"error": "object not found"})
				return
			}
			writeJSON(w, http.StatusOK, map[string]any{"key": key, "content_type": ct, "body": string(data), "size": len(data)})
			return

		case http.MethodPut:
			ct := r.Header.Get("Content-Type")
			var data []byte
			if strings.Contains(strings.ToLower(ct), "application/json") {
				var body struct {
					Body        string `json:"body"`
					ContentType string `json:"content_type"`
				}
				if err := json.NewDecoder(r.Body).Decode(&body); err == nil {
					data = []byte(body.Body)
					if body.ContentType != "" {
						ct = body.ContentType
					}
				}
			} else {
				data, _ = io.ReadAll(io.LimitReader(r.Body, 25*1024*1024))
			}
			if h.rpc != nil && h.rpc.Configured() {
				if _, err := h.rpc.R2PutObject(r.Context(), bucket, key, data, ct); err != nil {
					writeJSON(w, http.StatusBadRequest, map[string]any{"error": err.Error()})
					return
				}
			}
			reg.LocalR2PutObject(bucket, key, data, ct)
			writeJSON(w, http.StatusOK, map[string]any{"ok": true, "key": key, "size": len(data)})
			return

		case http.MethodDelete:
			if h.rpc != nil && h.rpc.Configured() {
				if err := h.rpc.R2DeleteObject(r.Context(), bucket, key); err != nil {
					writeJSON(w, http.StatusBadRequest, map[string]any{"error": err.Error()})
					return
				}
			}
			reg.LocalR2DeleteObject(bucket, key)
			writeJSON(w, http.StatusOK, map[string]any{"deleted": true})
			return
		}
	}

	writeJSON(w, http.StatusNotFound, map[string]any{"error": "r2 resource route not found"})
}

// --- D1 ---

func (h *Handler) routeResourceD1(w http.ResponseWriter, r *http.Request, parts []string) {
	reg := h.store.Resources()
	if len(parts) == 0 {
		switch r.Method {
		case http.MethodGet:
			writeJSON(w, http.StatusOK, map[string]any{"databases": h.mergedD1Databases(r.Context())})
			return
		case http.MethodPost:
			var body struct {
				Name string `json:"name"`
			}
			if err := json.NewDecoder(r.Body).Decode(&body); err != nil || strings.TrimSpace(body.Name) == "" {
				writeJSON(w, http.StatusBadRequest, map[string]any{"error": "database name required"})
				return
			}
			db := reg.CreateD1Database(body.Name)
			writeJSON(w, http.StatusCreated, map[string]any{"database": db})
			return
		}
	}

	dbID := parts[0]
	if len(parts) == 1 && r.Method == http.MethodDelete {
		_ = reg.DeleteD1Database(dbID)
		writeJSON(w, http.StatusOK, map[string]any{"deleted": true})
		return
	}

	if len(parts) == 2 && parts[1] == "query" && r.Method == http.MethodPost {
		var body struct {
			SQL    string `json:"sql"`
			Params []any  `json:"params"`
		}
		if err := json.NewDecoder(r.Body).Decode(&body); err != nil || strings.TrimSpace(body.SQL) == "" {
			writeJSON(w, http.StatusBadRequest, map[string]any{"error": "sql is required"})
			return
		}
		start := time.Now()
		if h.rpc != nil && h.rpc.Configured() {
			res, err := h.rpc.D1Query(r.Context(), dbID, body.SQL, body.Params)
			dur := time.Since(start).Milliseconds()
			if err != nil {
				writeJSON(w, http.StatusOK, map[string]any{"ok": false, "error": err.Error(), "duration_ms": dur})
				return
			}
			writeJSON(w, http.StatusOK, map[string]any{"ok": true, "result": res, "duration_ms": dur})
			return
		}
		writeJSON(w, http.StatusOK, map[string]any{
			"ok":          true,
			"result":      map[string]any{"results": []any{}, "success": true, "meta": map[string]any{"changes": 0}},
			"duration_ms": time.Since(start).Milliseconds(),
		})
		return
	}

	writeJSON(w, http.StatusNotFound, map[string]any{"error": "d1 resource route not found"})
}

// --- Durable Objects ---

func (h *Handler) routeResourceDO(w http.ResponseWriter, r *http.Request, parts []string) {
	if len(parts) == 0 && r.Method == http.MethodGet {
		workers, _ := h.store.ListWorkers(r.Context())
		writeJSON(w, http.StatusOK, map[string]any{"namespaces": store.DiscoverDONamespaces(workers)})
		return
	}
	if len(parts) == 2 && parts[1] == "objects" && r.Method == http.MethodGet {
		ns := parts[0]
		if h.rpc != nil && h.rpc.Configured() {
			if raw, err := h.rpc.Call(r.Context(), "do.list", map[string]any{"namespace": ns}); err == nil {
				var out any
				if json.Unmarshal(raw, &out) == nil {
					writeJSON(w, http.StatusOK, map[string]any{"objects": out})
					return
				}
			}
		}
		writeJSON(w, http.StatusOK, map[string]any{"objects": []any{}})
		return
	}
	writeJSON(w, http.StatusNotFound, map[string]any{"error": "durable objects resource route not found"})
}

// --- Queues ---

func (h *Handler) routeResourceQueues(w http.ResponseWriter, r *http.Request, parts []string) {
	reg := h.store.Resources()
	if len(parts) == 0 {
		switch r.Method {
		case http.MethodGet:
			writeJSON(w, http.StatusOK, map[string]any{"queues": reg.ListQueues()})
			return
		case http.MethodPost:
			var body struct {
				Name      string `json:"name"`
				QueueName string `json:"queue_name"`
			}
			_ = json.NewDecoder(r.Body).Decode(&body)
			name := strings.TrimSpace(body.QueueName)
			if name == "" {
				name = strings.TrimSpace(body.Name)
			}
			if name == "" {
				writeJSON(w, http.StatusBadRequest, map[string]any{"error": "queue name is required"})
				return
			}
			q := reg.CreateQueue(name)
			writeJSON(w, http.StatusCreated, map[string]any{"queue": q})
			return
		}
	}

	qName := parts[0]
	if len(parts) == 1 && r.Method == http.MethodDelete {
		_ = reg.DeleteQueue(qName)
		writeJSON(w, http.StatusOK, map[string]any{"deleted": true})
		return
	}
	if len(parts) == 2 && parts[1] == "messages" && r.Method == http.MethodPost {
		var payload any
		if err := json.NewDecoder(r.Body).Decode(&payload); err != nil {
			writeJSON(w, http.StatusBadRequest, map[string]any{"error": "invalid message JSON"})
			return
		}
		if h.rpc != nil && h.rpc.Configured() {
			if err := h.rpc.QueueSend(r.Context(), qName, payload); err != nil {
				writeJSON(w, http.StatusBadGateway, map[string]any{"error": err.Error()})
				return
			}
		}
		writeJSON(w, http.StatusOK, map[string]any{"ok": true, "queue": qName})
		return
	}
	if len(parts) == 2 && parts[1] == "stats" && r.Method == http.MethodGet {
		if h.rpc != nil && h.rpc.Configured() {
			if st, err := h.rpc.QueueStats(r.Context(), qName); err == nil {
				writeJSON(w, http.StatusOK, st)
				return
			}
		}
		writeJSON(w, http.StatusOK, map[string]any{"queue": qName, "depth": 0, "delivered": 0, "dlq": 0})
		return
	}
	writeJSON(w, http.StatusNotFound, map[string]any{"error": "queue resource route not found"})
}

// --- Analytics Engine ---

func (h *Handler) routeResourceAnalytics(w http.ResponseWriter, r *http.Request, parts []string) {
	reg := h.store.Resources()
	if len(parts) == 0 && r.Method == http.MethodGet {
		writeJSON(w, http.StatusOK, map[string]any{"datasets": reg.ListAnalyticsDatasets()})
		return
	}
	dataset := parts[0]
	if (len(parts) == 1 || (len(parts) == 2 && parts[1] == "query")) && r.Method == http.MethodGet {
		limit, _ := strconv.Atoi(r.URL.Query().Get("limit"))
		if h.rpc != nil && h.rpc.Configured() {
			if res, err := h.rpc.AnalyticsQuery(r.Context(), dataset, limit); err == nil {
				writeJSON(w, http.StatusOK, res)
				return
			}
		}
		writeJSON(w, http.StatusOK, map[string]any{
			"dataset":    dataset,
			"datapoints": reg.LocalAnalyticsQuery(dataset, limit),
		})
		return
	}
	if len(parts) == 2 && parts[1] == "write" && r.Method == http.MethodPost {
		var point map[string]any
		if err := json.NewDecoder(r.Body).Decode(&point); err != nil {
			writeJSON(w, http.StatusBadRequest, map[string]any{"error": "invalid datapoint JSON"})
			return
		}
		if h.rpc != nil && h.rpc.Configured() {
			_ = h.rpc.AnalyticsWrite(r.Context(), dataset, point)
		}
		reg.LocalAnalyticsWrite(dataset, point)
		writeJSON(w, http.StatusOK, map[string]any{"ok": true})
		return
	}
	writeJSON(w, http.StatusNotFound, map[string]any{"error": "analytics resource route not found"})
}

// --- Live Erlang RPC Resource Discovery Mergers ---

func (h *Handler) mergedKVNamespaces(ctx context.Context) []model.KVNamespace {
	reg := h.store.Resources()
	byID := make(map[string]model.KVNamespace)
	for _, ns := range reg.ListKVNamespaces() {
		byID[ns.ID] = ns
	}

	// Merge any kv_namespace bindings declared on deployed workers.
	if workers, err := h.store.ListWorkers(ctx); err == nil {
		for _, wk := range workers {
			for _, b := range wk.Bindings {
				if b.Type == "kv_namespace" && b.NamespaceID != "" {
					if _, ok := byID[b.NamespaceID]; !ok {
						title := b.Name
						if title == "" {
							title = b.NamespaceID
						}
						byID[b.NamespaceID] = model.KVNamespace{
							ID:        b.NamespaceID,
							Title:     title,
							CreatedAt: wk.UpdatedAt,
						}
					}
				}
			}
		}
	}

	// Discover live KV namespaces stored in Erlang RPC via its CRDT digest.
	if h.rpc != nil && h.rpc.Configured() {
		rpcCtx, cancel := context.WithTimeout(ctx, 2*time.Second)
		defer cancel()
		if liveNS, err := h.rpc.KVDiscoverNamespaces(rpcCtx); err == nil {
			now := time.Now().UTC()
			for _, id := range liveNS {
				if id == "" {
					continue
				}
				if _, ok := byID[id]; !ok {
					byID[id] = model.KVNamespace{
						ID:        id,
						Title:     id,
						CreatedAt: now,
					}
				}
			}
		}
	}

	out := make([]model.KVNamespace, 0, len(byID))
	for _, ns := range byID {
		out = append(out, ns)
	}
	sort.Slice(out, func(i, j int) bool { return out[i].Title < out[j].Title })
	return out
}

func (h *Handler) mergedR2Buckets(ctx context.Context) []model.R2Bucket {
	reg := h.store.Resources()
	byName := make(map[string]model.R2Bucket)
	for _, b := range reg.ListR2Buckets() {
		byName[b.Name] = b
	}

	if h.rpc != nil && h.rpc.Configured() {
		rpcCtx, cancel := context.WithTimeout(ctx, 2*time.Second)
		defer cancel()
		if live, err := h.rpc.R2ListBuckets(rpcCtx); err == nil {
			for _, item := range live {
				name := getString(item, "name")
				if name == "" {
					continue
				}
				var backing *model.R2BackingConfig
				if bm, ok := item["backing"].(map[string]any); ok && len(bm) > 0 {
					parsed := r2BackingFromMap(bm)
					backing = &parsed
				}
				if existing, ok := byName[name]; ok {
					if existing.Backing == nil && backing != nil {
						existing.Backing = backing
						byName[name] = existing
					}
					continue
				}
				createdAt := time.Now().UTC()
				if ms, ok := getInt64(item, "created_at_ms"); ok && ms > 0 {
					createdAt = time.UnixMilli(ms).UTC()
				} else if ts := getString(item, "creation_date"); ts != "" {
					if parsed, err := time.Parse(time.RFC3339, ts); err == nil {
						createdAt = parsed
					}
				}
				byName[name] = model.R2Bucket{
					Name:         name,
					CreationDate: createdAt,
					Location:     getString(item, "location"),
					Backing:      backing,
				}
			}
		}
	}

	out := make([]model.R2Bucket, 0, len(byName))
	for _, b := range byName {
		out = append(out, b)
	}
	sort.Slice(out, func(i, j int) bool { return out[i].Name < out[j].Name })
	return out
}

func (h *Handler) mergedD1Databases(ctx context.Context) []model.D1Database {
	reg := h.store.Resources()
	byUUID := make(map[string]model.D1Database)
	for _, db := range reg.ListD1Databases() {
		byUUID[db.UUID] = db
	}

	if h.rpc != nil && h.rpc.Configured() {
		rpcCtx, cancel := context.WithTimeout(ctx, 2*time.Second)
		defer cancel()
		if live, err := h.rpc.D1ListDatabases(rpcCtx); err == nil {
			for _, item := range live {
				uuid := firstNonEmpty(getString(item, "uuid"), getString(item, "name"))
				if uuid == "" {
					continue
				}
				if _, ok := byUUID[uuid]; ok {
					continue
				}
				createdAt := time.Now().UTC()
				if ms, ok := getInt64(item, "created_at_ms"); ok && ms > 0 {
					createdAt = time.UnixMilli(ms).UTC()
				}
				ver := getString(item, "version")
				if ver == "" {
					ver = "production"
				}
				byUUID[uuid] = model.D1Database{
					UUID:      uuid,
					Name:      firstNonEmpty(getString(item, "name"), uuid),
					Version:   ver,
					CreatedAt: createdAt,
				}
			}
		}
	}

	out := make([]model.D1Database, 0, len(byUUID))
	for _, db := range byUUID {
		out = append(out, db)
	}
	sort.Slice(out, func(i, j int) bool { return out[i].Name < out[j].Name })
	return out
}

func r2BackingFromMap(m map[string]any) model.R2BackingConfig {
	cfg := model.R2BackingConfig{
		Provider:      getString(m, "provider"),
		Endpoint:      getString(m, "endpoint"),
		Region:        getString(m, "region"),
		BackingBucket: getString(m, "backing_bucket"),
		Prefix:        getString(m, "prefix"),
		Path:          getString(m, "path"),
		AccessKeyID:   getString(m, "access_key_id"),
	}
	if v, ok := m["has_credentials"].(bool); ok {
		cfg.HasCredentials = v
	}
	return cfg.Sanitized()
}
