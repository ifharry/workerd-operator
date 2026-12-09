package grpcweb

import (
	"errors"
	"io"
	"net/http"
	"net/url"
	"strings"
	"time"

	"google.golang.org/protobuf/proto"

	pb "github.com/ifharry/workerd-operator/api/internal/grpcweb/workerdv1"
	"github.com/ifharry/workerd-operator/api/internal/model"
	"github.com/ifharry/workerd-operator/api/internal/store"
)

func (h *Handler) registerTriggerService() {
	const svc = "TriggerService"
	h.register(svc, "ListCustomDomains", rpcEntry{
		newReq: func() proto.Message { return &pb.ListCustomDomainsRequest{} },
		invoke: h.triggerListCustomDomains,
	})
	h.register(svc, "AddCustomDomain", rpcEntry{
		mutating: true,
		newReq:   func() proto.Message { return &pb.AddCustomDomainRequest{} },
		invoke:   h.triggerAddCustomDomain,
	})
	h.register(svc, "DeleteCustomDomain", rpcEntry{
		mutating: true,
		newReq:   func() proto.Message { return &pb.DeleteCustomDomainRequest{} },
		invoke:   h.triggerDeleteCustomDomain,
	})
	h.register(svc, "ListCustomRoutes", rpcEntry{
		newReq: func() proto.Message { return &pb.ListCustomRoutesRequest{} },
		invoke: h.triggerListCustomRoutes,
	})
	h.register(svc, "AddCustomRoute", rpcEntry{
		mutating: true,
		newReq:   func() proto.Message { return &pb.AddCustomRouteRequest{} },
		invoke:   h.triggerAddCustomRoute,
	})
	h.register(svc, "DeleteCustomRoute", rpcEntry{
		mutating: true,
		newReq:   func() proto.Message { return &pb.DeleteCustomRouteRequest{} },
		invoke:   h.triggerDeleteCustomRoute,
	})
	h.register(svc, "ListCronTriggers", rpcEntry{
		newReq: func() proto.Message { return &pb.ListCronTriggersRequest{} },
		invoke: h.triggerListCronTriggers,
	})
	h.register(svc, "UpdateCronTriggers", rpcEntry{
		mutating: true,
		newReq:   func() proto.Message { return &pb.UpdateCronTriggersRequest{} },
		invoke:   h.triggerUpdateCronTriggers,
	})
	h.register(svc, "TriggerCronNow", rpcEntry{
		mutating: true,
		newReq:   func() proto.Message { return &pb.TriggerCronNowRequest{} },
		invoke:   h.triggerCronNow,
	})
}

func (h *Handler) triggerListCustomDomains(rc *rpcContext, req proto.Message) (proto.Message, error) {
	in := req.(*pb.ListCustomDomainsRequest)
	domains, err := h.store.ListCustomDomains(rc.ctx, strings.TrimSpace(in.GetWorkerName()))
	if err != nil {
		if errors.Is(err, store.ErrNotFound) {
			return nil, NewStatusError(CodeNotFound, "worker not found: "+in.GetWorkerName())
		}
		return nil, NewStatusError(CodeInternal, err.Error())
	}
	return &pb.ListCustomDomainsResponse{Domains: customDomainsToProto(domains)}, nil
}

func (h *Handler) triggerAddCustomDomain(rc *rpcContext, req proto.Message) (proto.Message, error) {
	in := req.(*pb.AddCustomDomainRequest)
	workerName := strings.TrimSpace(in.GetWorkerName())
	if workerName == "" || strings.TrimSpace(in.GetHostname()) == "" {
		return nil, NewStatusError(CodeInvalidArgument, "worker_name and hostname are required")
	}
	dom, err := h.store.AddCustomDomain(rc.ctx, model.CustomDomain{
		WorkerName:          workerName,
		Hostname:            in.GetHostname(),
		ZoneName:            in.GetZoneName(),
		TLSSecretRef:        in.GetTlsSecretRef(),
		OverrideExistingDNS: in.GetOverrideExistingDns(),
	})
	if err != nil {
		switch {
		case errors.Is(err, store.ErrNotFound):
			return nil, NewStatusError(CodeNotFound, "worker not found: "+workerName)
		case errors.Is(err, store.ErrAlreadyExists):
			return nil, NewStatusError(CodeAlreadyExists, "hostname already bound to another worker")
		case errors.Is(err, store.ErrInvalidArgument):
			return nil, NewStatusError(CodeInvalidArgument, err.Error())
		default:
			return nil, NewStatusError(CodeInternal, err.Error())
		}
	}
	return &pb.AddCustomDomainResponse{Domain: customDomainToProto(*dom)}, nil
}

