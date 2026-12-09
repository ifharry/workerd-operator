package controller

import (
	"context"
	"encoding/json"
	"fmt"
	"sort"
	"strconv"
	"strings"

	appsv1 "k8s.io/api/apps/v1"
	corev1 "k8s.io/api/core/v1"
	networkingv1 "k8s.io/api/networking/v1"
	apierrors "k8s.io/apimachinery/pkg/api/errors"
	apimeta "k8s.io/apimachinery/pkg/api/meta"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/runtime"
	"k8s.io/apimachinery/pkg/types"
	"k8s.io/apimachinery/pkg/util/intstr"
	ctrl "sigs.k8s.io/controller-runtime"
	"sigs.k8s.io/controller-runtime/pkg/client"
	"sigs.k8s.io/controller-runtime/pkg/controller/controllerutil"
	"sigs.k8s.io/controller-runtime/pkg/handler"
	"sigs.k8s.io/controller-runtime/pkg/log"
	"sigs.k8s.io/controller-runtime/pkg/reconcile"

	"github.com/ifharry/workerd-operator/operator/api/v1alpha1"
	"github.com/ifharry/workerd-operator/operator/pkg/capnpgen"
	"github.com/ifharry/workerd-operator/operator/pkg/rpcclient"
)

const (
	workerdUID = int64(65532)
	workerdGID = int64(65532)

	workerdHTTPPort   = int32(8080)
	workerdHealthPort = int32(8081)
)

// WorkerReconciler reconciles Worker CRs into Secret (config.capnp + shims),
// Deployment (cloudflare/workerd), ClusterIP Service, and Erlang RPC route entries.
type WorkerReconciler struct {
	client.Client
	Scheme    *runtime.Scheme
	Config    OperatorConfig
	RPCClient rpcclient.Client
}

