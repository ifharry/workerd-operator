package rpcclient

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"strconv"

	"github.com/ifharry/workerd-operator/api/internal/model"
)

// HTTPURL returns the configured Erlang RPC HTTP base URL (used for federation proxy).
func (c *Client) HTTPURL() string {
	if c == nil {
		return ""
	}
	return c.httpURL
}

// AuthToken returns the configured RPC auth token.
func (c *Client) AuthToken() string {
	if c == nil {
		return ""
	}
	return c.authToken
}

// --- Phase 4 Multi-POP, Leader Election & Version Replication ---

// POPStatus fetches POP identity, intra-POP & global leader status, peers, KV stats, and version count.
func (c *Client) POPStatus(ctx context.Context) (map[string]any, error) {
	raw, err := c.Call(ctx, "pop.status", map[string]any{})
	if err != nil {
		return nil, err
	}
	var out map[string]any
	if err := json.Unmarshal(raw, &out); err != nil {
		return nil, err
	}
	return out, nil
}

// POPLagMatrix fetches the inter-region latency & replication lag matrix from Erlang RPC
// via TCP JSON-RPC `pop.lag_matrix`, falling back to HTTP `GET /rpc/v1/pop/lag` if needed.
func (c *Client) POPLagMatrix(ctx context.Context) (map[string]any, error) {
	raw, err := c.Call(ctx, "pop.lag_matrix", map[string]any{})
	if err == nil {
		var out map[string]any
		if err := json.Unmarshal(raw, &out); err != nil {
			return nil, err
		}
		return out, nil
	}
	if c != nil && c.httpURL != "" {
		status, _, data, httpErr := c.doHTTP(ctx, http.MethodGet, "/rpc/v1/pop/lag", nil, nil)
		if httpErr == nil && status == http.StatusOK {
			var out map[string]any
			if jsonErr := json.Unmarshal(data, &out); jsonErr == nil {
				return out, nil
			}
		}
	}
	return nil, err
}

// StorageBackends fetches active KV/R2/D1/DO/Queue storage backend details from Erlang RPC.
func (c *Client) StorageBackends(ctx context.Context) (map[string]any, error) {
	if c == nil || !c.Configured() {
		return nil, errors.New("erlang rpc client not configured")
	}
	hasBackendKeys := func(m map[string]any) bool {
		for _, k := range []string{"kv", "r2", "d1", "durable_objects", "queues"} {
			if _, ok := m[k]; ok {
				return true
			}
		}
		return false
	}
	unwrap := func(raw map[string]any) map[string]any {
		if raw == nil {
			return nil
		}
		if b, ok := raw["storage_backends"].(map[string]any); ok && hasBackendKeys(b) {
			return b
		}
		if b, ok := raw["backends"].(map[string]any); ok && hasBackendKeys(b) {
			return b
		}
		if b, ok := raw["storage"].(map[string]any); ok && hasBackendKeys(b) {
			return b
		}
		if hasBackendKeys(raw) {
			return raw
		}
		return nil
	}

	raw, err := c.Call(ctx, "storage.backends", map[string]any{})
	if err == nil {
		var out map[string]any
		if json.Unmarshal(raw, &out) == nil {
			if b := unwrap(out); len(b) > 0 {
				return b, nil
			}
		}
	}
	if c.httpURL != "" {
		if status, _, data, httpErr := c.doHTTP(ctx, http.MethodGet, "/rpc/v1/storage/backends", nil, nil); httpErr == nil && status == http.StatusOK {
			var out map[string]any
			if json.Unmarshal(data, &out) == nil {
				if b := unwrap(out); len(b) > 0 {
					return b, nil
				}
			}
		}
	}
	if st, stErr := c.POPStatus(ctx); stErr == nil && st != nil {
		if b := unwrap(st); len(b) > 0 {
			return b, nil
		}
	}
	return nil, err
}

// R2ListBuckets lists all live R2 buckets (including their backing configs) known to Erlang RPC.
func (c *Client) R2ListBuckets(ctx context.Context) ([]map[string]any, error) {
	status, _, data, err := c.doHTTP(ctx, http.MethodGet, "/rpc/v1/r2/buckets", nil, nil)
	if err != nil {
		return nil, err
	}
	if status != http.StatusOK {
		return nil, fmt.Errorf("r2 list buckets status %d: %s", status, string(data))
	}
	var wrap struct {
		Buckets []map[string]any `json:"buckets"`
	}
	if err := json.Unmarshal(data, &wrap); err != nil {
		return nil, err
	}
	return wrap.Buckets, nil
}

