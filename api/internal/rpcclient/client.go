package rpcclient

import (
	"bufio"
	"bytes"
	"context"
	"encoding/binary"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/url"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"github.com/ifharry/workerd-operator/api/internal/model"
)

const (
	maxFrameSize   = 16 * 1024 * 1024 // 16 MiB per docs/PROTOCOL.md
	defaultTimeout = 5 * time.Second
)

// RPCError represents an error returned by the Erlang RPC layer.
type RPCError struct {
	Code    string `json:"code"`
	Message string `json:"message"`
}

func (e *RPCError) Error() string {
	return fmt.Sprintf("rpc error (%s): %s", e.Code, e.Message)
}

type rpcRequest struct {
	ID        string `json:"id"`
	Method    string `json:"method"`
	AuthToken string `json:"auth_token,omitempty"`
	Params    any    `json:"params"`
}

type rpcResponse struct {
	ID     string          `json:"id"`
	OK     bool            `json:"ok"`
	Result json.RawMessage `json:"result,omitempty"`
	Error  *RPCError       `json:"error,omitempty"`
}

// PingResult matches system.ping result.
type PingResult struct {
	Pong       bool   `json:"pong"`
	Node       string `json:"node"`
	OTPRelease string `json:"otp_release"`
	UptimeMs   int64  `json:"uptime_ms"`
}

// SystemStatus matches system.status result.
type SystemStatus struct {
	Node               string `json:"node"`
	OTPRelease         string `json:"otp_release"`
	UptimeMs           int64  `json:"uptime_ms"`
	Processes          int    `json:"processes"`
	RegisteredBindings int    `json:"registered_bindings"`
	ActiveRoutes       int    `json:"active_routes"`
	TailSubscribers    int    `json:"tail_subscribers"`
}

// RPCBinding matches an entry returned by binding.list.
type RPCBinding struct {
	BindingType  string   `json:"binding_type"`
	Namespace    string   `json:"namespace"`
	ProviderKind string   `json:"provider_kind"`
	Endpoint     string   `json:"endpoint"`
	Methods      []string `json:"methods"`
	Description  string   `json:"description"`
	Builtin      bool     `json:"builtin"`
}

// BindingInvokeRequest matches binding.invoke params.
type BindingInvokeRequest struct {
	Worker      string         `json:"worker"`
	Namespace   string         `json:"namespace"`
	BindingType string         `json:"binding_type"`
	BindingName string         `json:"binding_name"`
	Config      map[string]any `json:"config"`
	Method      string         `json:"method"`
	Args        []any          `json:"args"`
}

// Client communicates with Erlang/OTP workerd_rpc over TCP :9090 ({packet, 4})
// and HTTP/1.1 :8081 (SSE tail streams & HTTP fallback).
type Client struct {
	tcpAddr    string
	httpURL    string
	authToken  string
	httpClient *http.Client
	sseClient  *http.Client

	mu    sync.Mutex
	conn  net.Conn
	reqID atomic.Uint64
}

// New creates a new Erlang RPC client. Either tcpAddr or httpURL (or both) may be empty
// when running in standalone mode without an Erlang RPC hub.
func New(tcpAddr, httpURL, authToken string) *Client {
	return &Client{
		tcpAddr:   strings.TrimSpace(tcpAddr),
		httpURL:   strings.TrimRight(strings.TrimSpace(httpURL), "/"),
		authToken: authToken,
		httpClient: &http.Client{
			Timeout: 10 * time.Second,
		},
		sseClient: &http.Client{
			// No overall timeout for long-lived SSE streams; governed by ctx.
		},
	}
}

// Configured reports whether at least one RPC transport address is configured.
func (c *Client) Configured() bool {
	return c != nil && (c.tcpAddr != "" || c.httpURL != "")
}

// Close closes the persistent TCP connection if open.
func (c *Client) Close() error {
	if c == nil {
		return nil
	}
	c.mu.Lock()
	defer c.mu.Unlock()
	if c.conn != nil {
		err := c.conn.Close()
		c.conn = nil
		return err
	}
	return nil
}

// Call executes an RPC method over TCP :9090 (falling back to HTTP POST /rpc/v1/call if only httpURL is configured).
func (c *Client) Call(ctx context.Context, method string, params any) (json.RawMessage, error) {
	if c == nil || !c.Configured() {
		return nil, errors.New("erlang rpc client not configured")
	}
	if params == nil {
		params = map[string]any{}
	}
	if c.tcpAddr != "" {
		res, err := c.callTCP(ctx, method, params)
		if err == nil || c.httpURL == "" {
			return res, err
		}
		// If TCP failed with transport error and HTTP URL is configured, fallback once.
		var rpcErr *RPCError
		if errors.As(err, &rpcErr) {
			return nil, err
		}
		return c.callHTTP(ctx, method, params)
	}
	return c.callHTTP(ctx, method, params)
}

