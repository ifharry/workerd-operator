package capnpgen

import (
	"fmt"
	"strings"
	"time"

	"github.com/ifharry/workerd-operator/operator/api/v1alpha1"
)

const (
	// VersionMetadataBindingKey is the canonical Helm toggle key for Cloudflare Version Metadata.
	VersionMetadataBindingKey = "version_metadata"
	// VersionMetadataWranglerType is the Wrangler metadata binding type for [version_metadata].
	VersionMetadataWranglerType = "version_metadata"
)

// VersionMetadataValue represents the synchronous Cloudflare WorkerVersionMetadata object
// exposed to Worker isolates as env.<BINDING> -> { id, tag, timestamp }.
type VersionMetadataValue struct {
	ID        string `json:"id"`
	Tag       string `json:"tag"`
	Timestamp string `json:"timestamp"`
}

// versionMetadataNow is a package-level clock hook used only when neither annotations,
// binding config, nor Worker.ObjectMeta.CreationTimestamp provide a deployment timestamp.
var versionMetadataNow = time.Now

type versionMetadataBindingRenderer struct{}

func init() {
	RegisterNativeBinding(versionMetadataBindingRenderer{})
}

func (versionMetadataBindingRenderer) Key() string {
	return VersionMetadataBindingKey
}

func (versionMetadataBindingRenderer) WranglerTypes() []string {
	return []string{VersionMetadataWranglerType}
}

// Render emits a native in-isolate workerd JSON binding populated directly from
// RenderContext.ActiveVersionID(), the Worker's tag annotation, and an RFC3339 UTC timestamp.
// Because it runs purely in-isolate, it requires zero runtime network hops and no downstream service.
func (versionMetadataBindingRenderer) Render(ctx *RenderContext, _ int, b v1alpha1.BindingSpec) (string, error) {
	cfg, err := b.ConfigMap()
	if err != nil {
		return "", fmt.Errorf("capnpgen: version_metadata binding %q config: %w", b.Name, err)
	}

	ann := ctx.Annotations()
	meta := resolveVersionMetadata(ctx, b, ann, cfg)
	return ctx.RenderJSONBinding(b.Name, meta)
}

func resolveVersionMetadata(
	ctx *RenderContext,
	b v1alpha1.BindingSpec,
	ann map[string]string,
	cfg map[string]any,
) VersionMetadataValue {
	w := ctx.Worker()

	// 1. Version ID: RenderContext.ActiveVersionID() takes primary precedence.
	id := strings.TrimSpace(ctx.ActiveVersionID())
	if id == "" {
		id = strings.TrimSpace(b.ID)
	}
	if id == "" {
		id = firstNonEmptyMapString(cfg, "id", "versionId", "version_id")
	}
	if id == "" {
		id = firstNonEmptyStringMap(ann, "workers/version-id", "workerd.io/version-id")
	}
	if id == "" && w != nil {
		id = strings.TrimSpace(w.Status.ActiveVersionID)
	}

	// 2. Version tag: Worker tag annotations (Spec.Annotations overrides ObjectMeta.Annotations).
	tag := firstNonEmptyStringMap(ann,
		"workers/tag",
		"workerd.io/version-tag",
		"workerd.io/tag",
		"workers/version-tag",
	)
	if tag == "" {
		tag = firstNonEmptyMapString(cfg, "tag", "versionTag", "version_tag")
	}

	// 3. Deployment timestamp (RFC3339 UTC): explicit annotation/config -> CreationTimestamp -> clock.
	rawTS := firstNonEmptyStringMap(ann,
		"workers/timestamp",
		"workerd.io/version-timestamp",
		"workerd.io/deployed-at",
		"workers/deployed-at",
	)
	if rawTS == "" {
		rawTS = firstNonEmptyMapString(cfg, "timestamp", "deployedAt", "deployed_at")
	}
	ts := normalizeVersionTimestamp(rawTS)
	if ts == "" && w != nil && !w.CreationTimestamp.IsZero() {
		ts = w.CreationTimestamp.UTC().Format(time.RFC3339)
	}
	if ts == "" {
		ts = versionMetadataNow().UTC().Format(time.RFC3339)
	}

	return VersionMetadataValue{
		ID:        id,
		Tag:       tag,
		Timestamp: ts,
	}
}

func normalizeVersionTimestamp(raw string) string {
	trimmed := strings.TrimSpace(raw)
	if trimmed == "" {
		return ""
	}
	if parsed, err := time.Parse(time.RFC3339Nano, trimmed); err == nil {
		utc := parsed.UTC()
		if utc.Nanosecond() == 0 {
			return utc.Format(time.RFC3339)
		}
		return utc.Format(time.RFC3339Nano)
	}
	if parsed, err := time.Parse(time.RFC3339, trimmed); err == nil {
		return parsed.UTC().Format(time.RFC3339)
	}
	return trimmed
}

func firstNonEmptyStringMap(m map[string]string, keys ...string) string {
	if len(m) == 0 {
		return ""
	}
	for _, k := range keys {
		if v := strings.TrimSpace(m[k]); v != "" {
			return v
		}
	}
	return ""
}

func firstNonEmptyMapString(m map[string]any, keys ...string) string {
	if len(m) == 0 {
		return ""
	}
	for _, k := range keys {
		if raw, ok := m[k]; ok {
			if s, ok := raw.(string); ok {
				if trimmed := strings.TrimSpace(s); trimmed != "" {
					return trimmed
				}
			}
		}
	}
	return ""
}