// R2GetBacking fetches the sanitized backing storage configuration for an R2 bucket from Erlang RPC.
func (c *Client) R2GetBacking(ctx context.Context, bucket string) (map[string]any, error) {
	if raw, err := c.Call(ctx, "r2.get_backing", map[string]any{"bucket": bucket}); err == nil {
		var out map[string]any
		if json.Unmarshal(raw, &out) == nil {
			if b, ok := out["backing"].(map[string]any); ok {
				return b, nil
			}
			return out, nil
		}
	}
	p := fmt.Sprintf("/rpc/v1/r2/%s/backing", url.PathEscape(bucket))
	status, _, data, err := c.doHTTP(ctx, http.MethodGet, p, nil, nil)
	if err != nil {
		return nil, err
	}
	if status != http.StatusOK {
		return nil, fmt.Errorf("r2 get backing status %d: %s", status, string(data))
	}
	var wrap struct {
		Backing map[string]any `json:"backing"`
	}
	if err := json.Unmarshal(data, &wrap); err != nil {
		return nil, err
	}
	return wrap.Backing, nil
}

// D1ListDatabases lists all live D1 databases known to Erlang RPC.
func (c *Client) D1ListDatabases(ctx context.Context) ([]map[string]any, error) {
	status, _, data, err := c.doHTTP(ctx, http.MethodGet, "/rpc/v1/d1/databases", nil, nil)
	if err != nil {
		return nil, err
	}
	if status != http.StatusOK {
		return nil, fmt.Errorf("d1 list databases status %d: %s", status, string(data))
	}
	var wrap struct {
		Databases []map[string]any `json:"databases"`
	}
	if err := json.Unmarshal(data, &wrap); err != nil {
		return nil, err
	}
	return wrap.Databases, nil
}

// KVDiscoverNamespaces discovers live KV namespace IDs present in Erlang RPC via its KV CRDT digest.
func (c *Client) KVDiscoverNamespaces(ctx context.Context) ([]string, error) {
	status, _, data, err := c.doHTTP(ctx, http.MethodGet, "/rpc/v1/federation/kv/digest", nil, nil)
	if err != nil {
		return nil, err
	}
	if status != http.StatusOK {
		return nil, fmt.Errorf("kv digest status %d", status)
	}
	var wrap struct {
		Digest map[string]any `json:"digest"`
	}
	if err := json.Unmarshal(data, &wrap); err != nil {
		return nil, err
	}
	seen := make(map[string]struct{})
	for composite := range wrap.Digest {
		if idx := bytes.IndexByte([]byte(composite), 0); idx > 0 {
			seen[composite[:idx]] = struct{}{}
		}
	}
	out := make([]string, 0, len(seen))
	for ns := range seen {
		out = append(out, ns)
	}
	return out, nil
}

// POPConfigure dynamically updates POP & peer federation configuration.
func (c *Client) POPConfigure(ctx context.Context, cfg map[string]any) (map[string]any, error) {
	raw, err := c.Call(ctx, "pop.configure", cfg)
	if err != nil {
		return nil, err
	}
	var out map[string]any
	_ = json.Unmarshal(raw, &out)
	return out, nil
}

// POPSync triggers an immediate on-demand KV + Worker version anti-entropy sync across peers.
func (c *Client) POPSync(ctx context.Context) (map[string]any, error) {
	raw, err := c.Call(ctx, "pop.sync", map[string]any{})
	if err != nil {
		// Graceful fallback if Erlang exposes federation.sync or only pop.status
		raw2, err2 := c.Call(ctx, "federation.sync", map[string]any{})
		if err2 != nil {
			return nil, err
		}
		raw = raw2
	}
	var out map[string]any
	_ = json.Unmarshal(raw, &out)
	return out, nil
}

// LeaderStepDown requests immediate Global Leader step-down / failover re-election.
func (c *Client) LeaderStepDown(ctx context.Context) (map[string]any, error) {
	raw, err := c.Call(ctx, "leader.step_down", map[string]any{})
	if err != nil {
		return nil, err
	}
	var out map[string]any
	_ = json.Unmarshal(raw, &out)
	return out, nil
}

// VersionPublish publishes an immutable WorkerVersion envelope to Erlang RPC for multi-POP replication.
func (c *Client) VersionPublish(ctx context.Context, ver model.ReplicatedVersion) error {
	_, err := c.Call(ctx, "version.publish", ver)
	return err
}

