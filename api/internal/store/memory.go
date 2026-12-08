package store

import (
	"context"
	"encoding/json"
	"sort"
	"strings"
	"sync"
	"time"

	"github.com/ifharry/workerd-operator/api/internal/config"
	"github.com/ifharry/workerd-operator/api/internal/model"
	"github.com/ifharry/workerd-operator/api/internal/rpcclient"
)

// MemoryStore is a thread-safe in-memory Store implementation for local/dev mode
// and unit testing. When an Erlang RPC client is configured, writes are synced best-effort.
type MemoryStore struct {
	cfg       config.Config
	rpc       *rpcclient.Client
	tailHub   *TailHub
	resources *ResourceRegistry

	mu           sync.RWMutex
	subdomain    string
	workers      map[string]*model.Worker
	secrets      map[string]map[string]string
	bindings     map[string]*model.CustomBinding
	tailSessions map[string]model.TailSession
}

// NewMemoryStore creates an in-memory store seeded with built-in Erlang custom binding metadata.
func NewMemoryStore(cfg config.Config, rpc *rpcclient.Client) *MemoryStore {
	s := &MemoryStore{
		cfg:          cfg,
		rpc:          rpc,
		tailHub:      NewTailHub(200),
		resources:    NewResourceRegistry(),
		subdomain:    cfg.Subdomain,
		workers:      make(map[string]*model.Worker),
		secrets:      make(map[string]map[string]string),
		bindings:     make(map[string]*model.CustomBinding),
		tailSessions: make(map[string]model.TailSession),
	}
	// Seed built-in Erlang providers so the UI and API always know about them.
	for _, b := range builtinBindings(cfg.OperatorNamespace) {
		cb := b
		s.bindings[cb.Name] = &cb
	}
	return s
}

func builtinBindings(ns string) []model.CustomBinding {
	return []model.CustomBinding{
		{
			Name:         "custom-echo",
			Namespace:    ns,
			BindingType:  "custom_echo",
			Description:  "Built-in Erlang echo & diagnostic binding",
			ProviderKind: "echo",
			Methods:      []string{"ping", "echo", "add", "info"},
			Registered:   true,
			Builtin:      true,
			Phase:        "Ready",
			Message:      "Built-in provider",
		},
		{
			Name:         "custom-kv",
			Namespace:    ns,
			BindingType:  "custom_kv",
			Description:  "Built-in Erlang ETS key-value binding",
			ProviderKind: "kv",
			Methods:      []string{"get", "put", "delete", "incr", "list"},
			Registered:   true,
			Builtin:      true,
			Phase:        "Ready",
			Message:      "Built-in provider",
		},
		{
			Name:         "custom-pubsub",
			Namespace:    ns,
			BindingType:  "custom_pubsub",
			Description:  "Built-in Erlang pg/ETS pub/sub binding",
			ProviderKind: "pubsub",
			Methods:      []string{"publish", "history", "topics"},
			Registered:   true,
			Builtin:      true,
			Phase:        "Ready",
			Message:      "Built-in provider",
		},
		{
			Name:         "custom-redis",
			Namespace:    ns,
			BindingType:  "custom_redis",
			Description:  "Built-in Erlang Redis RESP2 (or memory) binding",
			ProviderKind: "redis",
			Endpoint:     "memory://",
			Methods:      []string{"get", "set", "del", "incr", "expire", "cmd"},
			Registered:   true,
			Builtin:      true,
			Phase:        "Ready",
			Message:      "Built-in provider",
		},
		{
			Name:         "custom-http",
			Namespace:    ns,
			BindingType:  "custom_http",
			Description:  "Built-in Erlang HTTP webhook/microservice binding",
			ProviderKind: "http_service",
			Methods:      []string{"get", "post", "put", "delete", "request"},
			Registered:   true,
			Builtin:      true,
			Phase:        "Ready",
			Message:      "Built-in provider",
		},
	}
}

func (s *MemoryStore) BackendMode() string { return "memory" }