func (r *WorkerReconciler) Reconcile(ctx context.Context, req ctrl.Request) (ctrl.Result, error) {
	logger := log.FromContext(ctx)

	var worker v1alpha1.Worker
	if err := r.Get(ctx, req.NamespacedName, &worker); err != nil {
		if apierrors.IsNotFound(err) {
			return ctrl.Result{}, nil
		}
		return ctrl.Result{}, err
	}

	scriptName := worker.EffectiveScriptName()

	// Handle deletion via finalizer: remove route and cron schedules from Erlang RPC before owned K8s resources are GC'd.
	if !worker.DeletionTimestamp.IsZero() {
		if controllerutil.ContainsFinalizer(&worker, v1alpha1.FinalizerWorker) {
			if r.RPCClient != nil {
				if _, err := r.RPCClient.DeleteWorker(ctx, rpcclient.DeleteRouteParams{
					Worker:    scriptName,
					Namespace: worker.Namespace,
				}); err != nil {
					logger.Error(err, "failed to delete Worker route from Erlang RPC", "worker", scriptName)
					return ctrl.Result{}, err
				}
				if len(worker.EffectiveCrons()) > 0 {
					_, _ = r.RPCClient.DeleteCrons(ctx, rpcclient.DeleteCronsParams{
						Worker:    scriptName,
						Namespace: worker.Namespace,
					})
				}
				for _, cd := range worker.Spec.CustomDomains {
					if host := strings.ToLower(strings.TrimSpace(cd.Hostname)); host != "" {
						_, _ = r.RPCClient.DomainDelete(ctx, rpcclient.DomainDeleteParams{
							Worker:    scriptName,
							Namespace: worker.Namespace,
							Hostname:  host,
						})
					}
				}
				for i, rt := range worker.Spec.Routes {
					if pat := strings.TrimSpace(rt.Pattern); pat != "" {
						routeID := rt.ID
						if routeID == "" {
							routeID = fmt.Sprintf("%s-route-%d", scriptName, i)
						}
						_, _ = r.RPCClient.RoutePatternDelete(ctx, rpcclient.RoutePatternDeleteParams{
							ID:        routeID,
							Worker:    scriptName,
							Namespace: worker.Namespace,
							Pattern:   pat,
						})
					}
				}
			}
			controllerutil.RemoveFinalizer(&worker, v1alpha1.FinalizerWorker)
			if err := r.Update(ctx, &worker); err != nil {
				return ctrl.Result{}, err
			}
		}
		return ctrl.Result{}, nil
	}

	// Ensure finalizer is present.
	if !controllerutil.ContainsFinalizer(&worker, v1alpha1.FinalizerWorker) {
		controllerutil.AddFinalizer(&worker, v1alpha1.FinalizerWorker)
		if err := r.Update(ctx, &worker); err != nil {
			return ctrl.Result{}, err
		}
		return ctrl.Result{Requeue: true}, nil
	}

	// Resolve effective cluster configuration.
	cfg, clusterCR := ResolveClusterConfig(ctx, r.Client, r.Config)

	// 1. Resolve bundle modules (ConfigMap bundleRef OR inlineModules).
	modules, fromBundleCM, err := r.resolveModules(ctx, &worker)
	if err != nil {
		return r.failStatus(ctx, &worker, "BundleResolutionFailed", err.Error()), err
	}

	// 2. Resolve secret_text values from secretsRef Secret (if configured).
	secretsMap, err := r.resolveSecrets(ctx, &worker)
	if err != nil {
		return r.failStatus(ctx, &worker, "SecretsResolutionFailed", err.Error()), err
	}

	// 3. Resolve referenced CustomBinding CRDs (Worker namespace first, then operator namespace).
	customBindings, err := r.resolveCustomBindings(ctx, &worker, cfg.OperatorNamespace)
	if err != nil {
		return r.failStatus(ctx, &worker, "CustomBindingResolutionFailed", err.Error()), err
	}

	// 4. Render deterministic config.capnp + internal extension shims.
	var bindingToggles map[string]bool
	if clusterCR != nil && len(clusterCR.Spec.Bindings) > 0 {
		bindingToggles = make(map[string]bool, len(clusterCR.Spec.Bindings))
		for k, v := range clusterCR.Spec.Bindings {
			bindingToggles[capnpgen.NormalizeBindingKey(k)] = v.Enabled
		}
	}

	rendered, err := capnpgen.Render(capnpgen.RenderInput{
		Worker:          &worker,
		Modules:         modules,
		Secrets:         secretsMap,
		CustomBindings:  customBindings,
		BindingToggles:  bindingToggles,
		RPCHTTPAddress:  cfg.RPCHTTPAddress,
		RPCAuthToken:    cfg.RPCAuthToken,
		ShutdownDelayMs: cfg.ShutdownDelayMs,
		ClusterDomain:   cfg.ClusterDomain,
	})
	if err != nil {
		if _, isDisabled := capnpgen.IsBindingDisabledError(err); isDisabled {
			apimeta.SetStatusCondition(&worker.Status.Conditions, metav1.Condition{
				Type:               "BindingDisabled",
				Status:             metav1.ConditionTrue,
				ObservedGeneration: worker.Generation,
				Reason:             "BindingDisabled",
				Message:            err.Error(),
			})
			return r.failStatus(ctx, &worker, "BindingDisabled", err.Error()), nil
		}
		return r.failStatus(ctx, &worker, "ConfigGenerationFailed", err.Error()), nil
	}
	if apimeta.FindStatusCondition(worker.Status.Conditions, "BindingDisabled") != nil {
		apimeta.SetStatusCondition(&worker.Status.Conditions, metav1.Condition{
			Type:               "BindingDisabled",
			Status:             metav1.ConditionFalse,
			ObservedGeneration: worker.Generation,
			Reason:             "BindingsEnabled",
			Message:            "All referenced bindings are enabled",
		})
	}

	// 5. Reconcile rendered config Secret: workerd-cfg-<name>.
	cfgSecretName := ConfigSecretName(worker.Name)
	if err := r.reconcileConfigSecret(ctx, &worker, cfgSecretName, rendered, modules, fromBundleCM); err != nil {
		return r.failStatus(ctx, &worker, "ConfigSecretFailed", err.Error()), err
	}

	// 6. Reconcile Deployment: worker-<name>.
	workloadName := WorkloadName(worker.Name)
	dep, err := r.reconcileDeployment(ctx, &worker, workloadName, cfgSecretName, rendered, modules, fromBundleCM, cfg, clusterCR)
	if err != nil {
		return r.failStatus(ctx, &worker, "DeploymentReconcileFailed", err.Error()), err
	}

	// 7. Reconcile ClusterIP Service: worker-<name>.
	if err := r.reconcileService(ctx, &worker, workloadName); err != nil {
		return r.failStatus(ctx, &worker, "ServiceReconcileFailed", err.Error()), err
	}

	// 7b. Reconcile Kubernetes Ingress for spec.customDomains[] and spec.routes[].
	ingressName, err := r.reconcileIngress(ctx, &worker, workloadName)
	if err != nil {
		return r.failStatus(ctx, &worker, "IngressReconcileFailed", err.Error()), err
	}

	// 8. Compute URLs & readiness and sync route, custom domains, routes, crons, and scaling policy to Erlang RPC.
	serviceURL := fmt.Sprintf("http://%s.%s.%s:%d", workloadName, worker.Namespace, cfg.ClusterDomain, workerdHTTPPort)
	subdomainEnabled := true
	if worker.Spec.SubdomainEnabled != nil {
		subdomainEnabled = *worker.Spec.SubdomainEnabled
	}
	publicURL := cfg.BuildPublicURL(scriptName, subdomainEnabled)

	desiredReplicas := worker.EffectiveReplicas()
	if dep.Spec.Replicas != nil {
		desiredReplicas = *dep.Spec.Replicas
	}
	readyReplicas := dep.Status.ReadyReplicas
	isReady := desiredReplicas == 0 || readyReplicas >= desiredReplicas

	accountID := worker.Spec.AccountID
	if accountID == "" {
		accountID = "default"
	}

	domainStatuses := make([]v1alpha1.CustomDomainStatus, 0, len(worker.Spec.CustomDomains))
	for _, cd := range worker.Spec.CustomDomains {
		host := strings.ToLower(strings.TrimSpace(cd.Hostname))
		if host == "" {
			continue
		}
		ds := v1alpha1.CustomDomainStatus{
			Hostname:     host,
			ZoneName:     cd.ZoneName,
			TLSSecretRef: cd.TLSSecretRef,
			IngressName:  ingressName,
			Status:       "active",
		}
		if r.RPCClient != nil {
			if _, dErr := r.RPCClient.DomainUpsert(ctx, rpcclient.DomainUpsertParams{
				Worker:              scriptName,
				Namespace:           worker.Namespace,
				Hostname:            host,
				ZoneName:            cd.ZoneName,
				TLSSecretRef:        cd.TLSSecretRef,
				OverrideExistingDNS: cd.OverrideExistingDNS,
				Status:              "active",
			}); dErr != nil && !isRPCMethodNotFound(dErr) {
				logger.Error(dErr, "domain.upsert failed", "worker", scriptName, "hostname", host)
				ds.Status = "error"
				ds.Message = dErr.Error()
			}
		}
		domainStatuses = append(domainStatuses, ds)
	}

	if r.RPCClient != nil {
		if _, err := r.RPCClient.UpsertWorker(ctx, rpcclient.UpsertRouteParams{
			Worker:     scriptName,
			Namespace:  worker.Namespace,
			AccountID:  accountID,
			ServiceURL: serviceURL,
			PublicURL:  publicURL,
			VersionID:  worker.Spec.ActiveVersionID,
			Ready:      isReady,
		}); err != nil {
			logger.Error(err, "failed to sync Worker route to Erlang RPC", "worker", scriptName)
			return r.failStatus(ctx, &worker, "RPCRouteSyncFailed", err.Error()), err
		}

		// Sync custom route patterns to Erlang RPC.
		for i, rt := range worker.Spec.Routes {
			pat := strings.TrimSpace(rt.Pattern)
			if pat == "" {
				continue
			}
			routeID := rt.ID
			if routeID == "" {
				routeID = fmt.Sprintf("%s-route-%d", scriptName, i)
			}
			priority := rt.Priority
			if priority <= 0 {
				priority = 100
			}
			if _, rErr := r.RPCClient.RoutePatternUpsert(ctx, rpcclient.RoutePatternUpsertParams{
				ID:           routeID,
				Worker:       scriptName,
				Namespace:    worker.Namespace,
				Pattern:      pat,
				ZoneName:     rt.ZoneName,
				Priority:     priority,
				CustomDomain: rt.CustomDomain,
			}); rErr != nil && !isRPCMethodNotFound(rErr) {
				logger.V(1).Info("route.pattern_upsert failed (continuing)", "worker", scriptName, "pattern", pat, "error", rErr)
			}
		}

		// Sync isolate concurrency scaling policy to Erlang RPC.
		if worker.Spec.Scaling != nil {
			pol := worker.Spec.Scaling.Normalized()
			if _, sErr := r.RPCClient.ScalingSetPolicy(ctx, rpcclient.ScalingPolicyParams{
				Worker:                   scriptName,
				Namespace:                worker.Namespace,
				MinIsolates:              pol.MinIsolates,
				MaxIsolates:              pol.MaxIsolates,
				MaxRequestsPerIsolate:    pol.MaxRequestsPerIsolate,
				ScaleUpThresholdPct:      pol.ScaleUpThresholdPct,
				ScaleDownCooldownSeconds: pol.ScaleDownCooldownSeconds,
				TargetConcurrency:        pol.TargetConcurrency,
			}); sErr != nil && !isRPCMethodNotFound(sErr) {
				logger.V(1).Info("scaling.set_policy failed (continuing)", "worker", scriptName, "error", sErr)
			}
		}

		// Sync cron trigger schedules to Erlang RPC (leader-only scheduler).
		if crons := worker.EffectiveCrons(); len(crons) > 0 {
			if _, err := r.RPCClient.UpsertCrons(ctx, rpcclient.UpsertCronsParams{
				Worker:     scriptName,
				Namespace:  worker.Namespace,
				ServiceURL: serviceURL,
				Crons:      crons,
			}); err != nil {
				logger.V(1).Info("cron.upsert failed (continuing)", "worker", scriptName, "error", err)
			}
		}
	}

	// 9. Update Worker.Status.
	phase := v1alpha1.WorkerPhaseDeploying
	condStatus := metav1.ConditionFalse
	condReason := "DeploymentProgressing"
	msg := fmt.Sprintf("Deployment progressing (%d/%d ready)", readyReplicas, desiredReplicas)
	if isReady {
		phase = v1alpha1.WorkerPhaseReady
		condStatus = metav1.ConditionTrue
		condReason = "DeploymentReady"
		msg = "Deployment ready"
	}

	worker.Status.Phase = phase
	worker.Status.ReadyReplicas = readyReplicas
	worker.Status.DesiredReplicas = desiredReplicas
	worker.Status.ActiveIsolates = readyReplicas
	worker.Status.DesiredIsolates = desiredReplicas
	worker.Status.CustomDomains = domainStatuses
	worker.Status.ObservedGeneration = worker.Generation
	worker.Status.ActiveVersionID = worker.Spec.ActiveVersionID
	worker.Status.ServiceName = workloadName
	worker.Status.ServiceURL = serviceURL
	worker.Status.PublicURL = publicURL
	worker.Status.ConfigHash = rendered.ConfigHash
	worker.Status.Message = msg
	apimeta.SetStatusCondition(&worker.Status.Conditions, metav1.Condition{
		Type:               "Ready",
		Status:             condStatus,
		ObservedGeneration: worker.Generation,
		Reason:             condReason,
		Message:            msg,
	})

	if err := r.Status().Update(ctx, &worker); err != nil {
		return ctrl.Result{}, err
	}
	return ctrl.Result{}, nil
}

