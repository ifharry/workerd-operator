package store

import (
	"context"
	"encoding/json"
	"fmt"
	"sort"
	"strings"
	"sync"
	"time"

	corev1 "k8s.io/api/core/v1"
	apierrors "k8s.io/apimachinery/pkg/api/errors"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/apis/meta/v1/unstructured"
	"k8s.io/apimachinery/pkg/runtime/schema"
	"k8s.io/client-go/dynamic"
	"k8s.io/client-go/kubernetes"
	"k8s.io/client-go/rest"
	"k8s.io/client-go/tools/clientcmd"

	"github.com/ifharry/workerd-operator/api/internal/config"
	"github.com/ifharry/workerd-operator/api/internal/model"
	"github.com/ifharry/workerd-operator/api/internal/rpcclient"
)

var (
	workerGVR = schema.GroupVersionResource{
		Group:    "workerd.io",
		Version:  "v1alpha1",
		Resource: "workers",
	}
	customBindingGVR = schema.GroupVersionResource{
		Group:    "workerd.io",
		Version:  "v1alpha1",
		Resource: "custombindings",
	}
)

const (
	annModuleTypes   = "workerd.io/module-types"
	annModuleFiles   = "workerd.io/module-files"
	annVersions      = "workerd.io/versions"
	annDeployments   = "workerd.io/deployments"
	annSettings      = "workerd.io/script-settings"
	annSchedules     = "workerd.io/schedules"
	annMigrations    = "workerd.io/migrations"
	annUnsafeMeta    = "workerd.io/unsafe-metadata"
	annTag           = "workerd.io/tag"
	maxStoredHistory = 20
)

// K8sStore implements Store using Kubernetes dynamic client (Worker & CustomBinding CRDs)
// plus ConfigMaps (bundles) and Secrets (worker secrets) per docs/PROTOCOL.md.
type K8sStore struct {
	cfg       config.Config
	dyn       dynamic.Interface
	clients   kubernetes.Interface
	rpc       *rpcclient.Client
	tailHub   *TailHub
	resources *ResourceRegistry

	mu           sync.RWMutex
	subdomain    string
	tailSessions map[string]model.TailSession
	// Staged version modules awaiting deployment promotion via POST /deployments.
	stagedModules map[string]map[string][]model.Module
}

// NewK8sStore initializes a Kubernetes-backed Store using in-cluster config or default kubeconfig.
func NewK8sStore(cfg config.Config, rpc *rpcclient.Client) (*K8sStore, error) {
	restCfg, err := rest.InClusterConfig()
	if err != nil {
		loadingRules := clientcmd.NewDefaultClientConfigLoadingRules()
		clientCfg := clientcmd.NewNonInteractiveDeferredLoadingClientConfig(loadingRules, &clientcmd.ConfigOverrides{})
		restCfg, err = clientCfg.ClientConfig()
		if err != nil {
			return nil, fmt.Errorf("load kubernetes config: %w", err)
		}
	}
	dyn, err := dynamic.NewForConfig(restCfg)
	if err != nil {
		return nil, fmt.Errorf("create k8s dynamic client: %w", err)
	}
	clients, err := kubernetes.NewForConfig(restCfg)
	if err != nil {
		return nil, fmt.Errorf("create k8s typed client: %w", err)
	}
	return NewK8sStoreWithClients(cfg, dyn, clients, rpc), nil
}

// NewK8sStoreWithClients constructs a K8sStore with injected Kubernetes clients (useful for testing).
func NewK8sStoreWithClients(cfg config.Config, dyn dynamic.Interface, clients kubernetes.Interface, rpc *rpcclient.Client) *K8sStore {
	return &K8sStore{
		cfg:           cfg,
		dyn:           dyn,
		clients:       clients,
		rpc:           rpc,
		tailHub:       NewTailHub(200),
		resources:     NewResourceRegistry(),
		subdomain:     cfg.Subdomain,
		tailSessions:  make(map[string]model.TailSession),
		stagedModules: make(map[string]map[string][]model.Module),
	}
}

func (s *K8sStore) BackendMode() string { return "k8s" }

func (s *K8sStore) Resources() *ResourceRegistry { return s.resources }

func (s *K8sStore) GetSubdomain(_ context.Context) (string, error) {
	s.mu.RLock()
	defer s.mu.RUnlock()
	return s.subdomain, nil
}

func (s *K8sStore) SetSubdomain(_ context.Context, subdomain string) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	s.subdomain = subdomain
	return nil
}

func (s *K8sStore) ListWorkers(ctx context.Context) ([]*model.Worker, error) {
	list, err := s.dyn.Resource(workerGVR).Namespace(s.cfg.WorkersNamespace).List(ctx, metav1.ListOptions{})
	if err != nil {
		return nil, fmt.Errorf("list Worker CRs: %w", err)
	}
	out := make([]*model.Worker, 0, len(list.Items))
	for i := range list.Items {
		w := s.workerFromUnstructured(&list.Items[i])
		if secrets, err := s.readSecretMap(ctx, w.Name); err == nil {
			w.SecretNames = sortedKeys(secrets)
		}
		out = append(out, w)
	}
	sort.Slice(out, func(i, j int) bool { return out[i].Name < out[j].Name })
	return out, nil
}

func (s *K8sStore) GetWorker(ctx context.Context, name string) (*model.Worker, error) {
	u, err := s.dyn.Resource(workerGVR).Namespace(s.cfg.WorkersNamespace).Get(ctx, name, metav1.GetOptions{})
	if err != nil {
		if apierrors.IsNotFound(err) {
			return nil, ErrNotFound
		}
		return nil, fmt.Errorf("get Worker CR %s: %w", name, err)
	}
	w := s.workerFromUnstructured(u)
	if mods, err := s.readBundleConfigMap(ctx, name); err == nil && len(mods) > 0 {
		w.Modules = mods
	}
	if secrets, err := s.readSecretMap(ctx, name); err == nil {
		w.SecretNames = sortedKeys(secrets)
	}
	return w, nil
}

