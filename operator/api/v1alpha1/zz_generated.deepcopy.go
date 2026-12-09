// Code generated manually to mirror controller-gen DeepCopy output. DO NOT EDIT lightly.

package v1alpha1

import (
	apiextensionsv1 "k8s.io/apiextensions-apiserver/pkg/apis/apiextensions/v1"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	runtime "k8s.io/apimachinery/pkg/runtime"
)

// DeepCopyInto copies the receiver, writing into out.
func (in *BindingSpec) DeepCopyInto(out *BindingSpec) {
	*out = *in
	if in.CryptoKey != nil {
		in, out := &in.CryptoKey, &out.CryptoKey
		*out = new(CryptoKeySpec)
		(*in).DeepCopyInto(*out)
	}
	if in.Props != nil {
		in, out := &in.Props, &out.Props
		*out = new(apiextensionsv1.JSON)
		(*in).DeepCopyInto(*out)
	}
	if in.Simple != nil {
		in, out := &in.Simple, &out.Simple
		*out = new(RateLimitSimpleSpec)
		**out = **in
	}
	if in.Config != nil {
		in, out := &in.Config, &out.Config
		*out = new(apiextensionsv1.JSON)
		(*in).DeepCopyInto(*out)
	}
}

// DeepCopy creates a new BindingSpec.
func (in *BindingSpec) DeepCopy() *BindingSpec {
	if in == nil {
		return nil
	}
	out := new(BindingSpec)
	in.DeepCopyInto(out)
	return out
}

// DeepCopyInto copies the receiver, writing into out.
func (in *BundleRef) DeepCopyInto(out *BundleRef) {
	*out = *in
}

// DeepCopy creates a new BundleRef.
func (in *BundleRef) DeepCopy() *BundleRef {
	if in == nil {
		return nil
	}
	out := new(BundleRef)
	in.DeepCopyInto(out)
	return out
}

// DeepCopyInto copies the receiver, writing into out.
func (in *CryptoKeySpec) DeepCopyInto(out *CryptoKeySpec) {
	*out = *in
	if in.Algorithm != nil {
		in, out := &in.Algorithm, &out.Algorithm
		*out = new(apiextensionsv1.JSON)
		(*in).DeepCopyInto(*out)
	}
	if in.Usages != nil {
		in, out := &in.Usages, &out.Usages
		*out = make([]string, len(*in))
		copy(*out, *in)
	}
}

// DeepCopy creates a new CryptoKeySpec.
func (in *CryptoKeySpec) DeepCopy() *CryptoKeySpec {
	if in == nil {
		return nil
	}
	out := new(CryptoKeySpec)
	in.DeepCopyInto(out)
	return out
}

// DeepCopyInto copies the receiver, writing into out.
func (in *CustomBinding) DeepCopyInto(out *CustomBinding) {
	*out = *in
	out.TypeMeta = in.TypeMeta
	in.ObjectMeta.DeepCopyInto(&out.ObjectMeta)
	in.Spec.DeepCopyInto(&out.Spec)
	in.Status.DeepCopyInto(&out.Status)
}

// DeepCopy creates a new CustomBinding.
func (in *CustomBinding) DeepCopy() *CustomBinding {
	if in == nil {
		return nil
	}
	out := new(CustomBinding)
	in.DeepCopyInto(out)
	return out
}

// DeepCopyObject implements runtime.Object.
func (in *CustomBinding) DeepCopyObject() runtime.Object {
	if c := in.DeepCopy(); c != nil {
		return c
	}
	return nil
}

// DeepCopyInto copies the receiver, writing into out.
func (in *CustomBindingList) DeepCopyInto(out *CustomBindingList) {
	*out = *in
	out.TypeMeta = in.TypeMeta
	in.ListMeta.DeepCopyInto(&out.ListMeta)
	if in.Items != nil {
		in, out := &in.Items, &out.Items
		*out = make([]CustomBinding, len(*in))
		for i := range *in {
			(*in)[i].DeepCopyInto(&(*out)[i])
		}
	}
}

// DeepCopy creates a new CustomBindingList.
func (in *CustomBindingList) DeepCopy() *CustomBindingList {
	if in == nil {
		return nil
	}
	out := new(CustomBindingList)
	in.DeepCopyInto(out)
	return out
}

