package store

import (
	"context"
	"encoding/base64"
	"sort"
	"strings"
	"sync"
	"time"

	"github.com/ifharry/workerd-operator/api/internal/model"
	"github.com/ifharry/workerd-operator/api/internal/rpcclient"
)

// ResourceRegistry manages native resource metadata (KV namespaces, R2 buckets + backing configs,
// D1 databases, Queues + consumers, static assets, and local dev fallbacks) for both MemoryStore and K8sStore.
type ResourceRegistry struct {
	mu           sync.RWMutex
	kvNamespaces map[string]*model.KVNamespace
	kvData       map[string]map[string][]byte // fallback for standalone memory mode without RPC
	r2Buckets    map[string]*model.R2Bucket
	r2Objects    map[string]map[string]r2ObjEntry // fallback for standalone memory mode
	d1Databases  map[string]*model.D1Database
	queues       map[string]*model.QueueResource
	assets       map[string]map[string][]byte // worker -> path -> bytes
	analytics    map[string][]map[string]any  // fallback for standalone memory mode
}

type r2ObjEntry struct {
	Data        []byte
	ContentType string
	Uploaded    time.Time
}

func NewResourceRegistry() *ResourceRegistry {
	return &ResourceRegistry{
		kvNamespaces: make(map[string]*model.KVNamespace),
		kvData:       make(map[string]map[string][]byte),
		r2Buckets:    make(map[string]*model.R2Bucket),
		r2Objects:    make(map[string]map[string]r2ObjEntry),
		d1Databases:  make(map[string]*model.D1Database),
		queues:       make(map[string]*model.QueueResource),
		assets:       make(map[string]map[string][]byte),
		analytics:    make(map[string][]map[string]any),
	}
}

// TrackBindings auto-registers any KV, R2, D1, Queue, or Analytics resources referenced by a Worker.
func (r *ResourceRegistry) TrackBindings(workerName string, bindings []model.Binding) {
	r.mu.Lock()
	defer r.mu.Unlock()
	now := time.Now().UTC()

	for _, b := range bindings {
		switch b.Type {
		case "kv_namespace":
			if b.NamespaceID != "" {
				if _, ok := r.kvNamespaces[b.NamespaceID]; !ok {
					r.kvNamespaces[b.NamespaceID] = &model.KVNamespace{
						ID:        b.NamespaceID,
						Title:     nonEmpty(b.Name, b.NamespaceID),
						CreatedAt: now,
					}
				}
			}
		case "r2_bucket":
			if b.BucketName != "" {
				if _, ok := r.r2Buckets[b.BucketName]; !ok {
					r.r2Buckets[b.BucketName] = &model.R2Bucket{
						Name:         b.BucketName,
						CreationDate: now,
						Location:     b.Jurisdiction,
					}
				}
			}
		case "d1":
			if b.DatabaseID != "" {
				if _, ok := r.d1Databases[b.DatabaseID]; !ok {
					r.d1Databases[b.DatabaseID] = &model.D1Database{
						UUID:      b.DatabaseID,
						Name:      nonEmpty(b.DatabaseName, b.Name),
						Version:   "production",
						CreatedAt: now,
					}
				}
			}
		case "queue":
			if b.QueueName != "" {
				q, ok := r.queues[b.QueueName]
				if !ok {
					q = &model.QueueResource{
						QueueID:    "q-" + strings.ReplaceAll(NewUUID(), "-", "")[:16],
						QueueName:  b.QueueName,
						CreatedOn:  now,
						ModifiedOn: now,
						Producers:  []string{},
						Consumers:  []model.QueueConsumer{},
					}
					r.queues[b.QueueName] = q
				}
				if workerName != "" && !containsStr(q.Producers, workerName) {
					q.Producers = append(q.Producers, workerName)
				}
			}
		case "analytics_engine":
			if b.Dataset != "" {
				if _, ok := r.analytics[b.Dataset]; !ok {
					r.analytics[b.Dataset] = []map[string]any{}
				}
			}
		}
	}
}

// --- KV Namespaces ---

func (r *ResourceRegistry) ListKVNamespaces() []model.KVNamespace {
	r.mu.RLock()
	defer r.mu.RUnlock()
	out := make([]model.KVNamespace, 0, len(r.kvNamespaces))
	for _, ns := range r.kvNamespaces {
		out = append(out, *ns)
	}
	sort.Slice(out, func(i, j int) bool { return out[i].Title < out[j].Title })
	return out
}

