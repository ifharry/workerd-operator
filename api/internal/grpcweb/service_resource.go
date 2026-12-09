package grpcweb

import (
	"encoding/json"
	"errors"
	"net/http"
	"strings"
	"time"

	"google.golang.org/protobuf/proto"

	pb "github.com/ifharry/workerd-operator/api/internal/grpcweb/workerdv1"
	"github.com/ifharry/workerd-operator/api/internal/model"
	"github.com/ifharry/workerd-operator/api/internal/store"
)

func (h *Handler) registerResourceService() {
	const svc = "ResourceService"
	h.register(svc, "GetStorageBackends", rpcEntry{
		newReq: func() proto.Message { return &pb.GetStorageBackendsRequest{} },
		invoke: h.resGetStorageBackends,
	})

	// KV
	h.register(svc, "ListKVNamespaces", rpcEntry{
		newReq: func() proto.Message { return &pb.ListKVNamespacesRequest{} },
		invoke: h.resListKVNamespaces,
	})
	h.register(svc, "CreateKVNamespace", rpcEntry{
		mutating: true,
		newReq:   func() proto.Message { return &pb.CreateKVNamespaceRequest{} },
		invoke:   h.resCreateKVNamespace,
	})
	h.register(svc, "DeleteKVNamespace", rpcEntry{
		mutating: true,
		newReq:   func() proto.Message { return &pb.DeleteKVNamespaceRequest{} },
		invoke:   h.resDeleteKVNamespace,
	})
	h.register(svc, "ListKVKeys", rpcEntry{
		newReq: func() proto.Message { return &pb.ListKVKeysRequest{} },
		invoke: h.resListKVKeys,
	})
	h.register(svc, "GetKVValue", rpcEntry{
		newReq: func() proto.Message { return &pb.GetKVValueRequest{} },
		invoke: h.resGetKVValue,
	})
	h.register(svc, "PutKVValue", rpcEntry{
		mutating: true,
		newReq:   func() proto.Message { return &pb.PutKVValueRequest{} },
		invoke:   h.resPutKVValue,
	})
	h.register(svc, "DeleteKVValue", rpcEntry{
		mutating: true,
		newReq:   func() proto.Message { return &pb.DeleteKVValueRequest{} },
		invoke:   h.resDeleteKVValue,
	})

	// R2
	h.register(svc, "ListR2Buckets", rpcEntry{
		newReq: func() proto.Message { return &pb.ListR2BucketsRequest{} },
		invoke: h.resListR2Buckets,
	})
	h.register(svc, "CreateR2Bucket", rpcEntry{
		mutating: true,
		newReq:   func() proto.Message { return &pb.CreateR2BucketRequest{} },
		invoke:   h.resCreateR2Bucket,
	})
	h.register(svc, "DeleteR2Bucket", rpcEntry{
		mutating: true,
		newReq:   func() proto.Message { return &pb.DeleteR2BucketRequest{} },
		invoke:   h.resDeleteR2Bucket,
	})
	h.register(svc, "GetR2Backing", rpcEntry{
		newReq: func() proto.Message { return &pb.GetR2BackingRequest{} },
		invoke: h.resGetR2Backing,
	})
	h.register(svc, "ConfigureR2Backing", rpcEntry{
		adminOnly: true,
		mutating:  true,
		newReq:    func() proto.Message { return &pb.ConfigureR2BackingRequest{} },
		invoke:    h.resConfigureR2Backing,
	})
	h.register(svc, "ListR2Objects", rpcEntry{
		newReq: func() proto.Message { return &pb.ListR2ObjectsRequest{} },
		invoke: h.resListR2Objects,
	})
	h.register(svc, "GetR2Object", rpcEntry{
		newReq: func() proto.Message { return &pb.GetR2ObjectRequest{} },
		invoke: h.resGetR2Object,
	})
	h.register(svc, "PutR2Object", rpcEntry{
		mutating: true,
		newReq:   func() proto.Message { return &pb.PutR2ObjectRequest{} },
		invoke:   h.resPutR2Object,
	})
	h.register(svc, "DeleteR2Object", rpcEntry{
		mutating: true,
		newReq:   func() proto.Message { return &pb.DeleteR2ObjectRequest{} },
		invoke:   h.resDeleteR2Object,
	})

	// D1
	h.register(svc, "ListD1Databases", rpcEntry{
		newReq: func() proto.Message { return &pb.ListD1DatabasesRequest{} },
		invoke: h.resListD1Databases,
	})
	h.register(svc, "CreateD1Database", rpcEntry{
		mutating: true,
		newReq:   func() proto.Message { return &pb.CreateD1DatabaseRequest{} },
		invoke:   h.resCreateD1Database,
	})
	h.register(svc, "DeleteD1Database", rpcEntry{
		mutating: true,
		newReq:   func() proto.Message { return &pb.DeleteD1DatabaseRequest{} },
		invoke:   h.resDeleteD1Database,
	})
	h.register(svc, "QueryD1", rpcEntry{
		newReq: func() proto.Message { return &pb.QueryD1Request{} },
		invoke: h.resQueryD1,
	})

	// Durable Objects (both canonical proto name and ListDurableObjects alias)
	h.register(svc, "ListDurableObjectNamespaces", rpcEntry{
		newReq: func() proto.Message { return &pb.ListDurableObjectNamespacesRequest{} },
		invoke: h.resListDurableObjects,
	})
	h.register(svc, "ListDurableObjects", rpcEntry{
		newReq: func() proto.Message { return &pb.ListDurableObjectNamespacesRequest{} },
		invoke: h.resListDurableObjects,
	})
	h.register(svc, "InspectDurableObject", rpcEntry{
		newReq: func() proto.Message { return &pb.InspectDurableObjectRequest{} },
		invoke: h.resInspectDurableObject,
	})

	// Queues
	h.register(svc, "ListQueues", rpcEntry{
		newReq: func() proto.Message { return &pb.ListQueuesRequest{} },
		invoke: h.resListQueues,
	})
	h.register(svc, "CreateQueue", rpcEntry{
		mutating: true,
		newReq:   func() proto.Message { return &pb.CreateQueueRequest{} },
		invoke:   h.resCreateQueue,
	})
	h.register(svc, "SendQueueMessage", rpcEntry{
		mutating: true,
		newReq:   func() proto.Message { return &pb.SendQueueMessageRequest{} },
		invoke:   h.resSendQueueMessage,
	})
	h.register(svc, "GetQueueStats", rpcEntry{
		newReq: func() proto.Message { return &pb.GetQueueStatsRequest{} },
		invoke: h.resGetQueueStats,
	})

	// Analytics
	h.register(svc, "ListAnalyticsDatasets", rpcEntry{
		newReq: func() proto.Message { return &pb.ListAnalyticsDatasetsRequest{} },
		invoke: h.resListAnalyticsDatasets,
	})
	h.register(svc, "QueryAnalytics", rpcEntry{
		newReq: func() proto.Message { return &pb.QueryAnalyticsRequest{} },
		invoke: h.resQueryAnalytics,
	})
	h.register(svc, "QueryAnalyticsSQL", rpcEntry{
		newReq: func() proto.Message { return &pb.QueryAnalyticsSQLRequest{} },
		invoke: h.resQueryAnalyticsSQL,
	})

	// Vectorize
	h.register(svc, "ListVectorizeIndexes", rpcEntry{
		newReq: func() proto.Message { return &pb.ListVectorizeIndexesRequest{} },
		invoke: h.resListVectorizeIndexes,
	})
	h.register(svc, "QueryVectorize", rpcEntry{
		newReq: func() proto.Message { return &pb.QueryVectorizeRequest{} },
		invoke: h.resQueryVectorize,
	})

	// Workflows
	h.register(svc, "ListWorkflows", rpcEntry{
		newReq: func() proto.Message { return &pb.ListWorkflowsRequest{} },
		invoke: h.resListWorkflows,
	})
	h.register(svc, "TriggerWorkflow", rpcEntry{
		mutating: true,
		newReq:   func() proto.Message { return &pb.TriggerWorkflowRequest{} },
		invoke:   h.resTriggerWorkflow,
	})

	// Secrets Store
	h.register(svc, "ListSecretsStoreSecrets", rpcEntry{
		newReq: func() proto.Message { return &pb.ListSecretsStoreSecretsRequest{} },
		invoke: h.resListSecretsStoreSecrets,
	})
	h.register(svc, "PutSecretsStoreSecret", rpcEntry{
		mutating: true,
		newReq:   func() proto.Message { return &pb.PutSecretsStoreSecretRequest{} },
		invoke:   h.resPutSecretsStoreSecret,
	})
	h.register(svc, "DeleteSecretsStoreSecret", rpcEntry{
		mutating: true,
		newReq:   func() proto.Message { return &pb.DeleteSecretsStoreSecretRequest{} },
		invoke:   h.resDeleteSecretsStoreSecret,
	})

	// Generic Native Binding Invoke
	h.register(svc, "InvokeNativeBinding", rpcEntry{
		newReq: func() proto.Message { return &pb.InvokeNativeBindingRequest{} },
		invoke: h.resInvokeNativeBinding,
	})
}