// DeepCopyObject implements runtime.Object.
func (in *CustomBindingList) DeepCopyObject() runtime.Object {
	if c := in.DeepCopy(); c != nil {
		return c
	}
	return nil
}

// DeepCopyInto copies the receiver, writing into out.
func (in *CustomBindingProvider) DeepCopyInto(out *CustomBindingProvider) {
	*out = *in
	if in.Headers != nil {
		in, out := &in.Headers, &out.Headers
		*out = make(map[string]string, len(*in))
		for key, val := range *in {
			(*out)[key] = val
		}
	}
	if in.SecretRef != nil {
		in, out := &in.SecretRef, &out.SecretRef
		*out = new(SecretKeyRef)
		**out = **in
	}
	if in.DefaultConfig != nil {
		in, out := &in.DefaultConfig, &out.DefaultConfig
		*out = new(apiextensionsv1.JSON)
		(*in).DeepCopyInto(*out)
	}
}

// DeepCopy creates a new CustomBindingProvider.
func (in *CustomBindingProvider) DeepCopy() *CustomBindingProvider {
	if in == nil {
		return nil
	}
	out := new(CustomBindingProvider)
	in.DeepCopyInto(out)
	return out
}

// DeepCopyInto copies the receiver, writing into out.
func (in *CustomBindingSpec) DeepCopyInto(out *CustomBindingSpec) {
	*out = *in
	in.Provider.DeepCopyInto(&out.Provider)
	if in.Methods != nil {
		in, out := &in.Methods, &out.Methods
		*out = make([]string, len(*in))
		copy(*out, *in)
	}
}

// DeepCopy creates a new CustomBindingSpec.
func (in *CustomBindingSpec) DeepCopy() *CustomBindingSpec {
	if in == nil {
		return nil
	}
	out := new(CustomBindingSpec)
	in.DeepCopyInto(out)
	return out
}

// DeepCopyInto copies the receiver, writing into out.
func (in *CustomBindingStatus) DeepCopyInto(out *CustomBindingStatus) {
	*out = *in
	if in.Conditions != nil {
		in, out := &in.Conditions, &out.Conditions
		*out = make([]metav1.Condition, len(*in))
		for i := range *in {
			(*in)[i].DeepCopyInto(&(*out)[i])
		}
	}
}

// DeepCopy creates a new CustomBindingStatus.
func (in *CustomBindingStatus) DeepCopy() *CustomBindingStatus {
	if in == nil {
		return nil
	}
	out := new(CustomBindingStatus)
	in.DeepCopyInto(out)
	return out
}

// DeepCopyInto copies the receiver, writing into out.
func (in *DurableObjectMigration) DeepCopyInto(out *DurableObjectMigration) {
	*out = *in
	if in.NewClasses != nil {
		in, out := &in.NewClasses, &out.NewClasses
		*out = make([]string, len(*in))
		copy(*out, *in)
	}
	if in.NewSQLiteClasses != nil {
		in, out := &in.NewSQLiteClasses, &out.NewSQLiteClasses
		*out = make([]string, len(*in))
		copy(*out, *in)
	}
	if in.DeletedClasses != nil {
		in, out := &in.DeletedClasses, &out.DeletedClasses
		*out = make([]string, len(*in))
		copy(*out, *in)
	}
	if in.RenamedClasses != nil {
		in, out := &in.RenamedClasses, &out.RenamedClasses
		*out = make([]RenamedClass, len(*in))
		copy(*out, *in)
	}
}

// DeepCopy creates a new DurableObjectMigration.
func (in *DurableObjectMigration) DeepCopy() *DurableObjectMigration {
	if in == nil {
		return nil
	}
	out := new(DurableObjectMigration)
	in.DeepCopyInto(out)
	return out
}

// DeepCopyInto copies the receiver, writing into out.
func (in *FederationPeerSpec) DeepCopyInto(out *FederationPeerSpec) {
	*out = *in
}

// DeepCopy creates a new FederationPeerSpec.
func (in *FederationPeerSpec) DeepCopy() *FederationPeerSpec {
	if in == nil {
		return nil
	}
	out := new(FederationPeerSpec)
	in.DeepCopyInto(out)
	return out
}