func (r *ResourceRegistry) CreateKVNamespace(title string) model.KVNamespace {
	return r.CreateKVNamespaceWithID("", title)
}

func (r *ResourceRegistry) CreateKVNamespaceWithID(id, title string) model.KVNamespace {
	r.mu.Lock()
	defer r.mu.Unlock()
	id = strings.TrimSpace(id)
	if id == "" {
		id = strings.ReplaceAll(NewUUID(), "-", "")
	}
	ns := &model.KVNamespace{
		ID:        id,
		Title:     nonEmpty(strings.TrimSpace(title), id),
		CreatedAt: time.Now().UTC(),
	}
	r.kvNamespaces[id] = ns
	return *ns
}

func (r *ResourceRegistry) DeleteKVNamespace(id string) error {
	r.mu.Lock()
	defer r.mu.Unlock()
	if _, ok := r.kvNamespaces[id]; !ok {
		return ErrNotFound
	}
	delete(r.kvNamespaces, id)
	delete(r.kvData, id)
	return nil
}

// Local KV fallback helpers (used when Erlang RPC is not connected)
func (r *ResourceRegistry) LocalKVList(ns, prefix string) []map[string]any {
	r.mu.RLock()
	defer r.mu.RUnlock()
	m := r.kvData[ns]
	keys := make([]string, 0, len(m))
	for k := range m {
		if prefix == "" || strings.HasPrefix(k, prefix) {
			keys = append(keys, k)
		}
	}
	sort.Strings(keys)
	out := make([]map[string]any, 0, len(keys))
	for _, k := range keys {
		out = append(out, map[string]any{"name": k})
	}
	return out
}

func (r *ResourceRegistry) LocalKVGet(ns, key string) ([]byte, bool) {
	r.mu.RLock()
	defer r.mu.RUnlock()
	v, ok := r.kvData[ns][key]
	if !ok {
		return nil, false
	}
	cp := make([]byte, len(v))
	copy(cp, v)
	return cp, true
}

func (r *ResourceRegistry) LocalKVPut(ns, key string, val []byte) {
	r.mu.Lock()
	defer r.mu.Unlock()
	if _, ok := r.kvNamespaces[ns]; !ok {
		r.kvNamespaces[ns] = &model.KVNamespace{ID: ns, Title: ns, CreatedAt: time.Now().UTC()}
	}
	if r.kvData[ns] == nil {
		r.kvData[ns] = make(map[string][]byte)
	}
	cp := make([]byte, len(val))
	copy(cp, val)
	r.kvData[ns][key] = cp
}

func (r *ResourceRegistry) LocalKVDelete(ns, key string) {
	r.mu.Lock()
	defer r.mu.Unlock()
	delete(r.kvData[ns], key)
}

// --- R2 Buckets & Backing Config ---

func (r *ResourceRegistry) ListR2Buckets() []model.R2Bucket {
	r.mu.RLock()
	defer r.mu.RUnlock()
	out := make([]model.R2Bucket, 0, len(r.r2Buckets))
	for _, b := range r.r2Buckets {
		cp := *b
		if b.Backing != nil {
			san := b.Backing.Sanitized()
			cp.Backing = &san
		}
		out = append(out, cp)
	}
	sort.Slice(out, func(i, j int) bool { return out[i].Name < out[j].Name })
	return out
}

func (r *ResourceRegistry) GetR2Bucket(name string) (*model.R2Bucket, bool) {
	r.mu.RLock()
	defer r.mu.RUnlock()
	b, ok := r.r2Buckets[name]
	if !ok {
		return nil, false
	}
	cp := *b
	if b.Backing != nil {
		san := b.Backing.Sanitized()
		cp.Backing = &san
	}
	return &cp, true
}

func (r *ResourceRegistry) CreateR2Bucket(name, location string) model.R2Bucket {
	r.mu.Lock()
	defer r.mu.Unlock()
	if existing, ok := r.r2Buckets[name]; ok {
		cp := *existing
		if existing.Backing != nil {
			san := existing.Backing.Sanitized()
			cp.Backing = &san
		}
		return cp
	}
	b := &model.R2Bucket{
		Name:         name,
		CreationDate: time.Now().UTC(),
		Location:     location,
	}
	r.r2Buckets[name] = b
	return *b
}

func (r *ResourceRegistry) DeleteR2Bucket(name string) error {
	r.mu.Lock()
	defer r.mu.Unlock()
	if _, ok := r.r2Buckets[name]; !ok {
		return ErrNotFound
	}
	delete(r.r2Buckets, name)
	delete(r.r2Objects, name)
	return nil
}