func (s *K8sStore) PutWorkerScript(ctx context.Context, req UploadRequest) (*model.Worker, *model.WorkerVersion, *model.WorkerDeployment, error) {
	now := time.Now().UTC()
	existing, err := s.GetWorker(ctx, req.Name)
	if err != nil && err != ErrNotFound {
		return nil, nil, nil, err
	}
	existingSecrets, _ := s.readSecretMap(ctx, req.Name)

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
	source := nonEmpty(req.Source, "wrangler")
	authorEmail := nonEmpty(req.AuthorEmail, s.cfg.UserEmail)
	compatDate := nonEmpty(req.CompatibilityDate, "2025-08-01")
	usageModel := nonEmpty(req.UsageModel, "standard")
	format := nonEmpty(req.Format, "esm")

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

	// 1. Upsert bundle ConfigMap (worker-bundle-<name>)
	bundleCMName := "worker-bundle-" + req.Name
	if err := s.upsertBundleConfigMap(ctx, bundleCMName, req.Name, req.Modules); err != nil {
		return nil, nil, nil, err
	}

	// 2. Upsert secrets Secret (worker-secrets-<name>)
	secretName := "worker-secrets-" + req.Name
	if err := s.upsertSecretMap(ctx, secretName, req.Name, updatedSecrets); err != nil {
		return nil, nil, nil, err
	}

	w := existing
	if w == nil {
		w = &model.Worker{
			Name:        req.Name,
			Namespace:   s.cfg.WorkersNamespace,
			AccountID:   nonEmpty(req.AccountID, s.cfg.AccountID),
			Tag:         strings.ReplaceAll(NewUUID(), "-", ""),
			Phase:       "Deploying",
			Placement:   "off",
			Scaling:     model.DefaultIsolateScalingConfig(),
			Subdomain:   model.SubdomainSettings{Enabled: true, PreviewsEnabled: true},
			Settings:    model.ScriptSettings{TailConsumers: []map[string]any{}, Tags: []string{}},
			TailEnabled: true,
			CreatedAt:   now,
		}
	}

	annotations := cloneStringMap(req.Annotations)
	if annotations["workers/triggered_by"] == "" {
		annotations["workers/triggered_by"] = "upload"
	}
	annotations["workers/last_deployed_from"] = "wrangler"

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
		UsageModel:         usageModel,
		Limits:             req.Limits,
		Annotations:        annotations,
		Bindings:           mergedBindings,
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

	w.ETag = etag
	w.Format = format
	w.MainModule = req.MainModule
	w.CompatibilityDate = compatDate
	w.CompatibilityFlags = nonNilStrings(req.CompatibilityFlags)
	if req.Placement != "" {
		w.Placement = req.Placement
	}
	if w.Placement == "" {
		w.Placement = "off"
	}
	w.UsageModel = usageModel
	w.Limits = req.Limits
	if req.Scaling != nil {
		w.Scaling = req.Scaling.Normalized(true)
	} else if w.Scaling.MaxIsolates == 0 {
		w.Scaling = model.DefaultIsolateScalingConfig()
	}
	w.Replicas = replicas
	if req.Image != "" {
		w.Image = req.Image
	}
	w.PublicURL = s.cfg.WorkerPublicURL(req.Name)
	w.ActiveVersionID = verID
	w.Modules = cloneModules(req.Modules)
	w.Bindings = mergedBindings
	w.SecretNames = sortedKeys(updatedSecrets)
	w.Annotations = annotations
	if len(req.CustomDomains) > 0 {
		for _, dom := range req.CustomDomains {
			if norm, err := NormalizeHostname(dom.Hostname); err == nil {
				dom.Hostname = norm
				dom.WorkerName = req.Name
				if dom.ID == "" {
					dom.ID = "dom-" + strings.ReplaceAll(NewUUID(), "-", "")[:12]
				}
				if dom.ZoneName == "" {
					dom.ZoneName = inferZoneFromHostOrPattern(norm)
				}
				if dom.Status == "" {
					dom.Status = "active"
				}
				if dom.CreatedAt.IsZero() {
					dom.CreatedAt = now
				}
				upsertDomainSlice(&w.CustomDomains, dom)
			}
		}
	}
	if len(req.Routes) > 0 {
		for _, rt := range req.Routes {
			if norm, err := NormalizeRoutePattern(rt.Pattern); err == nil {
				rt.Pattern = norm
				rt.WorkerName = req.Name
				if rt.ID == "" {
					rt.ID = "rt-" + strings.ReplaceAll(NewUUID(), "-", "")[:12]
				}
				if rt.ZoneName == "" {
					rt.ZoneName = inferZoneFromHostOrPattern(norm)
				}
				if rt.Priority == 0 {
					rt.Priority = 100
				}
				if rt.CreatedAt.IsZero() {
					rt.CreatedAt = now
				}
				upsertRouteSlice(&w.Routes, rt)
			}
		}
	}
	if len(req.Crons) > 0 {
		scheds := make([]model.Schedule, 0, len(req.Crons))
		for _, c := range req.Crons {
			if strings.TrimSpace(c) != "" {
				scheds = append(scheds, model.Schedule{Cron: strings.TrimSpace(c), CreatedOn: now})
			}
		}
		w.Schedules = scheds
	}
	if req.Migrations != nil {
		w.Migrations = req.Migrations
	}
	w.SourcePOP = s.cfg.POPID
	if len(req.UnsafeMetadata) > 0 {
		w.UnsafeMetadata = req.UnsafeMetadata
	}
	if req.Logpush != nil {
		w.Settings.Logpush = *req.Logpush
	}
	if req.TailConsumers != nil {
		w.Settings.TailConsumers = req.TailConsumers
	}
	if req.Observability != nil {
		w.Settings.Observability = req.Observability
	}
	if req.Tags != nil {
		w.Settings.Tags = req.Tags
	}
	w.Versions = trimVersions(append(w.Versions, ver))
	w.Deployments = trimDeployments(append([]model.WorkerDeployment{dep}, w.Deployments...))
	w.UpdatedAt = now

	if err := s.upsertWorkerCR(ctx, w, bundleCMName, secretName); err != nil {
		return nil, nil, nil, err
	}
	s.resources.TrackBindings(w.Name, w.Bindings)
	s.syncTriggersAndScalingToRPC(ctx, w)
	PublishWorkerVersionToRPC(ctx, s.rpc, s.cfg.POPID, w, false)
	return w, &ver, &dep, nil
}

func (s *K8sStore) CreateVersion(ctx context.Context, name string, req UploadRequest) (*model.WorkerVersion, error) {
	w, err := s.GetWorker(ctx, name)
	if err != nil {
		return nil, err
	}
	existingSecrets, _ := s.readSecretMap(ctx, name)
	mergedBindings, updatedSecrets := MergeBindings(w.Bindings, existingSecrets, req.Bindings, req.KeepBindings)
	if err := s.upsertSecretMap(ctx, "worker-secrets-"+name, name, updatedSecrets); err != nil {
		return nil, err
	}

	now := time.Now().UTC()
	etag := req.RawETag
	if etag == "" {
		etag = ComputeModulesETag(req.MainModule, req.Modules)
	}
	verID := NewUUID()
	annotations := cloneStringMap(req.Annotations)
	if annotations["workers/triggered_by"] == "" {
		annotations["workers/triggered_by"] = "upload"
	}

	ver := model.WorkerVersion{
		ID:                 verID,
		Number:             len(w.Versions) + 1,
		CreatedOn:          now,
		ModifiedOn:         now,
		Source:             nonEmpty(req.Source, "wrangler"),
		AuthorID:           "usr-workerd",
		AuthorEmail:        nonEmpty(req.AuthorEmail, s.cfg.UserEmail),
		ETag:               etag,
		Format:             nonEmpty(req.Format, nonEmpty(w.Format, "esm")),
		MainModule:         req.MainModule,
		CompatibilityDate:  nonEmpty(req.CompatibilityDate, nonEmpty(w.CompatibilityDate, "2025-08-01")),
		CompatibilityFlags: nonNilStrings(req.CompatibilityFlags),
		UsageModel:         nonEmpty(req.UsageModel, "standard"),
		Limits:             req.Limits,
		Annotations:        annotations,
		Bindings:           mergedBindings,
		StartupTimeMs:      3,
	}

	if hRep, hImg := ExtractOperatorHints(req.UnsafeMetadata); hRep > 0 || hImg != "" {
		if hRep > 0 {
			w.Replicas = hRep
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

	// Stage modules so CreateDeployment writes them into the bundle ConfigMap.
	s.mu.Lock()
	if s.stagedModules[name] == nil {
		s.stagedModules[name] = make(map[string][]model.Module)
	}
	s.stagedModules[name][verID] = cloneModules(req.Modules)
	s.mu.Unlock()

	w.Versions = trimVersions(append(w.Versions, ver))
	w.UpdatedAt = now
	if err := s.upsertWorkerCR(ctx, w, "worker-bundle-"+name, "worker-secrets-"+name); err != nil {
		return nil, err
	}
	return &ver, nil
}

func (s *K8sStore) ListVersions(ctx context.Context, name string) ([]model.WorkerVersion, error) {
	w, err := s.GetWorker(ctx, name)
	if err != nil {
		return nil, err
	}
	if w.Versions == nil {
		return []model.WorkerVersion{}, nil
	}
	return w.Versions, nil
}

func (s *K8sStore) GetVersion(ctx context.Context, name, versionID string) (*model.WorkerVersion, error) {
	w, err := s.GetWorker(ctx, name)
	if err != nil {
		return nil, err
	}
	for _, v := range w.Versions {
		if v.ID == versionID {
			cp := v
			return &cp, nil
		}
	}
	return nil, ErrNotFound
}

func (s *K8sStore) CreateDeployment(ctx context.Context, name string, strategy string, versions []model.DeploymentVersion, annotations map[string]string, authorEmail string) (*model.WorkerDeployment, error) {
	w, err := s.GetWorker(ctx, name)
	if err != nil {
		return nil, err
	}
	now := time.Now().UTC()
	dep := model.WorkerDeployment{
		ID:          NewUUID(),
		Source:      "wrangler",
		Strategy:    nonEmpty(strategy, "percentage"),
		AuthorEmail: nonEmpty(authorEmail, s.cfg.UserEmail),
		CreatedOn:   now,
		Annotations: cloneStringMap(annotations),
		Versions:    versions,
	}

	bundleCMName := "worker-bundle-" + name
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
				break
			}
		}
		s.mu.Lock()
		staged := s.stagedModules[name][primary.VersionID]
		delete(s.stagedModules[name], primary.VersionID)
		s.mu.Unlock()
		if len(staged) > 0 {
			if err := s.upsertBundleConfigMap(ctx, bundleCMName, name, staged); err != nil {
				return nil, err
			}
		}
	}

	w.Deployments = trimDeployments(append([]model.WorkerDeployment{dep}, w.Deployments...))
	w.UpdatedAt = now
	if err := s.upsertWorkerCR(ctx, w, bundleCMName, "worker-secrets-"+name); err != nil {
		return nil, err
	}
	s.resources.TrackBindings(w.Name, w.Bindings)
	if mods, err := s.readBundleConfigMap(ctx, name); err == nil && len(mods) > 0 {
		w.Modules = mods
	}
	PublishWorkerVersionToRPC(ctx, s.rpc, s.cfg.POPID, w, false)
	return &dep, nil
}

