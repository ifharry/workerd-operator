// Package rpcclient implements a resilient Go client for the Erlang/OTP workerd_rpc
// TCP {packet, 4} length-prefixed JSON-RPC protocol defined in docs/PROTOCOL.md.
package rpcclient

import (
	"context"
	"encoding/binary"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"sync"
	"sync/atomic"
	"time"
)

const (
	// MaxFrameSize is the maximum {packet, 4} JSON frame payload size (16 MiB).
	MaxFrameSize = 16 * 1024 * 1024

	defaultDialTimeout    = 5 * time.Second
	defaultRequestTimeout = 10 * time.Second
)

// Client is the interface implemented by TCPClient for control-plane RPC calls.
type Client interface {
	Ping(ctx context.Context) (*PingResult, error)
	ClusterInfo(ctx context.Context) (*ClusterInfoResult, error)
	UpsertWorker(ctx context.Context, req UpsertRouteParams) (*UpsertRouteResult, error)
	DeleteWorker(ctx context.Context, req DeleteRouteParams) (*DeleteRouteResult, error)
	UpsertBinding(ctx context.Context, req RegisterBindingParams) (*RegisterBindingResult, error)
	DeleteBinding(ctx context.Context, req UnregisterBindingParams) (*UnregisterBindingResult, error)
	ListBindings(ctx context.Context, namespace string) (*ListBindingsResult, error)
	InvokeBinding(ctx context.Context, req InvokeBindingParams) (json.RawMessage, error)
	// Phase 4: POP federation, leader election, version replication, and cron schedules.
	POPStatus(ctx context.Context) (*POPStatusResult, error)
	ConfigurePOP(ctx context.Context, req ConfigurePOPParams) (*ConfigurePOPResult, error)
	LeaderStatus(ctx context.Context) (*LeaderStatusResult, error)
	LeaderStepDown(ctx context.Context) (*LeaderStepDownResult, error)
	PublishVersion(ctx context.Context, req ReplicatedWorkerVersion) (*PublishVersionResult, error)
	ListReplicatedVersions(ctx context.Context) (*ListReplicatedVersionsResult, error)
	UpsertCrons(ctx context.Context, req UpsertCronsParams) (*UpsertCronsResult, error)
	DeleteCrons(ctx context.Context, req DeleteCronsParams) (*DeleteCronsResult, error)
	ConfigureR2Bucket(ctx context.Context, req ConfigureR2BucketParams) (*ConfigureR2BucketResult, error)
	Close() error
}

// RPCError represents a structured error returned by Erlang workerd_rpc.
type RPCError struct {
	Code    string `json:"code"`
	Message string `json:"message"`
}

func (e *RPCError) Error() string {
	if e.Code != "" {
		return fmt.Sprintf("workerd_rpc error [%s]: %s", e.Code, e.Message)
	}
	return fmt.Sprintf("workerd_rpc error: %s", e.Message)
}

type requestFrame struct {
	ID        string `json:"id"`
	Method    string `json:"method"`
	AuthToken string `json:"auth_token,omitempty"`
	Params    any    `json:"params"`
}

type responseFrame struct {
	ID     string          `json:"id"`
	OK     bool            `json:"ok"`
	Result json.RawMessage `json:"result,omitempty"`
	Error  *RPCError       `json:"error,omitempty"`
}

// PingResult is returned by system.ping.
type PingResult struct {
	Pong       bool   `json:"pong"`
	Node       string `json:"node"`
	OTPRelease string `json:"otp_release"`
	UptimeMs   int64  `json:"uptime_ms"`
}

// ClusterInfoResult is returned by system.status.
type ClusterInfoResult struct {
	Node               string `json:"node"`
	OTPRelease         string `json:"otp_release"`
	UptimeMs           int64  `json:"uptime_ms"`
	Processes          int    `json:"processes"`
	RegisteredBindings int    `json:"registered_bindings"`
	ActiveRoutes       int    `json:"active_routes"`
	TailSubscribers    int    `json:"tail_subscribers"`
}

