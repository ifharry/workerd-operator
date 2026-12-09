package grpcweb

import (
	"encoding/json"
	"strings"

	"google.golang.org/protobuf/proto"

	pb "github.com/ifharry/workerd-operator/api/internal/grpcweb/workerdv1"
	"github.com/ifharry/workerd-operator/api/internal/uiapi"
)

func (h *Handler) registerClusterService() {
	const svc = "ClusterService"
	h.register(svc, "GetClusters", rpcEntry{
		newReq: func() proto.Message { return &pb.GetClustersRequest{} },
		invoke: h.clusterGetClusters,
	})
	h.register(svc, "GetClusterDetail", rpcEntry{
		newReq: func() proto.Message { return &pb.GetClusterDetailRequest{} },
		invoke: h.clusterGetClusterDetail,
	})
	h.register(svc, "GetLagMatrix", rpcEntry{
		newReq: func() proto.Message { return &pb.GetLagMatrixRequest{} },
		invoke: h.clusterGetLagMatrix,
	})
	h.register(svc, "TriggerSync", rpcEntry{
		adminOnly: true,
		mutating:  true,
		newReq:    func() proto.Message { return &pb.TriggerSyncRequest{} },
		invoke:    h.clusterTriggerSync,
	})
	h.register(svc, "TriggerFailover", rpcEntry{
		adminOnly: true,
		mutating:  true,
		newReq:    func() proto.Message { return &pb.TriggerFailoverRequest{} },
		invoke:    h.clusterTriggerFailover,
	})
	h.register(svc, "GetAnycastStatus", rpcEntry{
		newReq: func() proto.Message { return &pb.GetAnycastStatusRequest{} },
		invoke: h.clusterGetAnycastStatus,
	})
}

func (h *Handler) clusterGetClusters(rc *rpcContext, _ proto.Message) (proto.Message, error) {
	agg := h.ui.AggregateClusters(rc.ctx, rc.r.Header.Get("Authorization"))
	nodes := make([]*pb.ClusterNodeSummary, 0, len(agg.Clusters))
	globalLeader := agg.PrimaryIngressPOP
	var globalTerm int64 = 1
	for _, c := range agg.Clusters {
		if c.IsGlobalLeader {
			globalLeader = c.POPID
			globalTerm = c.GlobalTerm
		}
		nodes = append(nodes, clusterSummaryToProto(c))
	}
	return &pb.GetClustersResponse{
		LocalPopId:      h.cfg.POPID,
		GlobalLeaderPop: globalLeader,
		GlobalTerm:      globalTerm,
		Clusters:        nodes,
	}, nil
}

func (h *Handler) clusterGetClusterDetail(rc *rpcContext, req proto.Message) (proto.Message, error) {
	in := req.(*pb.GetClusterDetailRequest)
	popID := strings.TrimSpace(in.GetPopId())
	if popID == "" {
		popID = h.cfg.POPID
	}
	agg := h.ui.AggregateClusters(rc.ctx, rc.r.Header.Get("Authorization"))
	var target *uiapi.ClusterSummary
	for i := range agg.Clusters {
		if agg.Clusters[i].POPID == popID {
			cp := agg.Clusters[i]
			target = &cp
			break
		}
	}
	if target == nil {
		return nil, NewStatusError(CodeNotFound, "cluster not found: "+popID)
	}
	backendsJSON, _ := json.Marshal(target.StorageBackends)
	rpcJSON, _ := json.Marshal(map[string]any{
		"intra_pop_leader": target.IntraPOPLeader,
		"erlang_nodes":     target.ErlangNodes,
		"peers":            target.Peers,
	})
	var workerProtos []*pb.WorkerSummary
	if workers, err := h.store.ListWorkers(rc.ctx); err == nil {
		workerProtos = make([]*pb.WorkerSummary, 0, len(workers))
		for _, wk := range workers {
			workerProtos = append(workerProtos, h.workerToProtoSummary(wk))
		}
	}
	return &pb.GetClusterDetailResponse{
		Cluster:             clusterSummaryToProto(*target),
		RpcStatusJson:       string(rpcJSON),
		StorageBackendsJson: string(backendsJSON),
		Workers:             workerProtos,
	}, nil
}