func (s *MemoryStore) Resources() *ResourceRegistry { return s.resources }

func (s *MemoryStore) GetSubdomain(_ context.Context) (string, error) {
	s.mu.RLock()
	defer s.mu.RUnlock()
	return s.subdomain, nil
}

func (s *MemoryStore) SetSubdomain(_ context.Context, subdomain string) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	s.subdomain = subdomain
	return nil
}

func (s *MemoryStore) ListWorkers(_ context.Context) ([]*model.Worker, error) {
	s.mu.RLock()
	defer s.mu.RUnlock()
	out := make([]*model.Worker, 0, len(s.workers))
	for _, w := range s.workers {
		out = append(out, cloneWorker(w, s.secrets[w.Name]))
	}
	sort.Slice(out, func(i, j int) bool { return out[i].Name < out[j].Name })
	return out, nil
}

func (s *MemoryStore) GetWorker(_ context.Context, name string) (*model.Worker, error) {
	s.mu.RLock()
	defer s.mu.RUnlock()
	w, ok := s.workers[name]
	if !ok {
		return nil, ErrNotFound
	}
	return cloneWorker(w, s.secrets[name]), nil
}

func (s *MemoryStore) PutWorkerScript(ctx context.Context, req UploadRequest) (*model.Worker, *model.WorkerVersion, *model.WorkerDeployment, error) {
	s.mu.Lock()

	now := time.Now().UTC()
	existing := s.workers[req.Name]
	existingSecrets := s.secrets[req.Name]

	var existingBindings []model.Binding
	if existing != nil {
		existingBindings = existing.Bindings
	}
	mergedBindings, updatedSecrets := MergeBindings(existingBindings, existingSecrets, req.Bindings, req.KeepBindings)

	etag := req.RawETag
	if etag == "" {
		etag = ComputeModulesETag(req.MainModule, req.Modules)
	}
	verID := NewUUID()
	source := req.Source
	if source == "" {
		source = "wrangler"
	}
	authorEmail := req.AuthorEmail
	if authorEmail == "" {
		authorEmail = s.cfg.UserEmail
	}
	compatDate := req.CompatibilityDate
	if compatDate == "" {
		compatDate = "2025-08-01"
	}
	usageModel := req.UsageModel
	if usageModel == "" {
		usageModel = "standard"
	}
	format := req.Format
	if format == "" {
		format = "esm"
	}
	replicas := req.Replicas
	if hRep, hImg := ExtractOperatorHints(req.UnsafeMetadata); hRep > 0 || hImg != "" {
		if replicas <= 0 && hRep > 0 {
			replicas = hRep
		}
		if req.Image == "" && hImg != "" {
			req.Image = hImg
		}
	}
	if replicas <= 0 {
		if existing != nil && existing.Replicas > 0 {
			replicas = existing.Replicas
		} else {
			replicas = 1
		}
	}

	if existing == nil {
		existing = &model.Worker{
			Name:        req.Name,
			Namespace:   s.cfg.WorkersNamespace,
			AccountID:   nonEmpty(req.AccountID, s.cfg.AccountID),
			Tag:         strings.ReplaceAll(NewUUID(), "-", ""),
			Phase:       "Ready",
			Replicas:    replicas,
			ReadyReplicas: replicas,
			ServiceName: "worker-" + req.Name,
			PublicURL:   s.cfg.WorkerPublicURL(req.Name),
			Subdomain:   model.SubdomainSettings{Enabled: true, PreviewsEnabled: true},
			Settings: model.ScriptSettings{
				TailConsumers: []map[string]any{},
				Tags:          []string{},
			},
			TailEnabled: true,
			CreatedAt:   now,
		}
		s.workers[req.Name] = existing
	}

	verNum := len(existing.Versions) + 1
	annotations := cloneStringMap(req.Annotations)
	if annotations["workers/triggered_by"] == "" {
		annotations["workers/triggered_by"] = "upload"
	}
	ver := model.WorkerVersion{
		ID:                 verID,
		Number:             verNum,
		CreatedOn:          now,
		ModifiedOn:         now,
		Source:             source,
		AuthorID:           "usr-workerd",
		AuthorEmail:        authorEmail,
		ETag:               etag,
		Format:             format,
		MainModule:         req.MainModule,
		CompatibilityDate:  compatDate,
		CompatibilityFlags: nonNilStrings(req.CompatibilityFlags),
		UsageModel:         usageModel,
		Limits:             req.Limits,
		Annotations:        annotations,
		Bindings:           mergedBindings,
		Modules:            cloneModules(req.Modules),
		StartupTimeMs:      4,
	}

	dep := model.WorkerDeployment{
		ID:          NewUUID(),
		Source:      source,
		Strategy:    "percentage",
		AuthorEmail: authorEmail,
		CreatedOn:   now,
		Annotations: cloneStringMap(req.Annotations),
		Versions:    []model.DeploymentVersion{{VersionID: verID, Percentage: 100}},
	}

	existing.ETag = etag
	existing.Format = format
	existing.MainModule = req.MainModule
	existing.CompatibilityDate = compatDate
	existing.CompatibilityFlags = nonNilStrings(req.CompatibilityFlags)
	existing.UsageModel = usageModel
	existing.Limits = req.Limits
	existing.Replicas = replicas
	existing.ReadyReplicas = replicas
	if req.Image != "" {
		existing.Image = req.Image
	}
	existing.Phase = "Ready"
	existing.PublicURL = s.cfg.WorkerPublicURL(req.Name)
	existing.ActiveVersionID = verID
	existing.Modules = cloneModules(req.Modules)
	existing.Bindings = mergedBindings
	existing.Annotations = annotations
	if req.Migrations != nil {
		existing.Migrations = req.Migrations
	}
	existing.SourcePOP = s.cfg.POPID
	if len(req.UnsafeMetadata) > 0 {
		existing.UnsafeMetadata = req.UnsafeMetadata
	}
	if req.Logpush != nil {
		existing.Settings.Logpush = *req.Logpush
	}
	if req.TailConsumers != nil {
		existing.Settings.TailConsumers = req.TailConsumers
	}
	if req.Observability != nil {
		existing.Settings.Observability = req.Observability
	}
	if req.Tags != nil {
		existing.Settings.Tags = req.Tags
	}
	existing.Versions = append(existing.Versions, ver)
	// Prepend deployment (newest-first!)
	existing.Deployments = append([]model.WorkerDeployment{dep}, existing.Deployments...)
	existing.UpdatedAt = now
	s.secrets[req.Name] = updatedSecrets

	wCopy := cloneWorker(existing, updatedSecrets)
	s.mu.Unlock()

	s.resources.TrackBindings(wCopy.Name, wCopy.Bindings)
	s.syncRouteToRPC(ctx, wCopy)
	PublishWorkerVersionToRPC(ctx, s.rpc, s.cfg.POPID, wCopy, false)
	return wCopy, &ver, &dep, nil
}