// DeepCopyInto copies the receiver, writing into out.
func (in *FederationPeerStatus) DeepCopyInto(out *FederationPeerStatus) {
	*out = *in
}

// DeepCopy creates a new FederationPeerStatus.
func (in *FederationPeerStatus) DeepCopy() *FederationPeerStatus {
	if in == nil {
		return nil
	}
	out := new(FederationPeerStatus)
	in.DeepCopyInto(out)
	return out
}

// DeepCopyInto copies the receiver, writing into out.
func (in *FederationSpec) DeepCopyInto(out *FederationSpec) {
	*out = *in
	if in.SharedSecretRef != nil {
		in, out := &in.SharedSecretRef, &out.SharedSecretRef
		*out = new(SecretKeyRef)
		**out = **in
	}
	if in.Peers != nil {
		in, out := &in.Peers, &out.Peers
		*out = make([]FederationPeerSpec, len(*in))
		copy(*out, *in)
	}
}

// DeepCopy creates a new FederationSpec.
func (in *FederationSpec) DeepCopy() *FederationSpec {
	if in == nil {
		return nil
	}
	out := new(FederationSpec)
	in.DeepCopyInto(out)
	return out
}

// DeepCopyInto copies the receiver, writing into out.
func (in *InlineModule) DeepCopyInto(out *InlineModule) {
	*out = *in
	if in.BinaryData != nil {
		in, out := &in.BinaryData, &out.BinaryData
		*out = make([]byte, len(*in))
		copy(*out, *in)
	}
}

// DeepCopy creates a new InlineModule.
func (in *InlineModule) DeepCopy() *InlineModule {
	if in == nil {
		return nil
	}
	out := new(InlineModule)
	in.DeepCopyInto(out)
	return out
}

// DeepCopyInto copies the receiver, writing into out.
func (in *LeaderElectionSpec) DeepCopyInto(out *LeaderElectionSpec) {
	*out = *in
	if in.Enabled != nil {
		in, out := &in.Enabled, &out.Enabled
		*out = new(bool)
		**out = **in
	}
}

// DeepCopy creates a new LeaderElectionSpec.
func (in *LeaderElectionSpec) DeepCopy() *LeaderElectionSpec {
	if in == nil {
		return nil
	}
	out := new(LeaderElectionSpec)
	in.DeepCopyInto(out)
	return out
}

// DeepCopyInto copies the receiver, writing into out.
func (in *LeaderStatusSummary) DeepCopyInto(out *LeaderStatusSummary) {
	*out = *in
}

// DeepCopy creates a new LeaderStatusSummary.
func (in *LeaderStatusSummary) DeepCopy() *LeaderStatusSummary {
	if in == nil {
		return nil
	}
	out := new(LeaderStatusSummary)
	in.DeepCopyInto(out)
	return out
}

// DeepCopyInto copies the receiver, writing into out.
func (in *POPSpec) DeepCopyInto(out *POPSpec) {
	*out = *in
}

// DeepCopy creates a new POPSpec.
func (in *POPSpec) DeepCopy() *POPSpec {
	if in == nil {
		return nil
	}
	out := new(POPSpec)
	in.DeepCopyInto(out)
	return out
}

// DeepCopyInto copies the receiver, writing into out.
func (in *QueueConsumerSpec) DeepCopyInto(out *QueueConsumerSpec) {
	*out = *in
}

// DeepCopy creates a new QueueConsumerSpec.
func (in *QueueConsumerSpec) DeepCopy() *QueueConsumerSpec {
	if in == nil {
		return nil
	}
	out := new(QueueConsumerSpec)
	in.DeepCopyInto(out)
	return out
}

// DeepCopyInto copies the receiver, writing into out.
func (in *RateLimitSimpleSpec) DeepCopyInto(out *RateLimitSimpleSpec) {
	*out = *in
}

// DeepCopy creates a new RateLimitSimpleSpec.
func (in *RateLimitSimpleSpec) DeepCopy() *RateLimitSimpleSpec {
	if in == nil {
		return nil
	}
	out := new(RateLimitSimpleSpec)
	in.DeepCopyInto(out)
	return out
}

