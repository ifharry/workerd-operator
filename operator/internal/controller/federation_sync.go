package controller

import (
	"context"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"strings"
	"time"

	corev1 "k8s.io/api/core/v1"
	apierrors "k8s.io/apimachinery/pkg/api/errors"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/types"
	"sigs.k8s.io/controller-runtime/pkg/client"
	"sigs.k8s.io/controller-runtime/pkg/controller/controllerutil"
	"sigs.k8s.io/controller-runtime/pkg/log"

	"github.com/ifharry/workerd-operator/operator/api/v1alpha1"
	"github.com/ifharry/workerd-operator/operator/pkg/capnpgen"
	"github.com/ifharry/workerd-operator/operator/pkg/rpcclient"
)

// FederationSync is a leader-elected controller-runtime Runnable that polls local Erlang RPC
// for WorkerVersion envelopes replicated from peer POPs and idempotently reconciles them into
// local Kubernetes bundle ConfigMaps + Worker CRDs.
type FederationSync struct {
	Client    client.Client
	Config    OperatorConfig
	RPCClient rpcclient.Client
}

// NeedLeaderElection implements manager.LeaderElectionRunnable so only the active
// Kubernetes Lease leader reconciles federated Worker versions.
func (s *FederationSync) NeedLeaderElection() bool {
	return true
}

// Start runs the periodic federation version reconciliation loop until ctx is canceled.
func (s *FederationSync) Start(ctx context.Context) error {
	logger := log.FromContext(ctx).WithName("federation-sync")
	interval := s.Config.WithDefaults().FederationSyncInterval
	if interval <= 0 {
		interval = DefaultFederationSyncInterval
	}

	logger.Info("starting multi-POP federation version sync loop", "interval", interval.String(), "popId", s.Config.POPID)

	// Run an initial pass quickly, then on every tick.
	if err := s.SyncOnce(ctx); err != nil {
		logger.V(1).Info("initial federation sync skipped", "error", err)
	}

	ticker := time.NewTicker(interval)
	defer ticker.Stop()

	for {
		select {
		case <-ctx.Done():
			return nil
		case <-ticker.C:
			if err := s.SyncOnce(ctx); err != nil {
				logger.V(1).Info("federation sync pass failed", "error", err)
			}
		}
	}
}

// SyncOnce fetches all replicated WorkerVersions from local Erlang RPC and ensures matching
// local Kubernetes bundle ConfigMaps and Worker CRDs exist (or are deleted on tombstones).
func (s *FederationSync) SyncOnce(ctx context.Context) error {
	if s.RPCClient == nil {
		return nil
	}

	listCtx, cancel := context.WithTimeout(ctx, 5*time.Second)
	res, err := s.RPCClient.ListReplicatedVersions(listCtx)
	cancel()
	if err != nil {
		var rpcErr *rpcclient.RPCError
		if errors.As(err, &rpcErr) && rpcErr.Code == "method_not_found" {
			return nil
		}
		return err
	}
	if res == nil || len(res.Versions) == 0 {
		return nil
	}

	var firstErr error
	for _, ver := range res.Versions {
		if err := s.reconcileVersion(ctx, ver); err != nil && firstErr == nil {
			firstErr = err
		}
	}
	return firstErr
}

