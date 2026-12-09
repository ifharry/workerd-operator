package controller

import (
	"context"
	"fmt"
	"strings"
	"time"

	corev1 "k8s.io/api/core/v1"
	"k8s.io/apimachinery/pkg/api/resource"
	"sigs.k8s.io/controller-runtime/pkg/client"

	"github.com/ifharry/workerd-operator/operator/api/v1alpha1"
)

const (
	DefaultOperatorNamespace = "workerd-system"
	DefaultWorkerdImage      = "docker.io/cloudflare/workerd:1.20261207.1"
	DefaultRPCTCPAddress     = "workerd-rpc.workerd-system.svc.cluster.local:9090"
	DefaultRPCHTTPAddress    = "workerd-rpc.workerd-system.svc.cluster.local:8081"
	DefaultPublicBaseURL     = "http://localhost:8787"
	DefaultShutdownDelayMs        = uint32(5000)
	DefaultClusterDomain          = "svc.cluster.local"
	DefaultFederationSyncInterval = 5 * time.Second
	DefaultAutoscalerPollInterval = 5 * time.Second
)

// OperatorConfig holds operator-wide runtime defaults loaded from CLI flags and env vars.
type OperatorConfig struct {
	OperatorNamespace      string
	WorkersNamespace       string
	WorkerdImage           string
	RPCTCPAddress          string
	RPCHTTPAddress         string
	RPCAuthToken           string
	PublicBaseURL          string
	PublicDomain           string
	ShutdownDelayMs        uint32
	ClusterDomain          string
	POPID                  string
	POPRegion              string
	FederationSyncInterval time.Duration
	AutoscalerPollInterval time.Duration
}

// WithDefaults returns a copy of OperatorConfig with empty fields populated with standard defaults.
func (c OperatorConfig) WithDefaults() OperatorConfig {
	if c.OperatorNamespace == "" {
		c.OperatorNamespace = DefaultOperatorNamespace
	}
	if c.WorkerdImage == "" {
		c.WorkerdImage = DefaultWorkerdImage
	}
	if c.RPCTCPAddress == "" {
		c.RPCTCPAddress = DefaultRPCTCPAddress
	}
	if c.RPCHTTPAddress == "" {
		c.RPCHTTPAddress = DefaultRPCHTTPAddress
	}
	if c.PublicBaseURL == "" {
		c.PublicBaseURL = DefaultPublicBaseURL
	}
	if c.ShutdownDelayMs == 0 {
		c.ShutdownDelayMs = DefaultShutdownDelayMs
	}
	if c.ClusterDomain == "" {
		c.ClusterDomain = DefaultClusterDomain
	}
	if c.FederationSyncInterval <= 0 {
		c.FederationSyncInterval = DefaultFederationSyncInterval
	}
	if c.AutoscalerPollInterval <= 0 {
		c.AutoscalerPollInterval = DefaultAutoscalerPollInterval
	}
	return c
}

// BuildPublicURL builds the externally reachable URL for a Worker matching PROTOCOL.md.
func (c OperatorConfig) BuildPublicURL(scriptName string, subdomainEnabled bool) string {
	if c.PublicDomain != "" && subdomainEnabled {
		scheme := "http"
		if strings.HasPrefix(strings.ToLower(c.PublicBaseURL), "https://") {
			scheme = "https"
		}
		return fmt.Sprintf("%s://%s.%s", scheme, scriptName, strings.TrimPrefix(c.PublicDomain, "."))
	}
	base := strings.TrimRight(c.PublicBaseURL, "/")
	if base == "" {
		base = DefaultPublicBaseURL
	}
	return fmt.Sprintf("%s/w/%s", base, scriptName)
}

// DefaultWorkerResources returns conservative resource requests/limits for workerd pods.
func DefaultWorkerResources() corev1.ResourceRequirements {
	return corev1.ResourceRequirements{
		Requests: corev1.ResourceList{
			corev1.ResourceCPU:    resource.MustParse("50m"),
			corev1.ResourceMemory: resource.MustParse("64Mi"),
		},
		Limits: corev1.ResourceList{
			corev1.ResourceCPU:    resource.MustParse("500m"),
			corev1.ResourceMemory: resource.MustParse("256Mi"),
		},
	}
}

// ResolveClusterConfig overlays any active WorkerdCluster CR in OperatorNamespace onto cfg.
func ResolveClusterConfig(ctx context.Context, c client.Client, cfg OperatorConfig) (OperatorConfig, *v1alpha1.WorkerdCluster) {
	resolved := cfg.WithDefaults()
	var list v1alpha1.WorkerdClusterList
	if err := c.List(ctx, &list, client.InNamespace(resolved.OperatorNamespace)); err != nil || len(list.Items) == 0 {
		return resolved, nil
	}

	// Prefer CR named "default", otherwise first item.
	chosen := &list.Items[0]
	for i := range list.Items {
		if list.Items[i].Name == "default" {
			chosen = &list.Items[i]
			break
		}
	}

	if chosen.Spec.DefaultImage != "" {
		resolved.WorkerdImage = chosen.Spec.DefaultImage
	}
	if chosen.Spec.RPCTCPAddress != "" {
		resolved.RPCTCPAddress = chosen.Spec.RPCTCPAddress
	}
	if chosen.Spec.RPCHTTPAddress != "" {
		resolved.RPCHTTPAddress = chosen.Spec.RPCHTTPAddress
	}
	if chosen.Spec.PublicBaseURL != "" {
		resolved.PublicBaseURL = chosen.Spec.PublicBaseURL
	}
	if chosen.Spec.PublicDomain != "" {
		resolved.PublicDomain = chosen.Spec.PublicDomain
	}
	if chosen.Spec.ShutdownDelayMs > 0 {
		resolved.ShutdownDelayMs = uint32(chosen.Spec.ShutdownDelayMs)
	}
	return resolved, chosen
}
