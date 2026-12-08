package controller

import (
	"context"
	"errors"
	"fmt"
	"time"

	appsv1 "k8s.io/api/apps/v1"
	corev1 "k8s.io/api/core/v1"
	apierrors "k8s.io/apimachinery/pkg/api/errors"
	apimeta "k8s.io/apimachinery/pkg/api/meta"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/runtime"
	"k8s.io/apimachinery/pkg/types"
	ctrl "sigs.k8s.io/controller-runtime"
	"sigs.k8s.io/controller-runtime/pkg/client"
	"sigs.k8s.io/controller-runtime/pkg/log"

	"github.com/ifharry/workerd-operator/operator/api/v1alpha1"
	"github.com/ifharry/workerd-operator/operator/pkg/rpcclient"
)

const clusterRequeueInterval = 30 * time.Second

// WorkerdClusterReconciler tracks control-plane workloads (Erlang RPC StatefulSet/Deployment,
// Wrangler API/UI Deployment), Erlang RPC connectivity, and cluster-wide Worker/CustomBinding counts.
type WorkerdClusterReconciler struct {
	client.Client
	Scheme    *runtime.Scheme
	Config    OperatorConfig
	RPCClient rpcclient.Client
}

func (r *WorkerdClusterReconciler) Reconcile(ctx context.Context, req ctrl.Request) (ctrl.Result, error) {
	logger := log.FromContext(ctx)

	var cluster v1alpha1.WorkerdCluster
	if err := r.Get(ctx, req.NamespacedName, &cluster); err != nil {
		if apierrors.IsNotFound(err) {
			return ctrl.Result{}, nil
		}
		return ctrl.Result{}, err
	}

	// Count Workers and CustomBindings across the cluster (or configured namespace).
	var listOpts []client.ListOption
	if r.Config.WorkersNamespace != "" {
		listOpts = append(listOpts, client.InNamespace(r.Config.WorkersNamespace))
	}

	var workers v1alpha1.WorkerList
	if err := r.List(ctx, &workers, listOpts...); err != nil {
		return ctrl.Result{}, err
	}
	var bindings v1alpha1.CustomBindingList
	if err := r.List(ctx, &bindings); err != nil {
		return ctrl.Result{}, err
	}

	// Inspect workerd-rpc StatefulSet (or Deployment fallback) and workerd-api Deployment status.
	var rpcReady int32
	var rpcSts appsv1.StatefulSet
	if err := r.Get(ctx, types.NamespacedName{Namespace: cluster.Namespace, Name: "workerd-rpc"}, &rpcSts); err == nil {
		rpcReady = rpcSts.Status.ReadyReplicas
	} else if apierrors.IsNotFound(err) {
		var rpcDep appsv1.Deployment
		if err := r.Get(ctx, types.NamespacedName{Namespace: cluster.Namespace, Name: "workerd-rpc"}, &rpcDep); err == nil {
			rpcReady = rpcDep.Status.ReadyReplicas
		}
	}

	var apiReady int32
	var apiDep appsv1.Deployment
	if err := r.Get(ctx, types.NamespacedName{Namespace: cluster.Namespace, Name: "workerd-api"}, &apiDep); err == nil {
		apiReady = apiDep.Status.ReadyReplicas
	}

	rpcConnected := false
	rpcNode := ""
	var rpcErr error
	var popStatus *rpcclient.POPStatusResult
	if r.RPCClient != nil {
		// Push declarative POP / Federation configuration to Erlang RPC when specified on WorkerdCluster.
		if cluster.Spec.POP != nil || cluster.Spec.Federation != nil {
			if cfgErr := r.syncPOPConfig(ctx, &cluster); cfgErr != nil {
				logger.V(1).Info("pop.configure skipped or failed", "error", cfgErr)
			}
		}

		// Sync declarative R2 backing bucket mappings (WorkerdCluster.spec.storage.r2.buckets) to Erlang RPC.
		if cluster.Spec.Storage != nil && cluster.Spec.Storage.R2 != nil && len(cluster.Spec.Storage.R2.Buckets) > 0 {
			if r2Err := r.syncR2BackingBuckets(ctx, &cluster); r2Err != nil {
				logger.Error(r2Err, "failed to sync R2 backing buckets to Erlang RPC")
			}
		}

		pingCtx, cancel := context.WithTimeout(ctx, 3*time.Second)
		ping, err := r.RPCClient.Ping(pingCtx)
		cancel()
		if err == nil && ping != nil && ping.Pong {
			rpcConnected = true
			rpcNode = ping.Node
		} else {
			rpcErr = err
		}

		if rpcConnected {
			popCtx, popCancel := context.WithTimeout(ctx, 3*time.Second)
			ps, psErr := r.RPCClient.POPStatus(popCtx)
			popCancel()
			if psErr == nil && ps != nil {
				popStatus = ps
			}
		}
	}

	cluster.Status.ObservedGeneration = cluster.Generation
	cluster.Status.WorkerCount = int32(len(workers.Items))
	cluster.Status.CustomBindingCount = int32(len(bindings.Items))
	cluster.Status.RPCConnected = rpcConnected
	cluster.Status.RPCNode = rpcNode
	cluster.Status.RPCReadyReplicas = rpcReady
	cluster.Status.APIReadyReplicas = apiReady

	if cluster.Spec.POP != nil {
		cluster.Status.POPID = cluster.Spec.POP.ID
		cluster.Status.Region = cluster.Spec.POP.Region
	}
	if popStatus != nil {
		if popStatus.POPID != "" {
			cluster.Status.POPID = popStatus.POPID
		}
		if popStatus.Region != "" {
			cluster.Status.Region = popStatus.Region
		}
		cluster.Status.LocalLeader = popStatus.LocalLeader
		cluster.Status.GlobalLeaderPop = popStatus.GlobalLeaderPop
		cluster.Status.GlobalLeaderTerm = popStatus.GlobalTerm
		cluster.Status.IsGlobalLeader = popStatus.IsGlobalLeader
		cluster.Status.ReplicatedVersions = popStatus.VersionCount
		cluster.Status.LeaderStatus = &v1alpha1.LeaderStatusSummary{
			LocalLeader:      popStatus.LocalLeader,
			IsLocalLeader:    popStatus.IsLocalLeader,
			LocalTerm:        popStatus.LocalTerm,
			GlobalLeaderPop:  popStatus.GlobalLeaderPop,
			IsGlobalLeader:   popStatus.IsGlobalLeader,
			GlobalTerm:       popStatus.GlobalTerm,
			LeaseExpiresAtMs: popStatus.LeaseExpiresAtMs,
		}
		var connected int32
		peers := make([]v1alpha1.FederationPeerStatus, 0, len(popStatus.Peers))
		for _, p := range popStatus.Peers {
			if p.Status == "healthy" || p.Status == "connected" || p.Status == "ok" {
				connected++
			}
			peers = append(peers, v1alpha1.FederationPeerStatus{
				ID:             p.ID,
				Region:         p.Region,
				Endpoint:       p.Endpoint,
				Priority:       p.Priority,
				Status:         p.Status,
				LatencyMs:      p.LatencyMs,
				LastSeenMs:     p.LastSeenMs,
				IsGlobalLeader: p.IsGlobalLeader,
			})
		}
		cluster.Status.ConnectedPeers = connected
		cluster.Status.FederationPeers = peers
	}

	condStatus := metav1.ConditionTrue
	condReason := "ClusterReady"
	if r.RPCClient != nil && !rpcConnected {
		cluster.Status.Phase = v1alpha1.ClusterPhaseDegraded
		cluster.Status.Message = fmt.Sprintf("Erlang RPC unreachable: %v", rpcErr)
		condStatus = metav1.ConditionFalse
		condReason = "RPCUnreachable"
	} else if rpcReady == 0 && apiReady == 0 && r.RPCClient == nil {
		cluster.Status.Phase = v1alpha1.ClusterPhasePending
		cluster.Status.Message = "Waiting for control-plane workloads"
		condStatus = metav1.ConditionFalse
		condReason = "ControlPlanePending"
	} else {
		cluster.Status.Phase = v1alpha1.ClusterPhaseReady
		cluster.Status.Message = fmt.Sprintf("Ready (%d workers, %d custom bindings)", len(workers.Items), len(bindings.Items))
	}

	apimeta.SetStatusCondition(&cluster.Status.Conditions, metav1.Condition{
		Type:               "Ready",
		Status:             condStatus,
		ObservedGeneration: cluster.Generation,
		Reason:             condReason,
		Message:            cluster.Status.Message,
	})

	if err := r.Status().Update(ctx, &cluster); err != nil {
		logger.Error(err, "failed to update WorkerdCluster status")
		return ctrl.Result{}, err
	}

	return ctrl.Result{RequeueAfter: clusterRequeueInterval}, nil
}