func (s *MemoryStore) CreateVersion(_ context.Context, name string, req UploadRequest) (*model.WorkerVersion, error) {
	s.mu.Lock()
	defer s.mu.Unlock()

	w, ok := s.workers[name]
	if !ok {
		return nil, ErrNotFound
	}

	now := time.Now().UTC()
	mergedBindings, updatedSecrets := MergeBindings(w.Bindings, s.secrets[name], req.Bindings, req.KeepBindings)
	s.secrets[name] = updatedSecrets

	etag := req.RawETag
	if etag == "" {
		etag = ComputeModulesETag(req.MainModule, req.Modules)
	}
	verID := NewUUID()
	source := nonEmpty(req.Source, "wrangler")
	authorEmail := nonEmpty(req.AuthorEmail, s.cfg.UserEmail)
	compatDate := nonEmpty(req.CompatibilityDate, w.CompatibilityDate)
	if compatDate == "" {
		compatDate = "2025-08-01"
	}
	format := nonEmpty(req.Format, w.Format)
	if format == "" {
		format = "esm"
	}

	annotations := cloneStringMap(req.Annotations)
	if annotations["workers/triggered_by"] == "" {
		annotations["workers/triggered_by"] = "upload"
	}

	ver := model.WorkerVersion{
		ID:                 verID,
		Number:             len(w.Versions) + 1,
		CreatedOn:          now,
		ModifiedOn:         now,
		Source:             source,
		AuthorID:           "usr-workerd",
		AuthorEmail:        authorEmail,
		ETag:               etag,
		Format:             format,
		MainModule:         req.MainModule,
		CompatibilityDate:  compatDate,
		CompatibilityFlags: nonNilStrings(req.CompatibilityFlags),
		UsageModel:         nonEmpty(req.UsageModel, "standard"),
		Limits:             req.Limits,
		Annotations:        annotations,
		Bindings:           mergedBindings,
		Modules:            cloneModules(req.Modules),
		StartupTimeMs:      3,
	}

	if hRep, hImg := ExtractOperatorHints(req.UnsafeMetadata); hRep > 0 || hImg != "" {
		if hRep > 0 {
			w.Replicas = hRep
			w.ReadyReplicas = hRep
		}
		if hImg != "" {
			w.Image = hImg
		}
	}
	if len(req.UnsafeMetadata) > 0 {
		w.UnsafeMetadata = req.UnsafeMetadata
	}
	if req.Migrations != nil {
		w.Migrations = req.Migrations
	}

	w.Versions = append(w.Versions, ver)
	w.UpdatedAt = now
	return &ver, nil
}

