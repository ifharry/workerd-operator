package grpcweb

import (
	"encoding/json"
	"errors"
	"strings"
	"time"

	"google.golang.org/protobuf/proto"

	pb "github.com/ifharry/workerd-operator/api/internal/grpcweb/workerdv1"
	"github.com/ifharry/workerd-operator/api/internal/model"
	"github.com/ifharry/workerd-operator/api/internal/rpcclient"
	"github.com/ifharry/workerd-operator/api/internal/store"
)

func (h *Handler) registerBindingService() {
	const svc = "BindingService"
	h.register(svc, "ListBindingCatalog", rpcEntry{
		newReq: func() proto.Message { return &pb.ListBindingCatalogRequest{} },
		invoke: h.bindingListCatalog,
	})
	h.register(svc, "ListWorkerBindings", rpcEntry{
		newReq: func() proto.Message { return &pb.ListWorkerBindingsRequest{} },
		invoke: h.bindingListWorkerBindings,
	})
	h.register(svc, "UpdateWorkerBindings", rpcEntry{
		mutating: true,
		newReq:   func() proto.Message { return &pb.UpdateWorkerBindingsRequest{} },
		invoke:   h.bindingUpdateWorkerBindings,
	})
	h.register(svc, "ListCustomBindings", rpcEntry{
		newReq: func() proto.Message { return &pb.ListCustomBindingsRequest{} },
		invoke: h.bindingListCustomBindings,
	})
	h.register(svc, "UpsertCustomBinding", rpcEntry{
		mutating: true,
		newReq:   func() proto.Message { return &pb.UpsertCustomBindingRequest{} },
		invoke:   h.bindingUpsertCustomBinding,
	})
	h.register(svc, "DeleteCustomBinding", rpcEntry{
		mutating: true,
		newReq:   func() proto.Message { return &pb.DeleteCustomBindingRequest{} },
		invoke:   h.bindingDeleteCustomBinding,
	})
	h.register(svc, "TestCustomBinding", rpcEntry{
		newReq: func() proto.Message { return &pb.TestCustomBindingRequest{} },
		invoke: h.bindingTestCustomBinding,
	})
}

// enrichedCatalogResponse wraps pb.ListBindingCatalogResponse so binary protobuf encoding
// uses the exact generated proto message while JSON encoding also surfaces the Phase 6
// downstream configuration fields (requiresDownstream, downstreamConfigured, downstreamProvider, downstreamHint).
type enrichedCatalogResponse struct {
	*pb.ListBindingCatalogResponse
	entries []model.BindingCatalogEntry
}

func (r *enrichedCatalogResponse) MarshalGRPCWebJSON() ([]byte, error) {
	items := make([]map[string]any, 0, len(r.entries))
	for _, e := range r.entries {
		wTypes := e.WranglerTypes
		if wTypes == nil {
			wTypes = []string{}
		}
		methods := e.Methods
		if methods == nil {
			methods = []string{}
		}
		items = append(items, map[string]any{
			"key":                  e.Key,
			"name":                 e.Name,
			"category":             e.Category,
			"description":          e.Description,
			"wranglerTypes":        wTypes,
			"tomlBlock":            e.TomlBlock,
			"helmFlag":             e.HelmFlag,
			"enabled":              e.Enabled,
			"backend":              e.Backend,
			"workerCount":          e.WorkerCount,
			"resourceCount":        e.ResourceCount,
			"docsUrl":              e.DocsURL,
			"methods":              methods,
			"requiresDownstream":   e.RequiresDownstream,
			"downstreamConfigured": e.DownstreamConfigured,
			"downstreamProvider":   e.DownstreamProvider,
			"downstreamHint":       e.DownstreamHint,
		})
	}
	return json.Marshal(map[string]any{
		"bindings":     items,
		"totalCount":   r.GetTotalCount(),
		"enabledCount": r.GetEnabledCount(),
	})
}

