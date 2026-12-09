package grpcweb

import (
	"bytes"
	"encoding/json"
	"errors"
	"io"
	"net/http"
	"strings"
	"time"

	"google.golang.org/protobuf/proto"

	"github.com/ifharry/workerd-operator/api/internal/gateway"
	pb "github.com/ifharry/workerd-operator/api/internal/grpcweb/workerdv1"
	"github.com/ifharry/workerd-operator/api/internal/model"
	"github.com/ifharry/workerd-operator/api/internal/store"
)

func (h *Handler) registerWorkerService() {
	const svc = "WorkerService"
	h.register(svc, "ListWorkers", rpcEntry{
		newReq: func() proto.Message { return &pb.ListWorkersRequest{} },
		invoke: h.workerListWorkers,
	})
	h.register(svc, "GetWorker", rpcEntry{
		newReq: func() proto.Message { return &pb.GetWorkerRequest{} },
		invoke: h.workerGetWorker,
	})
	h.register(svc, "DeployWorker", rpcEntry{
		mutating: true,
		newReq:   func() proto.Message { return &pb.DeployWorkerRequest{} },
		invoke:   h.workerDeployWorker,
	})
	h.register(svc, "DeleteWorker", rpcEntry{
		mutating: true,
		newReq:   func() proto.Message { return &pb.DeleteWorkerRequest{} },
		invoke:   h.workerDeleteWorker,
	})
	h.register(svc, "UpdateWorkerSettings", rpcEntry{
		mutating: true,
		newReq:   func() proto.Message { return &pb.UpdateWorkerSettingsRequest{} },
		invoke:   h.workerUpdateSettings,
	})
	h.register(svc, "UpdateWorkerScaling", rpcEntry{
		mutating: true,
		newReq:   func() proto.Message { return &pb.UpdateWorkerScalingRequest{} },
		invoke:   h.workerUpdateScaling,
	})
	h.register(svc, "ListDeployments", rpcEntry{
		newReq: func() proto.Message { return &pb.ListDeploymentsRequest{} },
		invoke: h.workerListDeployments,
	})
	h.register(svc, "RollbackDeployment", rpcEntry{
		mutating: true,
		newReq:   func() proto.Message { return &pb.RollbackDeploymentRequest{} },
		invoke:   h.workerRollbackDeployment,
	})
	h.register(svc, "InvokeWorker", rpcEntry{
		newReq: func() proto.Message { return &pb.InvokeWorkerRequest{} },
		invoke: h.workerInvokeWorker,
	})
	h.register(svc, "GetWorkerMetrics", rpcEntry{
		newReq: func() proto.Message { return &pb.GetWorkerMetricsRequest{} },
		invoke: h.workerGetMetrics,
	})
	h.register(svc, "ListWorkerSecrets", rpcEntry{
		newReq: func() proto.Message { return &pb.ListWorkerSecretsRequest{} },
		invoke: h.workerListSecrets,
	})
	h.register(svc, "UpsertWorkerSecret", rpcEntry{
		mutating: true,
		newReq:   func() proto.Message { return &pb.UpsertWorkerSecretRequest{} },
		invoke:   h.workerUpsertSecret,
	})
	h.register(svc, "DeleteWorkerSecret", rpcEntry{
		mutating: true,
		newReq:   func() proto.Message { return &pb.DeleteWorkerSecretRequest{} },
		invoke:   h.workerDeleteSecret,
	})
	h.register(svc, "GetWorkerLogs", rpcEntry{
		newReq: func() proto.Message { return &pb.GetWorkerLogsRequest{} },
		invoke: h.workerGetLogs,
	})
}

func (h *Handler) workerListWorkers(rc *rpcContext, req proto.Message) (proto.Message, error) {
	in := req.(*pb.ListWorkersRequest)
	workers, err := h.store.ListWorkers(rc.ctx)
	if err != nil {
		return nil, NewStatusError(CodeInternal, err.Error())
	}
	search := strings.ToLower(strings.TrimSpace(in.GetSearch()))
	nsFilter := strings.TrimSpace(in.GetNamespace())

	out := make([]*pb.WorkerSummary, 0, len(workers))
	for _, wk := range workers {
		if nsFilter != "" && wk.Namespace != nsFilter {
			continue
		}
		if search != "" && !strings.Contains(strings.ToLower(wk.Name), search) {
			continue
		}
		out = append(out, h.workerToProtoSummary(wk))
	}
	return &pb.ListWorkersResponse{Workers: out}, nil
}