func (s *K8sStore) ListDeployments(ctx context.Context, name string) ([]model.WorkerDeployment, error) {
	w, err := s.GetWorker(ctx, name)
	if err != nil {
		return nil, err
	}
	if w.Deployments == nil {
		return []model.WorkerDeployment{}, nil
	}
	return w.Deployments, nil
}

func (s *K8sStore) UpdateScriptSettings(ctx context.Context, name string, settings model.ScriptSettings) (*model.ScriptSettings, error) {
	w, err := s.GetWorker(ctx, name)
	if err != nil {
		return nil, err
	}
	if settings.TailConsumers == nil {
		settings.TailConsumers = []map[string]any{}
	}
	if settings.Tags == nil {
		settings.Tags = []string{}
	}
	w.Settings = settings
	w.UpdatedAt = time.Now().UTC()
	if err := s.upsertWorkerCR(ctx, w, "worker-bundle-"+name, "worker-secrets-"+name); err != nil {
		return nil, err
	}
	cp := w.Settings
	return &cp, nil
}

func (s *K8sStore) UpdateWorkerSettings(ctx context.Context, name string, patch model.WorkerSettingsPatch) (*model.Worker, error) {
	w, err := s.GetWorker(ctx, name)
	if err != nil {
		return nil, err
	}
	applyWorkerSettingsPatch(w, patch)
	if err := s.upsertWorkerCR(ctx, w, "worker-bundle-"+name, "worker-secrets-"+name); err != nil {
		return nil, err
	}
	return w, nil
}

func (s *K8sStore) UpdateWorkerScaling(ctx context.Context, name string, scaling model.IsolateScalingConfig, hasExplicitMin bool) (*model.IsolateScalingConfig, error) {
	w, err := s.GetWorker(ctx, name)
	if err != nil {
		return nil, err
	}
	norm := scaling.Normalized(hasExplicitMin)
	w.Scaling = norm
	if norm.MinIsolates > 0 && w.Replicas < norm.MinIsolates {
		w.Replicas = norm.MinIsolates
	}
	if norm.MaxIsolates > 0 && w.Replicas > norm.MaxIsolates {
		w.Replicas = norm.MaxIsolates
	}
	w.UpdatedAt = time.Now().UTC()
	if err := s.upsertWorkerCR(ctx, w, "worker-bundle-"+name, "worker-secrets-"+name); err != nil {
		return nil, err
	}
	if s.rpc != nil && s.rpc.Configured() {
		_ = s.rpc.ScalingSetPolicy(ctx, name, norm)
	}
	cp := norm
	return &cp, nil
}

func (s *K8sStore) UpdateWorkerBindings(ctx context.Context, name string, bindings []model.Binding) ([]model.Binding, error) {
	w, err := s.GetWorker(ctx, name)
	if err != nil {
		return nil, err
	}
	existingSecrets, _ := s.readSecretMap(ctx, name)
	merged, updatedSecrets := MergeBindings(w.Bindings, existingSecrets, bindings, nil)
	if err := s.upsertSecretMap(ctx, "worker-secrets-"+name, name, updatedSecrets); err != nil {
		return nil, err
	}
	w.Bindings = merged
	w.SecretNames = sortedKeys(updatedSecrets)
	w.UpdatedAt = time.Now().UTC()
	if err := s.upsertWorkerCR(ctx, w, "worker-bundle-"+name, "worker-secrets-"+name); err != nil {
		return nil, err
	}
	s.resources.TrackBindings(w.Name, w.Bindings)
	PublishWorkerVersionToRPC(ctx, s.rpc, s.cfg.POPID, w, false)
	return merged, nil
}

func (s *K8sStore) RollbackDeployment(ctx context.Context, name, versionID, message, authorEmail string) (*model.Worker, *model.WorkerDeployment, error) {
	w, err := s.GetWorker(ctx, name)
	if err != nil {
		return nil, nil, err
	}
	found := false
	for _, v := range w.Versions {
		if v.ID == versionID {
			found = true
			break
		}
	}
	if !found {
		return nil, nil, ErrNotFound
	}
	ann := map[string]string{"workers/triggered_by": "rollback"}
	if strings.TrimSpace(message) != "" {
		ann["workers/message"] = strings.TrimSpace(message)
	}
	dep, err := s.CreateDeployment(ctx, name, "percentage", []model.DeploymentVersion{{VersionID: versionID, Percentage: 100}}, ann, authorEmail)
	if err != nil {
		return nil, nil, err
	}
	updated, err := s.GetWorker(ctx, name)
	if err != nil {
		return nil, nil, err
	}
	return updated, dep, nil
}

func (s *K8sStore) ListCustomDomains(ctx context.Context, workerName string) ([]model.CustomDomain, error) {
	out := make([]model.CustomDomain, 0)
	if workerName != "" {
		w, err := s.GetWorker(ctx, workerName)
		if err != nil {
			return nil, err
		}
		out = append(out, w.CustomDomains...)
	} else {
		workers, err := s.ListWorkers(ctx)
		if err != nil {
			return nil, err
		}
		for _, w := range workers {
			out = append(out, w.CustomDomains...)
		}
	}
	sort.Slice(out, func(i, j int) bool { return out[i].Hostname < out[j].Hostname })
	return out, nil
}

func (s *K8sStore) AddCustomDomain(ctx context.Context, dom model.CustomDomain) (*model.CustomDomain, error) {
	host, err := NormalizeHostname(dom.Hostname)
	if err != nil {
		return nil, err
	}
	w, err := s.GetWorker(ctx, dom.WorkerName)
	if err != nil {
		return nil, err
	}
	all, _ := s.ListWorkers(ctx)
	for _, other := range all {
		if other.Name == dom.WorkerName {
			continue
		}
		for i, existing := range other.CustomDomains {
			if existing.Hostname == host {
				if !dom.OverrideExistingDNS {
					return nil, ErrAlreadyExists
				}
				other.CustomDomains = append(other.CustomDomains[:i], other.CustomDomains[i+1:]...)
				_ = s.upsertWorkerCR(ctx, other, "worker-bundle-"+other.Name, "worker-secrets-"+other.Name)
				break
			}
		}
	}
	now := time.Now().UTC()
	dom.Hostname = host
	if dom.ID == "" {
		dom.ID = "dom-" + strings.ReplaceAll(NewUUID(), "-", "")[:12]
	}
	if dom.ZoneName == "" {
		dom.ZoneName = inferZoneFromHostOrPattern(host)
	}
	if dom.Status == "" {
		dom.Status = "active"
	}
	dom.CreatedAt = now
	upsertDomainSlice(&w.CustomDomains, dom)
	w.UpdatedAt = now
	if err := s.upsertWorkerCR(ctx, w, "worker-bundle-"+w.Name, "worker-secrets-"+w.Name); err != nil {
		return nil, err
	}
	if s.rpc != nil && s.rpc.Configured() {
		_ = s.rpc.DomainUpsert(ctx, dom, w.Namespace)
	}
	cp := dom
	return &cp, nil
}