func (h *Handler) resGetStorageBackends(rc *rpcContext, _ proto.Message) (proto.Message, error) {
	backends := h.ui.StorageBackendsSnapshot(rc.ctx)
	raw, _ := json.Marshal(backends)
	return &pb.GetStorageBackendsResponse{BackendsJson: string(raw)}, nil
}

// --- KV ---

func (h *Handler) resListKVNamespaces(rc *rpcContext, _ proto.Message) (proto.Message, error) {
	list := h.ui.MergedKVNamespaces(rc.ctx)
	out := make([]*pb.KVNamespace, 0, len(list))
	for _, ns := range list {
		out = append(out, &pb.KVNamespace{
			Id:    ns.ID,
			Title: ns.Title,
		})
	}
	return &pb.ListKVNamespacesResponse{Namespaces: out}, nil
}

func (h *Handler) resCreateKVNamespace(_ *rpcContext, req proto.Message) (proto.Message, error) {
	in := req.(*pb.CreateKVNamespaceRequest)
	ns := h.store.Resources().CreateKVNamespaceWithID(in.GetId(), in.GetTitle())
	return &pb.CreateKVNamespaceResponse{
		Namespace: &pb.KVNamespace{Id: ns.ID, Title: ns.Title},
	}, nil
}

func (h *Handler) resDeleteKVNamespace(_ *rpcContext, req proto.Message) (proto.Message, error) {
	in := req.(*pb.DeleteKVNamespaceRequest)
	if strings.TrimSpace(in.GetId()) == "" {
		return nil, NewStatusError(CodeInvalidArgument, "id is required")
	}
	if err := h.store.Resources().DeleteKVNamespace(in.GetId()); err != nil && !errors.Is(err, store.ErrNotFound) {
		return nil, NewStatusError(CodeInternal, err.Error())
	}
	return &pb.DeleteKVNamespaceResponse{Deleted: true}, nil
}