func (r *ResourceRegistry) SetR2BucketBacking(name string, backing model.R2BackingConfig) model.R2BackingConfig {
	r.mu.Lock()
	defer r.mu.Unlock()
	b, ok := r.r2Buckets[name]
	if !ok {
		b = &model.R2Bucket{
			Name:         name,
			CreationDate: time.Now().UTC(),
		}
		r.r2Buckets[name] = b
	}
	san := backing.Sanitized()
	b.Backing = &san
	return san
}

func (r *ResourceRegistry) GetR2BucketBacking(name string) model.R2BackingConfig {
	r.mu.RLock()
	defer r.mu.RUnlock()
	if b, ok := r.r2Buckets[name]; ok && b.Backing != nil {
		return b.Backing.Sanitized()
	}
	return model.R2BackingConfig{Provider: "unconfigured"}
}

func (r *ResourceRegistry) LocalR2ListObjects(bucket, prefix string) []map[string]any {
	r.mu.RLock()
	defer r.mu.RUnlock()
	m := r.r2Objects[bucket]
	keys := make([]string, 0, len(m))
	for k := range m {
		if prefix == "" || strings.HasPrefix(k, prefix) {
			keys = append(keys, k)
		}
	}
	sort.Strings(keys)
	out := make([]map[string]any, 0, len(keys))
	for _, k := range keys {
		obj := m[k]
		out = append(out, map[string]any{
			"key":          k,
			"size":         len(obj.Data),
			"content_type": obj.ContentType,
			"uploaded":     obj.Uploaded.Format(time.RFC3339),
		})
	}
	return out
}

func (r *ResourceRegistry) LocalR2PutObject(bucket, key string, data []byte, contentType string) {
	r.mu.Lock()
	defer r.mu.Unlock()
	if _, ok := r.r2Buckets[bucket]; !ok {
		r.r2Buckets[bucket] = &model.R2Bucket{Name: bucket, CreationDate: time.Now().UTC()}
	}
	if r.r2Objects[bucket] == nil {
		r.r2Objects[bucket] = make(map[string]r2ObjEntry)
	}
	cp := make([]byte, len(data))
	copy(cp, data)
	r.r2Objects[bucket][key] = r2ObjEntry{
		Data:        cp,
		ContentType: nonEmpty(contentType, "application/octet-stream"),
		Uploaded:    time.Now().UTC(),
	}
}

func (r *ResourceRegistry) LocalR2GetObject(bucket, key string) ([]byte, string, bool) {
	r.mu.RLock()
	defer r.mu.RUnlock()
	obj, ok := r.r2Objects[bucket][key]
	if !ok {
		return nil, "", false
	}
	cp := make([]byte, len(obj.Data))
	copy(cp, obj.Data)
	return cp, obj.ContentType, true
}

func (r *ResourceRegistry) LocalR2DeleteObject(bucket, key string) {
	r.mu.Lock()
	defer r.mu.Unlock()
	delete(r.r2Objects[bucket], key)
}

// --- D1 Databases ---

func (r *ResourceRegistry) ListD1Databases() []model.D1Database {
	r.mu.RLock()
	defer r.mu.RUnlock()
	out := make([]model.D1Database, 0, len(r.d1Databases))
	for _, db := range r.d1Databases {
		out = append(out, *db)
	}
	sort.Slice(out, func(i, j int) bool { return out[i].Name < out[j].Name })
	return out
}

func (r *ResourceRegistry) GetD1Database(idOrName string) (*model.D1Database, bool) {
	r.mu.RLock()
	defer r.mu.RUnlock()
	if db, ok := r.d1Databases[idOrName]; ok {
		cp := *db
		return &cp, true
	}
	for _, db := range r.d1Databases {
		if db.Name == idOrName {
			cp := *db
			return &cp, true
		}
	}
	return nil, false
}

func (r *ResourceRegistry) CreateD1Database(name string) model.D1Database {
	r.mu.Lock()
	defer r.mu.Unlock()
	id := NewUUID()
	db := &model.D1Database{
		UUID:      id,
		Name:      nonEmpty(strings.TrimSpace(name), id),
		Version:   "production",
		CreatedAt: time.Now().UTC(),
	}
	r.d1Databases[id] = db
	return *db
}