// DeepCopyInto copies the receiver, writing into out.
func (in *RenamedClass) DeepCopyInto(out *RenamedClass) {
	*out = *in
}

// DeepCopy creates a new RenamedClass.
func (in *RenamedClass) DeepCopy() *RenamedClass {
	if in == nil {
		return nil
	}
	out := new(RenamedClass)
	in.DeepCopyInto(out)
	return out
}

// DeepCopyInto copies the receiver, writing into out.
func (in *SecretKeyRef) DeepCopyInto(out *SecretKeyRef) {
	*out = *in
}

// DeepCopy creates a new SecretKeyRef.
func (in *SecretKeyRef) DeepCopy() *SecretKeyRef {
	if in == nil {
		return nil
	}
	out := new(SecretKeyRef)
	in.DeepCopyInto(out)
	return out
}

// DeepCopyInto copies the receiver, writing into out.
func (in *SecretsRef) DeepCopyInto(out *SecretsRef) {
	*out = *in
}

// DeepCopy creates a new SecretsRef.
func (in *SecretsRef) DeepCopy() *SecretsRef {
	if in == nil {
		return nil
	}
	out := new(SecretsRef)
	in.DeepCopyInto(out)
	return out
}

// DeepCopyInto copies the receiver, writing into out.
func (in *Worker) DeepCopyInto(out *Worker) {
	*out = *in
	out.TypeMeta = in.TypeMeta
	in.ObjectMeta.DeepCopyInto(&out.ObjectMeta)
	in.Spec.DeepCopyInto(&out.Spec)
	in.Status.DeepCopyInto(&out.Status)
}

// DeepCopy creates a new Worker.
func (in *Worker) DeepCopy() *Worker {
	if in == nil {
		return nil
	}
	out := new(Worker)
	in.DeepCopyInto(out)
	return out
}

// DeepCopyObject implements runtime.Object.
func (in *Worker) DeepCopyObject() runtime.Object {
	if c := in.DeepCopy(); c != nil {
		return c
	}
	return nil
}

// DeepCopyInto copies the receiver, writing into out.
func (in *WorkerList) DeepCopyInto(out *WorkerList) {
	*out = *in
	out.TypeMeta = in.TypeMeta
	in.ListMeta.DeepCopyInto(&out.ListMeta)
	if in.Items != nil {
		in, out := &in.Items, &out.Items
		*out = make([]Worker, len(*in))
		for i := range *in {
			(*in)[i].DeepCopyInto(&(*out)[i])
		}
	}
}

// DeepCopy creates a new WorkerList.
func (in *WorkerList) DeepCopy() *WorkerList {
	if in == nil {
		return nil
	}
	out := new(WorkerList)
	in.DeepCopyInto(out)
	return out
}

// DeepCopyObject implements runtime.Object.
func (in *WorkerList) DeepCopyObject() runtime.Object {
	if c := in.DeepCopy(); c != nil {
		return c
	}
	return nil
}

// DeepCopyInto copies the receiver, writing into out.
func (in *WorkerQueuesSpec) DeepCopyInto(out *WorkerQueuesSpec) {
	*out = *in
	if in.Consumers != nil {
		in, out := &in.Consumers, &out.Consumers
		*out = make([]QueueConsumerSpec, len(*in))
		copy(*out, *in)
	}
}

// DeepCopy creates a new WorkerQueuesSpec.
func (in *WorkerQueuesSpec) DeepCopy() *WorkerQueuesSpec {
	if in == nil {
		return nil
	}
	out := new(WorkerQueuesSpec)
	in.DeepCopyInto(out)
	return out
}