func (h *Handler) resListKVKeys(rc *rpcContext, req proto.Message) (proto.Message, error) {
	in := req.(*pb.ListKVKeysRequest)
	ns := strings.TrimSpace(in.GetNamespaceId())
	if ns == "" {
		return nil, NewStatusError(CodeInvalidArgument, "namespace_id is required")
	}
	if h.rpc != nil && h.rpc.Configured() {
		if res, err := h.rpc.KVList(rc.ctx, ns, in.GetPrefix(), in.GetCursor(), int(in.GetLimit())); err == nil {
			out := &pb.ListKVKeysResponse{ListComplete: true}
			if lc, ok := res["list_complete"].(bool); ok {
				out.ListComplete = lc
			}
			if cur, ok := res["cursor"].(string); ok {
				out.Cursor = cur
			}
			if keys, ok := res["keys"].([]any); ok {
				for _, item := range keys {
					if m, ok := item.(map[string]any); ok {
						name, _ := m["name"].(string)
						out.Keys = append(out.Keys, &pb.KVKeyInfo{Name: name})
					}
				}
			}
			return out, nil
		}
	}
	local := h.store.Resources().LocalKVList(ns, in.GetPrefix())
	keys := make([]*pb.KVKeyInfo, 0, len(local))
	for _, k := range local {
		name, _ := k["name"].(string)
		keys = append(keys, &pb.KVKeyInfo{Name: name})
	}
	return &pb.ListKVKeysResponse{Keys: keys, ListComplete: true}, nil
}

func (h *Handler) resGetKVValue(rc *rpcContext, req proto.Message) (proto.Message, error) {
	in := req.(*pb.GetKVValueRequest)
	if strings.TrimSpace(in.GetNamespaceId()) == "" || strings.TrimSpace(in.GetKey()) == "" {
		return nil, NewStatusError(CodeInvalidArgument, "namespace_id and key are required")
	}
	if h.rpc != nil && h.rpc.Configured() {
		if val, found, err := h.rpc.KVGet(rc.ctx, in.GetNamespaceId(), in.GetKey()); err == nil {
			return &pb.GetKVValueResponse{Found: found, Value: string(val)}, nil
		}
	}
	val, found := h.store.Resources().LocalKVGet(in.GetNamespaceId(), in.GetKey())
	return &pb.GetKVValueResponse{Found: found, Value: string(val)}, nil
}

func (h *Handler) resPutKVValue(rc *rpcContext, req proto.Message) (proto.Message, error) {
	in := req.(*pb.PutKVValueRequest)
	if strings.TrimSpace(in.GetNamespaceId()) == "" || strings.TrimSpace(in.GetKey()) == "" {
		return nil, NewStatusError(CodeInvalidArgument, "namespace_id and key are required")
	}
	if h.rpc != nil && h.rpc.Configured() {
		if err := h.rpc.KVPut(rc.ctx, in.GetNamespaceId(), in.GetKey(), []byte(in.GetValue()), int(in.GetExpirationTtl())); err != nil {
			return nil, NewStatusError(CodeUnavailable, err.Error())
		}
	}
	h.store.Resources().LocalKVPut(in.GetNamespaceId(), in.GetKey(), []byte(in.GetValue()))
	return &pb.PutKVValueResponse{Ok: true}, nil
}

func (h *Handler) resDeleteKVValue(rc *rpcContext, req proto.Message) (proto.Message, error) {
	in := req.(*pb.DeleteKVValueRequest)
	if strings.TrimSpace(in.GetNamespaceId()) == "" || strings.TrimSpace(in.GetKey()) == "" {
		return nil, NewStatusError(CodeInvalidArgument, "namespace_id and key are required")
	}
	if h.rpc != nil && h.rpc.Configured() {
		_ = h.rpc.KVDelete(rc.ctx, in.GetNamespaceId(), in.GetKey())
	}
	h.store.Resources().LocalKVDelete(in.GetNamespaceId(), in.GetKey())
	return &pb.DeleteKVValueResponse{Deleted: true}, nil
}

// --- R2 ---

func (h *Handler) resListR2Buckets(rc *rpcContext, _ proto.Message) (proto.Message, error) {
	list := h.ui.MergedR2Buckets(rc.ctx)
	out := make([]*pb.R2Bucket, 0, len(list))
	for _, b := range list {
		item := &pb.R2Bucket{
			Name:      b.Name,
			Region:    b.Location,
			CreatedAt: b.CreationDate.UTC().Format(time.RFC3339),
		}
		if b.Backing != nil {
			item.Provider = b.Backing.Provider
			item.BackingBucket = b.Backing.BackingBucket
			item.Endpoint = b.Backing.Endpoint
			if b.Backing.Region != "" {
				item.Region = b.Backing.Region
			}
		}
		out = append(out, item)
	}
	return &pb.ListR2BucketsResponse{Buckets: out}, nil
}

func (h *Handler) resCreateR2Bucket(rc *rpcContext, req proto.Message) (proto.Message, error) {
	in := req.(*pb.CreateR2BucketRequest)
	name := strings.TrimSpace(in.GetName())
	if name == "" {
		return nil, NewStatusError(CodeInvalidArgument, "bucket name is required")
	}
	b := h.store.Resources().CreateR2Bucket(name, "")
	if bk := in.GetBacking(); bk != nil && bk.GetProvider() != "" {
		cfg := protoR2BackingToModel(bk)
		if h.rpc != nil && h.rpc.Configured() {
			if _, err := h.rpc.R2ConfigureBucket(rc.ctx, name, cfg); err != nil {
				return nil, NewStatusError(CodeUnavailable, err.Error())
			}
		}
		san := h.store.Resources().SetR2BucketBacking(name, cfg)
		b.Backing = &san
	}
	out := &pb.R2Bucket{Name: b.Name, CreatedAt: b.CreationDate.UTC().Format(time.RFC3339)}
	if b.Backing != nil {
		out.Provider = b.Backing.Provider
		out.BackingBucket = b.Backing.BackingBucket
		out.Endpoint = b.Backing.Endpoint
		out.Region = b.Backing.Region
	}
	return &pb.CreateR2BucketResponse{Bucket: out}, nil
}

