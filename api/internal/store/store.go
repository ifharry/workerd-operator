package store

import (
	"context"
	"crypto/rand"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"sort"
	"strings"
	"sync"

	"github.com/ifharry/workerd-operator/api/internal/model"
)

var (
	// ErrNotFound indicates the requested Worker, Version, Secret, or CustomBinding does not exist.
	ErrNotFound = errors.New("not found")
	// ErrAlreadyExists indicates a conflicting resource (such as a duplicate Custom Domain).
	ErrAlreadyExists = errors.New("already exists")
	// ErrInvalidArgument indicates a validation failure.
	ErrInvalidArgument = errors.New("invalid argument")
)

// UploadRequest carries a parsed Worker upload from Wrangler or Web UI.
type UploadRequest struct {
	AccountID          string
	Name               string
	Format             string // "esm" | "sw"
	MainModule         string
	CompatibilityDate  string
	CompatibilityFlags []string
	Placement          string
	UsageModel         string
	Limits             map[string]any
	Scaling            *model.IsolateScalingConfig
	Bindings           []model.Binding
	KeepBindings       []string
	Modules            []model.Module
	CustomDomains      []model.CustomDomain
	Routes             []model.CustomRoute
	Crons              []string
	Annotations        map[string]string
	UnsafeMetadata     map[string]any
	Migrations         *model.Migration
	Logpush            *bool
	TailConsumers      []map[string]any
	Observability      map[string]any
	Tags               []string
	Replicas           int
	Image              string
	Source             string
	AuthorEmail        string
	RawETag            string
}

// Store is the persistence backend for workerd-api (k8s or memory).
type Store interface {
	BackendMode() string
	Resources() *ResourceRegistry

	// Account subdomain
	GetSubdomain(ctx context.Context) (string, error)
	SetSubdomain(ctx context.Context, subdomain string) error

	// Workers
	ListWorkers(ctx context.Context) ([]*model.Worker, error)
	GetWorker(ctx context.Context, name string) (*model.Worker, error)
	PutWorkerScript(ctx context.Context, req UploadRequest) (*model.Worker, *model.WorkerVersion, *model.WorkerDeployment, error)
	CreateVersion(ctx context.Context, name string, req UploadRequest) (*model.WorkerVersion, error)
	ListVersions(ctx context.Context, name string) ([]model.WorkerVersion, error)
	GetVersion(ctx context.Context, name, versionID string) (*model.WorkerVersion, error)
	CreateDeployment(ctx context.Context, name string, strategy string, versions []model.DeploymentVersion, annotations map[string]string, authorEmail string) (*model.WorkerDeployment, error)
	ListDeployments(ctx context.Context, name string) ([]model.WorkerDeployment, error)
	UpdateScriptSettings(ctx context.Context, name string, settings model.ScriptSettings) (*model.ScriptSettings, error)
	UpdateWorkerSettings(ctx context.Context, name string, patch model.WorkerSettingsPatch) (*model.Worker, error)
	UpdateWorkerScaling(ctx context.Context, name string, scaling model.IsolateScalingConfig, hasExplicitMin bool) (*model.IsolateScalingConfig, error)
	UpdateWorkerBindings(ctx context.Context, name string, bindings []model.Binding) ([]model.Binding, error)
	RollbackDeployment(ctx context.Context, name, versionID, message, authorEmail string) (*model.Worker, *model.WorkerDeployment, error)
	UpdateWorkerSubdomain(ctx context.Context, name string, sub model.SubdomainSettings) (*model.SubdomainSettings, error)
	UpdateSchedules(ctx context.Context, name string, schedules []model.Schedule) ([]model.Schedule, error)
	DeleteWorker(ctx context.Context, name string) error

	// Phase 6: Custom Domains & Custom Routes
	ListCustomDomains(ctx context.Context, workerName string) ([]model.CustomDomain, error)
	AddCustomDomain(ctx context.Context, dom model.CustomDomain) (*model.CustomDomain, error)
	DeleteCustomDomain(ctx context.Context, workerName, hostnameOrID string) error
	ListCustomRoutes(ctx context.Context, workerName string) ([]model.CustomRoute, error)
	AddCustomRoute(ctx context.Context, rt model.CustomRoute) (*model.CustomRoute, error)
	DeleteCustomRoute(ctx context.Context, workerName, idOrPattern string) error

	// Secrets
	ListSecrets(ctx context.Context, workerName string) ([]string, error)
	PutSecret(ctx context.Context, workerName, key, value string) error
	DeleteSecret(ctx context.Context, workerName, key string) error
	PatchSecretsBulk(ctx context.Context, workerName string, patch map[string]*string) error

	// Custom Bindings
	ListCustomBindings(ctx context.Context) ([]*model.CustomBinding, error)
	GetCustomBinding(ctx context.Context, nameOrType string) (*model.CustomBinding, error)
	UpsertCustomBinding(ctx context.Context, cb *model.CustomBinding) (*model.CustomBinding, error)
	DeleteCustomBinding(ctx context.Context, name string) error

	// Tail sessions & local tail event broker
	CreateTailSession(ctx context.Context, session model.TailSession) (*model.TailSession, error)
	GetTailSession(ctx context.Context, id string) (*model.TailSession, error)
	DeleteTailSession(ctx context.Context, id string) error
	PublishLocalTail(workerName string, event json.RawMessage)
	LocalTailHistory(workerName string, limit int) []json.RawMessage
	SubscribeLocalTail(ctx context.Context, workerName string) <-chan json.RawMessage
}

