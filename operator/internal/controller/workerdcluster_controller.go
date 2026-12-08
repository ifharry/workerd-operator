package controller

import (
	"context"
	"fmt"
	"time"

	appsv1 "k8s.io/api/apps/v1"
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
	if r.RPCClient != nil {
		pingCtx, cancel := context.WithTimeout(ctx, 3*time.Second)
		ping, err := r.RPCClient.Ping(pingCtx)
		cancel()
		if err == nil && ping != nil && ping.Pong {
			rpcConnected = true
			rpcNode = ping.Node
		} else {
			rpcErr = err
		}
	}

	cluster.Status.ObservedGeneration = cluster.Generation
	cluster.Status.WorkerCount = int32(len(workers.Items))
	cluster.Status.CustomBindingCount = int32(len(bindings.Items))
	cluster.Status.RPCConnected = rpcConnected
	cluster.Status.RPCNode = rpcNode
	cluster.Status.RPCReadyReplicas = rpcReady
	cluster.Status.APIReadyReplicas = apiReady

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

// SetupWithManager registers the WorkerdCluster controller with the controller manager.
func (r *WorkerdClusterReconciler) SetupWithManager(mgr ctrl.Manager) error {
	return ctrl.NewControllerManagedBy(mgr).
		For(&v1alpha1.WorkerdCluster{}).
		Complete(r)
}