// DeepCopyInto copies the receiver, writing into out.
func (in *WorkerSpec) DeepCopyInto(out *WorkerSpec) {
	*out = *in
	if in.CompatibilityFlags != nil {
		in, out := &in.CompatibilityFlags, &out.CompatibilityFlags
		*out = make([]string, len(*in))
		copy(*out, *in)
	}
	if in.Replicas != nil {
		in, out := &in.Replicas, &out.Replicas
		*out = new(int32)
		**out = **in
	}
	if in.SubdomainEnabled != nil {
		in, out := &in.SubdomainEnabled, &out.SubdomainEnabled
		*out = new(bool)
		**out = **in
	}
	if in.TailEnabled != nil {
		in, out := &in.TailEnabled, &out.TailEnabled
		*out = new(bool)
		**out = **in
	}
	if in.TailConsumers != nil {
		in, out := &in.TailConsumers, &out.TailConsumers
		*out = make([]string, len(*in))
		copy(*out, *in)
	}
	if in.Logpush != nil {
		in, out := &in.Logpush, &out.Logpush
		*out = new(bool)
		**out = **in
	}
	if in.Placement != nil {
		in, out := &in.Placement, &out.Placement
		*out = new(PlacementSpec)
		**out = **in
	}
	if in.CustomDomains != nil {
		in, out := &in.CustomDomains, &out.CustomDomains
		*out = make([]CustomDomainSpec, len(*in))
		copy(*out, *in)
	}
	if in.Routes != nil {
		in, out := &in.Routes, &out.Routes
		*out = make([]CustomRouteSpec, len(*in))
		copy(*out, *in)
	}
	if in.Scaling != nil {
		in, out := &in.Scaling, &out.Scaling
		*out = new(IsolateScalingSpec)
		**out = **in
	}
	if in.BundleRef != nil {
		in, out := &in.BundleRef, &out.BundleRef
		*out = new(BundleRef)
		**out = **in
	}
	if in.InlineModules != nil {
		in, out := &in.InlineModules, &out.InlineModules
		*out = make([]InlineModule, len(*in))
		for i := range *in {
			(*in)[i].DeepCopyInto(&(*out)[i])
		}
	}
	if in.SecretsRef != nil {
		in, out := &in.SecretsRef, &out.SecretsRef
		*out = new(SecretsRef)
		**out = **in
	}
	if in.Bindings != nil {
		in, out := &in.Bindings, &out.Bindings
		*out = make([]BindingSpec, len(*in))
		for i := range *in {
			(*in)[i].DeepCopyInto(&(*out)[i])
		}
	}
	if in.Crons != nil {
		in, out := &in.Crons, &out.Crons
		*out = make([]string, len(*in))
		copy(*out, *in)
	}
	if in.Triggers != nil {
		in, out := &in.Triggers, &out.Triggers
		*out = new(WorkerTriggersSpec)
		(*in).DeepCopyInto(*out)
	}
	if in.QueueConsumers != nil {
		in, out := &in.QueueConsumers, &out.QueueConsumers
		*out = make([]QueueConsumerSpec, len(*in))
		copy(*out, *in)
	}
	if in.Queues != nil {
		in, out := &in.Queues, &out.Queues
		*out = new(WorkerQueuesSpec)
		(*in).DeepCopyInto(*out)
	}
	if in.Migrations != nil {
		in, out := &in.Migrations, &out.Migrations
		*out = make([]DurableObjectMigration, len(*in))
		for i := range *in {
			(*in)[i].DeepCopyInto(&(*out)[i])
		}
	}
	if in.Annotations != nil {
		in, out := &in.Annotations, &out.Annotations
		*out = make(map[string]string, len(*in))
		for key, val := range *in {
			(*out)[key] = val
		}
	}
	in.Resources.DeepCopyInto(&out.Resources)
}

// DeepCopy creates a new WorkerSpec.
func (in *WorkerSpec) DeepCopy() *WorkerSpec {
	if in == nil {
		return nil
	}
	out := new(WorkerSpec)
	in.DeepCopyInto(out)
	return out
}

// DeepCopyInto copies the receiver, writing into out.
func (in *WorkerStatus) DeepCopyInto(out *WorkerStatus) {
	*out = *in
	if in.CustomDomains != nil {
		in, out := &in.CustomDomains, &out.CustomDomains
		*out = make([]CustomDomainStatus, len(*in))
		copy(*out, *in)
	}
	if in.ScaleEvents != nil {
		in, out := &in.ScaleEvents, &out.ScaleEvents
		*out = make([]ScaleEvent, len(*in))
		copy(*out, *in)
	}
	if in.Scaling != nil {
		in, out := &in.Scaling, &out.Scaling
		*out = new(WorkerScalingStatus)
		(*in).DeepCopyInto(*out)
	}
	if in.Conditions != nil {
		in, out := &in.Conditions, &out.Conditions
		*out = make([]metav1.Condition, len(*in))
		for i := range *in {
			(*in)[i].DeepCopyInto(&(*out)[i])
		}
	}
}