func (s *K8sStore) DeleteCustomDomain(ctx context.Context, workerName, hostnameOrID string) error {
	target := strings.ToLower(strings.TrimSpace(hostnameOrID))
	var workers []*model.Worker
	if workerName != "" {
		w, err := s.GetWorker(ctx, workerName)
		if err != nil {
			return err
		}
		workers = []*model.Worker{w}
	} else {
		var err error
		workers, err = s.ListWorkers(ctx)
		if err != nil {
			return err
		}
	}
	for _, w := range workers {
		for i, d := range w.CustomDomains {
			if strings.EqualFold(d.Hostname, target) || strings.EqualFold(d.ID, target) {
				deletedHost := d.Hostname
				w.CustomDomains = append(w.CustomDomains[:i], w.CustomDomains[i+1:]...)
				w.UpdatedAt = time.Now().UTC()
				if err := s.upsertWorkerCR(ctx, w, "worker-bundle-"+w.Name, "worker-secrets-"+w.Name); err != nil {
					return err
				}
				if s.rpc != nil && s.rpc.Configured() {
					_ = s.rpc.DomainDelete(ctx, w.Name, deletedHost)
				}
				return nil
			}
		}
	}
	return ErrNotFound
}

func (s *K8sStore) ListCustomRoutes(ctx context.Context, workerName string) ([]model.CustomRoute, error) {
	out := make([]model.CustomRoute, 0)
	if workerName != "" {
		w, err := s.GetWorker(ctx, workerName)
		if err != nil {
			return nil, err
		}
		out = append(out, w.Routes...)
	} else {
		workers, err := s.ListWorkers(ctx)
		if err != nil {
			return nil, err
		}
		for _, w := range workers {
			out = append(out, w.Routes...)
		}
	}
	sort.Slice(out, func(i, j int) bool {
		if out[i].Priority != out[j].Priority {
			return out[i].Priority < out[j].Priority
		}
		return out[i].Pattern < out[j].Pattern
	})
	return out, nil
}

func (s *K8sStore) AddCustomRoute(ctx context.Context, rt model.CustomRoute) (*model.CustomRoute, error) {
	pat, err := NormalizeRoutePattern(rt.Pattern)
	if err != nil {
		return nil, err
	}
	w, err := s.GetWorker(ctx, rt.WorkerName)
	if err != nil {
		return nil, err
	}
	now := time.Now().UTC()
	rt.Pattern = pat
	if rt.ID == "" {
		rt.ID = "rt-" + strings.ReplaceAll(NewUUID(), "-", "")[:12]
	}
	if rt.ZoneName == "" {
		rt.ZoneName = inferZoneFromHostOrPattern(pat)
	}
	if rt.Priority == 0 {
		rt.Priority = 100
	}
	rt.CreatedAt = now
	upsertRouteSlice(&w.Routes, rt)
	w.UpdatedAt = now
	if err := s.upsertWorkerCR(ctx, w, "worker-bundle-"+w.Name, "worker-secrets-"+w.Name); err != nil {
		return nil, err
	}
	if s.rpc != nil && s.rpc.Configured() {
		_ = s.rpc.RoutePatternUpsert(ctx, rt, w.Namespace)
	}
	cp := rt
	return &cp, nil
}

func (s *K8sStore) DeleteCustomRoute(ctx context.Context, workerName, idOrPattern string) error {
	target := strings.TrimSpace(idOrPattern)
	var workers []*model.Worker
	if workerName != "" {
		w, err := s.GetWorker(ctx, workerName)
		if err != nil {
			return err
		}
		workers = []*model.Worker{w}
	} else {
		var err error
		workers, err = s.ListWorkers(ctx)
		if err != nil {
			return err
		}
	}
	for _, w := range workers {
		for i, rt := range w.Routes {
			if rt.ID == target || strings.EqualFold(rt.Pattern, target) {
				deletedID, deletedPattern := rt.ID, rt.Pattern
				w.Routes = append(w.Routes[:i], w.Routes[i+1:]...)
				w.UpdatedAt = time.Now().UTC()
				if err := s.upsertWorkerCR(ctx, w, "worker-bundle-"+w.Name, "worker-secrets-"+w.Name); err != nil {
					return err
				}
				if s.rpc != nil && s.rpc.Configured() {
					_ = s.rpc.RoutePatternDelete(ctx, w.Name, deletedID, deletedPattern)
				}
				return nil
			}
		}
	}
	return ErrNotFound
}

func (s *K8sStore) syncTriggersAndScalingToRPC(ctx context.Context, w *model.Worker) {
	if s.rpc == nil || !s.rpc.Configured() || w == nil {
		return
	}
	if w.Scaling.MaxIsolates > 0 {
		_ = s.rpc.ScalingSetPolicy(ctx, w.Name, w.Scaling)
	}
	for _, dom := range w.CustomDomains {
		_ = s.rpc.DomainUpsert(ctx, dom, w.Namespace)
	}
	for _, rt := range w.Routes {
		_ = s.rpc.RoutePatternUpsert(ctx, rt, w.Namespace)
	}
	if len(w.Schedules) > 0 {
		crons := make([]string, 0, len(w.Schedules))
		for _, sc := range w.Schedules {
			if sc.Cron != "" {
				crons = append(crons, sc.Cron)
			}
		}
		_ = s.rpc.CronUpsert(ctx, w.Name, w.Namespace, crons)
	}
}

func (s *K8sStore) UpdateWorkerSubdomain(ctx context.Context, name string, sub model.SubdomainSettings) (*model.SubdomainSettings, error) {
	w, err := s.GetWorker(ctx, name)
	if err != nil {
		return nil, err
	}
	w.Subdomain = sub
	w.UpdatedAt = time.Now().UTC()
	if err := s.upsertWorkerCR(ctx, w, "worker-bundle-"+name, "worker-secrets-"+name); err != nil {
		return nil, err
	}
	cp := w.Subdomain
	return &cp, nil
}

func (s *K8sStore) UpdateSchedules(ctx context.Context, name string, schedules []model.Schedule) ([]model.Schedule, error) {
	w, err := s.GetWorker(ctx, name)
	if err != nil {
		return nil, err
	}
	now := time.Now().UTC()
	for i := range schedules {
		if schedules[i].CreatedOn.IsZero() {
			schedules[i].CreatedOn = now
		}
	}
	w.Schedules = schedules
	w.UpdatedAt = now
	if err := s.upsertWorkerCR(ctx, w, "worker-bundle-"+name, "worker-secrets-"+name); err != nil {
		return nil, err
	}
	crons := make([]string, 0, len(schedules))
	for _, sc := range schedules {
		if sc.Cron != "" {
			crons = append(crons, sc.Cron)
		}
	}
	if s.rpc != nil && s.rpc.Configured() {
		_ = s.rpc.CronUpsert(ctx, name, w.Namespace, crons)
	}
	return schedules, nil
}

func (s *K8sStore) DeleteWorker(ctx context.Context, name string) error {
	ns := s.cfg.WorkersNamespace
	existing, _ := s.GetWorker(ctx, name)
	err := s.dyn.Resource(workerGVR).Namespace(ns).Delete(ctx, name, metav1.DeleteOptions{})
	if err != nil && !apierrors.IsNotFound(err) {
		return fmt.Errorf("delete Worker CR %s: %w", name, err)
	}
	_ = s.clients.CoreV1().ConfigMaps(ns).Delete(ctx, "worker-bundle-"+name, metav1.DeleteOptions{})
	_ = s.clients.CoreV1().Secrets(ns).Delete(ctx, "worker-secrets-"+name, metav1.DeleteOptions{})
	if existing != nil {
		PublishWorkerVersionToRPC(ctx, s.rpc, s.cfg.POPID, existing, true)
	}
	return nil
}

func (s *K8sStore) ListSecrets(ctx context.Context, workerName string) ([]string, error) {
	if _, err := s.GetWorker(ctx, workerName); err != nil {
		return nil, err
	}
	secrets, err := s.readSecretMap(ctx, workerName)
	if err != nil {
		return []string{}, nil
	}
	return sortedKeys(secrets), nil
}

func (s *K8sStore) PutSecret(ctx context.Context, workerName, key, value string) error {
	w, err := s.GetWorker(ctx, workerName)
	if err != nil {
		return err
	}
	secrets, _ := s.readSecretMap(ctx, workerName)
	if secrets == nil {
		secrets = make(map[string]string)
	}
	secrets[key] = value
	if err := s.upsertSecretMap(ctx, "worker-secrets-"+workerName, workerName, secrets); err != nil {
		return err
	}
	ensureSecretBinding(w, key)
	w.UpdatedAt = time.Now().UTC()
	return s.upsertWorkerCR(ctx, w, "worker-bundle-"+workerName, "worker-secrets-"+workerName)
}