// VersionListReplicated lists replicated Worker versions known to Erlang RPC.
func (c *Client) VersionListReplicated(ctx context.Context) ([]json.RawMessage, error) {
	raw, err := c.Call(ctx, "version.list_replicated", map[string]any{})
	if err != nil {
		raw, err = c.Call(ctx, "version.list", map[string]any{})
		if err != nil {
			return nil, err
		}
	}
	var wrap struct {
		Versions []json.RawMessage `json:"versions"`
	}
	if err := json.Unmarshal(raw, &wrap); err == nil && wrap.Versions != nil {
		return wrap.Versions, nil
	}
	var arr []json.RawMessage
	if err := json.Unmarshal(raw, &arr); err == nil {
		return arr, nil
	}
	return []json.RawMessage{}, nil
}

// CronUpsert registers cron schedules for a Worker with Erlang RPC's leader-only cron scheduler.
func (c *Client) CronUpsert(ctx context.Context, worker, namespace string, crons []string) error {
	_, err := c.Call(ctx, "cron.upsert", map[string]any{
		"worker":    worker,
		"namespace": namespace,
		"crons":     crons,
	})
	return err
}

// --- Phase 4 Native Binding HTTP/RPC Helpers (KV, R2, D1, DO, Queues, Analytics) ---

func (c *Client) doHTTP(ctx context.Context, method, path string, headers map[string]string, body []byte) (int, http.Header, []byte, error) {
	if c == nil || c.httpURL == "" {
		return 0, nil, nil, errors.New("erlang rpc http url not configured")
	}
	var r io.Reader
	if len(body) > 0 {
		r = bytes.NewReader(body)
	}
	req, err := http.NewRequestWithContext(ctx, method, c.httpURL+path, r)
	if err != nil {
		return 0, nil, nil, err
	}
	if c.authToken != "" {
		req.Header.Set("X-Workerd-Operator-Token", c.authToken)
	}
	for k, v := range headers {
		req.Header.Set(k, v)
	}
	resp, err := c.httpClient.Do(req)
	if err != nil {
		return 0, nil, nil, err
	}
	defer resp.Body.Close()
	data, err := io.ReadAll(io.LimitReader(resp.Body, maxFrameSize))
	return resp.StatusCode, resp.Header, data, err
}

// KVList lists keys in a KV namespace via Erlang RPC HTTP bridge.
func (c *Client) KVList(ctx context.Context, ns, prefix, cursor string, limit int) (map[string]any, error) {
	q := url.Values{}
	if prefix != "" {
		q.Set("prefix", prefix)
	}
	if cursor != "" {
		q.Set("cursor", cursor)
	}
	if limit > 0 {
		q.Set("limit", strconv.Itoa(limit))
	}
	p := "/rpc/v1/kv"
	if enc := q.Encode(); enc != "" {
		p += "?" + enc
	}
	status, _, data, err := c.doHTTP(ctx, http.MethodGet, p, map[string]string{"X-KV-Namespace": ns}, nil)
	if err != nil {
		return nil, err
	}
	if status != http.StatusOK {
		return nil, fmt.Errorf("kv list status %d: %s", status, string(data))
	}
	var out map[string]any
	if err := json.Unmarshal(data, &out); err != nil {
		return nil, err
	}
	return out, nil
}

// KVGet fetches raw bytes for a KV key via Erlang RPC HTTP bridge.
func (c *Client) KVGet(ctx context.Context, ns, key string) ([]byte, bool, error) {
	p := "/rpc/v1/kv/" + url.PathEscape(key)
	status, _, data, err := c.doHTTP(ctx, http.MethodGet, p, map[string]string{"X-KV-Namespace": ns}, nil)
	if err != nil {
		return nil, false, err
	}
	if status == http.StatusNotFound {
		return nil, false, nil
	}
	if status != http.StatusOK {
		return nil, false, fmt.Errorf("kv get status %d", status)
	}
	return data, true, nil
}

// KVPut stores a value in a KV namespace via Erlang RPC HTTP bridge.
func (c *Client) KVPut(ctx context.Context, ns, key string, value []byte, ttlSeconds int) error {
	p := "/rpc/v1/kv/" + url.PathEscape(key)
	if ttlSeconds > 0 {
		p += "?expiration_ttl=" + strconv.Itoa(ttlSeconds)
	}
	status, _, data, err := c.doHTTP(ctx, http.MethodPut, p, map[string]string{"X-KV-Namespace": ns}, value)
	if err != nil {
		return err
	}
	if status < 200 || status >= 300 {
		return fmt.Errorf("kv put status %d: %s", status, string(data))
	}
	return nil
}

