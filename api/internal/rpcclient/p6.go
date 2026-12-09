package rpcclient

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"net/http"
	"net/url"

	"github.com/ifharry/workerd-operator/api/internal/model"
)

// --- Phase 6: 26-Binding Native Catalog & Plugin Invocation ---

// BindingCatalog fetches the live 26-binding catalog & enabled status from Erlang RPC.
func (c *Client) BindingCatalog(ctx context.Context) ([]map[string]any, error) {
	if c == nil || !c.Configured() {
		return nil, errors.New("erlang rpc client not configured")
	}
	for _, method := range []string{"binding.catalog", "native_binding.catalog"} {
		if raw, err := c.Call(ctx, method, map[string]any{}); err == nil {
			if list := parseBindingCatalogRaw(raw); len(list) > 0 {
				return list, nil
			}
		}
	}
	if c.httpURL != "" {
		status, _, data, err := c.doHTTP(ctx, http.MethodGet, "/rpc/v1/bindings/catalog", nil, nil)
		if err == nil && status == http.StatusOK {
			if list := parseBindingCatalogRaw(data); len(list) > 0 {
				return list, nil
			}
		}
	}
	return nil, errors.New("binding catalog unavailable")
}

func parseBindingCatalogRaw(raw []byte) []map[string]any {
	var wrap struct {
		Bindings []map[string]any `json:"bindings"`
		Catalog  []map[string]any `json:"catalog"`
	}
	if json.Unmarshal(raw, &wrap) == nil {
		if len(wrap.Bindings) > 0 {
			return wrap.Bindings
		}
		if len(wrap.Catalog) > 0 {
			return wrap.Catalog
		}
	}
	var arr []map[string]any
	if json.Unmarshal(raw, &arr) == nil && len(arr) > 0 {
		return arr
	}
	return nil
}

// NativeBindingInvoke calls a Phase 6 native binding plugin on Erlang RPC
// via HTTP POST /rpc/v1/native/:key/:op or TCP `binding.native_call` / `native_binding.invoke`.
func (c *Client) NativeBindingInvoke(ctx context.Context, bindingKey, op string, payload map[string]any) (map[string]any, int, error) {
	if c == nil || !c.Configured() {
		return nil, http.StatusServiceUnavailable, errors.New("erlang rpc client not configured")
	}
	if payload == nil {
		payload = map[string]any{}
	}
	if c.httpURL != "" {
		body, _ := json.Marshal(payload)
		p := fmt.Sprintf("/rpc/v1/native/%s/%s", url.PathEscape(bindingKey), url.PathEscape(op))
		status, _, data, err := c.doHTTP(ctx, http.MethodPost, p, map[string]string{"Content-Type": "application/json"}, body)
		if err == nil {
			var out map[string]any
			_ = json.Unmarshal(data, &out)
			if status == http.StatusForbidden {
				return out, status, fmt.Errorf("binding %q is disabled", bindingKey)
			}
			if status >= 200 && status < 300 {
				return out, status, nil
			}
			if out != nil {
				return out, status, fmt.Errorf("native binding %s/%s status %d", bindingKey, op, status)
			}
			return nil, status, fmt.Errorf("native binding %s/%s status %d: %s", bindingKey, op, status, string(data))
		}
	}

	reqPayload := map[string]any{
		"key":     bindingKey,
		"op":      op,
		"payload": payload,
		"meta":    map[string]any{},
	}
	raw, err := c.Call(ctx, "binding.native_call", reqPayload)
	if err != nil {
		raw, err = c.Call(ctx, "native_binding.invoke", reqPayload)
		if err != nil {
			return nil, http.StatusBadGateway, err
		}
	}
	var out map[string]any
	if err := json.Unmarshal(raw, &out); err != nil {
		return map[string]any{"result": string(raw)}, http.StatusOK, nil
	}
	return out, http.StatusOK, nil
}

// --- Phase 6: Custom Domains & Custom Routes ---

// DomainUpsert registers or updates a custom domain in Erlang RPC.
func (c *Client) DomainUpsert(ctx context.Context, dom model.CustomDomain, namespace string) error {
	if c == nil || !c.Configured() {
		return nil
	}
	_, err := c.Call(ctx, "domain.upsert", map[string]any{
		"id":                    dom.ID,
		"worker":                dom.WorkerName,
		"namespace":             namespace,
		"hostname":              dom.Hostname,
		"zone_name":             dom.ZoneName,
		"tls_secret":            dom.TLSSecretRef,
		"tls_secret_ref":        dom.TLSSecretRef,
		"override_existing_dns": dom.OverrideExistingDNS,
		"status":                dom.Status,
	})
	return err
}

// DomainDelete removes a custom domain from Erlang RPC.
func (c *Client) DomainDelete(ctx context.Context, worker, hostname string) error {
	if c == nil || !c.Configured() {
		return nil
	}
	_, err := c.Call(ctx, "domain.delete", map[string]any{
		"worker":   worker,
		"hostname": hostname,
	})
	return err
}

// RoutePatternUpsert registers or updates a wildcard custom route pattern in Erlang RPC.
func (c *Client) RoutePatternUpsert(ctx context.Context, rt model.CustomRoute, namespace string) error {
	if c == nil || !c.Configured() {
		return nil
	}
	payload := map[string]any{
		"id":            rt.ID,
		"worker":        rt.WorkerName,
		"namespace":     namespace,
		"pattern":       rt.Pattern,
		"zone_name":     rt.ZoneName,
		"priority":      rt.Priority,
		"custom_domain": rt.CustomDomain,
	}
	if _, err := c.Call(ctx, "route.pattern_upsert", payload); err != nil {
		_, err = c.Call(ctx, "route_pattern.upsert", payload)
		return err
	}
	return nil
}