func (h *Handler) clusterGetLagMatrix(rc *rpcContext, _ proto.Message) (proto.Message, error) {
	agg := h.ui.AggregateClusters(rc.ctx, rc.r.Header.Get("Authorization"))
	popIDs := make([]string, 0, len(agg.Clusters))
	for _, c := range agg.Clusters {
		popIDs = append(popIDs, c.POPID)
	}
	cells := make([]*pb.LagMatrixCell, 0, len(agg.LagMatrix))
	for _, entry := range agg.LagMatrix {
		cells = append(cells, &pb.LagMatrixCell{
			FromPop:    entry.FromPOP,
			ToPop:      entry.ToPOP,
			RttMs:      float64(entry.RTTMs),
			KvLagMs:    entry.KVLagMs,
			VersionLag: int64(entry.MissingVersions),
			Status:     nonEmpty(entry.Status, "ok"),
		})
	}
	return &pb.GetLagMatrixResponse{
		PopIds:     popIDs,
		Cells:      cells,
		MeasuredAt: agg.MeasuredAt,
	}, nil
}

func (h *Handler) clusterTriggerSync(rc *rpcContext, _ proto.Message) (proto.Message, error) {
	if h.rpc != nil && h.rpc.Configured() {
		res, err := h.rpc.POPSync(rc.ctx)
		if err != nil {
			return nil, NewStatusError(CodeUnavailable, "pop sync failed: "+err.Error())
		}
		raw, _ := json.Marshal(res)
		return &pb.TriggerSyncResponse{
			Ok:          true,
			DetailsJson: string(raw),
		}, nil
	}
	return &pb.TriggerSyncResponse{
		Ok:          true,
		DetailsJson: `{"mode":"standalone"}`,
	}, nil
}

func (h *Handler) clusterTriggerFailover(rc *rpcContext, _ proto.Message) (proto.Message, error) {
	prevLeader := h.cfg.POPID
	if h.rpc != nil && h.rpc.Configured() {
		res, err := h.rpc.LeaderStepDown(rc.ctx)
		if err != nil {
			return nil, NewStatusError(CodeUnavailable, "leader failover failed: "+err.Error())
		}
		newLeader, _ := res["global_leader_pop"].(string)
		var newTerm int64
		if t, ok := res["global_term"].(float64); ok {
			newTerm = int64(t)
		}
		return &pb.TriggerFailoverResponse{
			Ok:             true,
			PreviousLeader: prevLeader,
			NewLeader:      newLeader,
			NewTerm:        newTerm,
		}, nil
	}
	return &pb.TriggerFailoverResponse{
		Ok:             true,
		PreviousLeader: prevLeader,
		NewLeader:      prevLeader,
		NewTerm:        2,
	}, nil
}

func (h *Handler) clusterGetAnycastStatus(rc *rpcContext, _ proto.Message) (proto.Message, error) {
	agg := h.ui.AggregateClusters(rc.ctx, rc.r.Header.Get("Authorization"))
	pops := make([]*pb.AnycastPopStatus, 0, len(agg.Clusters))
	for _, c := range agg.Clusters {
		pops = append(pops, &pb.AnycastPopStatus{
			PopId:     c.POPID,
			Region:    c.Region,
			Coast:     c.Coast,
			Role:      c.Role,
			Endpoint:  nonEmpty(c.APIURL, c.PublicURL),
			Healthy:   c.Status == "healthy",
			LatencyMs: float64(c.LagBehindLeaderMs),
		})
	}
	return &pb.GetAnycastStatusResponse{
		Enabled:           agg.Anycast.Enabled,
		SingleDomain:      agg.Anycast.SingleDomain,
		PrimaryIngressPop: agg.Anycast.PrimaryIngressPOP,
		Vips:              agg.Anycast.VIPs,
		HealthyPops:       int32(agg.Anycast.HealthyPOPs),
		TotalPops:         int32(agg.Anycast.TotalPOPs),
		Pops:              pops,
	}, nil
}

func clusterSummaryToProto(c uiapi.ClusterSummary) *pb.ClusterNodeSummary {
	return &pb.ClusterNodeSummary{
		PopId:              c.POPID,
		Name:               c.Name,
		Region:             c.Region,
		Coast:              c.Coast,
		Role:               c.Role,
		PublicUrl:          c.PublicURL,
		Status:             c.Status,
		IsGlobalLeader:     c.IsGlobalLeader,
		IsLocalLeader:      c.IntraPOPLeader != "",
		GlobalTerm:         c.GlobalTerm,
		WorkerCount:        int32(c.ActiveWorkers),
		ReplicatedVersions: int64(c.ReplicatedVersions),
		RttMs:              float64(c.LagBehindLeaderMs),
	}
}