// BindingProviderParams describes the Erlang provider payload inside binding.register.
type BindingProviderParams struct {
	Kind          string            `json:"kind"`
	Endpoint      string            `json:"endpoint,omitempty"`
	Headers       map[string]string `json:"headers,omitempty"`
	Secret        string            `json:"secret,omitempty"`
	TimeoutMs     int32             `json:"timeout_ms,omitempty"`
	DefaultConfig map[string]any    `json:"default_config,omitempty"`
}

// RegisterBindingParams is the params payload for binding.register.
type RegisterBindingParams struct {
	BindingType string                `json:"binding_type"`
	Namespace   string                `json:"namespace"`
	Provider    BindingProviderParams `json:"provider"`
	Methods     []string              `json:"methods,omitempty"`
	Description string                `json:"description,omitempty"`
}

// RegisterBindingResult is returned by binding.register.
type RegisterBindingResult struct {
	Registered  bool   `json:"registered"`
	BindingType string `json:"binding_type"`
	Namespace   string `json:"namespace"`
}

// UnregisterBindingParams is the params payload for binding.unregister.
type UnregisterBindingParams struct {
	BindingType string `json:"binding_type"`
	Namespace   string `json:"namespace"`
}

// UnregisterBindingResult is returned by binding.unregister.
type UnregisterBindingResult struct {
	Unregistered bool `json:"unregistered"`
}

// BindingSummary is an item returned by binding.list.
type BindingSummary struct {
	BindingType  string   `json:"binding_type"`
	Namespace    string   `json:"namespace"`
	ProviderKind string   `json:"provider_kind"`
	Endpoint     string   `json:"endpoint,omitempty"`
	Methods      []string `json:"methods,omitempty"`
	Description  string   `json:"description,omitempty"`
	Builtin      bool     `json:"builtin"`
}

// ListBindingsResult is returned by binding.list.
type ListBindingsResult struct {
	Bindings []BindingSummary `json:"bindings"`
}

// InvokeBindingParams is the params payload for binding.invoke.
type InvokeBindingParams struct {
	Worker      string         `json:"worker"`
	Namespace   string         `json:"namespace"`
	BindingType string         `json:"binding_type"`
	BindingName string         `json:"binding_name"`
	Config      map[string]any `json:"config,omitempty"`
	Method      string         `json:"method"`
	Args        []any          `json:"args"`
}

// UpsertRouteParams is the params payload for route.upsert.
type UpsertRouteParams struct {
	Worker     string `json:"worker"`
	Namespace  string `json:"namespace"`
	AccountID  string `json:"account_id"`
	ServiceURL string `json:"service_url"`
	PublicURL  string `json:"public_url,omitempty"`
	VersionID  string `json:"version_id,omitempty"`
	Ready      bool   `json:"ready"`
}

// UpsertRouteResult is returned by route.upsert.
type UpsertRouteResult struct {
	Upserted bool `json:"upserted"`
}

// DeleteRouteParams is the params payload for route.delete.
type DeleteRouteParams struct {
	Worker    string `json:"worker"`
	Namespace string `json:"namespace"`
}

// DeleteRouteResult is returned by route.delete.
type DeleteRouteResult struct {
	Deleted bool `json:"deleted"`
}

// HLCStamp is a Hybrid Logical Clock stamp used by Multi-POP CRDTs and WorkerVersion replication.
type HLCStamp struct {
	WallMs  int64  `json:"wall_ms"`
	Logical int64  `json:"logical"`
	POPID   string `json:"pop_id"`
}

// POPPeerStatus describes a federated peer POP returned by pop.status.
type POPPeerStatus struct {
	ID             string `json:"id"`
	Region         string `json:"region,omitempty"`
	Endpoint       string `json:"endpoint,omitempty"`
	Priority       int32  `json:"priority,omitempty"`
	Status         string `json:"status,omitempty"`
	LatencyMs      int64  `json:"latency_ms,omitempty"`
	LastSeenMs     int64  `json:"last_seen_ms,omitempty"`
	IsGlobalLeader bool   `json:"is_global_leader,omitempty"`
}