// ConfigSecretName returns the deterministic rendered config Secret name for a Worker.
func ConfigSecretName(workerName string) string {
	return "workerd-cfg-" + workerName
}

// WorkloadName returns the deterministic Deployment and Service name for a Worker.
func WorkloadName(workerName string) string {
	return "worker-" + workerName
}

// IngressName returns the deterministic Kubernetes Ingress name for a Worker's custom domains/routes.
func IngressName(workerName string) string {
	return "worker-domains-" + workerName
}

func (r *WorkerReconciler) failStatus(ctx context.Context, w *v1alpha1.Worker, reason, message string) ctrl.Result {
	w.Status.Phase = v1alpha1.WorkerPhaseFailed
	w.Status.ObservedGeneration = w.Generation
	w.Status.Message = message
	apimeta.SetStatusCondition(&w.Status.Conditions, metav1.Condition{
		Type:               "Ready",
		Status:             metav1.ConditionFalse,
		ObservedGeneration: w.Generation,
		Reason:             reason,
		Message:            message,
	})
	_ = r.Status().Update(ctx, w)
	return ctrl.Result{}
}

func (r *WorkerReconciler) resolveModules(ctx context.Context, w *v1alpha1.Worker) ([]capnpgen.ModuleFile, bool, error) {
	if w.Spec.BundleRef != nil && w.Spec.BundleRef.ConfigMapName != "" {
		var cm corev1.ConfigMap
		if err := r.Get(ctx, types.NamespacedName{
			Namespace: w.Namespace,
			Name:      w.Spec.BundleRef.ConfigMapName,
		}, &cm); err != nil {
			return nil, true, fmt.Errorf("load bundle ConfigMap %q: %w", w.Spec.BundleRef.ConfigMapName, err)
		}

		moduleTypes := map[string]string{}
		if raw := cm.Annotations[v1alpha1.AnnotationModuleTypes]; raw != "" {
			if err := json.Unmarshal([]byte(raw), &moduleTypes); err != nil {
				return nil, true, fmt.Errorf("parse %s annotation on ConfigMap %q: %w", v1alpha1.AnnotationModuleTypes, cm.Name, err)
			}
		}

		// safeKey -> originalModuleName
		moduleFiles := map[string]string{}
		if raw := cm.Annotations[v1alpha1.AnnotationModuleFiles]; raw != "" {
			if err := json.Unmarshal([]byte(raw), &moduleFiles); err != nil {
				return nil, true, fmt.Errorf("parse %s annotation on ConfigMap %q: %w", v1alpha1.AnnotationModuleFiles, cm.Name, err)
			}
		}

		var mods []capnpgen.ModuleFile
		for safeKey, textContent := range cm.Data {
			origName := safeKey
			if mapped, ok := moduleFiles[safeKey]; ok && mapped != "" {
				origName = mapped
			}
			modType := moduleTypes[origName]
			if modType == "" {
				modType = moduleTypes[safeKey]
			}
			if modType == "" {
				modType = "esm"
			}
			mods = append(mods, capnpgen.ModuleFile{
				Name:    origName,
				SafeKey: safeKey,
				Type:    modType,
				Data:    []byte(textContent),
			})
		}
		for safeKey, binContent := range cm.BinaryData {
			origName := safeKey
			if mapped, ok := moduleFiles[safeKey]; ok && mapped != "" {
				origName = mapped
			}
			modType := moduleTypes[origName]
			if modType == "" {
				modType = moduleTypes[safeKey]
			}
			if modType == "" {
				modType = "data"
			}
			mods = append(mods, capnpgen.ModuleFile{
				Name:    origName,
				SafeKey: safeKey,
				Type:    modType,
				Data:    binContent,
			})
		}
		sort.Slice(mods, func(i, j int) bool { return mods[i].SafeKey < mods[j].SafeKey })
		if len(mods) == 0 {
			return nil, true, fmt.Errorf("bundle ConfigMap %q contains no module entries", cm.Name)
		}
		return mods, true, nil
	}

	if len(w.Spec.InlineModules) > 0 {
		mods := make([]capnpgen.ModuleFile, 0, len(w.Spec.InlineModules))
		for _, im := range w.Spec.InlineModules {
			data := im.BinaryData
			if len(data) == 0 {
				data = []byte(im.Content)
			}
			modType := im.Type
			if modType == "" {
				modType = "esm"
			}
			mods = append(mods, capnpgen.ModuleFile{
				Name:    im.Name,
				SafeKey: capnpgen.SafeModuleKey(im.Name),
				Type:    modType,
				Data:    data,
			})
		}
		return mods, false, nil
	}

	return nil, false, fmt.Errorf("worker %q specifies neither bundleRef nor inlineModules", w.Name)
}