func (r *WorkerdClusterReconciler) syncPOPConfig(ctx context.Context, cluster *v1alpha1.WorkerdCluster) error {
	params := rpcclient.ConfigurePOPParams{}
	if cluster.Spec.POP != nil {
		params.POPID = cluster.Spec.POP.ID
		params.Region = cluster.Spec.POP.Region
		params.Priority = cluster.Spec.POP.Priority
		params.PublicURL = cluster.Spec.POP.PublicURL
	}
	if cluster.Spec.Federation != nil {
		f := cluster.Spec.Federation
		params.FederationEnabled = f.Enabled
		params.SyncIntervalSeconds = f.SyncIntervalSeconds
		params.LeaseDurationSeconds = f.LeaseDurationSeconds
		if f.SharedSecretRef != nil && f.SharedSecretRef.Name != "" {
			var sec corev1.Secret
			if err := r.Get(ctx, types.NamespacedName{Namespace: cluster.Namespace, Name: f.SharedSecretRef.Name}, &sec); err == nil {
				key := f.SharedSecretRef.Key
				if key == "" {
					key = "token"
				}
				if raw, ok := sec.Data[key]; ok {
					params.FederationToken = string(raw)
				}
			}
		}
		for _, p := range f.Peers {
			params.Peers = append(params.Peers, rpcclient.ConfigurePOPPeer{
				ID:       p.ID,
				Region:   p.Region,
				Endpoint: p.Endpoint,
				Priority: p.Priority,
			})
		}
	}
	cfgCtx, cancel := context.WithTimeout(ctx, 3*time.Second)
	defer cancel()
	_, err := r.RPCClient.ConfigurePOP(cfgCtx, params)
	if err != nil {
		var rpcErr *rpcclient.RPCError
		if errors.As(err, &rpcErr) && rpcErr.Code == "method_not_found" {
			return nil
		}
	}
	return err
}