// NewUUID generates a RFC 4122 version 4 UUID string.
func NewUUID() string {
	var b [16]byte
	_, _ = rand.Read(b[:])
	b[6] = (b[6] & 0x0f) | 0x40
	b[8] = (b[8] & 0x3f) | 0x80
	return fmt.Sprintf("%08x-%04x-%04x-%04x-%012x",
		b[0:4], b[4:6], b[6:8], b[8:10], b[10:16])
}

// ComputeModulesETag computes a deterministic hex SHA-256 etag across modules and metadata.
func ComputeModulesETag(mainModule string, modules []model.Module) string {
	h := sha256.New()
	_, _ = h.Write([]byte(mainModule))
	sorted := make([]model.Module, len(modules))
	copy(sorted, modules)
	sort.Slice(sorted, func(i, j int) bool { return sorted[i].Name < sorted[j].Name })
	for _, m := range sorted {
		_, _ = h.Write([]byte{0})
		_, _ = h.Write([]byte(m.Name))
		_, _ = h.Write([]byte{0})
		_, _ = h.Write([]byte(m.Type))
		_, _ = h.Write([]byte{0})
		_, _ = h.Write(m.Content)
	}
	return hex.EncodeToString(h.Sum(nil))[:32]
}

// SafeModuleKey converts a Worker module path (e.g., "chunks/util.js") into a valid
// Kubernetes ConfigMap key matching [-._a-zA-Z0-9]+ per docs/PROTOCOL.md section 4.4.
func SafeModuleKey(moduleName string, used map[string]bool) string {
	replaced := strings.ReplaceAll(moduleName, "/", "__")
	var b strings.Builder
	for i := 0; i < len(replaced); i++ {
		ch := replaced[i]
		if (ch >= 'a' && ch <= 'z') || (ch >= 'A' && ch <= 'Z') ||
			(ch >= '0' && ch <= '9') || ch == '-' || ch == '.' || ch == '_' {
			b.WriteByte(ch)
		} else {
			b.WriteByte('_')
		}
	}
	candidate := b.String()
	if candidate == "" {
		candidate = "module"
	}
	if !used[candidate] {
		used[candidate] = true
		return candidate
	}
	for i := 2; ; i++ {
		next := fmt.Sprintf("%s_%d", candidate, i)
		if !used[next] {
			used[next] = true
			return next
		}
	}
}

// MergeBindings applies Cloudflare keep_bindings and type="inherit" semantics,
// extracts any inline secret_text values into updatedSecrets, and returns the
// final binding slice (with secret_text values stripped from Binding.Text).
func MergeBindings(
	existingBindings []model.Binding,
	existingSecrets map[string]string,
	incoming []model.Binding,
	keepBindings []string,
) (merged []model.Binding, updatedSecrets map[string]string) {
	keepSet := make(map[string]bool, len(keepBindings))
	for _, k := range keepBindings {
		keepSet[k] = true
	}

	existingByName := make(map[string]model.Binding, len(existingBindings))
	for _, b := range existingBindings {
		existingByName[b.Name] = b
	}

	updatedSecrets = make(map[string]string)
	if keepSet["secret_text"] || keepSet["secret_key"] {
		for k, v := range existingSecrets {
			updatedSecrets[k] = v
		}
	}

	seen := make(map[string]bool, len(incoming))
	merged = make([]model.Binding, 0, len(incoming)+len(existingBindings))

	for _, b := range incoming {
		if b.Type == "inherit" {
			if prev, ok := existingByName[b.Name]; ok {
				merged = append(merged, prev)
				seen[b.Name] = true
				if prev.Type == "secret_text" {
					if val, ok := existingSecrets[b.Name]; ok {
						updatedSecrets[b.Name] = val
					}
				}
			}
			continue
		}
		if b.Type == "secret_text" {
			if b.Text != "" {
				updatedSecrets[b.Name] = b.Text
			} else if val, ok := existingSecrets[b.Name]; ok {
				updatedSecrets[b.Name] = val
			}
			b.Text = "" // Never keep raw secret text in binding metadata
		}
		merged = append(merged, b)
		seen[b.Name] = true
	}

	// Preserve existing bindings whose type is listed in keep_bindings.
	for _, prev := range existingBindings {
		if seen[prev.Name] {
			continue
		}
		if keepSet[prev.Type] {
			prevCopy := prev
			if prevCopy.Type == "secret_text" {
				prevCopy.Text = ""
			}
			merged = append(merged, prevCopy)
			seen[prev.Name] = true
		}
	}

	// Ensure every preserved secret also appears as a secret_text binding.
	if keepSet["secret_text"] || keepSet["secret_key"] {
		names := make([]string, 0, len(updatedSecrets))
		for k := range updatedSecrets {
			names = append(names, k)
		}
		sort.Strings(names)
		for _, name := range names {
			if !seen[name] {
				merged = append(merged, model.Binding{
					Name: name,
					Type: "secret_text",
				})
				seen[name] = true
			}
		}
	}

	return merged, updatedSecrets
}