func (r *ResourceRegistry) DeleteD1Database(id string) error {
	r.mu.Lock()
	defer r.mu.Unlock()
	if _, ok := r.d1Databases[id]; !ok {
		return ErrNotFound
	}
	delete(r.d1Databases, id)
	return nil
}

// --- Queues ---

func (r *ResourceRegistry) ListQueues() []model.QueueResource {
	r.mu.RLock()
	defer r.mu.RUnlock()
	out := make([]model.QueueResource, 0, len(r.queues))
	for _, q := range r.queues {
		cp := *q
		out = append(out, cp)
	}
	sort.Slice(out, func(i, j int) bool { return out[i].QueueName < out[j].QueueName })
	return out
}

func (r *ResourceRegistry) GetQueue(idOrName string) (*model.QueueResource, bool) {
	r.mu.RLock()
	defer r.mu.RUnlock()
	if q, ok := r.queues[idOrName]; ok {
		cp := *q
		return &cp, true
	}
	for _, q := range r.queues {
		if q.QueueID == idOrName {
			cp := *q
			return &cp, true
		}
	}
	return nil, false
}

func (r *ResourceRegistry) CreateQueue(name string) model.QueueResource {
	r.mu.Lock()
	defer r.mu.Unlock()
	if q, ok := r.queues[name]; ok {
		return *q
	}
	now := time.Now().UTC()
	q := &model.QueueResource{
		QueueID:    "q-" + strings.ReplaceAll(NewUUID(), "-", "")[:16],
		QueueName:  name,
		CreatedOn:  now,
		ModifiedOn: now,
		Producers:  []string{},
		Consumers:  []model.QueueConsumer{},
	}
	r.queues[name] = q
	return *q
}

func (r *ResourceRegistry) DeleteQueue(idOrName string) error {
	r.mu.Lock()
	defer r.mu.Unlock()
	if _, ok := r.queues[idOrName]; ok {
		delete(r.queues, idOrName)
		return nil
	}
	for k, q := range r.queues {
		if q.QueueID == idOrName {
			delete(r.queues, k)
			return nil
		}
	}
	return ErrNotFound
}

func (r *ResourceRegistry) UpsertQueueConsumer(idOrName string, c model.QueueConsumer) (*model.QueueConsumer, error) {
	r.mu.Lock()
	defer r.mu.Unlock()
	var target *model.QueueResource
	if q, ok := r.queues[idOrName]; ok {
		target = q
	} else {
		for _, q := range r.queues {
			if q.QueueID == idOrName {
				target = q
				break
			}
		}
	}
	if target == nil {
		return nil, ErrNotFound
	}
	if c.ID == "" {
		c.ID = "qc-" + strings.ReplaceAll(NewUUID(), "-", "")[:12]
	}
	c.Queue = target.QueueName
	for i := range target.Consumers {
		if target.Consumers[i].ScriptName == c.ScriptName && c.ScriptName != "" {
			target.Consumers[i] = c
			target.ModifiedOn = time.Now().UTC()
			return &c, nil
		}
	}
	target.Consumers = append(target.Consumers, c)
	target.ModifiedOn = time.Now().UTC()
	return &c, nil
}

func (r *ResourceRegistry) DeleteQueueConsumer(idOrName, consumerID string) error {
	r.mu.Lock()
	defer r.mu.Unlock()
	var target *model.QueueResource
	if q, ok := r.queues[idOrName]; ok {
		target = q
	} else {
		for _, q := range r.queues {
			if q.QueueID == idOrName {
				target = q
				break
			}
		}
	}
	if target == nil {
		return ErrNotFound
	}
	filtered := make([]model.QueueConsumer, 0, len(target.Consumers))
	for _, c := range target.Consumers {
		if c.ID == consumerID || c.ScriptName == consumerID {
			continue
		}
		filtered = append(filtered, c)
	}
	target.Consumers = filtered
	target.ModifiedOn = time.Now().UTC()
	return nil
}

// --- Analytics & Assets ---

func (r *ResourceRegistry) ListAnalyticsDatasets() []string {
	r.mu.RLock()
	defer r.mu.RUnlock()
	out := make([]string, 0, len(r.analytics))
	for k := range r.analytics {
		out = append(out, k)
	}
	sort.Strings(out)
	return out
}

func (r *ResourceRegistry) LocalAnalyticsWrite(dataset string, point map[string]any) {
	r.mu.Lock()
	defer r.mu.Unlock()
	pts := append(r.analytics[dataset], point)
	if len(pts) > 500 {
		pts = pts[len(pts)-500:]
	}
	r.analytics[dataset] = pts
}