func (s *MemoryStore) ListVersions(_ context.Context, name string) ([]model.WorkerVersion, error) {
	s.mu.RLock()
	defer s.mu.RUnlock()
	w, ok := s.workers[name]
	if !ok {
		return nil, ErrNotFound
	}
	out := make([]model.WorkerVersion, len(w.Versions))
	copy(out, w.Versions)
	return out, nil
}

func (s *MemoryStore) GetVersion(_ context.Context, name, versionID string) (*model.WorkerVersion, error) {
	s.mu.RLock()
	defer s.mu.RUnlock()
	w, ok := s.workers[name]
	if !ok {
		return nil, ErrNotFound
	}
	for _, v := range w.Versions {
		if v.ID == versionID {
			cp := v
			return &cp, nil
		}
	}
	return nil, ErrNotFound
}

func (s *MemoryStore) CreateDeployment(ctx context.Context, name string, strategy string, versions []model.DeploymentVersion, annotations map[string]string, authorEmail string) (*model.WorkerDeployment, error) {
	s.mu.Lock()
	w, ok := s.workers[name]
	if !ok {
		s.mu.Unlock()
		return nil, ErrNotFound
	}

	now := time.Now().UTC()
	if strategy == "" {
		strategy = "percentage"
	}
	if authorEmail == "" {
		authorEmail = s.cfg.UserEmail
	}
	dep := model.WorkerDeployment{
		ID:          NewUUID(),
		Source:      "wrangler",
		Strategy:    strategy,
		AuthorEmail: authorEmail,
		CreatedOn:   now,
		Annotations: cloneStringMap(annotations),
		Versions:    versions,
	}

	// Promote highest-percentage version to active worker spec.
	if len(versions) > 0 {
		primary := versions[0]
		for _, dv := range versions[1:] {
			if dv.Percentage > primary.Percentage {
				primary = dv
			}
		}
		for _, v := range w.Versions {
			if v.ID == primary.VersionID {
				w.ActiveVersionID = v.ID
				w.ETag = v.ETag
				w.Format = v.Format
				w.MainModule = v.MainModule
				w.CompatibilityDate = v.CompatibilityDate
				w.CompatibilityFlags = nonNilStrings(v.CompatibilityFlags)
				w.Limits = v.Limits
				w.Bindings = v.Bindings
				if len(v.Modules) > 0 {
					w.Modules = cloneModules(v.Modules)
				}
				break
			}
		}
	}

	// Prepend (newest-first!).
	w.Deployments = append([]model.WorkerDeployment{dep}, w.Deployments...)
	w.UpdatedAt = now
	wCopy := cloneWorker(w, s.secrets[name])
	s.mu.Unlock()

	s.resources.TrackBindings(wCopy.Name, wCopy.Bindings)
	s.syncRouteToRPC(ctx, wCopy)
	PublishWorkerVersionToRPC(ctx, s.rpc, s.cfg.POPID, wCopy, false)
	return &dep, nil
}