// DeepCopy creates a new WorkerStatus.
func (in *WorkerStatus) DeepCopy() *WorkerStatus {
	if in == nil {
		return nil
	}
	out := new(WorkerStatus)
	in.DeepCopyInto(out)
	return out
}

// DeepCopyInto copies the receiver, writing into out.
func (in *WorkerTriggersSpec) DeepCopyInto(out *WorkerTriggersSpec) {
	*out = *in
	if in.Crons != nil {
		in, out := &in.Crons, &out.Crons
		*out = make([]string, len(*in))
		copy(*out, *in)
	}
}

// DeepCopy creates a new WorkerTriggersSpec.
func (in *WorkerTriggersSpec) DeepCopy() *WorkerTriggersSpec {
	if in == nil {
		return nil
	}
	out := new(WorkerTriggersSpec)
	in.DeepCopyInto(out)
	return out
}

// DeepCopyInto copies the receiver, writing into out.
func (in *WorkerdCluster) DeepCopyInto(out *WorkerdCluster) {
	*out = *in
	out.TypeMeta = in.TypeMeta
	in.ObjectMeta.DeepCopyInto(&out.ObjectMeta)
	in.Spec.DeepCopyInto(&out.Spec)
	in.Status.DeepCopyInto(&out.Status)
}

// DeepCopy creates a new WorkerdCluster.
func (in *WorkerdCluster) DeepCopy() *WorkerdCluster {
	if in == nil {
		return nil
	}
	out := new(WorkerdCluster)
	in.DeepCopyInto(out)
	return out
}

// DeepCopyObject implements runtime.Object.
func (in *WorkerdCluster) DeepCopyObject() runtime.Object {
	if c := in.DeepCopy(); c != nil {
		return c
	}
	return nil
}

// DeepCopyInto copies the receiver, writing into out.
func (in *WorkerdClusterList) DeepCopyInto(out *WorkerdClusterList) {
	*out = *in
	out.TypeMeta = in.TypeMeta
	in.ListMeta.DeepCopyInto(&out.ListMeta)
	if in.Items != nil {
		in, out := &in.Items, &out.Items
		*out = make([]WorkerdCluster, len(*in))
		for i := range *in {
			(*in)[i].DeepCopyInto(&(*out)[i])
		}
	}
}

// DeepCopy creates a new WorkerdClusterList.
func (in *WorkerdClusterList) DeepCopy() *WorkerdClusterList {
	if in == nil {
		return nil
	}
	out := new(WorkerdClusterList)
	in.DeepCopyInto(out)
	return out
}

// DeepCopyObject implements runtime.Object.
func (in *WorkerdClusterList) DeepCopyObject() runtime.Object {
	if c := in.DeepCopy(); c != nil {
		return c
	}
	return nil
}

// DeepCopyInto copies the receiver, writing into out.
func (in *WorkerdClusterSpec) DeepCopyInto(out *WorkerdClusterSpec) {
	*out = *in
	in.DefaultResources.DeepCopyInto(&out.DefaultResources)
	if in.Storage != nil {
		in, out := &in.Storage, &out.Storage
		*out = new(StorageSpec)
		(*in).DeepCopyInto(*out)
	}
	if in.Bindings != nil {
		in, out := &in.Bindings, &out.Bindings
		*out = make(map[string]BindingToggleSpec, len(*in))
		for key, val := range *in {
			var outVal BindingToggleSpec
			val.DeepCopyInto(&outVal)
			(*out)[key] = outVal
		}
	}
	if in.POP != nil {
		in, out := &in.POP, &out.POP
		*out = new(POPSpec)
		**out = **in
	}
	if in.Federation != nil {
		in, out := &in.Federation, &out.Federation
		*out = new(FederationSpec)
		(*in).DeepCopyInto(*out)
	}
	if in.LeaderElection != nil {
		in, out := &in.LeaderElection, &out.LeaderElection
		*out = new(LeaderElectionSpec)
		(*in).DeepCopyInto(*out)
	}
}