// RoutePatternDelete removes a wildcard custom route pattern from Erlang RPC.
func (c *Client) RoutePatternDelete(ctx context.Context, worker, id, pattern string) error {
	if c == nil || !c.Configured() {
		return nil
	}
	payload := map[string]any{
		"worker":  worker,
		"id":      id,
		"pattern": pattern,
	}
	if _, err := c.Call(ctx, "route.pattern_delete", payload); err != nil {
		_, err = c.Call(ctx, "route_pattern.delete", payload)
		return err
	}
	return nil
}

// RouteMatch queries Erlang RPC `route.match` for a host+path combination.
func (c *Client) RouteMatch(ctx context.Context, host, reqPath string) (map[string]any, error) {
	if c == nil || !c.Configured() {
		return nil, errors.New("erlang rpc client not configured")
	}
	if raw, err := c.Call(ctx, "route.match", map[string]any{"host": host, "path": reqPath}); err == nil {
		var out map[string]any
		if json.Unmarshal(raw, &out) == nil {
			return out, nil
		}
	}
	if c.httpURL != "" {
		q := url.Values{}
		q.Set("host", host)
		q.Set("path", reqPath)
		status, _, data, err := c.doHTTP(ctx, http.MethodGet, "/rpc/v1/route/match?"+q.Encode(), nil, nil)
		if err == nil && status == http.StatusOK {
			var out map[string]any
			if json.Unmarshal(data, &out) == nil {
				return out, nil
			}
		}
	}
	return nil, errors.New("route match failed")
}

// --- Phase 6: Isolate Concurrency Scaling & Metrics ---

// ScalingSetPolicy pushes a Worker's isolate scaling policy to Erlang RPC.
func (c *Client) ScalingSetPolicy(ctx context.Context, worker string, cfg model.IsolateScalingConfig) error {
	if c == nil || !c.Configured() {
		return nil
	}
	payload := map[string]any{
		"worker":                      worker,
		"min_isolates":                cfg.MinIsolates,
		"max_isolates":                cfg.MaxIsolates,
		"max_requests_per_isolate":    cfg.MaxRequestsPerIsolate,
		"scale_up_threshold_pct":      cfg.ScaleUpThresholdPct,
		"scale_down_cooldown_seconds": cfg.ScaleDownCooldownSeconds,
		"target_concurrency":          cfg.TargetConcurrency,
	}
	_, err := c.Call(ctx, "scaling.set_policy", payload)
	if err != nil && c.httpURL != "" {
		body, _ := json.Marshal(payload)
		p := fmt.Sprintf("/rpc/v1/scaling/%s", url.PathEscape(worker))
		status, _, _, httpErr := c.doHTTP(ctx, http.MethodPut, p, map[string]string{"Content-Type": "application/json"}, body)
		if httpErr == nil && status >= 200 && status < 300 {
			return nil
		}
	}
	return err
}

// ScalingRecordRequest notifies Erlang RPC `scaling.record_request` of live concurrency/request telemetry.
func (c *Client) ScalingRecordRequest(ctx context.Context, worker string, payload map[string]any) (map[string]any, error) {
	if c == nil || !c.Configured() {
		return nil, nil
	}
	if payload == nil {
		payload = map[string]any{}
	}
	payload["worker"] = worker
	raw, err := c.Call(ctx, "scaling.record_request", payload)
	if err != nil {
		return nil, err
	}
	var out map[string]any
	_ = json.Unmarshal(raw, &out)
	return out, nil
}

// ScalingStatus retrieves live isolate scaling status from Erlang RPC.
func (c *Client) ScalingStatus(ctx context.Context, worker string) (map[string]any, error) {
	if c == nil || !c.Configured() {
		return nil, errors.New("erlang rpc client not configured")
	}
	if raw, err := c.Call(ctx, "scaling.status", map[string]any{"worker": worker}); err == nil {
		var out map[string]any
		if json.Unmarshal(raw, &out) == nil {
			return out, nil
		}
	}
	if c.httpURL != "" {
		p := fmt.Sprintf("/rpc/v1/scaling/%s", url.PathEscape(worker))
		status, _, data, err := c.doHTTP(ctx, http.MethodGet, p, nil, nil)
		if err == nil && status == http.StatusOK {
			var out map[string]any
			if json.Unmarshal(data, &out) == nil {
				return out, nil
			}
		}
	}
	return nil, errors.New("scaling status unavailable")
}

// MetricsReport pushes a worker metrics snapshot to Erlang RPC (`metrics.report`).
func (c *Client) MetricsReport(ctx context.Context, worker string, payload map[string]any) error {
	if c == nil || !c.Configured() {
		return nil
	}
	if payload == nil {
		payload = map[string]any{}
	}
	payload["worker"] = worker
	_, err := c.Call(ctx, "metrics.report", payload)
	return err
}

// CronTriggerNow triggers a worker cron job immediately via Erlang RPC (`cron.trigger`).
func (c *Client) CronTriggerNow(ctx context.Context, worker, cron string) (map[string]any, error) {
	if c == nil || !c.Configured() {
		return nil, errors.New("erlang rpc client not configured")
	}
	raw, err := c.Call(ctx, "cron.trigger", map[string]any{
		"worker": worker,
		"cron":   cron,
	})
	if err != nil {
		return nil, err
	}
	var out map[string]any
	_ = json.Unmarshal(raw, &out)
	return out, nil
}