func (h *Handler) workerGetWorker(rc *rpcContext, req proto.Message) (proto.Message, error) {
	in := req.(*pb.GetWorkerRequest)
	name := strings.TrimSpace(in.GetName())
	if name == "" {
		return nil, NewStatusError(CodeInvalidArgument, "worker name is required")
	}
	wk, err := h.store.GetWorker(rc.ctx, name)
	if err != nil {
		if errors.Is(err, store.ErrNotFound) {
			return nil, NewStatusError(CodeNotFound, "worker not found: "+name)
		}
		return nil, NewStatusError(CodeInternal, err.Error())
	}
	return &pb.GetWorkerResponse{Worker: h.workerToProtoDetail(wk)}, nil
}

func (h *Handler) workerDeployWorker(rc *rpcContext, req proto.Message) (proto.Message, error) {
	in := req.(*pb.DeployWorkerRequest)
	name := strings.TrimSpace(in.GetName())
	if name == "" {
		return nil, NewStatusError(CodeInvalidArgument, "worker name is required")
	}

	// Check disabled Helm bindings before deploying!
	for _, b := range in.GetBindings() {
		if key := model.CanonicalKeyForBindingType(b.GetType()); key != "" && !h.cfg.IsBindingEnabled(key) {
			return nil, NewStatusError(CodePermissionDenied, "binding "+key+" is disabled by cluster configuration (bindings."+key+".enabled=false)")
		}
	}

	mainMod := nonEmpty(in.GetMainModule(), "index.js")
	format := nonEmpty(in.GetFormat(), "esm")

	modules := make([]model.Module, 0, len(in.GetModules()))
	for _, m := range in.GetModules() {
		content := m.GetBinaryData()
		if len(content) == 0 && m.GetContent() != "" {
			content = []byte(m.GetContent())
		}
		modType := nonEmpty(m.GetType(), "esm")
		modules = append(modules, model.Module{
			Name:    nonEmpty(m.GetName(), mainMod),
			Type:    modType,
			Content: content,
			Text:    m.GetContent(),
		})
	}
	if len(modules) == 0 {
		if in.GetCode() == "" {
			return nil, NewStatusError(CodeInvalidArgument, "code or modules is required")
		}
		modType := "esm"
		if format == "sw" {
			modType = "cjs"
		}
		modules = []model.Module{{
			Name:        mainMod,
			Type:        modType,
			ContentType: "application/javascript+module",
			Content:     []byte(in.GetCode()),
			Text:        in.GetCode(),
		}}
	}

	bindings := protoBindingsToModel(in.GetBindings())
	uploadReq := store.UploadRequest{
		AccountID:    h.cfg.AccountID,
		Name:         name,
		Format:       format,
		MainModule:   mainMod,
		Bindings:     bindings,
		KeepBindings: []string{"secret_text", "secret_key"},
		Modules:      modules,
		Crons:        in.GetCrons(),
		Source:       "grpc-web",
		AuthorEmail:  h.effectivePrincipal(rc).User.Email,
		Annotations:  map[string]string{"workers/triggered_by": "grpc-web"},
	}
	if strings.TrimSpace(in.GetMessage()) != "" {
		uploadReq.Annotations["workers/message"] = strings.TrimSpace(in.GetMessage())
	}
	if s := in.GetSettings(); s != nil {
		uploadReq.CompatibilityDate = s.GetCompatibilityDate()
		uploadReq.CompatibilityFlags = s.GetCompatibilityFlags()
		uploadReq.Placement = s.GetPlacement()
		uploadReq.UsageModel = s.GetUsageModel()
		lp := s.GetLogpush()
		uploadReq.Logpush = &lp
	}
	if sc := in.GetScaling(); sc != nil {
		cfg := protoScalingToModel(sc)
		uploadReq.Scaling = &cfg
	}

	wk, _, dep, err := h.store.PutWorkerScript(rc.ctx, uploadReq)
	if err != nil {
		return nil, NewStatusError(CodeInternal, err.Error())
	}
	if h.gw != nil {
		h.gw.Concurrency().SetPolicy(wk.Name, wk.Scaling)
	}
	return &pb.DeployWorkerResponse{
		Worker:     h.workerToProtoDetail(wk),
		Deployment: deploymentToProto(wk, *dep),
	}, nil
}