func (s *FederationSync) reconcileVersion(ctx context.Context, ver rpcclient.ReplicatedWorkerVersion) error {
	if strings.TrimSpace(ver.ScriptName) == "" || strings.TrimSpace(ver.VersionID) == "" {
		return nil
	}

	ns := ver.Namespace
	if ns == "" {
		ns = s.Config.WorkersNamespace
	}
	if ns == "" {
		ns = "default"
	}

	workerKey := types.NamespacedName{Name: ver.ScriptName, Namespace: ns}
	bundleCMName := "worker-bundle-" + ver.ScriptName

	// Handle deletion tombstones replicated across POPs.
	if ver.Deleted {
		var existing v1alpha1.Worker
		if err := s.Client.Get(ctx, workerKey, &existing); err == nil {
			if err := s.Client.Delete(ctx, &existing); err != nil && !apierrors.IsNotFound(err) {
				return fmt.Errorf("delete replicated worker %s: %w", workerKey, err)
			}
		}
		var cm corev1.ConfigMap
		if err := s.Client.Get(ctx, types.NamespacedName{Name: bundleCMName, Namespace: ns}, &cm); err == nil {
			_ = s.Client.Delete(ctx, &cm)
		}
		return nil
	}

	// Idempotency check: if the local Worker CR already has this exact versionId, do nothing!
	var existing v1alpha1.Worker
	exists := true
	if err := s.Client.Get(ctx, workerKey, &existing); err != nil {
		if !apierrors.IsNotFound(err) {
			return err
		}
		exists = false
	} else if existing.Spec.ActiveVersionID == ver.VersionID && existing.Spec.ReplicatedVersion == ver.VersionID {
		return nil
	} else if existing.Spec.ActiveVersionID == ver.VersionID && s.Config.POPID != "" && ver.OriginPOP == s.Config.POPID {
		// Originated locally with the same versionId; avoid unnecessary write churn.
		return nil
	}

	// 1. Reconcile bundle ConfigMap from base64-encoded replicated modules.
	if len(ver.Modules) > 0 {
		cm := &corev1.ConfigMap{
			ObjectMeta: metav1.ObjectMeta{
				Name:      bundleCMName,
				Namespace: ns,
			},
		}
		_, err := controllerutil.CreateOrUpdate(ctx, s.Client, cm, func() error {
			if cm.Labels == nil {
				cm.Labels = map[string]string{}
			}
			cm.Labels[v1alpha1.LabelManagedBy] = v1alpha1.ManagedByValue
			cm.Labels[v1alpha1.LabelScriptName] = ver.ScriptName

			modTypes := map[string]string{}
			modFiles := map[string]string{}
			textData := map[string]string{}
			binData := map[string][]byte{}

			for _, m := range ver.Modules {
				decoded, decErr := base64.StdEncoding.DecodeString(m.ContentB64)
				if decErr != nil {
					decoded = []byte(m.ContentB64)
				}
				safeKey := capnpgen.SafeModuleKey(m.Name)
				modType := m.Type
				if modType == "" {
					modType = "esm"
				}
				modTypes[m.Name] = modType
				modFiles[safeKey] = m.Name
				if modType == "wasm" || modType == "data" {
					binData[safeKey] = decoded
				} else {
					textData[safeKey] = string(decoded)
				}
			}

			typesJSON, _ := json.Marshal(modTypes)
			filesJSON, _ := json.Marshal(modFiles)
			if cm.Annotations == nil {
				cm.Annotations = map[string]string{}
			}
			cm.Annotations[v1alpha1.AnnotationModuleTypes] = string(typesJSON)
			cm.Annotations[v1alpha1.AnnotationModuleFiles] = string(filesJSON)
			cm.Data = textData
			cm.BinaryData = binData
			return nil
		})
		if err != nil {
			return fmt.Errorf("reconcile replicated bundle ConfigMap %s/%s: %w", ns, bundleCMName, err)
		}
	}

	// 2. Decode bindings from canonical WorkerVersion envelope.
	var bindings []v1alpha1.BindingSpec
	for _, rawB := range ver.Bindings {
		var bs v1alpha1.BindingSpec
		if err := json.Unmarshal(rawB, &bs); err == nil && bs.Name != "" && bs.Type != "" {
			bindings = append(bindings, bs)
		}
	}

	// 3. Create or update local Worker CR.
	target := &v1alpha1.Worker{
		ObjectMeta: metav1.ObjectMeta{
			Name:      ver.ScriptName,
			Namespace: ns,
		},
	}
	if exists {
		target = existing.DeepCopy()
	}

	_, err := controllerutil.CreateOrUpdate(ctx, s.Client, target, func() error {
		if target.Labels == nil {
			target.Labels = map[string]string{}
		}
		acct := ver.AccountID
		if acct == "" {
			acct = "default"
		}
		target.Labels[v1alpha1.LabelAccountID] = acct
		target.Labels[v1alpha1.LabelScriptName] = ver.ScriptName

		target.Spec.AccountID = acct
		target.Spec.ScriptName = ver.ScriptName
		if ver.Format != "" {
			target.Spec.Format = v1alpha1.WorkerFormat(ver.Format)
		} else if target.Spec.Format == "" {
			target.Spec.Format = v1alpha1.WorkerFormatESM
		}
		if ver.MainModule != "" {
			target.Spec.MainModule = ver.MainModule
		}
		if ver.CompatibilityDate != "" {
			target.Spec.CompatibilityDate = ver.CompatibilityDate
		}
		if len(ver.CompatibilityFlags) > 0 {
			target.Spec.CompatibilityFlags = ver.CompatibilityFlags
		}
		if ver.Replicas > 0 {
			r := ver.Replicas
			target.Spec.Replicas = &r
		}
		if len(ver.Crons) > 0 {
			target.Spec.Crons = ver.Crons
		}
		if len(ver.Modules) > 0 {
			target.Spec.BundleRef = &v1alpha1.BundleRef{
				ConfigMapName: bundleCMName,
				ETag:          ver.VersionID,
			}
		}
		if len(bindings) > 0 {
			target.Spec.Bindings = bindings
		}
		target.Spec.ActiveVersionID = ver.VersionID
		target.Spec.ReplicatedVersion = ver.VersionID
		target.Spec.SourcePOP = ver.OriginPOP
		return nil
	})
	return err
}