func (c *Client) callTCP(ctx context.Context, method string, params any) (json.RawMessage, error) {
	c.mu.Lock()
	defer c.mu.Unlock()

	id := fmt.Sprintf("api-%d", c.reqID.Add(1))
	req := rpcRequest{
		ID:        id,
		Method:    method,
		AuthToken: c.authToken,
		Params:    params,
	}
	payload, err := json.Marshal(req)
	if err != nil {
		return nil, fmt.Errorf("marshal rpc request: %w", err)
	}
	if len(payload) > maxFrameSize {
		return nil, fmt.Errorf("rpc request exceeds max frame size (%d)", maxFrameSize)
	}

	// Try up to 2 times in case a pooled persistent TCP connection was closed by the peer.
	var lastErr error
	for attempt := 0; attempt < 2; attempt++ {
		if err := c.ensureConnLocked(ctx); err != nil {
			return nil, err
		}

		deadline, ok := ctx.Deadline()
		if !ok {
			deadline = time.Now().Add(defaultTimeout)
		}
		_ = c.conn.SetDeadline(deadline)

		if err := writePacket4(c.conn, payload); err != nil {
			lastErr = err
			c.resetConnLocked()
			continue
		}

		respBytes, err := readPacket4(c.conn)
		if err != nil {
			lastErr = err
			c.resetConnLocked()
			continue
		}

		var resp rpcResponse
		if err := json.Unmarshal(respBytes, &resp); err != nil {
			return nil, fmt.Errorf("decode rpc response: %w", err)
		}
		if !resp.OK {
			if resp.Error != nil {
				return nil, resp.Error
			}
			return nil, &RPCError{Code: "unknown", Message: "rpc call failed"}
		}
		return resp.Result, nil
	}
	return nil, fmt.Errorf("rpc tcp call %s failed: %w", method, lastErr)
}

func (c *Client) ensureConnLocked(ctx context.Context) error {
	if c.conn != nil {
		return nil
	}
	dialer := &net.Dialer{Timeout: 3 * time.Second}
	conn, err := dialer.DialContext(ctx, "tcp", c.tcpAddr)
	if err != nil {
		return fmt.Errorf("dial erlang rpc tcp %s: %w", c.tcpAddr, err)
	}
	c.conn = conn
	return nil
}

func (c *Client) resetConnLocked() {
	if c.conn != nil {
		_ = c.conn.Close()
		c.conn = nil
	}
}

func writePacket4(w io.Writer, payload []byte) error {
	var hdr [4]byte
	binary.BigEndian.PutUint32(hdr[:], uint32(len(payload)))
	if _, err := w.Write(hdr[:]); err != nil {
		return err
	}
	_, err := w.Write(payload)
	return err
}

func readPacket4(r io.Reader) ([]byte, error) {
	var hdr [4]byte
	if _, err := io.ReadFull(r, hdr[:]); err != nil {
		return nil, err
	}
	n := binary.BigEndian.Uint32(hdr[:])
	if n > maxFrameSize {
		return nil, fmt.Errorf("frame size %d exceeds limit %d", n, maxFrameSize)
	}
	buf := make([]byte, n)
	if _, err := io.ReadFull(r, buf); err != nil {
		return nil, err
	}
	return buf, nil
}

func (c *Client) callHTTP(ctx context.Context, method string, params any) (json.RawMessage, error) {
	id := fmt.Sprintf("api-http-%d", c.reqID.Add(1))
	bodyBytes, err := json.Marshal(rpcRequest{
		ID:        id,
		Method:    method,
		AuthToken: c.authToken,
		Params:    params,
	})
	if err != nil {
		return nil, err
	}

	req, err := http.NewRequestWithContext(ctx, http.MethodPost, c.httpURL+"/rpc/v1/call", bytes.NewReader(bodyBytes))
	if err != nil {
		return nil, err
	}
	req.Header.Set("Content-Type", "application/json")
	if c.authToken != "" {
		req.Header.Set("X-Workerd-Operator-Token", c.authToken)
	}

	resp, err := c.httpClient.Do(req)
	if err != nil {
		return nil, err
	}
	defer resp.Body.Close()

	respBytes, err := io.ReadAll(io.LimitReader(resp.Body, maxFrameSize))
	if err != nil {
		return nil, err
	}
	var rpcResp rpcResponse
	if err := json.Unmarshal(respBytes, &rpcResp); err != nil {
		return nil, fmt.Errorf("decode rpc http response (status %d): %w", resp.StatusCode, err)
	}
	if !rpcResp.OK {
		if rpcResp.Error != nil {
			return nil, rpcResp.Error
		}
		return nil, &RPCError{Code: "http_error", Message: fmt.Sprintf("status %d", resp.StatusCode)}
	}
	return rpcResp.Result, nil
}