func (h *Handler) workerDeleteWorker(rc *rpcContext, req proto.Message) (proto.Message, error) {
	in := req.(*pb.DeleteWorkerRequest)
	name := strings.TrimSpace(in.GetName())
	if name == "" {
		return nil, NewStatusError(CodeInvalidArgument, "worker name is required")
	}
	if err := h.store.DeleteWorker(rc.ctx, name); err != nil && !errors.Is(err, store.ErrNotFound) {
		return nil, NewStatusError(CodeInternal, err.Error())
	}
	return &pb.DeleteWorkerResponse{Deleted: true}, nil
}

func (h *Handler) workerUpdateSettings(rc *rpcContext, req proto.Message) (proto.Message, error) {
	in := req.(*pb.UpdateWorkerSettingsRequest)
	name := strings.TrimSpace(in.GetName())
	if name == "" {
		return nil, NewStatusError(CodeInvalidArgument, "worker name is required")
	}
	s := in.GetSettings()
	if s == nil {
		return nil, NewStatusError(CodeInvalidArgument, "settings is required")
	}
	compatDate := s.GetCompatibilityDate()
	placement := s.GetPlacement()
	usageModel := s.GetUsageModel()
	logpush := s.GetLogpush()
	tailEnabled := s.GetTailEnabled()
	subEnabled := s.GetSubdomainEnabled()

	patch := model.WorkerSettingsPatch{
		CompatibilityFlags: s.GetCompatibilityFlags(),
		HasCompatFlags:     s.GetCompatibilityFlags() != nil,
		TailConsumers:      s.GetTailConsumers(),
		HasTailConsumers:   s.GetTailConsumers() != nil,
		Logpush:            &logpush,
		TailEnabled:        &tailEnabled,
		SubdomainEnabled:   &subEnabled,
	}
	if compatDate != "" {
		patch.CompatibilityDate = &compatDate
	}
	if placement != "" {
		patch.Placement = &placement
	}
	if usageModel != "" {
		patch.UsageModel = &usageModel
	}

	wk, err := h.store.UpdateWorkerSettings(rc.ctx, name, patch)
	if err != nil {
		if errors.Is(err, store.ErrNotFound) {
			return nil, NewStatusError(CodeNotFound, "worker not found: "+name)
		}
		return nil, NewStatusError(CodeInternal, err.Error())
	}
	return &pb.UpdateWorkerSettingsResponse{Worker: h.workerToProtoSummary(wk)}, nil
}

func (h *Handler) workerUpdateScaling(rc *rpcContext, req proto.Message) (proto.Message, error) {
	in := req.(*pb.UpdateWorkerScalingRequest)
	name := strings.TrimSpace(in.GetName())
	if name == "" {
		return nil, NewStatusError(CodeInvalidArgument, "worker name is required")
	}
	sc := in.GetScaling()
	if sc == nil {
		return nil, NewStatusError(CodeInvalidArgument, "scaling config is required")
	}
	if sc.GetMinIsolates() < 0 || sc.GetMaxIsolates() < 0 || sc.GetMaxRequestsPerIsolate() < 0 {
		return nil, NewStatusError(CodeInvalidArgument, "scaling values cannot be negative")
	}
	if sc.GetMaxIsolates() > 0 && sc.GetMinIsolates() > sc.GetMaxIsolates() {
		return nil, NewStatusError(CodeInvalidArgument, "min_isolates cannot exceed max_isolates")
	}

	modelCfg := protoScalingToModel(sc)
	saved, err := h.store.UpdateWorkerScaling(rc.ctx, name, modelCfg, true)
	if err != nil {
		if errors.Is(err, store.ErrNotFound) {
			return nil, NewStatusError(CodeNotFound, "worker not found: "+name)
		}
		return nil, NewStatusError(CodeInternal, err.Error())
	}
	var snap gateway.WorkerMetricsSnapshot
	if h.gw != nil {
		snap = h.gw.Concurrency().SetPolicy(name, *saved)
	}
	return &pb.UpdateWorkerScalingResponse{
		Scaling: modelScalingToProto(*saved),
		Status:  metricsSnapToScalingStatus(snap),
	}, nil
}