func (h *Handler) resDeleteR2Bucket(_ *rpcContext, req proto.Message) (proto.Message, error) {
	in := req.(*pb.DeleteR2BucketRequest)
	if strings.TrimSpace(in.GetName()) == "" {
		return nil, NewStatusError(CodeInvalidArgument, "bucket name is required")
	}
	_ = h.store.Resources().DeleteR2Bucket(in.GetName())
	return &pb.DeleteR2BucketResponse{Deleted: true}, nil
}

func (h *Handler) resGetR2Backing(_ *rpcContext, req proto.Message) (proto.Message, error) {
	in := req.(*pb.GetR2BackingRequest)
	if strings.TrimSpace(in.GetBucket()) == "" {
		return nil, NewStatusError(CodeInvalidArgument, "bucket is required")
	}
	cfg := h.store.Resources().GetR2BucketBacking(in.GetBucket())
	return &pb.GetR2BackingResponse{Backing: modelR2BackingToProto(in.GetBucket(), cfg)}, nil
}

func (h *Handler) resConfigureR2Backing(rc *rpcContext, req proto.Message) (proto.Message, error) {
	in := req.(*pb.ConfigureR2BackingRequest)
	bk := in.GetBacking()
	if bk == nil || strings.TrimSpace(bk.GetBucket()) == "" {
		return nil, NewStatusError(CodeInvalidArgument, "backing.bucket is required")
	}
	provider := strings.ToLower(strings.TrimSpace(bk.GetProvider()))
	if provider != "s3" && provider != "filesystem" && provider != "memory" {
		return nil, NewStatusError(CodeInvalidArgument, "provider must be 's3', 'filesystem', or 'memory'")
	}
	cfg := protoR2BackingToModel(bk)
	cfg.Provider = provider
	if provider == "s3" && strings.TrimSpace(cfg.BackingBucket) == "" {
		return nil, NewStatusError(CodeFailedPrecondition, "backing_bucket is required for s3 provider")
	}
	if h.rpc != nil && h.rpc.Configured() {
		if _, err := h.rpc.R2ConfigureBucket(rc.ctx, bk.GetBucket(), cfg); err != nil {
			return nil, NewStatusError(CodeUnavailable, err.Error())
		}
	}
	san := h.store.Resources().SetR2BucketBacking(bk.GetBucket(), cfg)
	return &pb.ConfigureR2BackingResponse{Backing: modelR2BackingToProto(bk.GetBucket(), san)}, nil
}

func (h *Handler) resListR2Objects(rc *rpcContext, req proto.Message) (proto.Message, error) {
	in := req.(*pb.ListR2ObjectsRequest)
	bucket := strings.TrimSpace(in.GetBucket())
	if bucket == "" {
		return nil, NewStatusError(CodeInvalidArgument, "bucket is required")
	}
	if h.rpc != nil && h.rpc.Configured() {
		if res, err := h.rpc.R2ListObjects(rc.ctx, bucket, in.GetPrefix(), in.GetCursor(), int(in.GetLimit())); err == nil {
			out := &pb.ListR2ObjectsResponse{}
			if tr, ok := res["truncated"].(bool); ok {
				out.Truncated = tr
			}
			if cur, ok := res["cursor"].(string); ok {
				out.Cursor = cur
			}
			if objs, ok := res["objects"].([]any); ok {
				for _, item := range objs {
					if m, ok := item.(map[string]any); ok {
						info := &pb.R2ObjectInfo{}
						info.Key, _ = m["key"].(string)
						if sz, ok := m["size"].(float64); ok {
							info.Size = int64(sz)
						}
						info.Etag, _ = m["etag"].(string)
						info.ContentType, _ = m["content_type"].(string)
						out.Objects = append(out.Objects, info)
					}
				}
			}
			return out, nil
		}
	}
	local := h.store.Resources().LocalR2ListObjects(bucket, in.GetPrefix())
	out := make([]*pb.R2ObjectInfo, 0, len(local))
	for _, item := range local {
		info := &pb.R2ObjectInfo{}
		info.Key, _ = item["key"].(string)
		if sz, ok := item["size"].(int); ok {
			info.Size = int64(sz)
		}
		info.ContentType, _ = item["content_type"].(string)
		out = append(out, info)
	}
	return &pb.ListR2ObjectsResponse{Objects: out}, nil
}

func (h *Handler) resGetR2Object(rc *rpcContext, req proto.Message) (proto.Message, error) {
	in := req.(*pb.GetR2ObjectRequest)
	if strings.TrimSpace(in.GetBucket()) == "" || strings.TrimSpace(in.GetKey()) == "" {
		return nil, NewStatusError(CodeInvalidArgument, "bucket and key are required")
	}
	if h.rpc != nil && h.rpc.Configured() {
		if data, ct, found, err := h.rpc.R2GetObject(rc.ctx, in.GetBucket(), in.GetKey()); err == nil {
			return &pb.GetR2ObjectResponse{
				Found:    found,
				Info:     &pb.R2ObjectInfo{Key: in.GetKey(), Size: int64(len(data)), ContentType: ct},
				Body:     data,
				BodyText: string(data),
			}, nil
		}
	}
	data, ct, found := h.store.Resources().LocalR2GetObject(in.GetBucket(), in.GetKey())
	return &pb.GetR2ObjectResponse{
		Found:    found,
		Info:     &pb.R2ObjectInfo{Key: in.GetKey(), Size: int64(len(data)), ContentType: ct},
		Body:     data,
		BodyText: string(data),
	}, nil
}

