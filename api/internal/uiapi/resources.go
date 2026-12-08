package uiapi

import (
	"context"
	"encoding/json"
	"errors"
	"io"
	"net/http"
	"net/url"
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

	rpcConnected := false
	if h.rpc != nil && h.rpc.Configured() {
		ctx, cancel := context.WithTimeout(r.Context(), 2*time.Second)
		defer cancel()
		if st, err := h.rpc.POPStatus(ctx); err == nil && st != nil {
			rpcConnected = true
			if storage, ok := st["storage"].(map[string]any); ok {
				for k, v := range storage {
					defaults[k] = v
				}
			}
		} else if raw, err := h.rpc.Call(ctx, "system.status", map[string]any{}); err == nil {
			rpcConnected = true
			var m map[string]any
			if json.Unmarshal(raw, &m) == nil {
				if storage, ok := m["storage"].(map[string]any); ok {
					for k, v := range storage {
						defaults[k] = v
					}
				}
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
			writeJSON(w, http.StatusOK, map[string]any{"namespaces": reg.ListKVNamespaces()})
			return
		case http.MethodPost:
			var body struct {
				Title string `json:"title"`
			}
			_ = json.NewDecoder(r.Body).Decode(&body)
			ns := reg.CreateKVNamespace(body.Title)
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
			writeJSON(w, http.StatusOK, map[string]any{"buckets": reg.ListR2Buckets()})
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
			writeJSON(w, http.StatusOK, map[string]any{
				"bucket":  bucket,
				"backing": reg.GetR2BucketBacking(bucket),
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
			writeJSON(w, http.StatusOK, map[string]any{"databases": reg.ListD1Databases()})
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