func (r *WorkerReconciler) resolveSecrets(ctx context.Context, w *v1alpha1.Worker) (map[string]string, error) {
	out := map[string]string{}
	if w.Spec.SecretsRef == nil || w.Spec.SecretsRef.SecretName == "" {
		return out, nil
	}
	var sec corev1.Secret
	err := r.Get(ctx, types.NamespacedName{
		Namespace: w.Namespace,
		Name:      w.Spec.SecretsRef.SecretName,
	}, &sec)
	if err != nil {
		if apierrors.IsNotFound(err) {
			return out, nil
		}
		return nil, fmt.Errorf("load secretsRef %q: %w", w.Spec.SecretsRef.SecretName, err)
	}
	for k, v := range sec.Data {
		out[k] = string(v)
	}
	for k, v := range sec.StringData {
		out[k] = v
	}
	return out, nil
}

func (r *WorkerReconciler) resolveCustomBindings(ctx context.Context, w *v1alpha1.Worker, operatorNS string) (map[string]*v1alpha1.CustomBinding, error) {
	needed := map[string]struct{}{}
	for _, b := range w.Spec.Bindings {
		if _, isPlugin := capnpgen.LookupNativeBinding(b.Type); isPlugin {
			continue
		}
		if !v1alpha1.IsStandardBindingType(b.Type) {
			needed[b.Type] = struct{}{}
		}
	}
	if len(needed) == 0 {
		return nil, nil
	}

	resolved := map[string]*v1alpha1.CustomBinding{}

	// Lookup order per docs/ARCHITECTURE.md:
	// 1. Worker's own namespace first
	// 2. Operator system namespace (shared cluster-wide bindings)
	namespaces := []string{w.Namespace}
	if operatorNS != "" && operatorNS != w.Namespace {
		namespaces = append(namespaces, operatorNS)
	}

	for _, ns := range namespaces {
		var list v1alpha1.CustomBindingList
		if err := r.List(ctx, &list, client.InNamespace(ns)); err != nil {
			return nil, fmt.Errorf("list CustomBindings in %q: %w", ns, err)
		}
		for i := range list.Items {
			cb := list.Items[i]
			if _, want := needed[cb.Spec.BindingType]; !want {
				continue
			}
			if _, already := resolved[cb.Spec.BindingType]; !already {
				cbCopy := cb.DeepCopy()
				resolved[cb.Spec.BindingType] = cbCopy
			}
		}
	}
	return resolved, nil
}