func (r *ResourceRegistry) LocalAnalyticsQuery(dataset string, limit int) []map[string]any {
	if limit <= 0 {
		limit = 50
	}
	r.mu.RLock()
	defer r.mu.RUnlock()
	pts := r.analytics[dataset]
	if len(pts) == 0 {
		return []map[string]any{}
	}
	start := 0
	if len(pts) > limit {
		start = len(pts) - limit
	}
	out := make([]map[string]any, len(pts)-start)
	copy(out, pts[start:])
	return out
}

func (r *ResourceRegistry) StoreAsset(workerName, assetPath string, data []byte) {
	r.mu.Lock()
	defer r.mu.Unlock()
	if r.assets[workerName] == nil {
		r.assets[workerName] = make(map[string][]byte)
	}
	cp := make([]byte, len(data))
	copy(cp, data)
	r.assets[workerName][assetPath] = cp
}

// --- Helpers for Durable Objects Discovery & Multi-POP Version Replication ---

// DiscoverDONamespaces extracts all Durable Object namespaces declared across deployed Workers.
func DiscoverDONamespaces(workers []*model.Worker) []model.DONamespace {
	seen := make(map[string]model.DONamespace)
	for _, w := range workers {
		sqliteClasses := map[string]bool{}
		if w.Migrations != nil {
			collectSQLiteClasses(w.Migrations, sqliteClasses)
		}
		for _, b := range w.Bindings {
			if b.Type != "durable_object_namespace" || b.ClassName == "" {
				continue
			}
			script := nonEmpty(b.ScriptName, w.Name)
			id := script + ":" + b.ClassName
			seen[id] = model.DONamespace{
				ID:        id,
				Name:      b.Name,
				Script:    script,
				Class:     b.ClassName,
				UseSQLite: b.EnableSQL || sqliteClasses[b.ClassName],
			}
		}
	}
	out := make([]model.DONamespace, 0, len(seen))
	for _, ns := range seen {
		out = append(out, ns)
	}
	sort.Slice(out, func(i, j int) bool { return out[i].ID < out[j].ID })
	return out
}

func collectSQLiteClasses(m *model.Migration, out map[string]bool) {
	if m == nil {
		return
	}
	for _, c := range m.NewSQLiteClasses {
		out[c] = true
	}
	for i := range m.Steps {
		collectSQLiteClasses(&m.Steps[i], out)
	}
}

// PublishWorkerVersionToRPC builds a canonical ReplicatedVersion envelope and publishes it
// to Erlang RPC (version.publish) for automatic multi-POP replication per docs/PROTOCOL.md §10.3.
func PublishWorkerVersionToRPC(ctx context.Context, rpc *rpcclient.Client, popID string, w *model.Worker, deleted bool) {
	if rpc == nil || !rpc.Configured() || w == nil {
		return
	}
	mods := make([]model.ReplicatedModule, 0, len(w.Modules))
	for _, m := range w.Modules {
		raw := m.Content
		if len(raw) == 0 && m.Text != "" {
			raw = []byte(m.Text)
		}
		mods = append(mods, model.ReplicatedModule{
			Name:       m.Name,
			Type:       m.Type,
			ContentB64: base64.StdEncoding.EncodeToString(raw),
		})
	}
	crons := make([]string, 0, len(w.Schedules))
	for _, sc := range w.Schedules {
		if sc.Cron != "" {
			crons = append(crons, sc.Cron)
		}
	}
	env := model.ReplicatedVersion{
		ScriptName:         w.Name,
		Namespace:          w.Namespace,
		AccountID:          w.AccountID,
		VersionID:          w.ActiveVersionID,
		Format:             w.Format,
		MainModule:         w.MainModule,
		CompatibilityDate:  w.CompatibilityDate,
		CompatibilityFlags: nonNilStrings(w.CompatibilityFlags),
		Modules:            mods,
		Bindings:           w.Bindings,
		Replicas:           w.Replicas,
		Crons:              crons,
		OriginPOP:          nonEmpty(popID, "pop-local"),
		HLC: model.HLC{
			WallMs:  time.Now().UTC().UnixMilli(),
			Logical: 0,
			POPID:   nonEmpty(popID, "pop-local"),
		},
		Deleted: deleted,
	}
	_ = rpc.VersionPublish(ctx, env)
}

func containsStr(list []string, target string) bool {
	for _, s := range list {
		if s == target {
			return true
		}
	}
	return false
}