func (s *K8sStore) DeleteSecret(ctx context.Context, workerName, key string) error {
	w, err := s.GetWorker(ctx, workerName)
	if err != nil {
		return err
	}
	secrets, _ := s.readSecretMap(ctx, workerName)
	delete(secrets, key)
	if err := s.upsertSecretMap(ctx, "worker-secrets-"+workerName, workerName, secrets); err != nil {
		return err
	}
	removeSecretBinding(w, key)
	w.UpdatedAt = time.Now().UTC()
	return s.upsertWorkerCR(ctx, w, "worker-bundle-"+workerName, "worker-secrets-"+workerName)
}

func (s *K8sStore) PatchSecretsBulk(ctx context.Context, workerName string, patch map[string]*string) error {
	w, err := s.GetWorker(ctx, workerName)
	if err != nil {
		return err
	}
	secrets, _ := s.readSecretMap(ctx, workerName)
	if secrets == nil {
		secrets = make(map[string]string)
	}
	for k, val := range patch {
		if val == nil {
			delete(secrets, k)
			removeSecretBinding(w, k)
		} else {
			secrets[k] = *val
			ensureSecretBinding(w, k)
		}
	}
	if err := s.upsertSecretMap(ctx, "worker-secrets-"+workerName, workerName, secrets); err != nil {
		return err
	}
	w.UpdatedAt = time.Now().UTC()
	return s.upsertWorkerCR(ctx, w, "worker-bundle-"+workerName, "worker-secrets-"+workerName)
}

func (s *K8sStore) ListCustomBindings(ctx context.Context) ([]*model.CustomBinding, error) {
	byKey := make(map[string]*model.CustomBinding)
	// Seed built-ins first; CRD resources with matching bindingType override/enrich them.
	for _, b := range builtinBindings(s.cfg.OperatorNamespace) {
		cb := b
		byKey[cb.BindingType] = &cb
	}

	namespaces := []string{s.cfg.OperatorNamespace}
	if s.cfg.WorkersNamespace != s.cfg.OperatorNamespace {
		namespaces = append(namespaces, s.cfg.WorkersNamespace)
	}
	for _, ns := range namespaces {
		list, err := s.dyn.Resource(customBindingGVR).Namespace(ns).List(ctx, metav1.ListOptions{})
		if err != nil {
			continue
		}
		for i := range list.Items {
			cb := customBindingFromUnstructured(&list.Items[i])
			byKey[cb.BindingType] = cb
		}
	}

	out := make([]*model.CustomBinding, 0, len(byKey))
	for _, cb := range byKey {
		out = append(out, cb)
	}
	sort.Slice(out, func(i, j int) bool { return out[i].Name < out[j].Name })
	return out, nil
}

func (s *K8sStore) GetCustomBinding(ctx context.Context, nameOrType string) (*model.CustomBinding, error) {
	all, err := s.ListCustomBindings(ctx)
	if err != nil {
		return nil, err
	}
	for _, cb := range all {
		if cb.Name == nameOrType || cb.BindingType == nameOrType {
			return cb, nil
		}
	}
	return nil, ErrNotFound
}

func (s *K8sStore) UpsertCustomBinding(ctx context.Context, cb *model.CustomBinding) (*model.CustomBinding, error) {
	ns := nonEmpty(cb.Namespace, s.cfg.WorkersNamespace)
	cb.Namespace = ns
	if cb.TimeoutMs <= 0 {
		cb.TimeoutMs = 5000
	}
	if cb.Methods == nil {
		cb.Methods = []string{}
	}

	u := customBindingToUnstructured(cb)
	res := s.dyn.Resource(customBindingGVR).Namespace(ns)
	existing, err := res.Get(ctx, cb.Name, metav1.GetOptions{})
	if err != nil {
		if !apierrors.IsNotFound(err) {
			return nil, fmt.Errorf("get CustomBinding %s: %w", cb.Name, err)
		}
		created, err := res.Create(ctx, u, metav1.CreateOptions{})
		if err != nil {
			return nil, fmt.Errorf("create CustomBinding %s: %w", cb.Name, err)
		}
		return customBindingFromUnstructured(created), nil
	}
	u.SetResourceVersion(existing.GetResourceVersion())
	updated, err := res.Update(ctx, u, metav1.UpdateOptions{})
	if err != nil {
		return nil, fmt.Errorf("update CustomBinding %s: %w", cb.Name, err)
	}
	return customBindingFromUnstructured(updated), nil
}

func (s *K8sStore) DeleteCustomBinding(ctx context.Context, name string) error {
	for _, ns := range []string{s.cfg.WorkersNamespace, s.cfg.OperatorNamespace} {
		err := s.dyn.Resource(customBindingGVR).Namespace(ns).Delete(ctx, name, metav1.DeleteOptions{})
		if err == nil {
			return nil
		}
		if !apierrors.IsNotFound(err) {
			return fmt.Errorf("delete CustomBinding %s: %w", name, err)
		}
	}
	return ErrNotFound
}

func (s *K8sStore) CreateTailSession(_ context.Context, session model.TailSession) (*model.TailSession, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	s.tailSessions[session.ID] = session
	cp := session
	return &cp, nil
}

func (s *K8sStore) GetTailSession(_ context.Context, id string) (*model.TailSession, error) {
	s.mu.RLock()
	defer s.mu.RUnlock()
	sess, ok := s.tailSessions[id]
	if !ok {
		return nil, ErrNotFound
	}
	cp := sess
	return &cp, nil
}

func (s *K8sStore) DeleteTailSession(_ context.Context, id string) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	delete(s.tailSessions, id)
	return nil
}

func (s *K8sStore) PublishLocalTail(workerName string, event json.RawMessage) {
	s.tailHub.Publish(workerName, event)
}

func (s *K8sStore) LocalTailHistory(workerName string, limit int) []json.RawMessage {
	return s.tailHub.History(workerName, limit)
}

func (s *K8sStore) SubscribeLocalTail(ctx context.Context, workerName string) <-chan json.RawMessage {
	return s.tailHub.Subscribe(ctx, workerName)
}

// --- Kubernetes Resource Conversion Helpers ---

func (s *K8sStore) upsertBundleConfigMap(ctx context.Context, cmName, workerName string, modules []model.Module) error {
	ns := s.cfg.WorkersNamespace
	data := make(map[string]string)
	binData := make(map[string][]byte)
	modTypes := make(map[string]string, len(modules))
	modFiles := make(map[string]string, len(modules))
	used := make(map[string]bool, len(modules))

	for _, m := range modules {
		safeKey := SafeModuleKey(m.Name, used)
		modTypes[m.Name] = m.Type
		modFiles[safeKey] = m.Name
		if m.IsBinary() {
			binData[safeKey] = m.Content
		} else {
			if len(m.Content) > 0 {
				data[safeKey] = string(m.Content)
			} else {
				data[safeKey] = m.Text
			}
		}
	}

	typesJSON, _ := json.Marshal(modTypes)
	filesJSON, _ := json.Marshal(modFiles)
	cm := &corev1.ConfigMap{
		ObjectMeta: metav1.ObjectMeta{
			Name:      cmName,
			Namespace: ns,
			Labels: map[string]string{
				"workerd.io/script-name": workerName,
				"workerd.io/component":   "bundle",
			},
			Annotations: map[string]string{
				annModuleTypes: string(typesJSON),
				annModuleFiles: string(filesJSON),
			},
		},
		Data:       data,
		BinaryData: binData,
	}

	cmClient := s.clients.CoreV1().ConfigMaps(ns)
	existing, err := cmClient.Get(ctx, cmName, metav1.GetOptions{})
	if err != nil {
		if !apierrors.IsNotFound(err) {
			return fmt.Errorf("get bundle ConfigMap %s: %w", cmName, err)
		}
		_, err = cmClient.Create(ctx, cm, metav1.CreateOptions{})
		return err
	}
	cm.ResourceVersion = existing.ResourceVersion
	_, err = cmClient.Update(ctx, cm, metav1.UpdateOptions{})
	return err
}