// Ping executes system.ping.
func (c *Client) Ping(ctx context.Context) (*PingResult, error) {
	raw, err := c.Call(ctx, "system.ping", map[string]any{})
	if err != nil {
		return nil, err
	}
	var out PingResult
	if err := json.Unmarshal(raw, &out); err != nil {
		return nil, err
	}
	return &out, nil
}

// Status executes system.status.
func (c *Client) Status(ctx context.Context) (*SystemStatus, error) {
	raw, err := c.Call(ctx, "system.status", map[string]any{})
	if err != nil {
		return nil, err
	}
	var out SystemStatus
	if err := json.Unmarshal(raw, &out); err != nil {
		return nil, err
	}
	return &out, nil
}

// BindingRegister registers a custom binding provider in Erlang RPC.
func (c *Client) BindingRegister(ctx context.Context, cb model.CustomBinding) error {
	timeoutMs := cb.TimeoutMs
	if timeoutMs <= 0 {
		timeoutMs = 5000
	}
	headers := cb.Headers
	if headers == nil {
		headers = map[string]string{}
	}
	defaultCfg := cb.DefaultConfig
	if defaultCfg == nil {
		defaultCfg = map[string]any{}
	}
	methods := cb.Methods
	if methods == nil {
		methods = []string{}
	}
	params := map[string]any{
		"binding_type": cb.BindingType,
		"namespace":    cb.Namespace,
		"provider": map[string]any{
			"kind":           cb.ProviderKind,
			"endpoint":       cb.Endpoint,
			"headers":        headers,
			"secret":         "",
			"timeout_ms":     timeoutMs,
			"default_config": defaultCfg,
		},
		"methods":     methods,
		"description": cb.Description,
	}
	_, err := c.Call(ctx, "binding.register", params)
	return err
}

// BindingUnregister removes a custom binding from Erlang RPC.
func (c *Client) BindingUnregister(ctx context.Context, bindingType, namespace string) error {
	_, err := c.Call(ctx, "binding.unregister", map[string]any{
		"binding_type": bindingType,
		"namespace":    namespace,
	})
	return err
}

// BindingList lists all bindings registered in Erlang RPC (including built-ins).
func (c *Client) BindingList(ctx context.Context, namespace string) ([]RPCBinding, error) {
	raw, err := c.Call(ctx, "binding.list", map[string]any{"namespace": namespace})
	if err != nil {
		return nil, err
	}
	var wrap struct {
		Bindings []RPCBinding `json:"bindings"`
	}
	if err := json.Unmarshal(raw, &wrap); err != nil {
		return nil, err
	}
	return wrap.Bindings, nil
}

// BindingInvoke invokes a custom binding method via Erlang RPC.
func (c *Client) BindingInvoke(ctx context.Context, req BindingInvokeRequest) (any, error) {
	if req.Config == nil {
		req.Config = map[string]any{}
	}
	if req.Args == nil {
		req.Args = []any{}
	}
	raw, err := c.Call(ctx, "binding.invoke", req)
	if err != nil {
		return nil, err
	}
	var out any
	if err := json.Unmarshal(raw, &out); err != nil {
		return string(raw), nil
	}
	return out, nil
}

// RouteUpsert upserts a worker route in Erlang RPC.
func (c *Client) RouteUpsert(ctx context.Context, route model.Route) error {
	_, err := c.Call(ctx, "route.upsert", route)
	return err
}

// RouteDelete deletes a worker route in Erlang RPC.
func (c *Client) RouteDelete(ctx context.Context, worker, namespace string) error {
	_, err := c.Call(ctx, "route.delete", map[string]any{
		"worker":    worker,
		"namespace": namespace,
	})
	return err
}

// RouteResolve resolves a worker route from Erlang RPC.
func (c *Client) RouteResolve(ctx context.Context, worker string) (*model.Route, bool, error) {
	raw, err := c.Call(ctx, "route.resolve", map[string]any{"worker": worker})
	if err != nil {
		return nil, false, err
	}
	var resp struct {
		Found bool         `json:"found"`
		Route *model.Route `json:"route"`
	}
	if err := json.Unmarshal(raw, &resp); err != nil {
		return nil, false, err
	}
	return resp.Route, resp.Found, nil
}

// RouteList returns all active routes registered in Erlang RPC.
func (c *Client) RouteList(ctx context.Context) ([]model.Route, error) {
	raw, err := c.Call(ctx, "route.list", map[string]any{})
	if err != nil {
		return nil, err
	}
	var resp struct {
		Routes []model.Route `json:"routes"`
	}
	if err := json.Unmarshal(raw, &resp); err != nil {
		return nil, err
	}
	return resp.Routes, nil
}