func (r *WorkerReconciler) reconcileConfigSecret(
	ctx context.Context,
	w *v1alpha1.Worker,
	secretName string,
	rendered *capnpgen.RenderOutput,
	modules []capnpgen.ModuleFile,
	fromBundleCM bool,
) error {
	sec := &corev1.Secret{
		ObjectMeta: metav1.ObjectMeta{
			Name:      secretName,
			Namespace: w.Namespace,
		},
	}

	_, err := controllerutil.CreateOrUpdate(ctx, r.Client, sec, func() error {
		if err := controllerutil.SetControllerReference(w, sec, r.Scheme); err != nil {
			return err
		}
		sec.Labels = workerResourceLabels(w)
		if sec.Annotations == nil {
			sec.Annotations = map[string]string{}
		}
		sec.Annotations[v1alpha1.AnnotationConfigHash] = rendered.ConfigHash
		sec.Type = corev1.SecretTypeOpaque

		data := map[string][]byte{
			"config.capnp": []byte(rendered.ConfigCapnp),
		}
		for extName, extBytes := range rendered.Extensions {
			data["ext__"+extName] = extBytes
		}
		if !fromBundleCM {
			for _, m := range modules {
				data["mod__"+m.SafeKey] = m.Data
			}
		}
		sec.Data = data
		return nil
	})
	return err
}