func (s *K8sStore) readBundleConfigMap(ctx context.Context, workerName string) ([]model.Module, error) {
	cm, err := s.clients.CoreV1().ConfigMaps(s.cfg.WorkersNamespace).Get(ctx, "worker-bundle-"+workerName, metav1.GetOptions{})
	if err != nil {
		return nil, err
	}
	modTypes := map[string]string{}
	modFiles := map[string]string{}
	_ = json.Unmarshal([]byte(cm.Annotations[annModuleTypes]), &modTypes)
	_ = json.Unmarshal([]byte(cm.Annotations[annModuleFiles]), &modFiles)

	var mods []model.Module
	for safeKey, text := range cm.Data {
		origName := nonEmpty(modFiles[safeKey], safeKey)
		mods = append(mods, model.Module{
			Name:    origName,
			Type:    nonEmpty(modTypes[origName], "esm"),
			Content: []byte(text),
			Text:    text,
		})
	}
	for safeKey, bin := range cm.BinaryData {
		origName := nonEmpty(modFiles[safeKey], safeKey)
		mods = append(mods, model.Module{
			Name:    origName,
			Type:    nonEmpty(modTypes[origName], "data"),
			Content: bin,
		})
	}
	sort.Slice(mods, func(i, j int) bool { return mods[i].Name < mods[j].Name })
	return mods, nil
}

func (s *K8sStore) readSecretMap(ctx context.Context, workerName string) (map[string]string, error) {
	sec, err := s.clients.CoreV1().Secrets(s.cfg.WorkersNamespace).Get(ctx, "worker-secrets-"+workerName, metav1.GetOptions{})
	if err != nil {
		return map[string]string{}, err
	}
	out := make(map[string]string, len(sec.Data))
	for k, v := range sec.Data {
		out[k] = string(v)
	}
	return out, nil
}

func (s *K8sStore) upsertSecretMap(ctx context.Context, secretName, workerName string, values map[string]string) error {
	ns := s.cfg.WorkersNamespace
	data := make(map[string][]byte, len(values))
	for k, v := range values {
		data[k] = []byte(v)
	}
	sec := &corev1.Secret{
		ObjectMeta: metav1.ObjectMeta{
			Name:      secretName,
			Namespace: ns,
			Labels: map[string]string{
				"workerd.io/script-name": workerName,
				"workerd.io/component":   "secrets",
			},
		},
		Type: corev1.SecretTypeOpaque,
		Data: data,
	}
	secClient := s.clients.CoreV1().Secrets(ns)
	existing, err := secClient.Get(ctx, secretName, metav1.GetOptions{})
	if err != nil {
		if !apierrors.IsNotFound(err) {
			return fmt.Errorf("get secrets Secret %s: %w", secretName, err)
		}
		_, err = secClient.Create(ctx, sec, metav1.CreateOptions{})
		return err
	}
	sec.ResourceVersion = existing.ResourceVersion
	_, err = secClient.Update(ctx, sec, metav1.UpdateOptions{})
	return err
}

func (s *K8sStore) upsertWorkerCR(ctx context.Context, w *model.Worker, bundleCMName, secretName string) error {
	ns := nonEmpty(w.Namespace, s.cfg.WorkersNamespace)
	u := workerToUnstructured(w, ns, bundleCMName, secretName)
	res := s.dyn.Resource(workerGVR).Namespace(ns)
	existing, err := res.Get(ctx, w.Name, metav1.GetOptions{})
	if err != nil {
		if !apierrors.IsNotFound(err) {
			return fmt.Errorf("get Worker CR %s: %w", w.Name, err)
		}
		_, err = res.Create(ctx, u, metav1.CreateOptions{})
		return err
	}
	u.SetResourceVersion(existing.GetResourceVersion())
	_, err = res.Update(ctx, u, metav1.UpdateOptions{})
	return err
}

func workerToUnstructured(w *model.Worker, ns, bundleCMName, secretName string) *unstructured.Unstructured {
	crdBindings := make([]any, 0, len(w.Bindings))
	for _, b := range w.Bindings {
		item := map[string]any{
			"name": b.Name,
			"type": b.Type,
		}
		switch b.Type {
		case "plain_text":
			item["text"] = b.Text
		case "json":
			item["json"] = string(b.JSON)
		case "secret_text", "secret_key":
			// Value lives exclusively in secretsRef Secret.
		case "kv_namespace":
			item["namespaceId"] = b.NamespaceID
		case "service":
			item["service"] = b.Service
			if b.Entrypoint != "" {
				item["entrypoint"] = b.Entrypoint
			}
			if b.Environment != "" {
				item["environment"] = b.Environment
			}
			if len(b.Props) > 0 {
				item["config"] = map[string]any{"props": b.Props}
			}
		case "r2_bucket":
			item["bucketName"] = b.BucketName
			if b.Jurisdiction != "" {
				item["config"] = map[string]any{"jurisdiction": b.Jurisdiction}
			}
		case "d1":
			item["databaseId"] = b.DatabaseID
			if b.DatabaseName != "" {
				item["databaseName"] = b.DatabaseName
			}
		case "durable_object_namespace":
			item["className"] = b.ClassName
			if b.ScriptName != "" {
				item["scriptName"] = b.ScriptName
			}
			if b.UniqueKey != "" {
				item["uniqueKey"] = b.UniqueKey
			}
			if b.EnableSQL {
				item["enableSql"] = true
			}
		case "queue":
			item["queueName"] = b.QueueName
			if b.DeliveryDelay != nil {
				item["deliveryDelay"] = int64(*b.DeliveryDelay)
			}
		case "analytics_engine":
			item["dataset"] = b.Dataset
		case "hyperdrive":
			item["id"] = b.ID
			if len(b.Config) > 0 {
				item["config"] = b.Config
			}
		case "ratelimit":
			item["namespaceId"] = b.NamespaceID
			if len(b.Simple) > 0 {
				item["simple"] = b.Simple
			}
		case "crypto_key":
			if len(b.CryptoKey) > 0 {
				item["cryptoKey"] = b.CryptoKey
			}
		case "assets":
			if b.Directory != "" {
				item["directory"] = b.Directory
			}
			if b.AssetConfigMap != "" {
				item["assetConfigMap"] = b.AssetConfigMap
			}
		case "data", "data_blob", "text_blob", "wasm_module":
			if b.Part != "" {
				item["part"] = b.Part
			}
			if b.Data != "" {
				item["data"] = b.Data
			}
			if b.Text != "" {
				item["text"] = b.Text
			}
		default:
			if len(b.Config) > 0 {
				item["config"] = b.Config
			}
		}
		crdBindings = append(crdBindings, item)
	}

	flags := make([]any, 0, len(w.CompatibilityFlags))
	for _, f := range w.CompatibilityFlags {
		flags = append(flags, f)
	}

	metaAnn := map[string]string{
		annTag: w.Tag,
	}
	if b, err := json.Marshal(w.Versions); err == nil {
		metaAnn[annVersions] = string(b)
	}
	if b, err := json.Marshal(w.Deployments); err == nil {
		metaAnn[annDeployments] = string(b)
	}
	if b, err := json.Marshal(w.Settings); err == nil {
		metaAnn[annSettings] = string(b)
	}
	if len(w.Schedules) > 0 {
		if b, err := json.Marshal(w.Schedules); err == nil {
			metaAnn[annSchedules] = string(b)
		}
	}
	if w.Migrations != nil {
		if b, err := json.Marshal(w.Migrations); err == nil {
			metaAnn[annMigrations] = string(b)
		}
	}
	if len(w.UnsafeMetadata) > 0 {
		if b, err := json.Marshal(w.UnsafeMetadata); err == nil {
			metaAnn[annUnsafeMeta] = string(b)
		}
	}

	specAnnotations := map[string]any{}
	for k, v := range w.Annotations {
		specAnnotations[k] = v
	}

	crons := make([]any, 0, len(w.Schedules))
	for _, sc := range w.Schedules {
		if sc.Cron != "" {
			crons = append(crons, sc.Cron)
		}
	}

	spec := map[string]any{
		"accountId":          w.AccountID,
		"scriptName":         w.Name,
		"format":             nonEmpty(w.Format, "esm"),
		"mainModule":         w.MainModule,
		"compatibilityDate":  w.CompatibilityDate,
		"compatibilityFlags": flags,
		"replicas":           int64(maxInt(w.Replicas, 1)),
		"subdomainEnabled":   w.Subdomain.Enabled,
		"tailEnabled":        w.TailEnabled,
		"activeVersionId":    w.ActiveVersionID,
		"bundleRef": map[string]any{
			"configMapName": bundleCMName,
			"etag":          w.ETag,
		},
		"secretsRef": map[string]any{
			"secretName": secretName,
		},
		"bindings":    crdBindings,
		"annotations": specAnnotations,
	}
	if len(crons) > 0 {
		spec["crons"] = crons
	}
	if w.Placement != "" {
		spec["placement"] = map[string]any{"mode": w.Placement}
	}
	if w.UsageModel != "" {
		spec["usageModel"] = w.UsageModel
	}
	if w.Scaling.MaxIsolates > 0 || w.Scaling.MaxRequestsPerIsolate > 0 {
		spec["scaling"] = map[string]any{
			"minIsolates":              int64(w.Scaling.MinIsolates),
			"maxIsolates":              int64(w.Scaling.MaxIsolates),
			"maxRequestsPerIsolate":    int64(w.Scaling.MaxRequestsPerIsolate),
			"scaleUpThresholdPct":      int64(w.Scaling.ScaleUpThresholdPct),
			"scaleDownCooldownSeconds": int64(w.Scaling.ScaleDownCooldownSeconds),
			"targetConcurrency":        int64(w.Scaling.TargetConcurrency),
		}
	}
	if len(w.CustomDomains) > 0 {
		doms := make([]any, 0, len(w.CustomDomains))
		for _, d := range w.CustomDomains {
			item := map[string]any{
				"id":                  d.ID,
				"hostname":            d.Hostname,
				"zoneName":            d.ZoneName,
				"tlsSecretRef":        d.TLSSecretRef,
				"overrideExistingDNS": d.OverrideExistingDNS,
				"status":              d.Status,
			}
			if !d.CreatedAt.IsZero() {
				item["createdAt"] = d.CreatedAt.UTC().Format(time.RFC3339)
			}
			doms = append(doms, item)
		}
		spec["customDomains"] = doms
	}
	if len(w.Routes) > 0 {
		rts := make([]any, 0, len(w.Routes))
		for _, rt := range w.Routes {
			item := map[string]any{
				"id":           rt.ID,
				"pattern":      rt.Pattern,
				"zoneName":     rt.ZoneName,
				"priority":     int64(rt.Priority),
				"customDomain": rt.CustomDomain,
			}
			if !rt.CreatedAt.IsZero() {
				item["createdAt"] = rt.CreatedAt.UTC().Format(time.RFC3339)
			}
			rts = append(rts, item)
		}
		spec["routes"] = rts
	}
	if w.SourcePOP != "" {
		spec["sourcePOP"] = w.SourcePOP
	}
	if w.Image != "" {
		spec["image"] = w.Image
	}

	u := &unstructured.Unstructured{
		Object: map[string]any{
			"apiVersion": "workerd.io/v1alpha1",
			"kind":       "Worker",
			"metadata": map[string]any{
				"name":      w.Name,
				"namespace": ns,
				"labels": map[string]any{
					"workerd.io/account-id":  w.AccountID,
					"workerd.io/script-name": w.Name,
				},
			},
			"spec": spec,
		},
	}
	u.SetAnnotations(metaAnn)
	return u
}