func (h *Handler) workerListDeployments(rc *rpcContext, req proto.Message) (proto.Message, error) {
	in := req.(*pb.ListDeploymentsRequest)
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
	deps := wk.Deployments
	if in.GetLimit() > 0 && int(in.GetLimit()) < len(deps) {
		deps = deps[:in.GetLimit()]
	}
	out := make([]*pb.WorkerDeployment, 0, len(deps))
	for _, d := range deps {
		out = append(out, deploymentToProto(wk, d))
	}
	return &pb.ListDeploymentsResponse{Deployments: out}, nil
}

func (h *Handler) workerRollbackDeployment(rc *rpcContext, req proto.Message) (proto.Message, error) {
	in := req.(*pb.RollbackDeploymentRequest)
	name := strings.TrimSpace(in.GetWorkerName())
	verID := strings.TrimSpace(in.GetVersionId())
	if name == "" || verID == "" {
		return nil, NewStatusError(CodeInvalidArgument, "worker_name and version_id are required")
	}
	wk, dep, err := h.store.RollbackDeployment(rc.ctx, name, verID, in.GetMessage(), h.effectivePrincipal(rc).User.Email)
	if err != nil {
		if errors.Is(err, store.ErrNotFound) {
			return nil, NewStatusError(CodeNotFound, "worker or version not found")
		}
		return nil, NewStatusError(CodeInternal, err.Error())
	}
	return &pb.RollbackDeploymentResponse{
		Worker:     h.workerToProtoDetail(wk),
		Deployment: deploymentToProto(wk, *dep),
	}, nil
}

func (h *Handler) workerInvokeWorker(rc *rpcContext, req proto.Message) (proto.Message, error) {
	in := req.(*pb.InvokeWorkerRequest)
	name := strings.TrimSpace(in.GetName())
	if name == "" {
		return nil, NewStatusError(CodeInvalidArgument, "worker name is required")
	}
	method := strings.ToUpper(nonEmpty(in.GetMethod(), http.MethodGet))
	reqPath := nonEmpty(in.GetPath(), "/")
	if !strings.HasPrefix(reqPath, "/") {
		reqPath = "/" + reqPath
	}

	var targetURL string
	hasAnycastHint := false
	for k := range in.GetHeaders() {
		if strings.EqualFold(k, "X-Client-Region") || strings.EqualFold(k, "X-Client-Coast") || strings.EqualFold(k, "X-Anycast-POP") {
			hasAnycastHint = true
		}
	}
	if h.cfg.AnycastRouterURL != "" && (hasAnycastHint || in.GetHostOverride() != "") {
		if in.GetHostOverride() != "" {
			targetURL = strings.TrimRight(h.cfg.AnycastRouterURL, "/") + reqPath
		} else {
			targetURL = strings.TrimRight(h.cfg.AnycastRouterURL, "/") + "/w/" + name + reqPath
		}
	} else {
		upstream, err := h.gw.ResolveUpstream(rc.ctx, name)
		if err != nil {
			if errors.Is(err, gateway.ErrWorkerNotFound) {
				return nil, NewStatusError(CodeNotFound, "worker not found: "+name)
			}
			if errors.Is(err, gateway.ErrUpstreamUnavailable) {
				return nil, NewStatusError(CodeUnavailable, "worker upstream not ready: "+name)
			}
			return nil, NewStatusError(CodeUnavailable, err.Error())
		}
		targetURL = strings.TrimRight(upstream, "/") + reqPath
	}

	var bodyReader io.Reader
	if in.GetBody() != "" {
		bodyReader = bytes.NewBufferString(in.GetBody())
	}
	outReq, err := http.NewRequestWithContext(rc.ctx, method, targetURL, bodyReader)
	if err != nil {
		return nil, NewStatusError(CodeInvalidArgument, err.Error())
	}
	for k, v := range in.GetHeaders() {
		outReq.Header.Set(k, v)
	}
	if in.GetHostOverride() != "" {
		outReq.Host = in.GetHostOverride()
	}

	start := time.Now()
	resp, err := h.httpClient.Do(outReq)
	durMs := time.Since(start).Milliseconds()
	if err != nil {
		return nil, NewStatusError(CodeUnavailable, err.Error())
	}
	defer resp.Body.Close()
	respBytes, _ := io.ReadAll(io.LimitReader(resp.Body, 4*1024*1024))
	respHdrs := make(map[string]string, len(resp.Header))
	for k, vals := range resp.Header {
		respHdrs[k] = strings.Join(vals, ", ")
	}
	return &pb.InvokeWorkerResponse{
		Status:     int32(resp.StatusCode),
		Headers:    respHdrs,
		Body:       string(respBytes),
		DurationMs: durMs,
	}, nil
}

