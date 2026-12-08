package wrangler

import (
	"encoding/base64"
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

// --- KV Namespaces & Values (/accounts/:a/storage/kv/namespaces...) ---

func (h *Handler) routeKV(w http.ResponseWriter, r *http.Request, rest []string) {
	reg := h.store.Resources()

	if len(rest) == 0 {
		switch r.Method {
		case http.MethodGet:
			list := reg.ListKVNamespaces()
			writeJSON(w, http.StatusOK, list, &ResultInfo{Page: 1, PerPage: 100, Count: len(list), TotalCount: len(list)})
			return
		case http.MethodPost:
			var body struct {
				Title string `json:"title"`
			}
			_ = json.NewDecoder(r.Body).Decode(&body)
			ns := reg.CreateKVNamespace(body.Title)
			writeJSON(w, http.StatusOK, ns, nil)
			return
		}
	}

	nsID := rest[0]
	if len(rest) == 1 && r.Method == http.MethodDelete {
		if err := reg.DeleteKVNamespace(nsID); err != nil && !errors.Is(err, store.ErrNotFound) {
			writeError(w, http.StatusInternalServerError, ErrCodeUnauthorized, err.Error())
			return
		}
		writeJSON(w, http.StatusOK, nil, nil)
		return
	}

	if len(rest) == 2 {
		switch rest[1] {
		case "keys":
			if r.Method == http.MethodGet {
				prefix := r.URL.Query().Get("prefix")
				cursor := r.URL.Query().Get("cursor")
				limit, _ := strconv.Atoi(r.URL.Query().Get("limit"))
				if h.rpc != nil && h.rpc.Configured() {
					if res, err := h.rpc.KVList(r.Context(), nsID, prefix, cursor, limit); err == nil {
						keys, _ := res["keys"]
						if keys == nil {
							keys = []any{}
						}
						writeJSON(w, http.StatusOK, keys, nil)
						return
					}
				}
				writeJSON(w, http.StatusOK, reg.LocalKVList(nsID, prefix), nil)
				return
			}
		case "bulk":
			if r.Method == http.MethodPut {
				var items []struct {
					Key           string `json:"key"`
					Value         string `json:"value"`
					Base64        bool   `json:"base64"`
					ExpirationTTL int    `json:"expiration_ttl"`
				}
				if err := json.NewDecoder(r.Body).Decode(&items); err != nil {
					writeError(w, http.StatusBadRequest, ErrCodeScriptValidation, "invalid bulk KV payload")
					return
				}
				for _, item := range items {
					raw := []byte(item.Value)
					if item.Base64 {
						if dec, err := base64.StdEncoding.DecodeString(item.Value); err == nil {
							raw = dec
						}
					}
					if h.rpc != nil && h.rpc.Configured() {
						_ = h.rpc.KVPut(r.Context(), nsID, item.Key, raw, item.ExpirationTTL)
					}
					reg.LocalKVPut(nsID, item.Key, raw)
				}
				writeJSON(w, http.StatusOK, map[string]any{"successful_key_count": len(items)}, nil)
				return
			}
		}
	}

	if len(rest) == 3 && rest[1] == "bulk" && rest[2] == "delete" && r.Method == http.MethodPost {
		var keys []string
		if err := json.NewDecoder(r.Body).Decode(&keys); err != nil {
			writeError(w, http.StatusBadRequest, ErrCodeScriptValidation, "invalid bulk delete payload")
			return
		}
		for _, k := range keys {
			if h.rpc != nil && h.rpc.Configured() {
				_ = h.rpc.KVDelete(r.Context(), nsID, k)
			}
			reg.LocalKVDelete(nsID, k)
		}
		writeJSON(w, http.StatusOK, map[string]any{"successful_key_count": len(keys)}, nil)
		return
	}

	if len(rest) >= 3 && rest[1] == "values" {
		rawKey := strings.Join(rest[2:], "/")
		key, err := url.PathUnescape(rawKey)
		if err != nil {
			key = rawKey
		}
		switch r.Method {
		case http.MethodGet:
			if h.rpc != nil && h.rpc.Configured() {
				if val, found, err := h.rpc.KVGet(r.Context(), nsID, key); err == nil {
					if !found {
						writeError(w, http.StatusNotFound, ErrCodeWorkerNotFound, "key not found")
						return
					}
					w.Header().Set("Content-Type", "application/octet-stream")
					w.WriteHeader(http.StatusOK)
					_, _ = w.Write(val)
					return
				}
			}
			val, found := reg.LocalKVGet(nsID, key)
			if !found {
				writeError(w, http.StatusNotFound, ErrCodeWorkerNotFound, "key not found")
				return
			}
			w.Header().Set("Content-Type", "application/octet-stream")
			w.WriteHeader(http.StatusOK)
			_, _ = w.Write(val)
			return

		case http.MethodPut:
			val, err := io.ReadAll(io.LimitReader(r.Body, 25*1024*1024))
			if err != nil {
				writeError(w, http.StatusBadRequest, ErrCodeScriptValidation, err.Error())
				return
			}
			ttl, _ := strconv.Atoi(r.URL.Query().Get("expiration_ttl"))
			if h.rpc != nil && h.rpc.Configured() {
				_ = h.rpc.KVPut(r.Context(), nsID, key, val, ttl)
			}
			reg.LocalKVPut(nsID, key, val)
			writeJSON(w, http.StatusOK, map[string]any{}, nil)
			return

		case http.MethodDelete:
			if h.rpc != nil && h.rpc.Configured() {
				_ = h.rpc.KVDelete(r.Context(), nsID, key)
			}
			reg.LocalKVDelete(nsID, key)
			writeJSON(w, http.StatusOK, map[string]any{}, nil)
			return
		}
	}

	writeError(w, http.StatusNotFound, ErrCodeUnauthorized, "unhandled KV route")
}

// --- R2 Buckets (/accounts/:a/r2/buckets...) ---

func (h *Handler) routeR2(w http.ResponseWriter, r *http.Request, rest []string) {
	reg := h.store.Resources()
	if len(rest) == 0 {
		switch r.Method {
		case http.MethodGet:
			buckets := reg.ListR2Buckets()
			writeJSON(w, http.StatusOK, map[string]any{"buckets": buckets}, nil)
			return
		case http.MethodPost:
			var body struct {
				Name         string `json:"name"`
				LocationHint string `json:"locationHint"`
			}
			if err := json.NewDecoder(r.Body).Decode(&body); err != nil || strings.TrimSpace(body.Name) == "" {
				writeError(w, http.StatusBadRequest, ErrCodeScriptValidation, "bucket name required")
				return
			}
			b := reg.CreateR2Bucket(strings.TrimSpace(body.Name), body.LocationHint)
			writeJSON(w, http.StatusOK, b, nil)
			return
		}
	}

	bucketName := rest[0]
	if len(rest) == 1 {
		switch r.Method {
		case http.MethodGet:
			if b, ok := reg.GetR2Bucket(bucketName); ok {
				writeJSON(w, http.StatusOK, b, nil)
				return
			}
			// Return synthetic bucket metadata so Wrangler provisionBindings passes during deploy.
			writeJSON(w, http.StatusOK, map[string]any{
				"name":          bucketName,
				"creation_date": time.Now().UTC().Format(time.RFC3339),
			}, nil)
			return
		case http.MethodPut:
			b := reg.CreateR2Bucket(bucketName, "")
			writeJSON(w, http.StatusOK, b, nil)
			return
		case http.MethodDelete:
			_ = reg.DeleteR2Bucket(bucketName)
			writeJSON(w, http.StatusOK, map[string]any{}, nil)
			return
		}
	}

	writeError(w, http.StatusNotFound, ErrCodeR2BucketNotFound, "unhandled R2 route")
}

// --- D1 Databases & SQL Query (/accounts/:a/d1/database...) ---

func (h *Handler) routeD1(w http.ResponseWriter, r *http.Request, rest []string) {
	reg := h.store.Resources()
	if len(rest) == 0 {
		switch r.Method {
		case http.MethodGet:
			dbs := reg.ListD1Databases()
			writeJSON(w, http.StatusOK, dbs, &ResultInfo{Page: 1, PerPage: 100, Count: len(dbs), TotalCount: len(dbs)})
			return
		case http.MethodPost:
			var body struct {
				Name string `json:"name"`
			}
			if err := json.NewDecoder(r.Body).Decode(&body); err != nil || strings.TrimSpace(body.Name) == "" {
				writeError(w, http.StatusBadRequest, ErrCodeScriptValidation, "database name required")
				return
			}
			db := reg.CreateD1Database(body.Name)
			writeJSON(w, http.StatusOK, db, nil)
			return
		}
	}

	dbID := rest[0]
	if len(rest) == 1 {
		switch r.Method {
		case http.MethodGet:
			if db, ok := reg.GetD1Database(dbID); ok {
				writeJSON(w, http.StatusOK, db, nil)
				return
			}
			writeJSON(w, http.StatusOK, model.D1Database{
				UUID:      dbID,
				Name:      dbID,
				Version:   "production",
				CreatedAt: time.Now().UTC(),
			}, nil)
			return
		case http.MethodDelete:
			_ = reg.DeleteD1Database(dbID)
			writeJSON(w, http.StatusOK, map[string]any{}, nil)
			return
		}
	}

	if len(rest) == 2 && rest[1] == "query" && r.Method == http.MethodPost {
		var body struct {
			SQL    string `json:"sql"`
			Params []any  `json:"params"`
		}
		if err := json.NewDecoder(r.Body).Decode(&body); err != nil || strings.TrimSpace(body.SQL) == "" {
			writeError(w, http.StatusBadRequest, ErrCodeScriptValidation, "sql is required")
			return
		}
		if h.rpc != nil && h.rpc.Configured() {
			res, err := h.rpc.D1Query(r.Context(), dbID, body.SQL, body.Params)
			if err != nil {
				writeError(w, http.StatusBadRequest, ErrCodeScriptValidation, err.Error())
				return
			}
			writeJSON(w, http.StatusOK, []any{res}, nil)
			return
		}
		writeJSON(w, http.StatusOK, []map[string]any{{
			"results": []any{},
			"success": true,
			"meta":    map[string]any{"changes": 0, "duration": 0},
		}}, nil)
		return
	}

	writeError(w, http.StatusNotFound, ErrCodeUnauthorized, "unhandled D1 route")
}

// --- Durable Objects (/accounts/:a/workers/durable_objects/namespaces...) ---

func (h *Handler) routeDurableObjects(w http.ResponseWriter, r *http.Request, rest []string) {
	if len(rest) == 0 && r.Method == http.MethodGet {
		workers, _ := h.store.ListWorkers(r.Context())
		ns := store.DiscoverDONamespaces(workers)
		writeJSON(w, http.StatusOK, ns, &ResultInfo{Page: 1, PerPage: 1000, Count: len(ns), TotalCount: len(ns)})
		return
	}
	if len(rest) == 2 && rest[1] == "objects" && r.Method == http.MethodGet {
		nsID := rest[0]
		if h.rpc != nil && h.rpc.Configured() {
			if raw, err := h.rpc.Call(r.Context(), "do.list", map[string]any{"namespace": nsID}); err == nil {
				var out any
				if json.Unmarshal(raw, &out) == nil {
					writeJSON(w, http.StatusOK, out, nil)
					return
				}
			}
		}
		writeJSON(w, http.StatusOK, []any{}, nil)
		return
	}
	writeError(w, http.StatusNotFound, ErrCodeUnauthorized, "unhandled Durable Objects route")
}

// --- Queues (/accounts/:a/queues...) ---

func (h *Handler) routeQueues(w http.ResponseWriter, r *http.Request, rest []string) {
	reg := h.store.Resources()
	if len(rest) == 0 {
		switch r.Method {
		case http.MethodGet:
			qs := reg.ListQueues()
			writeJSON(w, http.StatusOK, qs, &ResultInfo{Page: 1, PerPage: 100, Count: len(qs), TotalCount: len(qs)})
			return
		case http.MethodPost:
			var body struct {
				QueueName string `json:"queue_name"`
			}
			if err := json.NewDecoder(r.Body).Decode(&body); err != nil || strings.TrimSpace(body.QueueName) == "" {
				writeError(w, http.StatusBadRequest, ErrCodeScriptValidation, "queue_name is required")
				return
			}
			q := reg.CreateQueue(strings.TrimSpace(body.QueueName))
			writeJSON(w, http.StatusOK, q, nil)
			return
		}
	}

	qID := rest[0]
	if len(rest) == 1 {
		switch r.Method {
		case http.MethodGet:
			if q, ok := reg.GetQueue(qID); ok {
				writeJSON(w, http.StatusOK, q, nil)
				return
			}
			writeError(w, http.StatusNotFound, ErrCodeWorkerNotFound, "queue not found")
			return
		case http.MethodDelete:
			_ = reg.DeleteQueue(qID)
			writeJSON(w, http.StatusOK, map[string]any{}, nil)
			return
		}
	}

	if len(rest) == 2 && rest[1] == "consumers" && r.Method == http.MethodPost {
		var body struct {
			ScriptName string `json:"script_name"`
			Type       string `json:"type"`
			Settings   struct {
				BatchSize       int `json:"batch_size"`
				MaxRetries      int `json:"max_retries"`
				MaxWaitTimeMs   int `json:"max_wait_time_ms"`
			} `json:"settings"`
			DeadLetterQueue string `json:"dead_letter_queue"`
		}
		if err := json.NewDecoder(r.Body).Decode(&body); err != nil {
			writeError(w, http.StatusBadRequest, ErrCodeScriptValidation, "invalid queue consumer payload")
			return
		}
		c, err := reg.UpsertQueueConsumer(qID, model.QueueConsumer{
			ScriptName:      body.ScriptName,
			Type:            nonEmptyStr(body.Type, "worker"),
			MaxBatchSize:    body.Settings.BatchSize,
			MaxRetries:      body.Settings.MaxRetries,
			MaxBatchTimeout: body.Settings.MaxWaitTimeMs / 1000,
			DeadLetterQueue: body.DeadLetterQueue,
		})
		if err != nil {
			writeError(w, http.StatusNotFound, ErrCodeWorkerNotFound, err.Error())
			return
		}
		writeJSON(w, http.StatusOK, c, nil)
		return
	}

	if len(rest) == 3 && rest[1] == "consumers" && r.Method == http.MethodDelete {
		_ = reg.DeleteQueueConsumer(qID, rest[2])
		writeJSON(w, http.StatusOK, map[string]any{}, nil)
		return
	}

	writeError(w, http.StatusNotFound, ErrCodeUnauthorized, "unhandled Queues route")
}

// --- Static Assets Upload Session & Upload ---

func (h *Handler) handleAssetsUploadSession(w http.ResponseWriter, r *http.Request, scriptName string) {
	var body struct {
		Manifest map[string]struct {
			Hash string `json:"hash"`
			Size int    `json:"size"`
		} `json:"manifest"`
	}
	_ = json.NewDecoder(r.Body).Decode(&body)
	hashes := make([]string, 0, len(body.Manifest))
	for _, entry := range body.Manifest {
		if entry.Hash != "" {
			hashes = append(hashes, entry.Hash)
		}
	}
	buckets := [][]string{}
	if len(hashes) > 0 {
		buckets = append(buckets, hashes)
	}
	writeJSON(w, http.StatusOK, map[string]any{
		"jwt":     "wkd-assets-" + scriptName + "-" + store.NewUUID(),
		"buckets": buckets,
	}, nil)
}

func (h *Handler) handleAssetsUpload(w http.ResponseWriter, r *http.Request) {
	if err := r.ParseMultipartForm(32 << 20); err == nil && r.MultipartForm != nil {
		for k, vals := range r.MultipartForm.Value {
			if len(vals) > 0 {
				decoded, decErr := base64.StdEncoding.DecodeString(vals[0])
				if decErr != nil {
					decoded = []byte(vals[0])
				}
				h.store.Resources().StoreAsset("_assets", k, decoded)
			}
		}
		for k, files := range r.MultipartForm.File {
			if len(files) > 0 {
				if f, err := files[0].Open(); err == nil {
					data, _ := io.ReadAll(io.LimitReader(f, 16<<20))
					_ = f.Close()
					h.store.Resources().StoreAsset("_assets", k, data)
				}
			}
		}
	}
	writeJSON(w, http.StatusOK, map[string]any{
		"jwt": "wkd-assets-complete-" + store.NewUUID(),
	}, nil)
}