func (r *WorkerReconciler) reconcileDeployment(
	ctx context.Context,
	w *v1alpha1.Worker,
	depName, cfgSecretName string,
	rendered *capnpgen.RenderOutput,
	modules []capnpgen.ModuleFile,
	fromBundleCM bool,
	cfg OperatorConfig,
	clusterCR *v1alpha1.WorkerdCluster,
) (*appsv1.Deployment, error) {
	dep := &appsv1.Deployment{
		ObjectMeta: metav1.ObjectMeta{
			Name:      depName,
			Namespace: w.Namespace,
		},
	}

	image := cfg.WorkerdImage
	if w.Spec.Image != "" {
		image = w.Spec.Image
	}

	replicas := w.EffectiveReplicas()
	labels := workerResourceLabels(w)
	selectorLabels := map[string]string{
		v1alpha1.LabelWorkerName: w.Name,
		v1alpha1.LabelManagedBy:  v1alpha1.ManagedByValue,
	}

	podAnnotations := map[string]string{
		v1alpha1.AnnotationConfigHash: rendered.ConfigHash,
	}
	for k, v := range w.Spec.Annotations {
		podAnnotations[k] = v
	}

	resources := w.Spec.Resources
	if len(resources.Requests) == 0 && len(resources.Limits) == 0 {
		if clusterCR != nil && (len(clusterCR.Spec.DefaultResources.Requests) > 0 || len(clusterCR.Spec.DefaultResources.Limits) > 0) {
			resources = clusterCR.Spec.DefaultResources
		} else {
			resources = DefaultWorkerResources()
		}
	}

	// Build unified ProjectedVolume at /etc/workerd so config.capnp, extensions/, and modules/
	// coexist cleanly under readOnlyRootFilesystem: true with relative Cap'n Proto embed paths.
	secretItems := []corev1.KeyToPath{
		{Key: "config.capnp", Path: "config.capnp"},
	}
	extKeys := make([]string, 0, len(rendered.Extensions))
	for k := range rendered.Extensions {
		extKeys = append(extKeys, k)
	}
	sort.Strings(extKeys)
	for _, k := range extKeys {
		secretItems = append(secretItems, corev1.KeyToPath{
			Key:  "ext__" + k,
			Path: "extensions/" + k,
		})
	}
	if !fromBundleCM {
		for _, m := range modules {
			secretItems = append(secretItems, corev1.KeyToPath{
				Key:  "mod__" + m.SafeKey,
				Path: "modules/" + m.SafeKey,
			})
		}
	}

	sources := []corev1.VolumeProjection{
		{
			Secret: &corev1.SecretProjection{
				LocalObjectReference: corev1.LocalObjectReference{Name: cfgSecretName},
				Items:                secretItems,
			},
		},
	}

	if fromBundleCM && w.Spec.BundleRef != nil {
		cmItems := make([]corev1.KeyToPath, 0, len(modules))
		for _, m := range modules {
			cmItems = append(cmItems, corev1.KeyToPath{
				Key:  m.SafeKey,
				Path: "modules/" + m.SafeKey,
			})
		}
		sources = append(sources, corev1.VolumeProjection{
			ConfigMap: &corev1.ConfigMapProjection{
				LocalObjectReference: corev1.LocalObjectReference{Name: w.Spec.BundleRef.ConfigMapName},
				Items:                cmItems,
			},
		})
	}

	// Mount any static assets ConfigMap referenced by an `assets` binding into /etc/workerd/assets/.
	for _, b := range w.Spec.Bindings {
		if b.Type == v1alpha1.BindingTypeAssets && b.AssetConfigMap != "" {
			var assetCM corev1.ConfigMap
			if err := r.Get(ctx, types.NamespacedName{Namespace: w.Namespace, Name: b.AssetConfigMap}, &assetCM); err == nil {
				var assetItems []corev1.KeyToPath
				for k := range assetCM.Data {
					assetItems = append(assetItems, corev1.KeyToPath{Key: k, Path: "assets/" + k})
				}
				for k := range assetCM.BinaryData {
					assetItems = append(assetItems, corev1.KeyToPath{Key: k, Path: "assets/" + k})
				}
				sort.Slice(assetItems, func(i, j int) bool { return assetItems[i].Key < assetItems[j].Key })
				if len(assetItems) > 0 {
					sources = append(sources, corev1.VolumeProjection{
						ConfigMap: &corev1.ConfigMapProjection{
							LocalObjectReference: corev1.LocalObjectReference{Name: b.AssetConfigMap},
							Items:                assetItems,
						},
					})
				}
			}
		}
	}

	runAsNonRoot := true
	readOnlyRootFS := true
	allowPrivEsc := false
	uid := workerdUID
	gid := workerdGID
	termGrace := int64(cfg.ShutdownDelayMs/1000) + 25
	if termGrace < 30 {
		termGrace = 30
	}
	maxUnavailable := intstr.FromInt32(0)
	maxSurge := intstr.FromInt32(1)

	_, err := controllerutil.CreateOrUpdate(ctx, r.Client, dep, func() error {
		if err := controllerutil.SetControllerReference(w, dep, r.Scheme); err != nil {
			return err
		}
		dep.Labels = labels
		if w.Spec.Scaling != nil {
			pol := w.Spec.Scaling.Normalized()
			if dep.Spec.Replicas == nil {
				initReplicas := clampInt32(replicas, pol.MinIsolates, pol.MaxIsolates)
				if w.Spec.Replicas == nil {
					initReplicas = pol.MinIsolates
				}
				dep.Spec.Replicas = &initReplicas
			} else {
				clamped := clampInt32(*dep.Spec.Replicas, pol.MinIsolates, pol.MaxIsolates)
				dep.Spec.Replicas = &clamped
			}
		} else {
			dep.Spec.Replicas = &replicas
		}
		dep.Spec.Selector = &metav1.LabelSelector{MatchLabels: selectorLabels}
		dep.Spec.Strategy = appsv1.DeploymentStrategy{
			Type: appsv1.RollingUpdateDeploymentStrategyType,
			RollingUpdate: &appsv1.RollingUpdateDeployment{
				MaxUnavailable: &maxUnavailable,
				MaxSurge:       &maxSurge,
			},
		}
		dep.Spec.Template = corev1.PodTemplateSpec{
			ObjectMeta: metav1.ObjectMeta{
				Labels:      labels,
				Annotations: podAnnotations,
			},
			Spec: corev1.PodSpec{
				TerminationGracePeriodSeconds: &termGrace,
				SecurityContext: &corev1.PodSecurityContext{
					RunAsNonRoot: &runAsNonRoot,
					RunAsUser:    &uid,
					RunAsGroup:   &gid,
					FSGroup:      &gid,
				},
				Containers: []corev1.Container{
					{
						Name:  "workerd",
						Image: image,
						Command: []string{
							"/usr/local/bin/workerd",
							"serve",
							"/etc/workerd/config.capnp",
						},
						Env: []corev1.EnvVar{
							{
								Name:  "WORKERD_SHUTDOWN_DELAY_MS",
								Value: strconv.FormatUint(uint64(cfg.ShutdownDelayMs), 10),
							},
						},
						Ports: []corev1.ContainerPort{
							{Name: "http", ContainerPort: workerdHTTPPort, Protocol: corev1.ProtocolTCP},
							{Name: "health", ContainerPort: workerdHealthPort, Protocol: corev1.ProtocolTCP},
						},
						ReadinessProbe: &corev1.Probe{
							ProbeHandler: corev1.ProbeHandler{
								HTTPGet: &corev1.HTTPGetAction{
									Path: "/healthz",
									Port: intstr.FromString("health"),
								},
							},
							InitialDelaySeconds: 1,
							PeriodSeconds:       5,
							TimeoutSeconds:      2,
							FailureThreshold:    3,
						},
						LivenessProbe: &corev1.Probe{
							ProbeHandler: corev1.ProbeHandler{
								HTTPGet: &corev1.HTTPGetAction{
									Path: "/healthz",
									Port: intstr.FromString("health"),
								},
							},
							InitialDelaySeconds: 5,
							PeriodSeconds:       15,
							TimeoutSeconds:      2,
							FailureThreshold:    3,
						},
						Resources: resources,
						SecurityContext: &corev1.SecurityContext{
							RunAsNonRoot:             &runAsNonRoot,
							RunAsUser:                &uid,
							RunAsGroup:               &gid,
							ReadOnlyRootFilesystem:   &readOnlyRootFS,
							AllowPrivilegeEscalation: &allowPrivEsc,
							Capabilities: &corev1.Capabilities{
								Drop: []corev1.Capability{"ALL"},
							},
						},
						VolumeMounts: []corev1.VolumeMount{
							{
								Name:      "workerd-config",
								MountPath: "/etc/workerd",
								ReadOnly:  true,
							},
						},
					},
				},
				Volumes: []corev1.Volume{
					{
						Name: "workerd-config",
						VolumeSource: corev1.VolumeSource{
							Projected: &corev1.ProjectedVolumeSource{
								Sources: sources,
							},
						},
					},
				},
			},
		}
		return nil
	})
	return dep, err
}