// DeepCopyInto copies the receiver, writing into out.
func (in *StorageSpec) DeepCopyInto(out *StorageSpec) {
	*out = *in
	if in.KV != nil {
		in, out := &in.KV, &out.KV
		*out = new(KVStorageSpec)
		(*in).DeepCopyInto(*out)
	}
	if in.R2 != nil {
		in, out := &in.R2, &out.R2
		*out = new(R2StorageSpec)
		(*in).DeepCopyInto(*out)
	}
	if in.D1 != nil {
		in, out := &in.D1, &out.D1
		*out = new(D1StorageSpec)
		**out = **in
	}
	if in.DurableObjects != nil {
		in, out := &in.DurableObjects, &out.DurableObjects
		*out = new(DOStorageSpec)
		**out = **in
	}
	if in.Queues != nil {
		in, out := &in.Queues, &out.Queues
		*out = new(QueueStorageSpec)
		**out = **in
	}
}

// DeepCopy creates a new StorageSpec.
func (in *StorageSpec) DeepCopy() *StorageSpec {
	if in == nil {
		return nil
	}
	out := new(StorageSpec)
	in.DeepCopyInto(out)
	return out
}

// DeepCopyInto copies the receiver, writing into out.
func (in *KVStorageSpec) DeepCopyInto(out *KVStorageSpec) {
	*out = *in
	if in.SecretRef != nil {
		in, out := &in.SecretRef, &out.SecretRef
		*out = new(SecretKeyRef)
		**out = **in
	}
}

// DeepCopyInto copies the receiver, writing into out.
func (in *R2S3DefaultsSpec) DeepCopyInto(out *R2S3DefaultsSpec) {
	*out = *in
	if in.CredentialsSecretRef != nil {
		in, out := &in.CredentialsSecretRef, &out.CredentialsSecretRef
		*out = new(SecretNameRef)
		**out = **in
	}
}

// DeepCopyInto copies the receiver, writing into out.
func (in *R2BucketBackingSpec) DeepCopyInto(out *R2BucketBackingSpec) {
	*out = *in
	if in.CredentialsSecretRef != nil {
		in, out := &in.CredentialsSecretRef, &out.CredentialsSecretRef
		*out = new(SecretNameRef)
		**out = **in
	}
}

// DeepCopyInto copies the receiver, writing into out.
func (in *R2StorageSpec) DeepCopyInto(out *R2StorageSpec) {
	*out = *in
	if in.RequireBackingBucket != nil {
		in, out := &in.RequireBackingBucket, &out.RequireBackingBucket
		*out = new(bool)
		**out = **in
	}
	if in.DefaultS3 != nil {
		in, out := &in.DefaultS3, &out.DefaultS3
		*out = new(R2S3DefaultsSpec)
		(*in).DeepCopyInto(*out)
	}
	if in.Buckets != nil {
		in, out := &in.Buckets, &out.Buckets
		*out = make([]R2BucketBackingSpec, len(*in))
		for i := range *in {
			(*in)[i].DeepCopyInto(&(*out)[i])
		}
	}
}

// DeepCopy creates a new WorkerdClusterSpec.
func (in *WorkerdClusterSpec) DeepCopy() *WorkerdClusterSpec {
	if in == nil {
		return nil
	}
	out := new(WorkerdClusterSpec)
	in.DeepCopyInto(out)
	return out
}

// DeepCopyInto copies the receiver, writing into out.
func (in *WorkerdClusterStatus) DeepCopyInto(out *WorkerdClusterStatus) {
	*out = *in
	if in.LeaderStatus != nil {
		in, out := &in.LeaderStatus, &out.LeaderStatus
		*out = new(LeaderStatusSummary)
		**out = **in
	}
	if in.FederationPeers != nil {
		in, out := &in.FederationPeers, &out.FederationPeers
		*out = make([]FederationPeerStatus, len(*in))
		copy(*out, *in)
	}
	if in.Conditions != nil {
		in, out := &in.Conditions, &out.Conditions
		*out = make([]metav1.Condition, len(*in))
		for i := range *in {
			(*in)[i].DeepCopyInto(&(*out)[i])
		}
	}
}