func (s *MemoryStore) ListDeployments(_ context.Context, name string) ([]model.WorkerDeployment, error) {
	s.mu.RLock()
	defer s.mu.RUnlock()
	w, ok := s.workers[name]
	if !ok {
		return nil, ErrNotFound
	}
	out := make([]model.WorkerDeployment, len(w.Deployments))
	copy(out, w.Deployments)
	return out, nil
}

func (s *MemoryStore) UpdateScriptSettings(_ context.Context, name string, settings model.ScriptSettings) (*model.ScriptSettings, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	w, ok := s.workers[name]
	if !ok {
		return nil, ErrNotFound
	}
	if settings.TailConsumers == nil {
		settings.TailConsumers = []map[string]any{}
	}
	if settings.Tags == nil {
		settings.Tags = []string{}
	}
	w.Settings = settings
	w.UpdatedAt = time.Now().UTC()
	cp := w.Settings
	return &cp, nil
}

func (s *MemoryStore) UpdateWorkerSubdomain(_ context.Context, name string, sub model.SubdomainSettings) (*model.SubdomainSettings, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	w, ok := s.workers[name]
	if !ok {
		return nil, ErrNotFound
	}
	w.Subdomain = sub
	w.UpdatedAt = time.Now().UTC()
	cp := w.Subdomain
	return &cp, nil
}

func (s *MemoryStore) UpdateSchedules(ctx context.Context, name string, schedules []model.Schedule) ([]model.Schedule, error) {
	s.mu.Lock()
	w, ok := s.workers[name]
	if !ok {
		s.mu.Unlock()
		return nil, ErrNotFound
	}
	now := time.Now().UTC()
	out := make([]model.Schedule, len(schedules))
	crons := make([]string, 0, len(schedules))
	for i, sc := range schedules {
		if sc.CreatedOn.IsZero() {
			sc.CreatedOn = now
		}
		out[i] = sc
		if sc.Cron != "" {
			crons = append(crons, sc.Cron)
		}
	}
	w.Schedules = out
	w.UpdatedAt = now
	ns := w.Namespace
	s.mu.Unlock()

	if s.rpc != nil && s.rpc.Configured() {
		_ = s.rpc.CronUpsert(ctx, name, ns, crons)
	}
	return out, nil
}

func (s *MemoryStore) DeleteWorker(ctx context.Context, name string) error {
	s.mu.Lock()
	w, ok := s.workers[name]
	ns := s.cfg.WorkersNamespace
	var deletedCopy *model.Worker
	if ok {
		ns = w.Namespace
		deletedCopy = cloneWorker(w, nil)
		delete(s.workers, name)
		delete(s.secrets, name)
	}
	s.mu.Unlock()

	if s.rpc != nil && s.rpc.Configured() {
		_ = s.rpc.RouteDelete(ctx, name, ns)
		if deletedCopy != nil {
			PublishWorkerVersionToRPC(ctx, s.rpc, s.cfg.POPID, deletedCopy, true)
		}
	}
	return nil
}

func (s *MemoryStore) ListSecrets(_ context.Context, workerName string) ([]string, error) {
	s.mu.RLock()
	defer s.mu.RUnlock()
	if _, ok := s.workers[workerName]; !ok {
		return nil, ErrNotFound
	}
	m := s.secrets[workerName]
	names := make([]string, 0, len(m))
	for k := range m {
		names = append(names, k)
	}
	sort.Strings(names)
	return names, nil
}