func (s *K8sStore) workerFromUnstructured(u *unstructured.Unstructured) *model.Worker {
	spec, _ := u.Object["spec"].(map[string]any)
	status, _ := u.Object["status"].(map[string]any)
	ann := u.GetAnnotations()

	w := &model.Worker{
		Name:               u.GetName(),
		Namespace:          u.GetNamespace(),
		AccountID:          nonEmpty(strField(spec, "accountId"), s.cfg.AccountID),
		Tag:                nonEmpty(ann[annTag], strings.ReplaceAll(NewUUID(), "-", "")),
		Format:             nonEmpty(strField(spec, "format"), "esm"),
		MainModule:         strField(spec, "mainModule"),
		CompatibilityDate:  nonEmpty(strField(spec, "compatibilityDate"), "2025-08-01"),
		CompatibilityFlags: strSliceField(spec, "compatibilityFlags"),
		Replicas:           int(intField(spec, "replicas", 1)),
		Image:              strField(spec, "image"),
		ActiveVersionID:    strField(spec, "activeVersionId"),
		Placement:          "off",
		UsageModel:         nonEmpty(strField(spec, "usageModel"), "standard"),
		Scaling:            model.DefaultIsolateScalingConfig(),
		Subdomain: model.SubdomainSettings{
			Enabled:         boolField(spec, "subdomainEnabled", true),
			PreviewsEnabled: boolField(spec, "subdomainEnabled", true),
		},
		TailEnabled: boolField(spec, "tailEnabled", true),
		Phase:       nonEmpty(strField(status, "phase"), "Pending"),
		ReadyReplicas: int(intField(status, "readyReplicas", 0)),
		ServiceName: nonEmpty(strField(status, "serviceName"), "worker-"+u.GetName()),
		ServiceURL:  strField(status, "serviceURL"),
		PublicURL:   nonEmpty(strField(status, "publicURL"), s.cfg.WorkerPublicURL(u.GetName())),
		CreatedAt:   u.GetCreationTimestamp().Time,
		UpdatedAt:   u.GetCreationTimestamp().Time,
		Bindings:    []model.Binding{},
		SecretNames: []string{},
		Settings:    model.ScriptSettings{TailConsumers: []map[string]any{}, Tags: []string{}},
	}
	if bundleRef, ok := spec["bundleRef"].(map[string]any); ok {
		w.ETag = strField(bundleRef, "etag")
	}
	if w.ServiceURL == "" {
		w.ServiceURL = fmt.Sprintf("http://worker-%s.%s.svc.cluster.local:8080", w.Name, w.Namespace)
	}
	if rawBindings, ok := spec["bindings"].([]any); ok {
		for _, rb := range rawBindings {
			bm, ok := rb.(map[string]any)
			if !ok {
				continue
			}
			b := model.Binding{
				Name:           strField(bm, "name"),
				Type:           strField(bm, "type"),
				Text:           strField(bm, "text"),
				Data:           strField(bm, "data"),
				Part:           strField(bm, "part"),
				NamespaceID:    strField(bm, "namespaceId"),
				Service:        strField(bm, "service"),
				Entrypoint:     strField(bm, "entrypoint"),
				Environment:    strField(bm, "environment"),
				BucketName:     strField(bm, "bucketName"),
				DatabaseID:     strField(bm, "databaseId"),
				DatabaseName:   strField(bm, "databaseName"),
				ClassName:      strField(bm, "className"),
				ScriptName:     strField(bm, "scriptName"),
				UniqueKey:      strField(bm, "uniqueKey"),
				EnableSQL:      boolField(bm, "enableSql", false),
				QueueName:      strField(bm, "queueName"),
				Dataset:        strField(bm, "dataset"),
				ID:             strField(bm, "id"),
				Directory:      strField(bm, "directory"),
				AssetConfigMap: strField(bm, "assetConfigMap"),
			}
			if ck, ok := bm["cryptoKey"].(map[string]any); ok {
				b.CryptoKey = ck
			}
			if sm, ok := bm["simple"].(map[string]any); ok {
				b.Simple = sm
			}
			if j := strField(bm, "json"); j != "" {
				b.JSON = json.RawMessage(j)
			}
			if cfgMap, ok := bm["config"].(map[string]any); ok {
				if b.Type == "service" {
					if props, ok := cfgMap["props"].(map[string]any); ok {
						b.Props = props
					}
				} else {
					b.Config = cfgMap
				}
			}
			w.Bindings = append(w.Bindings, b)
		}
	}
	if rawAnn, ok := spec["annotations"].(map[string]any); ok {
		w.Annotations = make(map[string]string, len(rawAnn))
		for k, v := range rawAnn {
			if vs, ok := v.(string); ok {
				w.Annotations[k] = vs
			}
		}
	}
	if raw := ann[annVersions]; raw != "" {
		_ = json.Unmarshal([]byte(raw), &w.Versions)
	}
	if raw := ann[annDeployments]; raw != "" {
		_ = json.Unmarshal([]byte(raw), &w.Deployments)
		if len(w.Deployments) > 0 && !w.Deployments[0].CreatedOn.IsZero() {
			w.UpdatedAt = w.Deployments[0].CreatedOn
		}
	}
	if raw := ann[annSettings]; raw != "" {
		_ = json.Unmarshal([]byte(raw), &w.Settings)
	}
	if raw := ann[annSchedules]; raw != "" {
		_ = json.Unmarshal([]byte(raw), &w.Schedules)
	}
	if raw := ann[annMigrations]; raw != "" {
		var mig model.Migration
		if err := json.Unmarshal([]byte(raw), &mig); err == nil {
			w.Migrations = &mig
		}
	}
	w.SourcePOP = strField(spec, "sourcePOP")
	if pm, ok := spec["placement"].(map[string]any); ok {
		if m := strField(pm, "mode"); m != "" {
			w.Placement = m
		}
	} else if ps := strField(spec, "placement"); ps != "" {
		w.Placement = ps
	}
	if sm, ok := spec["scaling"].(map[string]any); ok {
		_, hasMin := sm["minIsolates"]
		w.Scaling = model.IsolateScalingConfig{
			MinIsolates:              int(intField(sm, "minIsolates", 1)),
			MaxIsolates:              int(intField(sm, "maxIsolates", 10)),
			MaxRequestsPerIsolate:    int(intField(sm, "maxRequestsPerIsolate", 100)),
			ScaleUpThresholdPct:      int(intField(sm, "scaleUpThresholdPct", 75)),
			ScaleDownCooldownSeconds: int(intField(sm, "scaleDownCooldownSeconds", 60)),
			TargetConcurrency:        int(intField(sm, "targetConcurrency", 0)),
		}.Normalized(hasMin)
	}
	if rawDoms, ok := spec["customDomains"].([]any); ok {
		for _, rd := range rawDoms {
			dm, ok := rd.(map[string]any)
			if !ok {
				continue
			}
			dom := model.CustomDomain{
				ID:                  nonEmpty(strField(dm, "id"), "dom-"+strField(dm, "hostname")),
				WorkerName:          w.Name,
				Hostname:            strField(dm, "hostname"),
				ZoneName:            strField(dm, "zoneName"),
				TLSSecretRef:        strField(dm, "tlsSecretRef"),
				OverrideExistingDNS: boolField(dm, "overrideExistingDNS", false),
				Status:              nonEmpty(strField(dm, "status"), "active"),
			}
			if ts := strField(dm, "createdAt"); ts != "" {
				if parsed, err := time.Parse(time.RFC3339, ts); err == nil {
					dom.CreatedAt = parsed
				}
			}
			if dom.Hostname != "" {
				w.CustomDomains = append(w.CustomDomains, dom)
			}
		}
	}
	if rawRoutes, ok := spec["routes"].([]any); ok {
		for _, rr := range rawRoutes {
			rm, ok := rr.(map[string]any)
			if !ok {
				continue
			}
			rt := model.CustomRoute{
				ID:           nonEmpty(strField(rm, "id"), "rt-"+strField(rm, "pattern")),
				WorkerName:   w.Name,
				Pattern:      strField(rm, "pattern"),
				ZoneName:     strField(rm, "zoneName"),
				Priority:     int(intField(rm, "priority", 100)),
				CustomDomain: boolField(rm, "customDomain", false),
			}
			if ts := strField(rm, "createdAt"); ts != "" {
				if parsed, err := time.Parse(time.RFC3339, ts); err == nil {
					rt.CreatedAt = parsed
				}
			}
			if rt.Pattern != "" {
				w.Routes = append(w.Routes, rt)
			}
		}
	}
	if raw := ann[annUnsafeMeta]; raw != "" {
		_ = json.Unmarshal([]byte(raw), &w.UnsafeMetadata)
	}
	// Support inlineModules from direct kubectl apply
	if rawInline, ok := spec["inlineModules"].([]any); ok && len(rawInline) > 0 {
		for _, im := range rawInline {
			m, ok := im.(map[string]any)
			if !ok {
				continue
			}
			txt := strField(m, "content")
			w.Modules = append(w.Modules, model.Module{
				Name:    strField(m, "name"),
				Type:    nonEmpty(strField(m, "type"), "esm"),
				Content: []byte(txt),
				Text:    txt,
			})
		}
	}
	return w
}