// KVSyncStats reports CRDT KV replication telemetry.
type KVSyncStats struct {
	Entries    int `json:"entries"`
	Tombstones int `json:"tombstones"`
	SyncCount  int `json:"sync_count"`
}

// POPStatusResult is returned by pop.status (docs/PROTOCOL.md §10.6).
type POPStatusResult struct {
	POPID            string          `json:"pop_id"`
	Region           string          `json:"region"`
	Priority         int32           `json:"priority"`
	PublicURL        string          `json:"public_url"`
	LocalLeader      string          `json:"local_leader"`
	IsLocalLeader    bool            `json:"is_local_leader"`
	LocalTerm        int64           `json:"local_term"`
	GlobalLeaderPop  string          `json:"global_leader_pop"`
	IsGlobalLeader   bool            `json:"is_global_leader"`
	GlobalTerm       int64           `json:"global_term"`
	LeaseExpiresAtMs int64           `json:"lease_expires_at_ms"`
	Peers            []POPPeerStatus `json:"peers"`
	KVStats          KVSyncStats     `json:"kv_stats"`
	VersionCount     int32           `json:"version_count"`
}

// ConfigurePOPPeer describes a peer in pop.configure.
type ConfigurePOPPeer struct {
	ID       string `json:"id"`
	Region   string `json:"region,omitempty"`
	Endpoint string `json:"endpoint"`
	Priority int32  `json:"priority,omitempty"`
}

// ConfigurePOPParams is the params payload for pop.configure.
type ConfigurePOPParams struct {
	POPID                string             `json:"pop_id,omitempty"`
	Region               string             `json:"region,omitempty"`
	Priority             int32              `json:"priority,omitempty"`
	PublicURL            string             `json:"public_url,omitempty"`
	FederationEnabled    bool               `json:"federation_enabled"`
	FederationToken      string             `json:"federation_token,omitempty"`
	SyncIntervalSeconds  int32              `json:"sync_interval_seconds,omitempty"`
	LeaseDurationSeconds int32              `json:"lease_duration_seconds,omitempty"`
	Peers                []ConfigurePOPPeer `json:"peers,omitempty"`
}

// ConfigurePOPResult is returned by pop.configure.
type ConfigurePOPResult struct {
	Configured bool   `json:"configured"`
	POPID      string `json:"pop_id,omitempty"`
}

// LeaderStatusResult is returned by leader.status.
type LeaderStatusResult struct {
	LocalLeader      string `json:"local_leader"`
	IsLocalLeader    bool   `json:"is_local_leader"`
	LocalTerm        int64  `json:"local_term"`
	GlobalLeaderPop  string `json:"global_leader_pop"`
	IsGlobalLeader   bool   `json:"is_global_leader"`
	GlobalTerm       int64  `json:"global_term"`
	LeaseExpiresAtMs int64  `json:"lease_expires_at_ms"`
}

// LeaderStepDownResult is returned by leader.step_down.
type LeaderStepDownResult struct {
	SteppedDown bool  `json:"stepped_down"`
	Term        int64 `json:"term,omitempty"`
}

// ReplicatedModule represents a base64-encoded module inside a replicated WorkerVersion envelope.
type ReplicatedModule struct {
	Name       string `json:"name"`
	Type       string `json:"type,omitempty"`
	ContentB64 string `json:"content_b64"`
}