func (r *WorkerdClusterReconciler) syncR2BackingBuckets(ctx context.Context, cluster *v1alpha1.WorkerdCluster) error {
	r2 := cluster.Spec.Storage.R2
	var firstErr error
	for _, b := range r2.Buckets {
		if b.Name == "" || b.Provider == "" {
			continue
		}
		params := rpcclient.ConfigureR2BucketParams{
			Bucket:        b.Name,
			Provider:      b.Provider,
			Endpoint:      b.Endpoint,
			Region:        b.Region,
			BackingBucket: b.BackingBucket,
			Prefix:        b.Prefix,
			Path:          b.Path,
		}
		credRef := b.CredentialsSecretRef
		if b.Provider == "s3" && r2.DefaultS3 != nil {
			if params.Endpoint == "" {
				params.Endpoint = r2.DefaultS3.Endpoint
			}
			if params.Region == "" {
				params.Region = r2.DefaultS3.Region
			}
			if params.BackingBucket == "" {
				params.BackingBucket = r2.DefaultS3.BackingBucket
			}
			if params.Prefix == "" {
				params.Prefix = r2.DefaultS3.Prefix
			}
			if credRef == nil {
				credRef = r2.DefaultS3.CredentialsSecretRef
			}
		}
		if credRef != nil && credRef.Name != "" {
			var sec corev1.Secret
			if err := r.Get(ctx, types.NamespacedName{Namespace: cluster.Namespace, Name: credRef.Name}, &sec); err != nil {
				if firstErr == nil {
					firstErr = fmt.Errorf("load R2 credentials secret %q for bucket %q: %w", credRef.Name, b.Name, err)
				}
				continue
			}
			params.AccessKeyID = firstSecretValue(sec.Data, "accessKeyId", "access_key_id", "AWS_ACCESS_KEY_ID")
			params.SecretAccessKey = firstSecretValue(sec.Data, "secretAccessKey", "secret_access_key", "AWS_SECRET_ACCESS_KEY")
		}

		callCtx, cancel := context.WithTimeout(ctx, 3*time.Second)
		_, err := r.RPCClient.ConfigureR2Bucket(callCtx, params)
		cancel()
		if err != nil {
			var rpcErr *rpcclient.RPCError
			if errors.As(err, &rpcErr) && rpcErr.Code == "method_not_found" {
				continue
			}
			if firstErr == nil {
				firstErr = err
			}
		}
	}
	return firstErr
}

func firstSecretValue(data map[string][]byte, keys ...string) string {
	for _, k := range keys {
		if raw, ok := data[k]; ok && len(raw) > 0 {
			return string(raw)
		}
	}
	return ""
}

// SetupWithManager registers the WorkerdCluster controller with the controller manager.
func (r *WorkerdClusterReconciler) SetupWithManager(mgr ctrl.Manager) error {
	return ctrl.NewControllerManagedBy(mgr).
		For(&v1alpha1.WorkerdCluster{}).
		Complete(r)
}