func (h *Handler) bindingListCatalog(rc *rpcContext, req proto.Message) (proto.Message, error) {
	in := req.(*pb.ListBindingCatalogRequest)
	catFilter := strings.TrimSpace(in.GetCategory())

	all := h.ui.BuildBindingCatalog(rc.ctx)
	enabledCount := int32(0)
	filteredModel := make([]model.BindingCatalogEntry, 0, len(all))
	filteredProto := make([]*pb.BindingCatalogEntry, 0, len(all))

	for _, e := range all {
		if e.Enabled {
			enabledCount++
		}
		if catFilter != "" && !strings.EqualFold(e.Category, catFilter) {
			continue
		}
		if in.GetOnlyEnabled() && !e.Enabled {
			continue
		}
		filteredModel = append(filteredModel, e)
		filteredProto = append(filteredProto, &pb.BindingCatalogEntry{
			Key:           e.Key,
			Name:          e.Name,
			Category:      e.Category,
			Description:   e.Description,
			WranglerTypes: e.WranglerTypes,
			TomlBlock:     e.TomlBlock,
			HelmFlag:      e.HelmFlag,
			Enabled:       e.Enabled,
			Backend:       e.Backend,
			WorkerCount:   int32(e.WorkerCount),
			ResourceCount: int32(e.ResourceCount),
			DocsUrl:       e.DocsURL,
			Methods:       e.Methods,
		})
	}

	return &enrichedCatalogResponse{
		ListBindingCatalogResponse: &pb.ListBindingCatalogResponse{
			Bindings:     filteredProto,
			TotalCount:   int32(len(all)),
			EnabledCount: enabledCount,
		},
		entries: filteredModel,
	}, nil
}

func (h *Handler) bindingListWorkerBindings(rc *rpcContext, req proto.Message) (proto.Message, error) {
	in := req.(*pb.ListWorkerBindingsRequest)
	name := strings.TrimSpace(in.GetWorkerName())
	if name == "" {
		return nil, NewStatusError(CodeInvalidArgument, "worker_name is required")
	}
	wk, err := h.store.GetWorker(rc.ctx, name)
	if err != nil {
		if errors.Is(err, store.ErrNotFound) {
			return nil, NewStatusError(CodeNotFound, "worker not found: "+name)
		}
		return nil, NewStatusError(CodeInternal, err.Error())
	}
	return &pb.ListWorkerBindingsResponse{Bindings: modelBindingsToProto(wk.Bindings)}, nil
}

func (h *Handler) bindingUpdateWorkerBindings(rc *rpcContext, req proto.Message) (proto.Message, error) {
	in := req.(*pb.UpdateWorkerBindingsRequest)
	name := strings.TrimSpace(in.GetWorkerName())
	if name == "" {
		return nil, NewStatusError(CodeInvalidArgument, "worker_name is required")
	}
	for _, b := range in.GetBindings() {
		if key := model.CanonicalKeyForBindingType(b.GetType()); key != "" && !h.cfg.IsBindingEnabled(key) {
			return nil, NewStatusError(CodePermissionDenied, "binding "+key+" is disabled by cluster configuration (bindings."+key+".enabled=false)")
		}
	}
	saved, err := h.store.UpdateWorkerBindings(rc.ctx, name, protoBindingsToModel(in.GetBindings()))
	if err != nil {
		if errors.Is(err, store.ErrNotFound) {
			return nil, NewStatusError(CodeNotFound, "worker not found: "+name)
		}
		return nil, NewStatusError(CodeInternal, err.Error())
	}
	return &pb.UpdateWorkerBindingsResponse{Bindings: modelBindingsToProto(saved)}, nil
}

func (h *Handler) bindingListCustomBindings(rc *rpcContext, _ proto.Message) (proto.Message, error) {
	list, err := h.ui.MergedCustomBindings(rc.ctx)
	if err != nil {
		return nil, NewStatusError(CodeInternal, err.Error())
	}
	out := make([]*pb.CustomBindingSpec, 0, len(list))
	for _, cb := range list {
		out = append(out, customBindingToProto(cb))
	}
	return &pb.ListCustomBindingsResponse{Bindings: out}, nil
}