// ReplicatedWorkerVersion mirrors the canonical WorkerVersion envelope in docs/PROTOCOL.md §10.3.
type ReplicatedWorkerVersion struct {
	ScriptName         string             `json:"script_name"`
	Namespace          string             `json:"namespace"`
	AccountID          string             `json:"account_id,omitempty"`
	VersionID          string             `json:"version_id"`
	Format             string             `json:"format,omitempty"`
	MainModule         string             `json:"main_module,omitempty"`
	CompatibilityDate  string             `json:"compatibility_date,omitempty"`
	CompatibilityFlags []string           `json:"compatibility_flags,omitempty"`
	Modules            []ReplicatedModule `json:"modules,omitempty"`
	Bindings           []json.RawMessage  `json:"bindings,omitempty"`
	Replicas           int32              `json:"replicas,omitempty"`
	Crons              []string           `json:"crons,omitempty"`
	OriginPOP          string             `json:"origin_pop,omitempty"`
	HLC                *HLCStamp          `json:"hlc,omitempty"`
	Deleted            bool               `json:"deleted,omitempty"`
}

// PublishVersionResult is returned by version.publish.
type PublishVersionResult struct {
	Published bool   `json:"published"`
	VersionID string `json:"version_id,omitempty"`
}

// ListReplicatedVersionsResult is returned by version.list_replicated.
type ListReplicatedVersionsResult struct {
	Versions []ReplicatedWorkerVersion `json:"versions"`
}

// UpsertCronsParams is the params payload for cron.upsert.
type UpsertCronsParams struct {
	Worker     string   `json:"worker"`
	Namespace  string   `json:"namespace"`
	ServiceURL string   `json:"service_url"`
	Crons      []string `json:"crons"`
}

// UpsertCronsResult is returned by cron.upsert.
type UpsertCronsResult struct {
	Upserted bool `json:"upserted"`
}

// DeleteCronsParams is the params payload for cron.delete.
type DeleteCronsParams struct {
	Worker    string `json:"worker"`
	Namespace string `json:"namespace"`
}

// DeleteCronsResult is returned by cron.delete.
type DeleteCronsResult struct {
	Deleted bool `json:"deleted"`
}

// ConfigureR2BucketParams is the params payload for r2.configure_bucket (docs/PROTOCOL.md §7.3).
type ConfigureR2BucketParams struct {
	Bucket          string `json:"bucket"`
	Provider        string `json:"provider"` // "s3" | "filesystem" | "memory"
	Endpoint        string `json:"endpoint,omitempty"`
	Region          string `json:"region,omitempty"`
	BackingBucket   string `json:"backing_bucket,omitempty"`
	Prefix          string `json:"prefix,omitempty"`
	AccessKeyID     string `json:"access_key_id,omitempty"`
	SecretAccessKey string `json:"secret_access_key,omitempty"`
	Path            string `json:"path,omitempty"`
}

// ConfigureR2BucketResult is returned by r2.configure_bucket.
type ConfigureR2BucketResult struct {
	Configured bool   `json:"configured"`
	Bucket     string `json:"bucket,omitempty"`
	Provider   string `json:"provider,omitempty"`
}

// Options configures TCPClient.
type Options struct {
	Address        string
	AuthToken      string
	DialTimeout    time.Duration
	RequestTimeout time.Duration
}

// TCPClient is a concurrency-safe, auto-reconnecting TCP {packet, 4} JSON-RPC client.
type TCPClient struct {
	addr           string
	authToken      string
	dialTimeout    time.Duration
	requestTimeout time.Duration

	mu    sync.Mutex
	conn  net.Conn
	seqID atomic.Uint64
}

// NewTCPClient creates a new resilient TCP client targeting an Erlang workerd_rpc listener.
func NewTCPClient(opts Options) *TCPClient {
	dialTimeout := opts.DialTimeout
	if dialTimeout <= 0 {
		dialTimeout = defaultDialTimeout
	}
	reqTimeout := opts.RequestTimeout
	if reqTimeout <= 0 {
		reqTimeout = defaultRequestTimeout
	}
	return &TCPClient{
		addr:           opts.Address,
		authToken:      opts.AuthToken,
		dialTimeout:    dialTimeout,
		requestTimeout: reqTimeout,
	}
}

// Close terminates any active TCP connection.
func (c *TCPClient) Close() error {
	c.mu.Lock()
	defer c.mu.Unlock()
	if c.conn != nil {
		err := c.conn.Close()
		c.conn = nil
		return err
	}
	return nil
}