func (h *Handler) resPutR2Object(rc *rpcContext, req proto.Message) (proto.Message, error) {
	in := req.(*pb.PutR2ObjectRequest)
	if strings.TrimSpace(in.GetBucket()) == "" || strings.TrimSpace(in.GetKey()) == "" {
		return nil, NewStatusError(CodeInvalidArgument, "bucket and key are required")
	}
	data := in.GetBody()
	if len(data) == 0 && in.GetBodyText() != "" {
		data = []byte(in.GetBodyText())
	}
	ct := nonEmpty(in.GetContentType(), "application/octet-stream")
	if h.rpc != nil && h.rpc.Configured() {
		if _, err := h.rpc.R2PutObject(rc.ctx, in.GetBucket(), in.GetKey(), data, ct); err != nil {
			return nil, NewStatusError(CodeUnavailable, err.Error())
		}
	}
	h.store.Resources().LocalR2PutObject(in.GetBucket(), in.GetKey(), data, ct)
	return &pb.PutR2ObjectResponse{
		Info: &pb.R2ObjectInfo{
			Key:         in.GetKey(),
			Size:        int64(len(data)),
			ContentType: ct,
			UploadedAt:  time.Now().UTC().Format(time.RFC3339),
		},
	}, nil
}

func (h *Handler) resDeleteR2Object(rc *rpcContext, req proto.Message) (proto.Message, error) {
	in := req.(*pb.DeleteR2ObjectRequest)
	if strings.TrimSpace(in.GetBucket()) == "" || strings.TrimSpace(in.GetKey()) == "" {
		return nil, NewStatusError(CodeInvalidArgument, "bucket and key are required")
	}
	if h.rpc != nil && h.rpc.Configured() {
		_ = h.rpc.R2DeleteObject(rc.ctx, in.GetBucket(), in.GetKey())
	}
	h.store.Resources().LocalR2DeleteObject(in.GetBucket(), in.GetKey())
	return &pb.DeleteR2ObjectResponse{Deleted: true}, nil
}

// --- D1 ---

func (h *Handler) resListD1Databases(rc *rpcContext, _ proto.Message) (proto.Message, error) {
	list := h.ui.MergedD1Databases(rc.ctx)
	out := make([]*pb.D1Database, 0, len(list))
	for _, db := range list {
		out = append(out, &pb.D1Database{
			Uuid:      db.UUID,
			Name:      db.Name,
			Backend:   "sqlite",
			CreatedAt: db.CreatedAt.UTC().Format(time.RFC3339),
		})
	}
	return &pb.ListD1DatabasesResponse{Databases: out}, nil
}

func (h *Handler) resCreateD1Database(_ *rpcContext, req proto.Message) (proto.Message, error) {
	in := req.(*pb.CreateD1DatabaseRequest)
	if strings.TrimSpace(in.GetName()) == "" {
		return nil, NewStatusError(CodeInvalidArgument, "database name is required")
	}
	db := h.store.Resources().CreateD1Database(in.GetName())
	return &pb.CreateD1DatabaseResponse{
		Database: &pb.D1Database{Uuid: db.UUID, Name: db.Name, Backend: "sqlite", CreatedAt: db.CreatedAt.UTC().Format(time.RFC3339)},
	}, nil
}

func (h *Handler) resDeleteD1Database(_ *rpcContext, req proto.Message) (proto.Message, error) {
	in := req.(*pb.DeleteD1DatabaseRequest)
	_ = h.store.Resources().DeleteD1Database(in.GetUuid())
	return &pb.DeleteD1DatabaseResponse{Deleted: true}, nil
}

func (h *Handler) resQueryD1(rc *rpcContext, req proto.Message) (proto.Message, error) {
	in := req.(*pb.QueryD1Request)
	if strings.TrimSpace(in.GetDatabaseId()) == "" || strings.TrimSpace(in.GetSql()) == "" {
		return nil, NewStatusError(CodeInvalidArgument, "database_id and sql are required")
	}
	var params []any
	if in.GetParamsJson() != "" {
		_ = json.Unmarshal([]byte(in.GetParamsJson()), &params)
	}
	if h.rpc != nil && h.rpc.Configured() {
		res, err := h.rpc.D1Query(rc.ctx, in.GetDatabaseId(), in.GetSql(), params)
		if err != nil {
			return &pb.QueryD1Response{Success: false, Error: err.Error()}, nil
		}
		resJSON, _ := json.Marshal(res["results"])
		metaJSON, _ := json.Marshal(res["meta"])
		return &pb.QueryD1Response{
			Success:     true,
			ResultsJson: string(resJSON),
			MetaJson:    string(metaJSON),
		}, nil
	}
	return &pb.QueryD1Response{
		Success:     true,
		ResultsJson: "[]",
		MetaJson:    `{"changes":0}`,
	}, nil
}

// --- Durable Objects ---

func (h *Handler) resListDurableObjects(rc *rpcContext, _ proto.Message) (proto.Message, error) {
	workers, _ := h.store.ListWorkers(rc.ctx)
	nsList := store.DiscoverDONamespaces(workers)
	out := make([]*pb.DurableObjectNamespace, 0, len(nsList))
	for _, ns := range nsList {
		out = append(out, &pb.DurableObjectNamespace{
			Id:        ns.ID,
			Name:      ns.Name,
			Script:    ns.Script,
			ClassName: ns.Class,
		})
	}
	return &pb.ListDurableObjectNamespacesResponse{Namespaces: out}, nil
}