func (s *MemoryStore) PutSecret(_ context.Context, workerName, key, value string) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	w, ok := s.workers[workerName]
	if !ok {
		return ErrNotFound
	}
	if s.secrets[workerName] == nil {
		s.secrets[workerName] = make(map[string]string)
	}
	s.secrets[workerName][key] = value
	ensureSecretBinding(w, key)
	w.UpdatedAt = time.Now().UTC()
	return nil
}

func (s *MemoryStore) DeleteSecret(_ context.Context, workerName, key string) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	w, ok := s.workers[workerName]
	if !ok {
		return ErrNotFound
	}
	delete(s.secrets[workerName], key)
	removeSecretBinding(w, key)
	w.UpdatedAt = time.Now().UTC()
	return nil
}

func (s *MemoryStore) PatchSecretsBulk(_ context.Context, workerName string, patch map[string]*string) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	w, ok := s.workers[workerName]
	if !ok {
		return ErrNotFound
	}
	if s.secrets[workerName] == nil {
		s.secrets[workerName] = make(map[string]string)
	}
	for k, val := range patch {
		if val == nil {
			delete(s.secrets[workerName], k)
			removeSecretBinding(w, k)
		} else {
			s.secrets[workerName][k] = *val
			ensureSecretBinding(w, k)
		}
	}
	w.UpdatedAt = time.Now().UTC()
	return nil
}

func (s *MemoryStore) ListCustomBindings(_ context.Context) ([]*model.CustomBinding, error) {
	s.mu.RLock()
	defer s.mu.RUnlock()
	out := make([]*model.CustomBinding, 0, len(s.bindings))
	for _, b := range s.bindings {
		cp := *b
		out = append(out, &cp)
	}
	sort.Slice(out, func(i, j int) bool { return out[i].Name < out[j].Name })
	return out, nil
}

func (s *MemoryStore) GetCustomBinding(_ context.Context, nameOrType string) (*model.CustomBinding, error) {
	s.mu.RLock()
	defer s.mu.RUnlock()
	if b, ok := s.bindings[nameOrType]; ok {
		cp := *b
		return &cp, nil
	}
	for _, b := range s.bindings {
		if b.BindingType == nameOrType {
			cp := *b
			return &cp, nil
		}
	}
	return nil, ErrNotFound
}

func (s *MemoryStore) UpsertCustomBinding(ctx context.Context, cb *model.CustomBinding) (*model.CustomBinding, error) {
	s.mu.Lock()
	cp := *cb
	if cp.Namespace == "" {
		cp.Namespace = s.cfg.WorkersNamespace
	}
	if cp.Methods == nil {
		cp.Methods = []string{}
	}
	if cp.TimeoutMs <= 0 {
		cp.TimeoutMs = 5000
	}
	cp.Registered = true
	cp.Phase = "Ready"
	cp.Message = "Registered"
	s.bindings[cp.Name] = &cp
	s.mu.Unlock()

	if s.rpc != nil && s.rpc.Configured() {
		if err := s.rpc.BindingRegister(ctx, cp); err == nil {
			s.mu.Lock()
			if stored, ok := s.bindings[cp.Name]; ok {
				stored.Message = "Synced to Erlang RPC"
			}
			s.mu.Unlock()
		}
	}
	return &cp, nil
}

func (s *MemoryStore) DeleteCustomBinding(ctx context.Context, name string) error {
	s.mu.Lock()
	cb, ok := s.bindings[name]
	if !ok {
		s.mu.Unlock()
		return ErrNotFound
	}
	delete(s.bindings, name)
	s.mu.Unlock()

	if s.rpc != nil && s.rpc.Configured() {
		_ = s.rpc.BindingUnregister(ctx, cb.BindingType, cb.Namespace)
	}
	return nil
}

func (s *MemoryStore) CreateTailSession(_ context.Context, session model.TailSession) (*model.TailSession, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	s.tailSessions[session.ID] = session
	cp := session
	return &cp, nil
}