// Call sends a length-prefixed JSON-RPC request and decodes the response result into out.
// If the underlying persistent TCP connection was closed by the peer, Call reconnects
// and retries once automatically.
func (c *TCPClient) Call(ctx context.Context, method string, params any, out any) error {
	if c.addr == "" {
		return errors.New("rpcclient: empty RPC address")
	}
	if params == nil {
		params = map[string]any{}
	}

	reqID := fmt.Sprintf("op-%d", c.seqID.Add(1))
	frame := requestFrame{
		ID:        reqID,
		Method:    method,
		AuthToken: c.authToken,
		Params:    params,
	}
	payload, err := json.Marshal(frame)
	if err != nil {
		return fmt.Errorf("rpcclient: marshal %s request: %w", method, err)
	}
	if len(payload) > MaxFrameSize {
		return fmt.Errorf("rpcclient: request frame %d bytes exceeds max %d", len(payload), MaxFrameSize)
	}

	c.mu.Lock()
	defer c.mu.Unlock()

	var lastErr error
	for attempt := 0; attempt < 2; attempt++ {
		if ctx.Err() != nil {
			return ctx.Err()
		}

		reusedConn := c.conn != nil
		if err := c.ensureConnectedLocked(ctx); err != nil {
			return err
		}

		resp, err := c.roundTripLocked(ctx, payload)
		if err != nil {
			c.resetConnLocked()
			lastErr = err
			// Retry once if we failed on a previously open (potentially stale) connection.
			if attempt == 0 && reusedConn && ctx.Err() == nil {
				continue
			}
			return fmt.Errorf("rpcclient: call %s: %w", method, err)
		}

		if resp.ID != "" && resp.ID != reqID {
			c.resetConnLocked()
			return fmt.Errorf("rpcclient: response id mismatch: got %q, want %q", resp.ID, reqID)
		}
		if !resp.OK {
			if resp.Error != nil {
				return resp.Error
			}
			return fmt.Errorf("rpcclient: call %s returned ok=false with no error body", method)
		}
		if out != nil && len(resp.Result) > 0 {
			if rawPtr, ok := out.(*json.RawMessage); ok {
				*rawPtr = append((*rawPtr)[:0], resp.Result...)
				return nil
			}
			if err := json.Unmarshal(resp.Result, out); err != nil {
				return fmt.Errorf("rpcclient: unmarshal %s result: %w", method, err)
			}
		}
		return nil
	}
	return lastErr
}

func (c *TCPClient) ensureConnectedLocked(ctx context.Context) error {
	if c.conn != nil {
		return nil
	}
	dialer := &net.Dialer{
		Timeout:   c.dialTimeout,
		KeepAlive: 30 * time.Second,
	}
	conn, err := dialer.DialContext(ctx, "tcp", c.addr)
	if err != nil {
		return fmt.Errorf("rpcclient: dial %s: %w", c.addr, err)
	}
	c.conn = conn
	return nil
}

func (c *TCPClient) resetConnLocked() {
	if c.conn != nil {
		_ = c.conn.Close()
		c.conn = nil
	}
}

func (c *TCPClient) roundTripLocked(ctx context.Context, payload []byte) (*responseFrame, error) {
	deadline := time.Now().Add(c.requestTimeout)
	if ctxDeadline, ok := ctx.Deadline(); ok && ctxDeadline.Before(deadline) {
		deadline = ctxDeadline
	}
	if err := c.conn.SetDeadline(deadline); err != nil {
		return nil, err
	}
	defer func() {
		if c.conn != nil {
			_ = c.conn.SetDeadline(time.Time{})
		}
	}()

	if err := WriteFrame(c.conn, payload); err != nil {
		return nil, err
	}

	rawResp, err := ReadFrame(c.conn)
	if err != nil {
		return nil, err
	}

	var resp responseFrame
	if err := json.Unmarshal(rawResp, &resp); err != nil {
		return nil, fmt.Errorf("decode response frame: %w", err)
	}
	return &resp, nil
}