func (h *Handler) workerGetMetrics(rc *rpcContext, req proto.Message) (proto.Message, error) {
	in := req.(*pb.GetWorkerMetricsRequest)
	name := strings.TrimSpace(in.GetName())
	if name == "" {
		return nil, NewStatusError(CodeInvalidArgument, "worker name is required")
	}
	wk, err := h.store.GetWorker(rc.ctx, name)
	if err != nil {
		if errors.Is(err, store.ErrNotFound) {
			return nil, NewStatusError(CodeNotFound, "worker not found: "+name)
		}
		return nil, NewStatusError(CodeInternal, err.Error())
	}
	snap := h.gw.Concurrency().Metrics(name, wk.Scaling)
	series := make([]*pb.MetricPoint, 0, len(snap.Series))
	for _, pt := range snap.Series {
		series = append(series, &pb.MetricPoint{
			Timestamp:        pt.Timestamp.UTC().Format(time.RFC3339),
			Requests:         pt.Requests,
			Errors:           pt.Errors,
			P50Ms:            pt.P50Ms,
			P95Ms:            pt.P95Ms,
			P99Ms:            pt.P99Ms,
			ActiveIsolates:   int32(pt.ActiveIsolates),
			InFlightRequests: pt.InFlightRequests,
		})
	}
	return &pb.GetWorkerMetricsResponse{
		WorkerName:            name,
		Requests:              snap.Requests,
		Errors:                snap.Errors,
		ErrorRatePct:          snap.ErrorRatePct,
		P50Ms:                 snap.P50Ms,
		P95Ms:                 snap.P95Ms,
		P99Ms:                 snap.P99Ms,
		ActiveIsolates:        int32(snap.ActiveIsolates),
		DesiredIsolates:       int32(snap.DesiredIsolates),
		InFlightRequests:      snap.InFlightRequests,
		MaxRequestsPerIsolate: int32(snap.MaxRequestsPerIsolate),
		UtilizationPct:        snap.UtilizationPct,
		ScaleEvents:           scaleEventsToProto(snap.ScaleEvents),
		Series:                series,
	}, nil
}

func (h *Handler) workerListSecrets(rc *rpcContext, req proto.Message) (proto.Message, error) {
	in := req.(*pb.ListWorkerSecretsRequest)
	name := strings.TrimSpace(in.GetWorkerName())
	if name == "" {
		return nil, NewStatusError(CodeInvalidArgument, "worker_name is required")
	}
	secrets, err := h.store.ListSecrets(rc.ctx, name)
	if err != nil {
		if errors.Is(err, store.ErrNotFound) {
			return nil, NewStatusError(CodeNotFound, "worker not found: "+name)
		}
		return nil, NewStatusError(CodeInternal, err.Error())
	}
	return &pb.ListWorkerSecretsResponse{SecretNames: secrets}, nil
}

func (h *Handler) workerUpsertSecret(rc *rpcContext, req proto.Message) (proto.Message, error) {
	in := req.(*pb.UpsertWorkerSecretRequest)
	if strings.TrimSpace(in.GetWorkerName()) == "" || strings.TrimSpace(in.GetKey()) == "" {
		return nil, NewStatusError(CodeInvalidArgument, "worker_name and key are required")
	}
	if err := h.store.PutSecret(rc.ctx, in.GetWorkerName(), in.GetKey(), in.GetValue()); err != nil {
		if errors.Is(err, store.ErrNotFound) {
			return nil, NewStatusError(CodeNotFound, "worker not found")
		}
		return nil, NewStatusError(CodeInternal, err.Error())
	}
	return &pb.UpsertWorkerSecretResponse{Ok: true}, nil
}