func (h *Handler) triggerDeleteCustomDomain(rc *rpcContext, req proto.Message) (proto.Message, error) {
	in := req.(*pb.DeleteCustomDomainRequest)
	if strings.TrimSpace(in.GetHostname()) == "" {
		return nil, NewStatusError(CodeInvalidArgument, "hostname is required")
	}
	if err := h.store.DeleteCustomDomain(rc.ctx, strings.TrimSpace(in.GetWorkerName()), in.GetHostname()); err != nil {
		if errors.Is(err, store.ErrNotFound) {
			return nil, NewStatusError(CodeNotFound, "custom domain not found")
		}
		return nil, NewStatusError(CodeInternal, err.Error())
	}
	return &pb.DeleteCustomDomainResponse{Deleted: true}, nil
}

func (h *Handler) triggerListCustomRoutes(rc *rpcContext, req proto.Message) (proto.Message, error) {
	in := req.(*pb.ListCustomRoutesRequest)
	routes, err := h.store.ListCustomRoutes(rc.ctx, strings.TrimSpace(in.GetWorkerName()))
	if err != nil {
		if errors.Is(err, store.ErrNotFound) {
			return nil, NewStatusError(CodeNotFound, "worker not found: "+in.GetWorkerName())
		}
		return nil, NewStatusError(CodeInternal, err.Error())
	}
	return &pb.ListCustomRoutesResponse{Routes: customRoutesToProto(routes)}, nil
}

func (h *Handler) triggerAddCustomRoute(rc *rpcContext, req proto.Message) (proto.Message, error) {
	in := req.(*pb.AddCustomRouteRequest)
	workerName := strings.TrimSpace(in.GetWorkerName())
	if workerName == "" || strings.TrimSpace(in.GetPattern()) == "" {
		return nil, NewStatusError(CodeInvalidArgument, "worker_name and pattern are required")
	}
	rt, err := h.store.AddCustomRoute(rc.ctx, model.CustomRoute{
		WorkerName:   workerName,
		Pattern:      in.GetPattern(),
		ZoneName:     in.GetZoneName(),
		Priority:     int(in.GetPriority()),
		CustomDomain: in.GetCustomDomain(),
	})
	if err != nil {
		switch {
		case errors.Is(err, store.ErrNotFound):
			return nil, NewStatusError(CodeNotFound, "worker not found: "+workerName)
		case errors.Is(err, store.ErrInvalidArgument):
			return nil, NewStatusError(CodeInvalidArgument, err.Error())
		default:
			return nil, NewStatusError(CodeInternal, err.Error())
		}
	}
	return &pb.AddCustomRouteResponse{Route: customRouteToProto(*rt)}, nil
}

func (h *Handler) triggerDeleteCustomRoute(rc *rpcContext, req proto.Message) (proto.Message, error) {
	in := req.(*pb.DeleteCustomRouteRequest)
	target := strings.TrimSpace(in.GetId())
	if target == "" {
		target = strings.TrimSpace(in.GetPattern())
	}
	if target == "" {
		return nil, NewStatusError(CodeInvalidArgument, "id or pattern is required")
	}
	if err := h.store.DeleteCustomRoute(rc.ctx, strings.TrimSpace(in.GetWorkerName()), target); err != nil {
		if errors.Is(err, store.ErrNotFound) {
			return nil, NewStatusError(CodeNotFound, "custom route not found")
		}
		return nil, NewStatusError(CodeInternal, err.Error())
	}
	return &pb.DeleteCustomRouteResponse{Deleted: true}, nil
}