// KVDelete deletes a key from a KV namespace via Erlang RPC HTTP bridge.
func (c *Client) KVDelete(ctx context.Context, ns, key string) error {
	p := "/rpc/v1/kv/" + url.PathEscape(key)
	status, _, data, err := c.doHTTP(ctx, http.MethodDelete, p, map[string]string{"X-KV-Namespace": ns}, nil)
	if err != nil {
		return err
	}
	if status < 200 || status >= 300 && status != http.StatusNotFound {
		return fmt.Errorf("kv delete status %d: %s", status, string(data))
	}
	return nil
}

// R2ListObjects lists objects in an R2 bucket via Erlang RPC.
func (c *Client) R2ListObjects(ctx context.Context, bucket, prefix, cursor string, limit int) (map[string]any, error) {
	q := url.Values{}
	if prefix != "" {
		q.Set("prefix", prefix)
	}
	if cursor != "" {
		q.Set("cursor", cursor)
	}
	if limit > 0 {
		q.Set("limit", strconv.Itoa(limit))
	}
	p := fmt.Sprintf("/rpc/v1/r2/%s/objects", url.PathEscape(bucket))
	if enc := q.Encode(); enc != "" {
		p += "?" + enc
	}
	status, _, data, err := c.doHTTP(ctx, http.MethodGet, p, nil, nil)
	if err != nil {
		return nil, err
	}
	if status != http.StatusOK {
		return nil, fmt.Errorf("r2 list status %d: %s", status, string(data))
	}
	var out map[string]any
	if err := json.Unmarshal(data, &out); err != nil {
		return nil, err
	}
	return out, nil
}

// R2GetObject downloads an R2 object from Erlang RPC.
func (c *Client) R2GetObject(ctx context.Context, bucket, key string) ([]byte, string, bool, error) {
	p := fmt.Sprintf("/rpc/v1/r2/%s/objects/%s", url.PathEscape(bucket), url.PathEscape(key))
	status, hdrs, data, err := c.doHTTP(ctx, http.MethodGet, p, nil, nil)
	if err != nil {
		return nil, "", false, err
	}
	if status == http.StatusNotFound {
		return nil, "", false, nil
	}
	if status != http.StatusOK {
		return nil, "", false, fmt.Errorf("r2 get status %d", status)
	}
	return data, hdrs.Get("Content-Type"), true, nil
}

// R2PutObject uploads an R2 object to Erlang RPC.
func (c *Client) R2PutObject(ctx context.Context, bucket, key string, data []byte, contentType string) (map[string]any, error) {
	p := fmt.Sprintf("/rpc/v1/r2/%s/objects/%s", url.PathEscape(bucket), url.PathEscape(key))
	hdrs := map[string]string{}
	if contentType != "" {
		hdrs["Content-Type"] = contentType
	}
	status, _, respData, err := c.doHTTP(ctx, http.MethodPut, p, hdrs, data)
	if err != nil {
		return nil, err
	}
	if status < 200 || status >= 300 {
		return nil, fmt.Errorf("r2 put status %d: %s", status, string(respData))
	}
	var out map[string]any
	_ = json.Unmarshal(respData, &out)
	return out, nil
}

// R2DeleteObject removes an R2 object from Erlang RPC.
func (c *Client) R2DeleteObject(ctx context.Context, bucket, key string) error {
	p := fmt.Sprintf("/rpc/v1/r2/%s/objects/%s", url.PathEscape(bucket), url.PathEscape(key))
	status, _, respData, err := c.doHTTP(ctx, http.MethodDelete, p, nil, nil)
	if err != nil {
		return err
	}
	if status < 200 || status >= 300 && status != http.StatusNotFound {
		return fmt.Errorf("r2 delete status %d: %s", status, string(respData))
	}
	return nil
}

// D1Query executes a SQL statement against a D1 database via Erlang RPC.
func (c *Client) D1Query(ctx context.Context, dbID, sql string, params []any) (map[string]any, error) {
	if params == nil {
		params = []any{}
	}
	body, _ := json.Marshal(map[string]any{"sql": sql, "params": params})
	p := fmt.Sprintf("/rpc/v1/d1/%s/query", url.PathEscape(dbID))
	status, _, data, err := c.doHTTP(ctx, http.MethodPost, p, map[string]string{"Content-Type": "application/json"}, body)
	if err != nil {
		// Fallback to TCP RPC d1.query
		raw, tcpErr := c.Call(ctx, "d1.query", map[string]any{"database": dbID, "sql": sql, "params": params})
		if tcpErr != nil {
			return nil, err
		}
		var out map[string]any
		_ = json.Unmarshal(raw, &out)
		return out, nil
	}
	if status < 200 || status >= 300 {
		return nil, fmt.Errorf("d1 query status %d: %s", status, string(data))
	}
	var out map[string]any
	if err := json.Unmarshal(data, &out); err != nil {
		return nil, err
	}
	return out, nil
}