func (h *Handler) workerDeleteSecret(rc *rpcContext, req proto.Message) (proto.Message, error) {
	in := req.(*pb.DeleteWorkerSecretRequest)
	if strings.TrimSpace(in.GetWorkerName()) == "" || strings.TrimSpace(in.GetKey()) == "" {
		return nil, NewStatusError(CodeInvalidArgument, "worker_name and key are required")
	}
	if err := h.store.DeleteSecret(rc.ctx, in.GetWorkerName(), in.GetKey()); err != nil {
		if errors.Is(err, store.ErrNotFound) {
			return nil, NewStatusError(CodeNotFound, "worker not found")
		}
		return nil, NewStatusError(CodeInternal, err.Error())
	}
	return &pb.DeleteWorkerSecretResponse{Deleted: true}, nil
}

func (h *Handler) workerGetLogs(rc *rpcContext, req proto.Message) (proto.Message, error) {
	in := req.(*pb.GetWorkerLogsRequest)
	name := strings.TrimSpace(in.GetWorkerName())
	if name == "" {
		return nil, NewStatusError(CodeInvalidArgument, "worker_name is required")
	}
	limit := int(in.GetLimit())
	if limit <= 0 {
		limit = 50
	}
	var rawEvents []json.RawMessage
	if h.rpc != nil && h.rpc.Configured() {
		if evs, err := h.rpc.TailHistory(rc.ctx, name, limit); err == nil && len(evs) > 0 {
			rawEvents = evs
		}
	}
	if len(rawEvents) == 0 {
		rawEvents = h.store.LocalTailHistory(name, limit)
	}
	events := make([]*pb.LogEvent, 0, len(rawEvents))
	for _, raw := range rawEvents {
		ev := &pb.LogEvent{RawJson: string(raw), Level: "log", Outcome: "ok"}
		var parsed map[string]any
		if json.Unmarshal(raw, &parsed) == nil {
			if ts, ok := parsed["timestamp"].(string); ok {
				ev.Timestamp = ts
			}
			if oc, ok := parsed["outcome"].(string); ok {
				ev.Outcome = oc
			}
			if lv, ok := parsed["level"].(string); ok {
				ev.Level = lv
			}
			if msg, ok := parsed["message"].(string); ok {
				ev.Message = msg
			}
		}
		events = append(events, ev)
	}
	return &pb.GetWorkerLogsResponse{Events: events}, nil
}

// --- Proto conversion helpers ---

func (h *Handler) workerToProtoSummary(wk *model.Worker) *pb.WorkerSummary {
	crons := make([]string, 0, len(wk.Schedules))
	for _, sc := range wk.Schedules {
		if sc.Cron != "" {
			crons = append(crons, sc.Cron)
		}
	}
	tailConsumers := make([]string, 0, len(wk.Settings.TailConsumers))
	for _, tc := range wk.Settings.TailConsumers {
		if svc, ok := tc["service"].(string); ok && svc != "" {
			tailConsumers = append(tailConsumers, svc)
		}
	}
	var scalingStatus *pb.WorkerScalingStatus
	if h.gw != nil {
		snap := h.gw.Concurrency().Metrics(wk.Name, wk.Scaling)
		scalingStatus = metricsSnapToScalingStatus(snap)
	}
	return &pb.WorkerSummary{
		Name:            wk.Name,
		Namespace:       wk.Namespace,
		Format:          wk.Format,
		MainModule:      wk.MainModule,
		Phase:           wk.Phase,
		Replicas:        int32(wk.Replicas),
		ReadyReplicas:   int32(wk.ReadyReplicas),
		ActiveVersionId: wk.ActiveVersionID,
		ServiceUrl:      wk.ServiceURL,
		PublicUrl:       wk.PublicURL,
		Settings: &pb.WorkerSettings{
			CompatibilityDate:  wk.CompatibilityDate,
			CompatibilityFlags: wk.CompatibilityFlags,
			Placement:          nonEmpty(wk.Placement, "off"),
			UsageModel:         nonEmpty(wk.UsageModel, "standard"),
			Logpush:            wk.Settings.Logpush,
			TailEnabled:        wk.TailEnabled,
			TailConsumers:      tailConsumers,
			SubdomainEnabled:   wk.Subdomain.Enabled,
		},
		Scaling:       modelScalingToProto(wk.Scaling),
		ScalingStatus: scalingStatus,
		Bindings:      modelBindingsToProto(wk.Bindings),
		SecretNames:   wk.SecretNames,
		CustomDomains: customDomainsToProto(wk.CustomDomains),
		Routes:        customRoutesToProto(wk.Routes),
		Crons:         crons,
		UpdatedAt:     wk.UpdatedAt.UTC().Format(time.RFC3339),
		CreatedAt:     wk.CreatedAt.UTC().Format(time.RFC3339),
	}
}