// TailHistory returns recent tail events for a worker from Erlang RPC.
func (c *Client) TailHistory(ctx context.Context, worker string, limit int) ([]json.RawMessage, error) {
	if limit <= 0 {
		limit = 50
	}
	raw, err := c.Call(ctx, "tail.history", map[string]any{
		"worker": worker,
		"limit":  limit,
	})
	if err != nil {
		if c.httpURL != "" {
			return c.tailHistoryHTTP(ctx, worker, limit)
		}
		return nil, err
	}
	var resp struct {
		Events []json.RawMessage `json:"events"`
	}
	if err := json.Unmarshal(raw, &resp); err != nil {
		return nil, err
	}
	return resp.Events, nil
}

func (c *Client) tailHistoryHTTP(ctx context.Context, worker string, limit int) ([]json.RawMessage, error) {
	endpoint := fmt.Sprintf("%s/rpc/v1/tail/history/%s?limit=%d", c.httpURL, url.PathEscape(worker), limit)
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, endpoint, nil)
	if err != nil {
		return nil, err
	}
	if c.authToken != "" {
		req.Header.Set("X-Workerd-Operator-Token", c.authToken)
	}
	resp, err := c.httpClient.Do(req)
	if err != nil {
		return nil, err
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		return nil, fmt.Errorf("tail history status %d", resp.StatusCode)
	}
	var wrap struct {
		OK     bool              `json:"ok"`
		Events []json.RawMessage `json:"events"`
	}
	if err := json.NewDecoder(resp.Body).Decode(&wrap); err != nil {
		return nil, err
	}
	return wrap.Events, nil
}

// StreamTail subscribes to the Erlang RPC SSE tail stream for a worker.
// It tries docs/PROTOCOL.md's GET /rpc/v1/tail/stream/:worker first, and falls back
// to /rpc/v1/tail/:worker/stream if 404 is returned.
func (c *Client) StreamTail(ctx context.Context, worker string) (<-chan json.RawMessage, error) {
	if c == nil || c.httpURL == "" {
		return nil, errors.New("erlang rpc http url not configured")
	}

	paths := []string{
		fmt.Sprintf("%s/rpc/v1/tail/stream/%s", c.httpURL, url.PathEscape(worker)),
		fmt.Sprintf("%s/rpc/v1/tail/%s/stream", c.httpURL, url.PathEscape(worker)),
	}

	var resp *http.Response
	var lastErr error
	for _, endpoint := range paths {
		req, err := http.NewRequestWithContext(ctx, http.MethodGet, endpoint, nil)
		if err != nil {
			lastErr = err
			continue
		}
		req.Header.Set("Accept", "text/event-stream")
		if c.authToken != "" {
			req.Header.Set("X-Workerd-Operator-Token", c.authToken)
		}
		r, err := c.sseClient.Do(req)
		if err != nil {
			lastErr = err
			continue
		}
		if r.StatusCode == http.StatusNotFound {
			_ = r.Body.Close()
			lastErr = fmt.Errorf("sse endpoint %s returned 404", endpoint)
			continue
		}
		if r.StatusCode != http.StatusOK {
			_ = r.Body.Close()
			return nil, fmt.Errorf("sse endpoint %s returned status %d", endpoint, r.StatusCode)
		}
		resp = r
		break
	}
	if resp == nil {
		return nil, lastErr
	}

	ch := make(chan json.RawMessage, 64)
	go func() {
		defer close(ch)
		defer resp.Body.Close()

		scanner := bufio.NewScanner(resp.Body)
		// Allow large TraceItem JSON payloads (up to 4 MiB per SSE line).
		scanner.Buffer(make([]byte, 64*1024), 4*1024*1024)

		var dataLines []string
		flush := func() bool {
			if len(dataLines) == 0 {
				return true
			}
			joined := strings.TrimSpace(strings.Join(dataLines, "\n"))
			dataLines = dataLines[:0]
			if joined == "" {
				return true
			}
			msg := json.RawMessage(joined)
			select {
			case ch <- msg:
				return true
			case <-ctx.Done():
				return false
			}
		}

		for scanner.Scan() {
			line := scanner.Text()
			if line == "" {
				if !flush() {
					return
				}
				continue
			}
			if strings.HasPrefix(line, ":") {
				// SSE comment / heartbeat
				continue
			}
			if strings.HasPrefix(line, "data:") {
				dataLines = append(dataLines, strings.TrimSpace(strings.TrimPrefix(line, "data:")))
			}
		}
		flush()
	}()

	return ch, nil
}