func (s *MemoryStore) GetTailSession(_ context.Context, id string) (*model.TailSession, error) {
	s.mu.RLock()
	defer s.mu.RUnlock()
	sess, ok := s.tailSessions[id]
	if !ok {
		return nil, ErrNotFound
	}
	cp := sess
	return &cp, nil
}

func (s *MemoryStore) DeleteTailSession(_ context.Context, id string) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	delete(s.tailSessions, id)
	return nil
}

func (s *MemoryStore) PublishLocalTail(workerName string, event json.RawMessage) {
	s.tailHub.Publish(workerName, event)
}

func (s *MemoryStore) LocalTailHistory(workerName string, limit int) []json.RawMessage {
	return s.tailHub.History(workerName, limit)
}

func (s *MemoryStore) SubscribeLocalTail(ctx context.Context, workerName string) <-chan json.RawMessage {
	return s.tailHub.Subscribe(ctx, workerName)
}

// SetWorkerServiceURL allows tests or standalone runners to point a worker at a local HTTP upstream.
func (s *MemoryStore) SetWorkerServiceURL(name, serviceURL string) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if w, ok := s.workers[name]; ok {
		w.ServiceURL = serviceURL
	}
}

func (s *MemoryStore) syncRouteToRPC(ctx context.Context, w *model.Worker) {
	if s.rpc == nil || !s.rpc.Configured() || w == nil {
		return
	}
	_ = s.rpc.RouteUpsert(ctx, model.Route{
		Worker:     w.Name,
		Namespace:  w.Namespace,
		AccountID:  w.AccountID,
		ServiceURL: w.ServiceURL,
		PublicURL:  w.PublicURL,
		VersionID:  w.ActiveVersionID,
		Ready:      w.Phase == "Ready",
	})
}

func ensureSecretBinding(w *model.Worker, key string) {
	for _, b := range w.Bindings {
		if b.Name == key && b.Type == "secret_text" {
			return
		}
	}
	w.Bindings = append(w.Bindings, model.Binding{Name: key, Type: "secret_text"})
}

func removeSecretBinding(w *model.Worker, key string) {
	filtered := make([]model.Binding, 0, len(w.Bindings))
	for _, b := range w.Bindings {
		if b.Name == key && b.Type == "secret_text" {
			continue
		}
		filtered = append(filtered, b)
	}
	w.Bindings = filtered
}

func cloneWorker(w *model.Worker, secrets map[string]string) *model.Worker {
	cp := *w
	cp.CompatibilityFlags = nonNilStrings(w.CompatibilityFlags)
	cp.Modules = cloneModules(w.Modules)
	cp.Bindings = make([]model.Binding, len(w.Bindings))
	copy(cp.Bindings, w.Bindings)
	cp.Versions = make([]model.WorkerVersion, len(w.Versions))
	copy(cp.Versions, w.Versions)
	cp.Deployments = make([]model.WorkerDeployment, len(w.Deployments))
	copy(cp.Deployments, w.Deployments)
	cp.SecretNames = make([]string, 0, len(secrets))
	for k := range secrets {
		cp.SecretNames = append(cp.SecretNames, k)
	}
	sort.Strings(cp.SecretNames)
	return &cp
}

func cloneModules(mods []model.Module) []model.Module {
	out := make([]model.Module, len(mods))
	for i, m := range mods {
		cp := m
		if len(m.Content) > 0 {
			cp.Content = make([]byte, len(m.Content))
			copy(cp.Content, m.Content)
		}
		if !cp.IsBinary() && cp.Text == "" && len(cp.Content) > 0 {
			cp.Text = string(cp.Content)
		}
		out[i] = cp
	}
	return out
}

func cloneStringMap(in map[string]string) map[string]string {
	out := make(map[string]string, len(in))
	for k, v := range in {
		out[k] = v
	}
	return out
}

func nonNilStrings(in []string) []string {
	if in == nil {
		return []string{}
	}
	out := make([]string, len(in))
	copy(out, in)
	return out
}

func nonEmpty(a, b string) string {
	if a != "" {
		return a
	}
	return b
}