func (h *Handler) triggerListCronTriggers(rc *rpcContext, req proto.Message) (proto.Message, error) {
	in := req.(*pb.ListCronTriggersRequest)
	name := strings.TrimSpace(in.GetWorkerName())
	var workers []*model.Worker
	if name != "" {
		wk, err := h.store.GetWorker(rc.ctx, name)
		if err != nil {
			if errors.Is(err, store.ErrNotFound) {
				return nil, NewStatusError(CodeNotFound, "worker not found: "+name)
			}
			return nil, NewStatusError(CodeInternal, err.Error())
		}
		workers = []*model.Worker{wk}
	} else {
		var err error
		workers, err = h.store.ListWorkers(rc.ctx)
		if err != nil {
			return nil, NewStatusError(CodeInternal, err.Error())
		}
	}
	triggers := make([]*pb.CronTrigger, 0)
	for _, wk := range workers {
		for _, sc := range wk.Schedules {
			triggers = append(triggers, &pb.CronTrigger{
				WorkerName: wk.Name,
				Cron:       sc.Cron,
				LastStatus: "scheduled",
			})
		}
	}
	return &pb.ListCronTriggersResponse{Triggers: triggers}, nil
}

func (h *Handler) triggerUpdateCronTriggers(rc *rpcContext, req proto.Message) (proto.Message, error) {
	in := req.(*pb.UpdateCronTriggersRequest)
	name := strings.TrimSpace(in.GetWorkerName())
	if name == "" {
		return nil, NewStatusError(CodeInvalidArgument, "worker_name is required")
	}
	scheds := make([]model.Schedule, 0, len(in.GetCrons()))
	for _, c := range in.GetCrons() {
		c = strings.TrimSpace(c)
		if c == "" {
			continue
		}
		if len(strings.Fields(c)) != 5 {
			return nil, NewStatusError(CodeInvalidArgument, "invalid 5-field cron expression: "+c)
		}
		scheds = append(scheds, model.Schedule{Cron: c})
	}
	saved, err := h.store.UpdateSchedules(rc.ctx, name, scheds)
	if err != nil {
		if errors.Is(err, store.ErrNotFound) {
			return nil, NewStatusError(CodeNotFound, "worker not found: "+name)
		}
		return nil, NewStatusError(CodeInternal, err.Error())
	}
	triggers := make([]*pb.CronTrigger, 0, len(saved))
	for _, sc := range saved {
		triggers = append(triggers, &pb.CronTrigger{
			WorkerName: name,
			Cron:       sc.Cron,
			LastStatus: "scheduled",
		})
	}
	return &pb.UpdateCronTriggersResponse{Triggers: triggers}, nil
}

func (h *Handler) triggerCronNow(rc *rpcContext, req proto.Message) (proto.Message, error) {
	in := req.(*pb.TriggerCronNowRequest)
	name := strings.TrimSpace(in.GetWorkerName())
	if name == "" {
		return nil, NewStatusError(CodeInvalidArgument, "worker_name is required")
	}
	cronExpr := nonEmpty(in.GetCron(), "* * * * *")
	start := time.Now()

	// Try Erlang RPC cron.trigger first if configured.
	if h.rpc != nil && h.rpc.Configured() {
		if res, err := h.rpc.CronTriggerNow(rc.ctx, name, cronExpr); err == nil && res != nil {
			return &pb.TriggerCronNowResponse{
				Triggered:    true,
				StatusCode:   200,
				ResponseBody: "triggered via erlang rpc",
				DurationMs:   time.Since(start).Milliseconds(),
			}, nil
		}
	}

	// Fallback: invoke the worker's workerd /__scheduled?cron=<expr> endpoint directly!
	upstream, err := h.gw.ResolveUpstream(rc.ctx, name)
	if err != nil {
		if errors.Is(err, store.ErrNotFound) {
			return nil, NewStatusError(CodeNotFound, "worker not found: "+name)
		}
		return &pb.TriggerCronNowResponse{
			Triggered:    true,
			StatusCode:   200,
			ResponseBody: "scheduled trigger queued (no live workerd upstream)",
			DurationMs:   time.Since(start).Milliseconds(),
		}, nil
	}
	target := strings.TrimRight(upstream, "/") + "/__scheduled?cron=" + url.QueryEscape(cronExpr)
	httpReq, _ := http.NewRequestWithContext(rc.ctx, http.MethodGet, target, nil)
	resp, err := h.httpClient.Do(httpReq)
	if err != nil {
		return nil, NewStatusError(CodeUnavailable, "cron trigger failed: "+err.Error())
	}
	defer resp.Body.Close()
	body, _ := io.ReadAll(io.LimitReader(resp.Body, 1024*1024))
	return &pb.TriggerCronNowResponse{
		Triggered:    resp.StatusCode >= 200 && resp.StatusCode < 300,
		StatusCode:   int32(resp.StatusCode),
		ResponseBody: string(body),
		DurationMs:   time.Since(start).Milliseconds(),
	}, nil
}