func (h *Handler) resInspectDurableObject(rc *rpcContext, req proto.Message) (proto.Message, error) {
	in := req.(*pb.InspectDurableObjectRequest)
	if h.rpc != nil && h.rpc.Configured() {
		if raw, err := h.rpc.Call(rc.ctx, "do.list", map[string]any{
			"namespace": in.GetNamespaceName(),
			"object_id": in.GetObjectId(),
		}); err == nil {
			return &pb.InspectDurableObjectResponse{EntriesJson: string(raw)}, nil
		}
	}
	return &pb.InspectDurableObjectResponse{EntriesJson: "{}"}, nil
}

// --- Queues ---

func (h *Handler) resListQueues(_ *rpcContext, _ proto.Message) (proto.Message, error) {
	list := h.store.Resources().ListQueues()
	out := make([]*pb.QueueInfo, 0, len(list))
	for _, q := range list {
		consumers := make([]string, 0, len(q.Consumers))
		for _, c := range q.Consumers {
			consumers = append(consumers, c.ScriptName)
		}
		out = append(out, &pb.QueueInfo{
			Id:        q.QueueID,
			Name:      q.QueueName,
			Consumers: consumers,
		})
	}
	return &pb.ListQueuesResponse{Queues: out}, nil
}

func (h *Handler) resCreateQueue(_ *rpcContext, req proto.Message) (proto.Message, error) {
	in := req.(*pb.CreateQueueRequest)
	if strings.TrimSpace(in.GetName()) == "" {
		return nil, NewStatusError(CodeInvalidArgument, "queue name is required")
	}
	q := h.store.Resources().CreateQueue(in.GetName())
	return &pb.CreateQueueResponse{Queue: &pb.QueueInfo{Id: q.QueueID, Name: q.QueueName}}, nil
}

func (h *Handler) resSendQueueMessage(rc *rpcContext, req proto.Message) (proto.Message, error) {
	in := req.(*pb.SendQueueMessageRequest)
	if strings.TrimSpace(in.GetQueue()) == "" {
		return nil, NewStatusError(CodeInvalidArgument, "queue is required")
	}
	var payload any
	if in.GetBodyJson() != "" {
		if err := json.Unmarshal([]byte(in.GetBodyJson()), &payload); err != nil {
			payload = in.GetBodyJson()
		}
	}
	if h.rpc != nil && h.rpc.Configured() {
		if err := h.rpc.QueueSend(rc.ctx, in.GetQueue(), payload); err != nil {
			return nil, NewStatusError(CodeUnavailable, err.Error())
		}
	}
	return &pb.SendQueueMessageResponse{MessageId: "msg-" + store.NewUUID()[:12]}, nil
}

func (h *Handler) resGetQueueStats(rc *rpcContext, req proto.Message) (proto.Message, error) {
	in := req.(*pb.GetQueueStatsRequest)
	info := &pb.QueueInfo{Name: in.GetQueue()}
	if h.rpc != nil && h.rpc.Configured() {
		if st, err := h.rpc.QueueStats(rc.ctx, in.GetQueue()); err == nil && st != nil {
			if v, ok := st["depth"].(float64); ok {
				info.PendingMessages = int64(v)
			}
			if v, ok := st["delivered"].(float64); ok {
				info.DeliveredMessages = int64(v)
			}
			if v, ok := st["dlq"].(float64); ok {
				info.DeadLetterMessages = int64(v)
			}
		}
	}
	return &pb.GetQueueStatsResponse{Queue: info}, nil
}

// --- Analytics, Vectorize, Workflows, Secrets Store, Native Binding Invoke ---

func (h *Handler) resListAnalyticsDatasets(_ *rpcContext, _ proto.Message) (proto.Message, error) {
	names := h.store.Resources().ListAnalyticsDatasets()
	out := make([]*pb.AnalyticsDataset, 0, len(names))
	for _, name := range names {
		pts := h.store.Resources().LocalAnalyticsQuery(name, 1000)
		out = append(out, &pb.AnalyticsDataset{Name: name, PointCount: int64(len(pts))})
	}
	return &pb.ListAnalyticsDatasetsResponse{Datasets: out}, nil
}

func (h *Handler) resQueryAnalytics(rc *rpcContext, req proto.Message) (proto.Message, error) {
	in := req.(*pb.QueryAnalyticsRequest)
	limit := int(in.GetLimit())
	if limit <= 0 {
		limit = 50
	}
	if h.rpc != nil && h.rpc.Configured() {
		if res, err := h.rpc.AnalyticsQuery(rc.ctx, in.GetDataset(), limit); err == nil {
			raw, _ := json.Marshal(res["datapoints"])
			var cnt int64
			if arr, ok := res["datapoints"].([]any); ok {
				cnt = int64(len(arr))
			}
			return &pb.QueryAnalyticsResponse{PointsJson: string(raw), Count: cnt}, nil
		}
	}
	pts := h.store.Resources().LocalAnalyticsQuery(in.GetDataset(), limit)
	raw, _ := json.Marshal(pts)
	return &pb.QueryAnalyticsResponse{PointsJson: string(raw), Count: int64(len(pts))}, nil
}