func (h *Handler) workerToProtoDetail(wk *model.Worker) *pb.WorkerDetail {
	mods := make([]*pb.WorkerModule, 0, len(wk.Modules))
	for _, m := range wk.Modules {
		content := m.Text
		if content == "" && !m.IsBinary() {
			content = string(m.Content)
		}
		var bin []byte
		if m.IsBinary() {
			bin = m.Content
		}
		mods = append(mods, &pb.WorkerModule{
			Name:       m.Name,
			Type:       m.Type,
			Content:    content,
			BinaryData: bin,
		})
	}
	deps := make([]*pb.WorkerDeployment, 0, len(wk.Deployments))
	for _, d := range wk.Deployments {
		deps = append(deps, deploymentToProto(wk, d))
	}
	return &pb.WorkerDetail{
		Summary:     h.workerToProtoSummary(wk),
		Modules:     mods,
		Deployments: deps,
	}
}

func deploymentToProto(wk *model.Worker, d model.WorkerDeployment) *pb.WorkerDeployment {
	var verID string
	var verNum int32
	if len(d.Versions) > 0 {
		verID = d.Versions[0].VersionID
		for _, v := range wk.Versions {
			if v.ID == verID {
				verNum = int32(v.Number)
				break
			}
		}
	}
	msg := ""
	if d.Annotations != nil {
		msg = d.Annotations["workers/message"]
	}
	return &pb.WorkerDeployment{
		Id:            d.ID,
		VersionId:     verID,
		VersionNumber: verNum,
		Author:        d.AuthorEmail,
		Source:        d.Source,
		Message:       msg,
		OriginPop:     wk.SourcePOP,
		Active:        verID != "" && verID == wk.ActiveVersionID,
		CreatedAt:     d.CreatedOn.UTC().Format(time.RFC3339),
	}
}

func modelScalingToProto(c model.IsolateScalingConfig) *pb.WorkerScalingConfig {
	return &pb.WorkerScalingConfig{
		MinIsolates:              int32(c.MinIsolates),
		MaxIsolates:              int32(c.MaxIsolates),
		MaxRequestsPerIsolate:    int32(c.MaxRequestsPerIsolate),
		ScaleUpThresholdPct:      int32(c.ScaleUpThresholdPct),
		ScaleDownCooldownSeconds: int32(c.ScaleDownCooldownSeconds),
		TargetConcurrency:        int32(c.TargetConcurrency),
	}
}

func protoScalingToModel(c *pb.WorkerScalingConfig) model.IsolateScalingConfig {
	return model.IsolateScalingConfig{
		MinIsolates:              int(c.GetMinIsolates()),
		MaxIsolates:              int(c.GetMaxIsolates()),
		MaxRequestsPerIsolate:    int(c.GetMaxRequestsPerIsolate()),
		ScaleUpThresholdPct:      int(c.GetScaleUpThresholdPct()),
		ScaleDownCooldownSeconds: int(c.GetScaleDownCooldownSeconds()),
		TargetConcurrency:        int(c.GetTargetConcurrency()),
	}
}

func scaleEventsToProto(events []model.ScaleEvent) []*pb.ScaleEvent {
	out := make([]*pb.ScaleEvent, 0, len(events))
	for _, ev := range events {
		out = append(out, &pb.ScaleEvent{
			Timestamp:        ev.Timestamp.UTC().Format(time.RFC3339),
			FromIsolates:     int32(ev.FromIsolates),
			ToIsolates:       int32(ev.ToIsolates),
			Reason:           ev.Reason,
			InFlightRequests: ev.InFlightRequests,
			UtilizationPct:   ev.UtilizationPct,
		})
	}
	return out
}

func metricsSnapToScalingStatus(snap gateway.WorkerMetricsSnapshot) *pb.WorkerScalingStatus {
	lastScale := ""
	if !snap.LastScaleTime.IsZero() {
		lastScale = snap.LastScaleTime.UTC().Format(time.RFC3339)
	}
	return &pb.WorkerScalingStatus{
		ActiveIsolates:   int32(snap.ActiveIsolates),
		DesiredIsolates:  int32(snap.DesiredIsolates),
		InFlightRequests: snap.InFlightRequests,
		TotalRequests:    snap.Requests,
		UtilizationPct:   snap.UtilizationPct,
		LastScaleTime:    lastScale,
		ScaleEvents:      scaleEventsToProto(snap.ScaleEvents),
	}
}