// WriteFrame writes a 4-byte big-endian length-prefixed frame ({packet, 4}).
func WriteFrame(w io.Writer, payload []byte) error {
	if len(payload) > MaxFrameSize {
		return fmt.Errorf("frame payload %d exceeds max %d", len(payload), MaxFrameSize)
	}
	var hdr [4]byte
	binary.BigEndian.PutUint32(hdr[:], uint32(len(payload)))
	if _, err := w.Write(hdr[:]); err != nil {
		return err
	}
	_, err := w.Write(payload)
	return err
}

// ReadFrame reads a 4-byte big-endian length-prefixed frame ({packet, 4}).
func ReadFrame(r io.Reader) ([]byte, error) {
	var hdr [4]byte
	if _, err := io.ReadFull(r, hdr[:]); err != nil {
		return nil, err
	}
	n := binary.BigEndian.Uint32(hdr[:])
	if n > MaxFrameSize {
		return nil, fmt.Errorf("incoming frame %d bytes exceeds max %d", n, MaxFrameSize)
	}
	buf := make([]byte, n)
	if _, err := io.ReadFull(r, buf); err != nil {
		return nil, err
	}
	return buf, nil
}

// Ping executes system.ping.
func (c *TCPClient) Ping(ctx context.Context) (*PingResult, error) {
	var res PingResult
	if err := c.Call(ctx, "system.ping", map[string]any{}, &res); err != nil {
		return nil, err
	}
	return &res, nil
}

// ClusterInfo executes system.status.
func (c *TCPClient) ClusterInfo(ctx context.Context) (*ClusterInfoResult, error) {
	var res ClusterInfoResult
	if err := c.Call(ctx, "system.status", map[string]any{}, &res); err != nil {
		return nil, err
	}
	return &res, nil
}

// UpsertWorker executes route.upsert for a reconciled Worker.
func (c *TCPClient) UpsertWorker(ctx context.Context, req UpsertRouteParams) (*UpsertRouteResult, error) {
	var res UpsertRouteResult
	if err := c.Call(ctx, "route.upsert", req, &res); err != nil {
		return nil, err
	}
	return &res, nil
}

// DeleteWorker executes route.delete when a Worker is removed.
func (c *TCPClient) DeleteWorker(ctx context.Context, req DeleteRouteParams) (*DeleteRouteResult, error) {
	var res DeleteRouteResult
	if err := c.Call(ctx, "route.delete", req, &res); err != nil {
		return nil, err
	}
	return &res, nil
}

// UpsertBinding executes binding.register for a CustomBinding CRD.
func (c *TCPClient) UpsertBinding(ctx context.Context, req RegisterBindingParams) (*RegisterBindingResult, error) {
	var res RegisterBindingResult
	if err := c.Call(ctx, "binding.register", req, &res); err != nil {
		return nil, err
	}
	return &res, nil
}

// DeleteBinding executes binding.unregister when a CustomBinding CRD is deleted.
func (c *TCPClient) DeleteBinding(ctx context.Context, req UnregisterBindingParams) (*UnregisterBindingResult, error) {
	var res UnregisterBindingResult
	if err := c.Call(ctx, "binding.unregister", req, &res); err != nil {
		return nil, err
	}
	return &res, nil
}

// ListBindings executes binding.list.
func (c *TCPClient) ListBindings(ctx context.Context, namespace string) (*ListBindingsResult, error) {
	var res ListBindingsResult
	if err := c.Call(ctx, "binding.list", map[string]any{"namespace": namespace}, &res); err != nil {
		return nil, err
	}
	return &res, nil
}

// InvokeBinding executes binding.invoke and returns the raw JSON result value.
func (c *TCPClient) InvokeBinding(ctx context.Context, req InvokeBindingParams) (json.RawMessage, error) {
	if req.Args == nil {
		req.Args = []any{}
	}
	var res json.RawMessage
	if err := c.Call(ctx, "binding.invoke", req, &res); err != nil {
		return nil, err
	}
	return res, nil
}