// ExtractOperatorHints reads optional x_workerd_operator hints from [unsafe.metadata].
func ExtractOperatorHints(unsafeMeta map[string]any) (replicas int, image string) {
	if unsafeMeta == nil {
		return 0, ""
	}
	raw, ok := unsafeMeta["x_workerd_operator"]
	if !ok {
		return 0, ""
	}
	m, ok := raw.(map[string]any)
	if !ok {
		return 0, ""
	}
	if r, ok := m["replicas"]; ok {
		switch v := r.(type) {
		case float64:
			if int(v) > 0 {
				replicas = int(v)
			}
		case int:
			if v > 0 {
				replicas = v
			}
		}
	}
	if img, ok := m["image"].(string); ok {
		image = strings.TrimSpace(img)
	}
	return replicas, image
}

// TailHub provides an in-process ring buffer + pub/sub fanout for local tail events
// (used in memory mode, unit tests, and as a local mirror alongside Erlang RPC).
type TailHub struct {
	mu      sync.RWMutex
	history map[string][]json.RawMessage
	subs    map[string]map[chan json.RawMessage]struct{}
	maxHist int
}

// NewTailHub creates a new local tail event hub.
func NewTailHub(maxHist int) *TailHub {
	if maxHist <= 0 {
		maxHist = 200
	}
	return &TailHub{
		history: make(map[string][]json.RawMessage),
		subs:    make(map[string]map[chan json.RawMessage]struct{}),
		maxHist: maxHist,
	}
}

// Publish records an event in the ring buffer and fans it out to subscribers.
func (h *TailHub) Publish(workerName string, event json.RawMessage) {
	cp := make(json.RawMessage, len(event))
	copy(cp, event)

	h.mu.Lock()
	buf := append(h.history[workerName], cp)
	if len(buf) > h.maxHist {
		buf = buf[len(buf)-h.maxHist:]
	}
	h.history[workerName] = buf
	var channels []chan json.RawMessage
	for ch := range h.subs[workerName] {
		channels = append(channels, ch)
	}
	h.mu.Unlock()

	for _, ch := range channels {
		select {
		case ch <- cp:
		default:
			// Drop for slow subscriber to never block publishers.
		}
	}
}

// History returns up to limit most recent events for workerName.
func (h *TailHub) History(workerName string, limit int) []json.RawMessage {
	if limit <= 0 {
		limit = 50
	}
	h.mu.RLock()
	defer h.mu.RUnlock()
	buf := h.history[workerName]
	if len(buf) == 0 {
		return []json.RawMessage{}
	}
	start := 0
	if len(buf) > limit {
		start = len(buf) - limit
	}
	out := make([]json.RawMessage, len(buf)-start)
	copy(out, buf[start:])
	return out
}

// Subscribe registers a subscriber channel that is automatically unsubscribed and closed when ctx is done.
func (h *TailHub) Subscribe(ctx context.Context, workerName string) <-chan json.RawMessage {
	ch := make(chan json.RawMessage, 64)
	h.mu.Lock()
	if h.subs[workerName] == nil {
		h.subs[workerName] = make(map[chan json.RawMessage]struct{})
	}
	h.subs[workerName][ch] = struct{}{}
	h.mu.Unlock()

	go func() {
		<-ctx.Done()
		h.mu.Lock()
		if m := h.subs[workerName]; m != nil {
			delete(m, ch)
			if len(m) == 0 {
				delete(h.subs, workerName)
			}
		}
		h.mu.Unlock()
		close(ch)
	}()

	return ch
}