func (h *Handler) bindingUpsertCustomBinding(rc *rpcContext, req proto.Message) (proto.Message, error) {
	in := req.(*pb.UpsertCustomBindingRequest)
	b := in.GetBinding()
	if b == nil || strings.TrimSpace(b.GetName()) == "" || strings.TrimSpace(b.GetBindingType()) == "" || strings.TrimSpace(b.GetProviderKind()) == "" {
		return nil, NewStatusError(CodeInvalidArgument, "binding.name, binding.binding_type, and binding.provider_kind are required")
	}
	var defCfg map[string]any
	if b.GetDefaultConfigJson() != "" {
		_ = json.Unmarshal([]byte(b.GetDefaultConfigJson()), &defCfg)
	}
	saved, err := h.store.UpsertCustomBinding(rc.ctx, &model.CustomBinding{
		Name:          strings.TrimSpace(b.GetName()),
		Namespace:     b.GetNamespace(),
		BindingType:   strings.TrimSpace(b.GetBindingType()),
		Description:   b.GetDescription(),
		ProviderKind:  strings.TrimSpace(b.GetProviderKind()),
		Endpoint:      strings.TrimSpace(b.GetEndpoint()),
		Headers:       b.GetHeaders(),
		TimeoutMs:     int(b.GetTimeoutMs()),
		DefaultConfig: defCfg,
		Methods:       b.GetMethods(),
		ClientShim:    b.GetClientShim(),
	})
	if err != nil {
		return nil, NewStatusError(CodeInternal, err.Error())
	}
	return &pb.UpsertCustomBindingResponse{Binding: customBindingToProto(saved)}, nil
}

func (h *Handler) bindingDeleteCustomBinding(rc *rpcContext, req proto.Message) (proto.Message, error) {
	in := req.(*pb.DeleteCustomBindingRequest)
	if strings.TrimSpace(in.GetName()) == "" {
		return nil, NewStatusError(CodeInvalidArgument, "name is required")
	}
	if err := h.store.DeleteCustomBinding(rc.ctx, strings.TrimSpace(in.GetName())); err != nil {
		if errors.Is(err, store.ErrNotFound) {
			return nil, NewStatusError(CodeNotFound, "custom binding not found")
		}
		return nil, NewStatusError(CodeInternal, err.Error())
	}
	return &pb.DeleteCustomBindingResponse{Deleted: true}, nil
}

func (h *Handler) bindingTestCustomBinding(rc *rpcContext, req proto.Message) (proto.Message, error) {
	in := req.(*pb.TestCustomBindingRequest)
	bt := strings.TrimSpace(in.GetBindingType())
	method := strings.TrimSpace(in.GetMethod())
	if bt == "" || method == "" {
		return nil, NewStatusError(CodeInvalidArgument, "binding_type and method are required")
	}
	var args []any
	if in.GetArgsJson() != "" {
		_ = json.Unmarshal([]byte(in.GetArgsJson()), &args)
	}
	var cfg map[string]any
	if in.GetConfigJson() != "" {
		_ = json.Unmarshal([]byte(in.GetConfigJson()), &cfg)
	}
	if h.rpc == nil || !h.rpc.Configured() {
		return &pb.TestCustomBindingResponse{
			Ok:           false,
			ErrorCode:    "rpc_unconfigured",
			ErrorMessage: "erlang rpc is not configured",
		}, nil
	}
	start := time.Now()
	res, err := h.rpc.BindingInvoke(rc.ctx, rpcclient.BindingInvokeRequest{
		Worker:      "grpc-tester",
		Namespace:   h.cfg.WorkersNamespace,
		BindingType: bt,
		BindingName: strings.ToUpper(strings.ReplaceAll(bt, "-", "_")),
		Config:      cfg,
		Method:      method,
		Args:        args,
	})
	dur := time.Since(start).Milliseconds()
	if err != nil {
		return &pb.TestCustomBindingResponse{
			Ok:           false,
			ErrorCode:    "invoke_error",
			ErrorMessage: err.Error(),
			DurationMs:   dur,
		}, nil
	}
	resJSON, _ := json.Marshal(res)
	return &pb.TestCustomBindingResponse{
		Ok:         true,
		ResultJson: string(resJSON),
		DurationMs: dur,
	}, nil
}

func customBindingToProto(cb *model.CustomBinding) *pb.CustomBindingSpec {
	defJSON := ""
	if len(cb.DefaultConfig) > 0 {
		if raw, err := json.Marshal(cb.DefaultConfig); err == nil {
			defJSON = string(raw)
		}
	}
	return &pb.CustomBindingSpec{
		Name:              cb.Name,
		Namespace:         cb.Namespace,
		BindingType:       cb.BindingType,
		Description:       cb.Description,
		ProviderKind:      cb.ProviderKind,
		Endpoint:          cb.Endpoint,
		Headers:           cb.Headers,
		TimeoutMs:         int32(cb.TimeoutMs),
		DefaultConfigJson: defJSON,
		Methods:           cb.Methods,
		ClientShim:        cb.ClientShim,
		Registered:        cb.Registered,
		Builtin:           cb.Builtin,
	}
}