func modelBindingsToProto(list []model.Binding) []*pb.WorkerBinding {
	out := make([]*pb.WorkerBinding, 0, len(list))
	for _, b := range list {
		cfgJSON := ""
		if len(b.Config) > 0 {
			if raw, err := json.Marshal(b.Config); err == nil {
				cfgJSON = string(raw)
			}
		}
		out = append(out, &pb.WorkerBinding{
			Name:         b.Name,
			Type:         b.Type,
			Text:         b.Text,
			JsonValue:    string(b.JSON),
			DataB64:      b.Data,
			NamespaceId:  b.NamespaceID,
			Service:      b.Service,
			Entrypoint:   b.Entrypoint,
			BucketName:   b.BucketName,
			DatabaseId:   b.DatabaseID,
			DatabaseName: b.DatabaseName,
			ClassName:    b.ClassName,
			ScriptName:   b.ScriptName,
			QueueName:    b.QueueName,
			Dataset:      b.Dataset,
			Id:           b.ID,
			Directory:    b.Directory,
			ConfigJson:   cfgJSON,
		})
	}
	return out
}

func protoBindingsToModel(list []*pb.WorkerBinding) []model.Binding {
	out := make([]model.Binding, 0, len(list))
	for _, b := range list {
		mb := model.Binding{
			Name:         b.GetName(),
			Type:         b.GetType(),
			Text:         b.GetText(),
			Data:         b.GetDataB64(),
			NamespaceID:  b.GetNamespaceId(),
			Service:      b.GetService(),
			Entrypoint:   b.GetEntrypoint(),
			BucketName:   b.GetBucketName(),
			DatabaseID:   b.GetDatabaseId(),
			DatabaseName: b.GetDatabaseName(),
			ClassName:    b.GetClassName(),
			ScriptName:   b.GetScriptName(),
			QueueName:    b.GetQueueName(),
			Dataset:      b.GetDataset(),
			ID:           b.GetId(),
			Directory:    b.GetDirectory(),
		}
		if b.GetJsonValue() != "" {
			mb.JSON = json.RawMessage(b.GetJsonValue())
		}
		if b.GetConfigJson() != "" {
			var cfg map[string]any
			if json.Unmarshal([]byte(b.GetConfigJson()), &cfg) == nil {
				mb.Config = cfg
			}
		}
		out = append(out, mb)
	}
	return out
}

func customDomainsToProto(list []model.CustomDomain) []*pb.CustomDomain {
	out := make([]*pb.CustomDomain, 0, len(list))
	for _, d := range list {
		out = append(out, customDomainToProto(d))
	}
	return out
}

func customDomainToProto(d model.CustomDomain) *pb.CustomDomain {
	ts := ""
	if !d.CreatedAt.IsZero() {
		ts = d.CreatedAt.UTC().Format(time.RFC3339)
	}
	return &pb.CustomDomain{
		Id:                  d.ID,
		WorkerName:          d.WorkerName,
		Hostname:            d.Hostname,
		ZoneName:            d.ZoneName,
		TlsSecretRef:        d.TLSSecretRef,
		OverrideExistingDns: d.OverrideExistingDNS,
		Status:              nonEmpty(d.Status, "active"),
		CreatedAt:           ts,
	}
}

func customRoutesToProto(list []model.CustomRoute) []*pb.CustomRoute {
	out := make([]*pb.CustomRoute, 0, len(list))
	for _, rt := range list {
		out = append(out, customRouteToProto(rt))
	}
	return out
}

func customRouteToProto(rt model.CustomRoute) *pb.CustomRoute {
	ts := ""
	if !rt.CreatedAt.IsZero() {
		ts = rt.CreatedAt.UTC().Format(time.RFC3339)
	}
	return &pb.CustomRoute{
		Id:           rt.ID,
		WorkerName:   rt.WorkerName,
		Pattern:      rt.Pattern,
		ZoneName:     rt.ZoneName,
		Priority:     int32(rt.Priority),
		CustomDomain: rt.CustomDomain,
		CreatedAt:    ts,
	}
}