func (h *Handler) resQueryAnalyticsSQL(rc *rpcContext, req proto.Message) (proto.Message, error) {
	in := req.(*pb.QueryAnalyticsSQLRequest)
	if !h.cfg.IsBindingEnabled("analytics_sql") {
		return nil, NewStatusError(CodePermissionDenied, "binding analytics_sql is disabled")
	}
	var params map[string]any
	if in.GetParamsJson() != "" {
		_ = json.Unmarshal([]byte(in.GetParamsJson()), &params)
	}
	if h.rpc != nil && h.rpc.Configured() {
		res, status, err := h.rpc.NativeBindingInvoke(rc.ctx, "analytics_sql", "query", map[string]any{
			"query":  in.GetQuery(),
			"params": params,
		})
		if status == http.StatusPreconditionFailed {
			return nil, NewStatusError(CodeFailedPrecondition, "analytics_sql downstream (ClickHouse) is not configured")
		}
		if err == nil && res != nil {
			dataJSON, _ := json.Marshal(res["data"])
			metaJSON, _ := json.Marshal(res["meta"])
			var rows int64
			if r, ok := res["rows"].(float64); ok {
				rows = int64(r)
			}
			return &pb.QueryAnalyticsSQLResponse{DataJson: string(dataJSON), MetaJson: string(metaJSON), Rows: rows}, nil
		}
	}
	return &pb.QueryAnalyticsSQLResponse{DataJson: "[]", MetaJson: "[]", Rows: 0}, nil
}

func (h *Handler) resListVectorizeIndexes(rc *rpcContext, _ proto.Message) (proto.Message, error) {
	out := make([]*pb.VectorizeIndex, 0)
	if h.rpc != nil && h.rpc.Configured() {
		if res, _, err := h.rpc.NativeBindingInvoke(rc.ctx, "vectorize", "list_indexes", map[string]any{}); err == nil {
			if items, ok := res["indexes"].([]any); ok {
				for _, item := range items {
					if m, ok := item.(map[string]any); ok {
						vi := &pb.VectorizeIndex{}
						vi.Name, _ = m["name"].(string)
						vi.Metric, _ = m["metric"].(string)
						if d, ok := m["dimensions"].(float64); ok {
							vi.Dimensions = int32(d)
						}
						if c, ok := m["vector_count"].(float64); ok {
							vi.VectorCount = int64(c)
						}
						out = append(out, vi)
					}
				}
			}
		}
	}
	return &pb.ListVectorizeIndexesResponse{Indexes: out}, nil
}

func (h *Handler) resQueryVectorize(rc *rpcContext, req proto.Message) (proto.Message, error) {
	in := req.(*pb.QueryVectorizeRequest)
	if !h.cfg.IsBindingEnabled("vectorize") {
		return nil, NewStatusError(CodePermissionDenied, "binding vectorize is disabled")
	}
	if h.rpc != nil && h.rpc.Configured() {
		payload := map[string]any{
			"index":     in.GetIndexName(),
			"vector":    in.GetVector(),
			"topK":      in.GetTopK(),
			"namespace": in.GetNamespace(),
		}
		if in.GetFilterJson() != "" {
			var f any
			if json.Unmarshal([]byte(in.GetFilterJson()), &f) == nil {
				payload["filter"] = f
			}
		}
		res, status, err := h.rpc.NativeBindingInvoke(rc.ctx, "vectorize", "query", payload)
		if status == http.StatusPreconditionFailed {
			return nil, NewStatusError(CodeFailedPrecondition, "vectorize downstream is not configured")
		}
		if err == nil && res != nil {
			raw, _ := json.Marshal(res["matches"])
			var cnt int32
			if c, ok := res["count"].(float64); ok {
				cnt = int32(c)
			}
			return &pb.QueryVectorizeResponse{MatchesJson: string(raw), Count: cnt}, nil
		}
	}
	return &pb.QueryVectorizeResponse{MatchesJson: "[]", Count: 0}, nil
}

func (h *Handler) resListWorkflows(rc *rpcContext, _ proto.Message) (proto.Message, error) {
	out := make([]*pb.WorkflowSummary, 0)
	if h.rpc != nil && h.rpc.Configured() {
		if res, _, err := h.rpc.NativeBindingInvoke(rc.ctx, "workflows", "list_workflows", map[string]any{}); err == nil {
			if items, ok := res["workflows"].([]any); ok {
				for _, item := range items {
					if m, ok := item.(map[string]any); ok {
						wf := &pb.WorkflowSummary{}
						wf.Name, _ = m["name"].(string)
						wf.ClassName, _ = m["class_name"].(string)
						wf.ScriptName, _ = m["script_name"].(string)
						if c, ok := m["instance_count"].(float64); ok {
							wf.InstanceCount = int64(c)
						}
						out = append(out, wf)
					}
				}
			}
		}
	}
	return &pb.ListWorkflowsResponse{Workflows: out}, nil
}

func (h *Handler) resTriggerWorkflow(rc *rpcContext, req proto.Message) (proto.Message, error) {
	in := req.(*pb.TriggerWorkflowRequest)
	if strings.TrimSpace(in.GetWorkflowName()) == "" {
		return nil, NewStatusError(CodeInvalidArgument, "workflow_name is required")
	}
	if !h.cfg.IsBindingEnabled("workflows") {
		return nil, NewStatusError(CodePermissionDenied, "binding workflows is disabled")
	}
	var params any
	if in.GetParamsJson() != "" {
		_ = json.Unmarshal([]byte(in.GetParamsJson()), &params)
	}
	if h.rpc != nil && h.rpc.Configured() {
		res, _, err := h.rpc.NativeBindingInvoke(rc.ctx, "workflows", "create", map[string]any{
			"workflow": in.GetWorkflowName(),
			"id":       in.GetInstanceId(),
			"params":   params,
		})
		if err == nil && res != nil {
			id, _ := res["id"].(string)
			status, _ := res["status"].(string)
			outJSON, _ := json.Marshal(res["output"])
			return &pb.TriggerWorkflowResponse{
				InstanceId: nonEmpty(id, in.GetInstanceId()),
				Status:     nonEmpty(status, "queued"),
				OutputJson: string(outJSON),
			}, nil
		}
	}
	return &pb.TriggerWorkflowResponse{
		InstanceId: nonEmpty(in.GetInstanceId(), "wf-"+store.NewUUID()[:12]),
		Status:     "queued",
		OutputJson: "{}",
	}, nil
}

