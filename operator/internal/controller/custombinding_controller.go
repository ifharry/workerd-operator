package controller

import (
	"context"
	"fmt"
	"strings"

	corev1 "k8s.io/api/core/v1"
	apierrors "k8s.io/apimachinery/pkg/api/errors"
	apimeta "k8s.io/apimachinery/pkg/api/meta"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/runtime"
	"k8s.io/apimachinery/pkg/types"
	ctrl "sigs.k8s.io/controller-runtime"
	"sigs.k8s.io/controller-runtime/pkg/client"
	"sigs.k8s.io/controller-runtime/pkg/controller/controllerutil"
	"sigs.k8s.io/controller-runtime/pkg/log"

	"github.com/ifharry/workerd-operator/operator/api/v1alpha1"
	"github.com/ifharry/workerd-operator/operator/pkg/rpcclient"
)

// CustomBindingReconciler validates CustomBinding CRs, syncs provider definitions to the
// Erlang RPC registry via binding.register / binding.unregister, and updates CR status.
type CustomBindingReconciler struct {
	client.Client
	Scheme    *runtime.Scheme
	Config    OperatorConfig
	RPCClient rpcclient.Client
}

func (r *CustomBindingReconciler) Reconcile(ctx context.Context, req ctrl.Request) (ctrl.Result, error) {
	logger := log.FromContext(ctx)

	var cb v1alpha1.CustomBinding
	if err := r.Get(ctx, req.NamespacedName, &cb); err != nil {
		if apierrors.IsNotFound(err) {
			return ctrl.Result{}, nil
		}
		return ctrl.Result{}, err
	}

	// Handle deletion via finalizer: unregister from Erlang RPC before removal.
	if !cb.DeletionTimestamp.IsZero() {
		if controllerutil.ContainsFinalizer(&cb, v1alpha1.FinalizerCustomBinding) {
			if r.RPCClient != nil && cb.Spec.BindingType != "" {
				if _, err := r.RPCClient.DeleteBinding(ctx, rpcclient.UnregisterBindingParams{
					BindingType: cb.Spec.BindingType,
					Namespace:   cb.Namespace,
				}); err != nil {
					logger.Error(err, "failed to unregister CustomBinding from Erlang RPC", "bindingType", cb.Spec.BindingType)
					return ctrl.Result{}, err
				}
			}
			controllerutil.RemoveFinalizer(&cb, v1alpha1.FinalizerCustomBinding)
			if err := r.Update(ctx, &cb); err != nil {
				return ctrl.Result{}, err
			}
		}
		return ctrl.Result{}, nil
	}

	// Ensure finalizer is installed.
	if !controllerutil.ContainsFinalizer(&cb, v1alpha1.FinalizerCustomBinding) {
		controllerutil.AddFinalizer(&cb, v1alpha1.FinalizerCustomBinding)
		if err := r.Update(ctx, &cb); err != nil {
			return ctrl.Result{}, err
		}
		return ctrl.Result{Requeue: true}, nil
	}

	// Validate spec before contacting Erlang RPC.
	if err := validateCustomBinding(&cb); err != nil {
		return r.updateStatus(ctx, &cb, false, v1alpha1.CustomBindingPhaseError, "ValidationFailed", err.Error())
	}

	// Resolve optional SecretRef for provider credentials.
	providerSecret := ""
	if cb.Spec.Provider.SecretRef != nil && cb.Spec.Provider.SecretRef.Name != "" {
		var sec corev1.Secret
		if err := r.Get(ctx, types.NamespacedName{
			Namespace: cb.Namespace,
			Name:      cb.Spec.Provider.SecretRef.Name,
		}, &sec); err != nil {
			msg := fmt.Sprintf("failed to load secretRef %q: %v", cb.Spec.Provider.SecretRef.Name, err)
			_, _ = r.updateStatus(ctx, &cb, false, v1alpha1.CustomBindingPhaseError, "SecretNotFound", msg)
			return ctrl.Result{}, err
		}
		key := cb.Spec.Provider.SecretRef.Key
		if key == "" {
			key = "secret"
		}
		rawVal, ok := sec.Data[key]
		if !ok {
			msg := fmt.Sprintf("secret %q missing key %q", cb.Spec.Provider.SecretRef.Name, key)
			return r.updateStatus(ctx, &cb, false, v1alpha1.CustomBindingPhaseError, "SecretKeyMissing", msg)
		}
		providerSecret = string(rawVal)
	}

	defaultCfg, err := cb.Spec.Provider.DefaultConfigMap()
	if err != nil {
		msg := fmt.Sprintf("invalid provider.defaultConfig JSON: %v", err)
		return r.updateStatus(ctx, &cb, false, v1alpha1.CustomBindingPhaseError, "InvalidConfig", msg)
	}

	timeoutMs := cb.Spec.Provider.TimeoutMs
	if timeoutMs <= 0 {
		timeoutMs = 5000
	}

	if r.RPCClient != nil {
		_, err := r.RPCClient.UpsertBinding(ctx, rpcclient.RegisterBindingParams{
			BindingType: cb.Spec.BindingType,
			Namespace:   cb.Namespace,
			Provider: rpcclient.BindingProviderParams{
				Kind:          cb.Spec.Provider.Kind,
				Endpoint:      cb.Spec.Provider.Endpoint,
				Headers:       cb.Spec.Provider.Headers,
				Secret:        providerSecret,
				TimeoutMs:     timeoutMs,
				DefaultConfig: defaultCfg,
			},
			Methods:     cb.Spec.Methods,
			Description: cb.Spec.Description,
		})
		if err != nil {
			msg := fmt.Sprintf("Erlang RPC binding.register failed: %v", err)
			_, _ = r.updateStatus(ctx, &cb, false, v1alpha1.CustomBindingPhaseError, "RPCSyncFailed", msg)
			return ctrl.Result{}, err
		}
		if ping, pingErr := r.RPCClient.Ping(ctx); pingErr == nil && ping != nil && ping.Node != "" {
			cb.Status.RPCNode = ping.Node
		}
	}

	return r.updateStatus(ctx, &cb, true, v1alpha1.CustomBindingPhaseReady, "Synced", "Synced to Erlang RPC")
}