func (r *WorkerReconciler) reconcileService(ctx context.Context, w *v1alpha1.Worker, svcName string) error {
	svc := &corev1.Service{
		ObjectMeta: metav1.ObjectMeta{
			Name:      svcName,
			Namespace: w.Namespace,
		},
	}

	_, err := controllerutil.CreateOrUpdate(ctx, r.Client, svc, func() error {
		if err := controllerutil.SetControllerReference(w, svc, r.Scheme); err != nil {
			return err
		}
		svc.Labels = workerResourceLabels(w)
		svc.Spec.Type = corev1.ServiceTypeClusterIP
		svc.Spec.Selector = map[string]string{
			v1alpha1.LabelWorkerName: w.Name,
			v1alpha1.LabelManagedBy:  v1alpha1.ManagedByValue,
		}
		svc.Spec.Ports = []corev1.ServicePort{
			{
				Name:       "http",
				Port:       workerdHTTPPort,
				TargetPort: intstr.FromString("http"),
				Protocol:   corev1.ProtocolTCP,
			},
			{
				Name:       "health",
				Port:       workerdHealthPort,
				TargetPort: intstr.FromString("health"),
				Protocol:   corev1.ProtocolTCP,
			},
		}
		return nil
	})
	return err
}

// ParseRoutePattern parses a Cloudflare Workers route pattern (e.g. "api.example.com/v1/*",
// "*.example.com/app/*", "*/health") into a Kubernetes Ingress host and path prefix.
func ParseRoutePattern(pattern string) (host string, pathPrefix string) {
	p := strings.TrimSpace(pattern)
	if idx := strings.Index(p, "://"); idx >= 0 {
		p = p[idx+3:]
	}

	rawHost := p
	rawPath := "/"
	if slashIdx := strings.IndexByte(p, '/'); slashIdx >= 0 {
		rawHost = p[:slashIdx]
		rawPath = p[slashIdx:]
	}

	rawHost = strings.ToLower(strings.TrimSpace(rawHost))
	// Strip optional :port from host.
	if colonIdx := strings.LastIndexByte(rawHost, ':'); colonIdx >= 0 {
		rawHost = rawHost[:colonIdx]
	}
	switch {
	case rawHost == "" || rawHost == "*":
		host = ""
	case strings.HasPrefix(rawHost, "*."):
		host = rawHost
	case strings.HasPrefix(rawHost, "*"):
		// Wildcard prefix like "*example.com" -> normalize to "*.example.com" for valid K8s Ingress wildcard host.
		trimmed := strings.TrimPrefix(rawHost, "*")
		trimmed = strings.TrimPrefix(trimmed, ".")
		if trimmed != "" {
			host = "*." + trimmed
		}
	default:
		host = rawHost
	}

	// Normalize path prefix by stripping trailing wildcards and extra slashes.
	if starIdx := strings.IndexByte(rawPath, '*'); starIdx >= 0 {
		rawPath = rawPath[:starIdx]
	}
	rawPath = strings.TrimSpace(rawPath)
	if !strings.HasPrefix(rawPath, "/") {
		rawPath = "/" + rawPath
	}
	if len(rawPath) > 1 {
		rawPath = strings.TrimRight(rawPath, "/")
		if rawPath == "" {
			rawPath = "/"
		}
	}
	return host, rawPath
}

func (r *WorkerReconciler) reconcileIngress(ctx context.Context, w *v1alpha1.Worker, svcName string) (string, error) {
	ingName := IngressName(w.Name)

	if len(w.Spec.CustomDomains) == 0 && len(w.Spec.Routes) == 0 {
		var existing networkingv1.Ingress
		err := r.Get(ctx, types.NamespacedName{Namespace: w.Namespace, Name: ingName}, &existing)
		if err == nil {
			if delErr := r.Delete(ctx, &existing); delErr != nil && !apierrors.IsNotFound(delErr) {
				return "", delErr
			}
		} else if !apierrors.IsNotFound(err) {
			return "", err
		}
		return "", nil
	}

	pathTypePrefix := networkingv1.PathTypePrefix
	backend := networkingv1.IngressBackend{
		Service: &networkingv1.IngressServiceBackend{
			Name: svcName,
			Port: networkingv1.ServiceBackendPort{Number: workerdHTTPPort},
		},
	}

	hostOrder := make([]string, 0)
	pathsByHost := map[string][]string{}
	seenHostPath := map[string]struct{}{}
	addHostPath := func(host, p string) {
		key := host + "\x00" + p
		if _, exists := seenHostPath[key]; exists {
			return
		}
		seenHostPath[key] = struct{}{}
		if _, exists := pathsByHost[host]; !exists {
			hostOrder = append(hostOrder, host)
		}
		pathsByHost[host] = append(pathsByHost[host], p)
	}

	tlsHostsBySecret := map[string][]string{}
	tlsSeen := map[string]struct{}{}

	for _, cd := range w.Spec.CustomDomains {
		host := strings.ToLower(strings.TrimSpace(cd.Hostname))
		if host == "" {
			continue
		}
		addHostPath(host, "/")
		if secret := strings.TrimSpace(cd.TLSSecretRef); secret != "" {
			tKey := secret + "\x00" + host
			if _, ok := tlsSeen[tKey]; !ok {
				tlsSeen[tKey] = struct{}{}
				tlsHostsBySecret[secret] = append(tlsHostsBySecret[secret], host)
			}
		}
	}

	for _, rt := range w.Spec.Routes {
		if strings.TrimSpace(rt.Pattern) == "" {
			continue
		}
		host, pathPrefix := ParseRoutePattern(rt.Pattern)
		addHostPath(host, pathPrefix)
	}

	if len(hostOrder) == 0 {
		return "", nil
	}

	rules := make([]networkingv1.IngressRule, 0, len(hostOrder))
	for _, host := range hostOrder {
		paths := pathsByHost[host]
		httpPaths := make([]networkingv1.HTTPIngressPath, 0, len(paths))
		for _, p := range paths {
			httpPaths = append(httpPaths, networkingv1.HTTPIngressPath{
				Path:     p,
				PathType: &pathTypePrefix,
				Backend:  backend,
			})
		}
		rules = append(rules, networkingv1.IngressRule{
			Host: host,
			IngressRuleValue: networkingv1.IngressRuleValue{
				HTTP: &networkingv1.HTTPIngressRuleValue{
					Paths: httpPaths,
				},
			},
		})
	}

	var tlsBlocks []networkingv1.IngressTLS
	if len(tlsHostsBySecret) > 0 {
		secretNames := make([]string, 0, len(tlsHostsBySecret))
		for s := range tlsHostsBySecret {
			secretNames = append(secretNames, s)
		}
		sort.Strings(secretNames)
		for _, s := range secretNames {
			hosts := tlsHostsBySecret[s]
			sort.Strings(hosts)
			tlsBlocks = append(tlsBlocks, networkingv1.IngressTLS{
				Hosts:      hosts,
				SecretName: s,
			})
		}
	}

	ing := &networkingv1.Ingress{
		ObjectMeta: metav1.ObjectMeta{
			Name:      ingName,
			Namespace: w.Namespace,
		},
	}

	_, err := controllerutil.CreateOrUpdate(ctx, r.Client, ing, func() error {
		if err := controllerutil.SetControllerReference(w, ing, r.Scheme); err != nil {
			return err
		}
		ing.Labels = workerResourceLabels(w)
		ing.Spec.Rules = rules
		ing.Spec.TLS = tlsBlocks
		return nil
	})
	if err != nil {
		return "", err
	}
	return ingName, nil
}