// POPStatus executes pop.status.
func (c *TCPClient) POPStatus(ctx context.Context) (*POPStatusResult, error) {
	var res POPStatusResult
	if err := c.Call(ctx, "pop.status", map[string]any{}, &res); err != nil {
		return nil, err
	}
	return &res, nil
}

// ConfigurePOP executes pop.configure.
func (c *TCPClient) ConfigurePOP(ctx context.Context, req ConfigurePOPParams) (*ConfigurePOPResult, error) {
	var res ConfigurePOPResult
	if err := c.Call(ctx, "pop.configure", req, &res); err != nil {
		return nil, err
	}
	return &res, nil
}

// LeaderStatus executes leader.status (falling back to pop.status if leader.status is unsupported).
func (c *TCPClient) LeaderStatus(ctx context.Context) (*LeaderStatusResult, error) {
	var res LeaderStatusResult
	err := c.Call(ctx, "leader.status", map[string]any{}, &res)
	if err != nil {
		var rpcErr *RPCError
		if errors.As(err, &rpcErr) && rpcErr.Code == "method_not_found" {
			pop, popErr := c.POPStatus(ctx)
			if popErr != nil {
				return nil, popErr
			}
			return &LeaderStatusResult{
				LocalLeader:      pop.LocalLeader,
				IsLocalLeader:    pop.IsLocalLeader,
				LocalTerm:        pop.LocalTerm,
				GlobalLeaderPop:  pop.GlobalLeaderPop,
				IsGlobalLeader:   pop.IsGlobalLeader,
				GlobalTerm:       pop.GlobalTerm,
				LeaseExpiresAtMs: pop.LeaseExpiresAtMs,
			}, nil
		}
		return nil, err
	}
	return &res, nil
}

// LeaderStepDown executes leader.step_down.
func (c *TCPClient) LeaderStepDown(ctx context.Context) (*LeaderStepDownResult, error) {
	var res LeaderStepDownResult
	if err := c.Call(ctx, "leader.step_down", map[string]any{}, &res); err != nil {
		return nil, err
	}
	return &res, nil
}

// PublishVersion executes version.publish.
func (c *TCPClient) PublishVersion(ctx context.Context, req ReplicatedWorkerVersion) (*PublishVersionResult, error) {
	var res PublishVersionResult
	if err := c.Call(ctx, "version.publish", req, &res); err != nil {
		return nil, err
	}
	return &res, nil
}

// ListReplicatedVersions executes version.list_replicated.
func (c *TCPClient) ListReplicatedVersions(ctx context.Context) (*ListReplicatedVersionsResult, error) {
	var res ListReplicatedVersionsResult
	if err := c.Call(ctx, "version.list_replicated", map[string]any{}, &res); err != nil {
		return nil, err
	}
	return &res, nil
}

// UpsertCrons executes cron.upsert.
func (c *TCPClient) UpsertCrons(ctx context.Context, req UpsertCronsParams) (*UpsertCronsResult, error) {
	var res UpsertCronsResult
	if err := c.Call(ctx, "cron.upsert", req, &res); err != nil {
		return nil, err
	}
	return &res, nil
}

// DeleteCrons executes cron.delete.
func (c *TCPClient) DeleteCrons(ctx context.Context, req DeleteCronsParams) (*DeleteCronsResult, error) {
	var res DeleteCronsResult
	if err := c.Call(ctx, "cron.delete", req, &res); err != nil {
		return nil, err
	}
	return &res, nil
}

// ConfigureR2Bucket executes r2.configure_bucket to bind a logical R2 bucket to S3/filesystem/memory.
func (c *TCPClient) ConfigureR2Bucket(ctx context.Context, req ConfigureR2BucketParams) (*ConfigureR2BucketResult, error) {
	var res ConfigureR2BucketResult
	if err := c.Call(ctx, "r2.configure_bucket", req, &res); err != nil {
		return nil, err
	}
	return &res, nil
}