// DeepCopy creates a new WorkerdClusterStatus.
func (in *WorkerdClusterStatus) DeepCopy() *WorkerdClusterStatus {
	if in == nil {
		return nil
	}
	out := new(WorkerdClusterStatus)
	in.DeepCopyInto(out)
	return out
}

// DeepCopyInto copies the receiver, writing into out.
func (in *CustomDomainSpec) DeepCopyInto(out *CustomDomainSpec) {
	*out = *in
}

// DeepCopy creates a new CustomDomainSpec.
func (in *CustomDomainSpec) DeepCopy() *CustomDomainSpec {
	if in == nil {
		return nil
	}
	out := new(CustomDomainSpec)
	in.DeepCopyInto(out)
	return out
}

// DeepCopyInto copies the receiver, writing into out.
func (in *CustomRouteSpec) DeepCopyInto(out *CustomRouteSpec) {
	*out = *in
}

// DeepCopy creates a new CustomRouteSpec.
func (in *CustomRouteSpec) DeepCopy() *CustomRouteSpec {
	if in == nil {
		return nil
	}
	out := new(CustomRouteSpec)
	in.DeepCopyInto(out)
	return out
}

// DeepCopyInto copies the receiver, writing into out.
func (in *IsolateScalingSpec) DeepCopyInto(out *IsolateScalingSpec) {
	*out = *in
}

// DeepCopy creates a new IsolateScalingSpec.
func (in *IsolateScalingSpec) DeepCopy() *IsolateScalingSpec {
	if in == nil {
		return nil
	}
	out := new(IsolateScalingSpec)
	in.DeepCopyInto(out)
	return out
}

// DeepCopyInto copies the receiver, writing into out.
func (in *PlacementSpec) DeepCopyInto(out *PlacementSpec) {
	*out = *in
}

// DeepCopy creates a new PlacementSpec.
func (in *PlacementSpec) DeepCopy() *PlacementSpec {
	if in == nil {
		return nil
	}
	out := new(PlacementSpec)
	in.DeepCopyInto(out)
	return out
}

// DeepCopyInto copies the receiver, writing into out.
func (in *CustomDomainStatus) DeepCopyInto(out *CustomDomainStatus) {
	*out = *in
}

// DeepCopy creates a new CustomDomainStatus.
func (in *CustomDomainStatus) DeepCopy() *CustomDomainStatus {
	if in == nil {
		return nil
	}
	out := new(CustomDomainStatus)
	in.DeepCopyInto(out)
	return out
}

// DeepCopyInto copies the receiver, writing into out.
func (in *ScaleEvent) DeepCopyInto(out *ScaleEvent) {
	*out = *in
}

// DeepCopy creates a new ScaleEvent.
func (in *ScaleEvent) DeepCopy() *ScaleEvent {
	if in == nil {
		return nil
	}
	out := new(ScaleEvent)
	in.DeepCopyInto(out)
	return out
}

// DeepCopyInto copies the receiver, writing into out.
func (in *WorkerScalingStatus) DeepCopyInto(out *WorkerScalingStatus) {
	*out = *in
	if in.ScaleEvents != nil {
		in, out := &in.ScaleEvents, &out.ScaleEvents
		*out = make([]ScaleEvent, len(*in))
		copy(*out, *in)
	}
}

// DeepCopy creates a new WorkerScalingStatus.
func (in *WorkerScalingStatus) DeepCopy() *WorkerScalingStatus {
	if in == nil {
		return nil
	}
	out := new(WorkerScalingStatus)
	in.DeepCopyInto(out)
	return out
}

// DeepCopyInto copies the receiver, writing into out.
func (in *BindingToggleSpec) DeepCopyInto(out *BindingToggleSpec) {
	*out = *in
	if in.Config != nil {
		in, out := &in.Config, &out.Config
		*out = new(apiextensionsv1.JSON)
		(*in).DeepCopyInto(*out)
	}
}

// DeepCopy creates a new BindingToggleSpec.
func (in *BindingToggleSpec) DeepCopy() *BindingToggleSpec {
	if in == nil {
		return nil
	}
	out := new(BindingToggleSpec)
	in.DeepCopyInto(out)
	return out
}