func (h *Handler) resListSecretsStoreSecrets(rc *rpcContext, req proto.Message) (proto.Message, error) {
	in := req.(*pb.ListSecretsStoreSecretsRequest)
	out := make([]*pb.SecretsStoreSecret, 0)
	if h.rpc != nil && h.rpc.Configured() {
		if res, _, err := h.rpc.NativeBindingInvoke(rc.ctx, "secrets_store", "list_secrets", map[string]any{"store_id": in.GetStoreId()}); err == nil {
			if items, ok := res["secrets"].([]any); ok {
				for _, item := range items {
					if m, ok := item.(map[string]any); ok {
						sc := &pb.SecretsStoreSecret{}
						sc.StoreId, _ = m["store_id"].(string)
						sc.Name, _ = m["name"].(string)
						sc.UpdatedAt, _ = m["updated_at"].(string)
						out = append(out, sc)
					}
				}
			}
		}
	}
	return &pb.ListSecretsStoreSecretsResponse{Secrets: out}, nil
}

func (h *Handler) resPutSecretsStoreSecret(rc *rpcContext, req proto.Message) (proto.Message, error) {
	in := req.(*pb.PutSecretsStoreSecretRequest)
	if strings.TrimSpace(in.GetStoreId()) == "" || strings.TrimSpace(in.GetName()) == "" {
		return nil, NewStatusError(CodeInvalidArgument, "store_id and name are required")
	}
	if !h.cfg.IsBindingEnabled("secrets_store") {
		return nil, NewStatusError(CodePermissionDenied, "binding secrets_store is disabled")
	}
	if h.rpc != nil && h.rpc.Configured() {
		_, _, _ = h.rpc.NativeBindingInvoke(rc.ctx, "secrets_store", "put", map[string]any{
			"store_id": in.GetStoreId(),
			"name":     in.GetName(),
			"value":    in.GetValue(),
		})
	}
	return &pb.PutSecretsStoreSecretResponse{
		Secret: &pb.SecretsStoreSecret{
			StoreId:   in.GetStoreId(),
			Name:      in.GetName(),
			UpdatedAt: time.Now().UTC().Format(time.RFC3339),
		},
	}, nil
}

func (h *Handler) resDeleteSecretsStoreSecret(rc *rpcContext, req proto.Message) (proto.Message, error) {
	in := req.(*pb.DeleteSecretsStoreSecretRequest)
	if h.rpc != nil && h.rpc.Configured() {
		_, _, _ = h.rpc.NativeBindingInvoke(rc.ctx, "secrets_store", "delete", map[string]any{
			"store_id": in.GetStoreId(),
			"name":     in.GetName(),
		})
	}
	return &pb.DeleteSecretsStoreSecretResponse{Deleted: true}, nil
}

func (h *Handler) resInvokeNativeBinding(rc *rpcContext, req proto.Message) (proto.Message, error) {
	in := req.(*pb.InvokeNativeBindingRequest)
	key := strings.ToLower(strings.TrimSpace(in.GetBindingKey()))
	op := strings.TrimSpace(in.GetOp())
	if key == "" || op == "" {
		return nil, NewStatusError(CodeInvalidArgument, "binding_key and op are required")
	}
	if !h.cfg.IsBindingEnabled(key) {
		return nil, NewStatusError(CodePermissionDenied, "binding "+key+" is disabled by cluster configuration (bindings."+key+".enabled=false)")
	}
	var payload map[string]any
	if in.GetPayloadJson() != "" {
		_ = json.Unmarshal([]byte(in.GetPayloadJson()), &payload)
	}
	start := time.Now()
	res, status, err := h.rpc.NativeBindingInvoke(rc.ctx, key, op, payload)
	dur := time.Since(start).Milliseconds()
	if err != nil {
		if status == http.StatusForbidden {
			return nil, NewStatusError(CodePermissionDenied, err.Error())
		}
		if status == http.StatusPreconditionFailed {
			return nil, NewStatusError(CodeFailedPrecondition, err.Error())
		}
		return &pb.InvokeNativeBindingResponse{
			Ok:           false,
			ErrorCode:    "rpc_error",
			ErrorMessage: err.Error(),
			DurationMs:   dur,
		}, nil
	}
	resJSON, _ := json.Marshal(res)
	return &pb.InvokeNativeBindingResponse{
		Ok:         true,
		ResultJson: string(resJSON),
		DurationMs: dur,
	}, nil
}

func protoR2BackingToModel(bk *pb.R2BackingConfig) model.R2BackingConfig {
	return model.R2BackingConfig{
		Provider:        bk.GetProvider(),
		Endpoint:        bk.GetEndpoint(),
		Region:          bk.GetRegion(),
		BackingBucket:   bk.GetBackingBucket(),
		Prefix:          bk.GetPrefix(),
		AccessKeyID:     bk.GetAccessKeyId(),
		SecretAccessKey: bk.GetSecretAccessKey(),
		Path:            bk.GetPath(),
	}
}

func modelR2BackingToProto(bucket string, cfg model.R2BackingConfig) *pb.R2BackingConfig {
	san := cfg.Sanitized()
	return &pb.R2BackingConfig{
		Bucket:        bucket,
		Provider:      san.Provider,
		Endpoint:      san.Endpoint,
		Region:        san.Region,
		BackingBucket: san.BackingBucket,
		Prefix:        san.Prefix,
		AccessKeyId:   san.AccessKeyID,
		Path:          san.Path,
	}
}