// QueueSend enqueues a message onto an Erlang RPC queue.
func (c *Client) QueueSend(ctx context.Context, queue string, payload any) error {
	body, _ := json.Marshal(payload)
	p := fmt.Sprintf("/rpc/v1/queue/%s/messages", url.PathEscape(queue))
	status, _, data, err := c.doHTTP(ctx, http.MethodPost, p, map[string]string{
		"Content-Type": "application/json",
		"X-Queue-Name": queue,
	}, body)
	if err != nil {
		return err
	}
	if status == http.StatusNotFound {
		// Fallback to /rpc/v1/queue/message
		status, _, data, err = c.doHTTP(ctx, http.MethodPost, "/rpc/v1/queue/message", map[string]string{
			"Content-Type": "application/json",
			"X-Queue-Name": queue,
		}, body)
		if err != nil {
			return err
		}
	}
	if status < 200 || status >= 300 {
		return fmt.Errorf("queue send status %d: %s", status, string(data))
	}
	return nil
}

// QueueStats fetches statistics for an Erlang RPC queue.
func (c *Client) QueueStats(ctx context.Context, queue string) (map[string]any, error) {
	p := fmt.Sprintf("/rpc/v1/queue/%s/stats", url.PathEscape(queue))
	status, _, data, err := c.doHTTP(ctx, http.MethodGet, p, nil, nil)
	if err != nil {
		return nil, err
	}
	if status != http.StatusOK {
		return nil, fmt.Errorf("queue stats status %d", status)
	}
	var out map[string]any
	_ = json.Unmarshal(data, &out)
	return out, nil
}

// AnalyticsWrite records a datapoint into Erlang RPC's Analytics Engine dataset.
func (c *Client) AnalyticsWrite(ctx context.Context, dataset string, point map[string]any) error {
	body, _ := json.Marshal(point)
	p := fmt.Sprintf("/rpc/v1/analytics/%s/write", url.PathEscape(dataset))
	status, _, data, err := c.doHTTP(ctx, http.MethodPost, p, map[string]string{"Content-Type": "application/json"}, body)
	if err != nil {
		return err
	}
	if status < 200 || status >= 300 {
		return fmt.Errorf("analytics write status %d: %s", status, string(data))
	}
	return nil
}

// R2ConfigureBucket attaches an S3/MinIO/filesystem/memory backing bucket to an R2 bucket in Erlang RPC.
func (c *Client) R2ConfigureBucket(ctx context.Context, bucket string, backing model.R2BackingConfig) (map[string]any, error) {
	payload := map[string]any{
		"bucket":            bucket,
		"provider":          backing.Provider,
		"endpoint":          backing.Endpoint,
		"region":            backing.Region,
		"backing_bucket":    backing.BackingBucket,
		"prefix":            backing.Prefix,
		"path":              backing.Path,
		"access_key_id":     backing.AccessKeyID,
		"secret_access_key": backing.SecretAccessKey,
	}
	raw, err := c.Call(ctx, "r2.configure_bucket", payload)
	if err == nil {
		var out map[string]any
		_ = json.Unmarshal(raw, &out)
		return out, nil
	}
	// Fallback to HTTP POST /rpc/v1/r2/:bucket/backing
	body, _ := json.Marshal(payload)
	p := fmt.Sprintf("/rpc/v1/r2/%s/backing", url.PathEscape(bucket))
	status, _, respData, httpErr := c.doHTTP(ctx, http.MethodPost, p, map[string]string{"Content-Type": "application/json"}, body)
	if httpErr != nil {
		return nil, err
	}
	if status < 200 || status >= 300 {
		return nil, fmt.Errorf("r2 configure backing status %d: %s", status, string(respData))
	}
	var out map[string]any
	_ = json.Unmarshal(respData, &out)
	return out, nil
}

// AnalyticsQuery fetches recent datapoints from Erlang RPC's Analytics Engine dataset.
func (c *Client) AnalyticsQuery(ctx context.Context, dataset string, limit int) (map[string]any, error) {
	if limit <= 0 {
		limit = 50
	}
	p := fmt.Sprintf("/rpc/v1/analytics/%s/query?limit=%d", url.PathEscape(dataset), limit)
	status, _, data, err := c.doHTTP(ctx, http.MethodGet, p, nil, nil)
	if err != nil {
		return nil, err
	}
	if status != http.StatusOK {
		return nil, fmt.Errorf("analytics query status %d", status)
	}
	var out map[string]any
	_ = json.Unmarshal(data, &out)
	return out, nil
}