func (r *CustomBindingReconciler) updateStatus(
	ctx context.Context,
	cb *v1alpha1.CustomBinding,
	registered bool,
	phase v1alpha1.CustomBindingPhase,
	reason, message string,
) (ctrl.Result, error) {
	cb.Status.Registered = registered
	cb.Status.Phase = phase
	cb.Status.ObservedGeneration = cb.Generation
	cb.Status.Message = message

	condStatus := metav1.ConditionFalse
	if phase == v1alpha1.CustomBindingPhaseReady {
		condStatus = metav1.ConditionTrue
	}
	apimeta.SetStatusCondition(&cb.Status.Conditions, metav1.Condition{
		Type:               "Ready",
		Status:             condStatus,
		ObservedGeneration: cb.Generation,
		Reason:             reason,
		Message:            message,
	})

	if err := r.Status().Update(ctx, cb); err != nil {
		return ctrl.Result{}, err
	}
	return ctrl.Result{}, nil
}

func validateCustomBinding(cb *v1alpha1.CustomBinding) error {
	if strings.TrimSpace(cb.Spec.BindingType) == "" {
		return fmt.Errorf("spec.bindingType is required")
	}
	if v1alpha1.IsStandardBindingType(cb.Spec.BindingType) {
		return fmt.Errorf("spec.bindingType %q collides with a built-in standard binding type", cb.Spec.BindingType)
	}
	kind := strings.TrimSpace(cb.Spec.Provider.Kind)
	switch kind {
	case "echo", "kv", "pubsub":
		return nil
	case "redis":
		defCfg, _ := cb.Spec.Provider.DefaultConfigMap()
		if strings.TrimSpace(cb.Spec.Provider.Endpoint) == "" && defCfg["mode"] != "memory" {
			return fmt.Errorf("spec.provider.endpoint is required for redis provider unless defaultConfig.mode is 'memory'")
		}
		return nil
	case "http_service":
		if strings.TrimSpace(cb.Spec.Provider.Endpoint) == "" {
			return fmt.Errorf("spec.provider.endpoint is required for http_service provider")
		}
		return nil
	default:
		return fmt.Errorf("unsupported spec.provider.kind %q (expected echo, kv, pubsub, redis, or http_service)", kind)
	}
}

// SetupWithManager registers the CustomBinding controller with the controller manager.
func (r *CustomBindingReconciler) SetupWithManager(mgr ctrl.Manager) error {
	return ctrl.NewControllerManagedBy(mgr).
		For(&v1alpha1.CustomBinding{}).
		Complete(r)
}