func workerResourceLabels(w *v1alpha1.Worker) map[string]string {
	accountID := w.Spec.AccountID
	if accountID == "" {
		accountID = "default"
	}
	return map[string]string{
		"app.kubernetes.io/name":  "workerd",
		v1alpha1.LabelManagedBy:   v1alpha1.ManagedByValue,
		v1alpha1.LabelWorkerName:  w.Name,
		v1alpha1.LabelScriptName:  w.EffectiveScriptName(),
		v1alpha1.LabelAccountID:   accountID,
	}
}

// WorkersForCustomBinding returns reconcile requests for every Worker referencing the given CustomBinding.
func (r *WorkerReconciler) WorkersForCustomBinding(ctx context.Context, obj client.Object) []reconcile.Request {
	cb, ok := obj.(*v1alpha1.CustomBinding)
	if !ok || cb.Spec.BindingType == "" {
		return nil
	}

	var listOpts []client.ListOption
	opNS := r.Config.WithDefaults().OperatorNamespace
	if cb.Namespace != opNS {
		listOpts = append(listOpts, client.InNamespace(cb.Namespace))
	}

	var workers v1alpha1.WorkerList
	if err := r.List(ctx, &workers, listOpts...); err != nil {
		return nil
	}

	var reqs []reconcile.Request
	for _, w := range workers.Items {
		for _, b := range w.Spec.Bindings {
			if b.Type == cb.Spec.BindingType {
				reqs = append(reqs, reconcile.Request{
					NamespacedName: types.NamespacedName{Name: w.Name, Namespace: w.Namespace},
				})
				break
			}
		}
	}
	return reqs
}

// WorkersForBundleConfigMap returns reconcile requests for Workers referencing the changed ConfigMap.
func (r *WorkerReconciler) WorkersForBundleConfigMap(ctx context.Context, obj client.Object) []reconcile.Request {
	var workers v1alpha1.WorkerList
	if err := r.List(ctx, &workers, client.InNamespace(obj.GetNamespace())); err != nil {
		return nil
	}
	var reqs []reconcile.Request
	for _, w := range workers.Items {
		if w.Spec.BundleRef != nil && w.Spec.BundleRef.ConfigMapName == obj.GetName() {
			reqs = append(reqs, reconcile.Request{
				NamespacedName: types.NamespacedName{Name: w.Name, Namespace: w.Namespace},
			})
		}
	}
	return reqs
}

// WorkersForSecretsRef returns reconcile requests for Workers referencing the changed Secret.
func (r *WorkerReconciler) WorkersForSecretsRef(ctx context.Context, obj client.Object) []reconcile.Request {
	var workers v1alpha1.WorkerList
	if err := r.List(ctx, &workers, client.InNamespace(obj.GetNamespace())); err != nil {
		return nil
	}
	var reqs []reconcile.Request
	for _, w := range workers.Items {
		if w.Spec.SecretsRef != nil && w.Spec.SecretsRef.SecretName == obj.GetName() {
			reqs = append(reqs, reconcile.Request{
				NamespacedName: types.NamespacedName{Name: w.Name, Namespace: w.Namespace},
			})
		}
	}
	return reqs
}

// SetupWithManager registers the Worker controller and all secondary watches.
func (r *WorkerReconciler) SetupWithManager(mgr ctrl.Manager) error {
	return ctrl.NewControllerManagedBy(mgr).
		For(&v1alpha1.Worker{}).
		Owns(&appsv1.Deployment{}).
		Owns(&corev1.Service{}).
		Owns(&corev1.Secret{}).
		Owns(&networkingv1.Ingress{}).
		Watches(&v1alpha1.CustomBinding{}, handler.EnqueueRequestsFromMapFunc(r.WorkersForCustomBinding)).
		Watches(&corev1.ConfigMap{}, handler.EnqueueRequestsFromMapFunc(r.WorkersForBundleConfigMap)).
		Watches(&corev1.Secret{}, handler.EnqueueRequestsFromMapFunc(r.WorkersForSecretsRef)).
		Complete(r)
}