func customBindingToUnstructured(cb *model.CustomBinding) *unstructured.Unstructured {
	methods := make([]any, 0, len(cb.Methods))
	for _, m := range cb.Methods {
		methods = append(methods, m)
	}
	headers := map[string]any{}
	for k, v := range cb.Headers {
		headers[k] = v
	}
	defaultCfg := cb.DefaultConfig
	if defaultCfg == nil {
		defaultCfg = map[string]any{}
	}
	provider := map[string]any{
		"kind":          cb.ProviderKind,
		"endpoint":      cb.Endpoint,
		"headers":       headers,
		"timeoutMs":     int64(maxInt(cb.TimeoutMs, 5000)),
		"defaultConfig": defaultCfg,
	}
	if cb.SecretRefName != "" {
		provider["secretRef"] = map[string]any{
			"name": cb.SecretRefName,
			"key":  cb.SecretRefKey,
		}
	}
	return &unstructured.Unstructured{
		Object: map[string]any{
			"apiVersion": "workerd.io/v1alpha1",
			"kind":       "CustomBinding",
			"metadata": map[string]any{
				"name":      cb.Name,
				"namespace": cb.Namespace,
			},
			"spec": map[string]any{
				"bindingType": cb.BindingType,
				"description": cb.Description,
				"provider":    provider,
				"methods":     methods,
				"clientShim":  cb.ClientShim,
			},
		},
	}
}

func customBindingFromUnstructured(u *unstructured.Unstructured) *model.CustomBinding {
	spec, _ := u.Object["spec"].(map[string]any)
	status, _ := u.Object["status"].(map[string]any)
	provider, _ := spec["provider"].(map[string]any)

	headers := map[string]string{}
	if hm, ok := provider["headers"].(map[string]any); ok {
		for k, v := range hm {
			if vs, ok := v.(string); ok {
				headers[k] = vs
			}
		}
	}
	var defaultCfg map[string]any
	if dc, ok := provider["defaultConfig"].(map[string]any); ok {
		defaultCfg = dc
	}
	var secName, secKey string
	if sr, ok := provider["secretRef"].(map[string]any); ok {
		secName = strField(sr, "name")
		secKey = strField(sr, "key")
	}
	return &model.CustomBinding{
		Name:          u.GetName(),
		Namespace:     u.GetNamespace(),
		BindingType:   strField(spec, "bindingType"),
		Description:   strField(spec, "description"),
		ProviderKind:  strField(provider, "kind"),
		Endpoint:      strField(provider, "endpoint"),
		Headers:       headers,
		SecretRefName: secName,
		SecretRefKey:  secKey,
		TimeoutMs:     int(intField(provider, "timeoutMs", 5000)),
		DefaultConfig: defaultCfg,
		Methods:       strSliceField(spec, "methods"),
		ClientShim:    strField(spec, "clientShim"),
		Registered:    boolField(status, "registered", true),
		Builtin:       false,
		Phase:         nonEmpty(strField(status, "phase"), "Ready"),
		Message:       strField(status, "message"),
	}
}

func trimVersions(vs []model.WorkerVersion) []model.WorkerVersion {
	if len(vs) <= maxStoredHistory {
		return vs
	}
	return vs[len(vs)-maxStoredHistory:]
}

func trimDeployments(ds []model.WorkerDeployment) []model.WorkerDeployment {
	if len(ds) <= maxStoredHistory {
		return ds
	}
	return ds[:maxStoredHistory]
}

func sortedKeys(m map[string]string) []string {
	out := make([]string, 0, len(m))
	for k := range m {
		out = append(out, k)
	}
	sort.Strings(out)
	return out
}

func strField(m map[string]any, key string) string {
	if m == nil {
		return ""
	}
	s, _ := m[key].(string)
	return s
}

func strSliceField(m map[string]any, key string) []string {
	if m == nil {
		return []string{}
	}
	raw, ok := m[key].([]any)
	if !ok {
		return []string{}
	}
	out := make([]string, 0, len(raw))
	for _, item := range raw {
		if s, ok := item.(string); ok {
			out = append(out, s)
		}
	}
	return out
}

func intField(m map[string]any, key string, fallback int64) int64 {
	if m == nil {
		return fallback
	}
	switch v := m[key].(type) {
	case int64:
		return v
	case float64:
		return int64(v)
	case int:
		return int64(v)
	default:
		return fallback
	}
}

func boolField(m map[string]any, key string, fallback bool) bool {
	if m == nil {
		return fallback
	}
	if v, ok := m[key].(bool); ok {
		return v
	}
	return fallback
}

func maxInt(a, b int) int {
	if a > b {
		return a
	}
	return b
}
