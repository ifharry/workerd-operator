package capnpgen

import (
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"sort"
	"strings"
	"sync"

	"github.com/ifharry/workerd-operator/operator/api/v1alpha1"
)

// NativeBindingRenderer renders a single Cloudflare binding type into workerd config.capnp.
// Per-binding plugins live in operator/pkg/capnpgen/binding_<key>.go and self-register
// via func init() { RegisterNativeBinding(...) }.
type NativeBindingRenderer interface {
	// Key returns the canonical Helm toggle key (e.g. "vectorize", "ai_search").
	Key() string
	// WranglerTypes returns the Wrangler metadata binding type(s) handled by this plugin
	// (e.g. []string{"vectorize"} or []string{"ai_search", "ai_search_namespace"}).
	WranglerTypes() []string
	// Render emits the Cap'n Proto Worker.Binding entry for b and may register internal
	// extension modules, ExternalServer services, or disk services via ctx.
	Render(ctx *RenderContext, idx int, b v1alpha1.BindingSpec) (string, error)
}

// BindingDisabledError is returned when a Worker references a binding disabled via
// Helm/env configuration (BINDING_<KEY_UPPER>_ENABLED / BINDINGS_CONFIG_JSON) or
// WorkerdCluster.spec.bindings.
type BindingDisabledError struct {
	BindingName string
	BindingType string
	Key         string
}

func (e *BindingDisabledError) Error() string {
	return fmt.Sprintf(
		"capnpgen: binding %q (type=%q, helm=bindings.%s.enabled) is disabled by cluster policy",
		e.BindingName, e.BindingType, e.Key,
	)
}

// IsBindingDisabledError extracts a *BindingDisabledError from err if present.
func IsBindingDisabledError(err error) (*BindingDisabledError, bool) {
	var target *BindingDisabledError
	if errors.As(err, &target) {
		return target, true
	}
	return nil, false
}

var (
	nativeRegistryMu     sync.RWMutex
	nativeBindingsByType = map[string]NativeBindingRenderer{}
	nativeBindingsByKey  = map[string]NativeBindingRenderer{}
)

// NormalizeBindingKey canonicalizes a binding key (lowercase, '-' -> '_').
func NormalizeBindingKey(key string) string {
	k := strings.ToLower(strings.TrimSpace(key))
	k = strings.ReplaceAll(k, "-", "_")
	return k
}

// RegisterNativeBinding registers a modular per-binding renderer.
// Intended to be called from func init() in each operator/pkg/capnpgen/binding_<key>.go.
func RegisterNativeBinding(r NativeBindingRenderer) {
	if r == nil {
		panic("capnpgen: RegisterNativeBinding called with nil renderer")
	}
	key := NormalizeBindingKey(r.Key())
	if key == "" {
		panic("capnpgen: RegisterNativeBinding called with empty Key()")
	}

	nativeRegistryMu.Lock()
	defer nativeRegistryMu.Unlock()

	// Remove any previous type mappings for this key if re-registered.
	if prev, exists := nativeBindingsByKey[key]; exists {
		for _, t := range prev.WranglerTypes() {
			delete(nativeBindingsByType, strings.ToLower(strings.TrimSpace(t)))
		}
		delete(nativeBindingsByType, key)
	}

	nativeBindingsByKey[key] = r
	nativeBindingsByType[key] = r
	for _, t := range r.WranglerTypes() {
		nt := strings.ToLower(strings.TrimSpace(t))
		if nt != "" {
			nativeBindingsByType[nt] = r
		}
	}
}

// UnregisterNativeBinding removes a previously registered plugin by its canonical key.
// Primarily intended for unit tests.
func UnregisterNativeBinding(key string) {
	norm := NormalizeBindingKey(key)
	nativeRegistryMu.Lock()
	defer nativeRegistryMu.Unlock()

	if prev, exists := nativeBindingsByKey[norm]; exists {
		for _, t := range prev.WranglerTypes() {
			delete(nativeBindingsByType, strings.ToLower(strings.TrimSpace(t)))
		}
		delete(nativeBindingsByType, norm)
		delete(nativeBindingsByKey, norm)
	}
}

// LookupNativeBinding looks up a registered plugin by Wrangler binding type (or canonical key).
func LookupNativeBinding(bindingType string) (NativeBindingRenderer, bool) {
	nt := strings.ToLower(strings.TrimSpace(bindingType))
	if nt == "" {
		return nil, false
	}
	nativeRegistryMu.RLock()
	defer nativeRegistryMu.RUnlock()
	r, ok := nativeBindingsByType[nt]
	return r, ok
}

// LookupNativeBindingByKey looks up a registered plugin by its canonical Helm key.
func LookupNativeBindingByKey(key string) (NativeBindingRenderer, bool) {
	norm := NormalizeBindingKey(key)
	if norm == "" {
		return nil, false
	}
	nativeRegistryMu.RLock()
	defer nativeRegistryMu.RUnlock()
	r, ok := nativeBindingsByKey[norm]
	return r, ok
}

// RegisteredNativeBindings returns all registered native binding plugins sorted by Key().
func RegisteredNativeBindings() []NativeBindingRenderer {
	nativeRegistryMu.RLock()
	defer nativeRegistryMu.RUnlock()

	keys := make([]string, 0, len(nativeBindingsByKey))
	for k := range nativeBindingsByKey {
		keys = append(keys, k)
	}
	sort.Strings(keys)

	out := make([]NativeBindingRenderer, 0, len(keys))
	for _, k := range keys {
		out = append(out, nativeBindingsByKey[k])
	}
	return out
}

// CanonicalBindingKey maps a Wrangler binding type (built-in or registered plugin)
// to its canonical Helm toggle key from docs/BINDINGS_MATRIX.md.
func CanonicalBindingKey(bindingType string) string {
	nt := strings.ToLower(strings.TrimSpace(bindingType))
	if plugin, ok := LookupNativeBinding(nt); ok {
		return NormalizeBindingKey(plugin.Key())
	}
	switch nt {
	case v1alpha1.BindingTypePlainText, v1alpha1.BindingTypeJSON:
		return "vars"
	case v1alpha1.BindingTypeSecretText:
		return "secrets"
	case v1alpha1.BindingTypeService:
		return "services"
	case v1alpha1.BindingTypeKVNamespace:
		return "kv"
	case v1alpha1.BindingTypeDurableObjectNamespace:
		return "durable_objects"
	case v1alpha1.BindingTypeR2Bucket:
		return "r2"
	case v1alpha1.BindingTypeD1:
		return "d1"
	case v1alpha1.BindingTypeQueue:
		return "queues"
	case v1alpha1.BindingTypeAnalyticsEngine:
		return "analytics_engine"
	case v1alpha1.BindingTypeHyperdrive:
		return "hyperdrive"
	case v1alpha1.BindingTypeRateLimit:
		return "rate_limiting"
	case v1alpha1.BindingTypeAssets:
		return "assets"
	default:
		return ""
	}
}

// BindingEnabled reports whether the canonical binding key is enabled according to
// environment configuration (BINDING_<KEY_UPPER>_ENABLED taking precedence over
// BINDINGS_CONFIG_JSON, defaulting to true when omitted).
func BindingEnabled(key string) bool {
	norm := NormalizeBindingKey(key)
	if norm == "" {
		return true
	}

	// 1. Per-binding override env var takes highest precedence.
	envKey := "BINDING_" + strings.ToUpper(norm) + "_ENABLED"
	if raw, ok := os.LookupEnv(envKey); ok {
		if parsed, valid := parseToggleBool(raw); valid {
			return parsed
		}
	}

	// 2. Cluster-wide BINDINGS_CONFIG_JSON map.
	if rawJSON := strings.TrimSpace(os.Getenv("BINDINGS_CONFIG_JSON")); rawJSON != "" {
		var cfg map[string]any
		if err := json.Unmarshal([]byte(rawJSON), &cfg); err == nil {
			if entry, exists := lookupJSONBindingKey(cfg, norm); exists {
				switch v := entry.(type) {
				case bool:
					return v
				case map[string]any:
					if rawEn, hasEn := v["enabled"]; hasEn {
						switch en := rawEn.(type) {
						case bool:
							return en
						case string:
							if parsed, valid := parseToggleBool(en); valid {
								return parsed
							}
						}
					}
				case string:
					if parsed, valid := parseToggleBool(v); valid {
						return parsed
					}
				}
			}
		}
	}

	// 3. Default enabled for backward compatibility.
	return true
}

func lookupJSONBindingKey(cfg map[string]any, normKey string) (any, bool) {
	if v, ok := cfg[normKey]; ok {
		return v, true
	}
	for k, v := range cfg {
		if NormalizeBindingKey(k) == normKey {
			return v, true
		}
	}
	return nil, false
}

func parseToggleBool(raw string) (bool, bool) {
	switch strings.ToLower(strings.TrimSpace(raw)) {
	case "true", "1", "yes", "on":
		return true, true
	case "false", "0", "no", "off":
		return false, true
	default:
		return false, false
	}
}

// RenderContext provides controlled helpers to NativeBindingRenderer plugins so each
// plugin can register internal ES module shims, ExternalServer services, disk services,
// and standard Cap'n Proto bindings without editing generator.go.
type RenderContext struct {
	in              RenderInput
	workerName      string
	workerNamespace string
	clusterDomain   string

	extensions     map[string][]byte
	extModulesMap  map[string]extensionDef
	extraExternals *[]externalServiceDef
	diskServices   *[]diskServiceDef
	needsErlangRPC *bool
}

// RegisterExtension registers an internal ES module (internal = true) under
// <BaseDir>/extensions/<fileName> with Cap'n Proto module name modName.
func (c *RenderContext) RegisterExtension(modName, fileName string, js []byte) {
	copied := make([]byte, len(js))
	copy(copied, js)
	c.extModulesMap[modName] = extensionDef{
		ModuleName: modName,
		FileName:   fileName,
		Content:    copied,
	}
	c.extensions[fileName] = copied
}

// RenderWrappedBinding renders a Cap'n Proto wrapped binding pointing at internal module
// modName with a JSON-encoded meta inner binding and (when withRPC is true) the shared
// "erlang-rpc" service inner binding.
func (c *RenderContext) RenderWrappedBinding(name, modName string, withRPC bool, metaObj any) (string, error) {
	if withRPC {
		if c.in.RPCHTTPAddress == "" {
			return "", fmt.Errorf("capnpgen: binding %q requires RPCHTTPAddress", name)
		}
		c.RequireErlangRPC()
	}
	metaBytes, err := json.Marshal(metaObj)
	if err != nil {
		return "", fmt.Errorf("capnpgen: marshal meta for %q: %w", name, err)
	}
	var inner strings.Builder
	if withRPC {
		inner.WriteString("          ( name = \"rpc\", service = \"erlang-rpc\" ),\n")
	}
	inner.WriteString(fmt.Sprintf("          ( name = \"meta\", json = %s ),\n", quoteCapnp(string(metaBytes))))
	return fmt.Sprintf(
		"    (\n"+
			"      name = %s,\n"+
			"      wrapped = (\n"+
			"        moduleName = %s,\n"+
			"        innerBindings = [\n"+
			"%s"+
			"        ],\n"+
			"      ),\n"+
			"    ),",
		quoteCapnp(name),
		quoteCapnp(modName),
		inner.String(),
	), nil
}

// RenderTextBinding renders an in-isolate Cap'n Proto text binding.
func (c *RenderContext) RenderTextBinding(name, text string) string {
	return fmt.Sprintf("    ( name = %s, text = %s ),", quoteCapnp(name), quoteCapnp(text))
}

// RenderJSONBinding marshals obj as JSON and renders an in-isolate Cap'n Proto json binding.
func (c *RenderContext) RenderJSONBinding(name string, obj any) (string, error) {
	raw, err := json.Marshal(obj)
	if err != nil {
		return "", fmt.Errorf("capnpgen: marshal json binding %q: %w", name, err)
	}
	return fmt.Sprintf("    ( name = %s, json = %s ),", quoteCapnp(name), quoteCapnp(string(raw))), nil
}

// RenderRawJSONBinding validates rawJSON and renders an in-isolate Cap'n Proto json binding.
func (c *RenderContext) RenderRawJSONBinding(name, rawJSON string) (string, error) {
	trimmed := strings.TrimSpace(rawJSON)
	if trimmed == "" {
		trimmed = "{}"
	}
	if !json.Valid([]byte(trimmed)) {
		return "", fmt.Errorf("capnpgen: json binding %q contains invalid JSON", name)
	}
	return fmt.Sprintf("    ( name = %s, json = %s ),", quoteCapnp(name), quoteCapnp(trimmed)), nil
}

// RenderDataBinding renders an in-isolate Cap'n Proto binary data binding.
func (c *RenderContext) RenderDataBinding(name string, raw []byte) string {
	return fmt.Sprintf("    ( name = %s, data = 0x%q ),", quoteCapnp(name), hex.EncodeToString(raw))
}

// RenderServiceBinding renders a Worker.Binding referencing a named service in config.capnp.
func (c *RenderContext) RenderServiceBinding(name, serviceName string) string {
	return fmt.Sprintf("    ( name = %s, service = %s ),", quoteCapnp(name), quoteCapnp(serviceName))
}

// AddExternalService appends an ExternalServer service definition with deterministically sorted headers.
func (c *RenderContext) AddExternalService(name, address string, headers map[string]string) {
	var pairs []headerPair
	if len(headers) > 0 {
		keys := make([]string, 0, len(headers))
		for k := range headers {
			keys = append(keys, k)
		}
		sort.Strings(keys)
		pairs = make([]headerPair, 0, len(keys))
		for _, k := range keys {
			pairs = append(pairs, headerPair{Name: k, Value: headers[k]})
		}
	}
	*c.extraExternals = append(*c.extraExternals, externalServiceDef{
		Name:    name,
		Address: address,
		Headers: pairs,
	})
}

// AddDiskService appends a read-only DiskDirectory service definition.
func (c *RenderContext) AddDiskService(name, dirPath string) {
	*c.diskServices = append(*c.diskServices, diskServiceDef{
		Name: name,
		Path: dirPath,
	})
}

// RequireErlangRPC marks the rendered config as requiring the shared "erlang-rpc" ExternalServer.
func (c *RenderContext) RequireErlangRPC() {
	*c.needsErlangRPC = true
}

// IsBindingEnabled checks whether canonical binding key is enabled for this render invocation.
// Precedence: RenderInput.DisabledBindings -> RenderInput.BindingToggles -> env BindingEnabled(key).
func (c *RenderContext) IsBindingEnabled(key string) bool {
	norm := NormalizeBindingKey(key)
	if norm == "" {
		return true
	}
	if c.in.DisabledBindings != nil {
		if disabled, ok := c.in.DisabledBindings[norm]; ok && disabled {
			return false
		}
	}
	if c.in.BindingToggles != nil {
		if enabled, ok := c.in.BindingToggles[norm]; ok {
			return enabled
		}
	}
	return BindingEnabled(norm)
}

// Worker returns the Worker CR being rendered.
func (c *RenderContext) Worker() *v1alpha1.Worker { return c.in.Worker }

// WorkerName returns the effective script name of the Worker.
func (c *RenderContext) WorkerName() string { return c.workerName }

// WorkerNamespace returns the Kubernetes namespace of the Worker.
func (c *RenderContext) WorkerNamespace() string { return c.workerNamespace }

// ActiveVersionID returns Worker.Spec.ActiveVersionID.
func (c *RenderContext) ActiveVersionID() string { return c.in.Worker.Spec.ActiveVersionID }

// Annotations returns a copy of Worker.Spec.Annotations merged with Worker.ObjectMeta.Annotations.
func (c *RenderContext) Annotations() map[string]string {
	out := map[string]string{}
	for k, v := range c.in.Worker.Annotations {
		out[k] = v
	}
	for k, v := range c.in.Worker.Spec.Annotations {
		out[k] = v
	}
	return out
}

// Secrets returns the resolved secrets map (if any) for the Worker.
func (c *RenderContext) Secrets() map[string]string { return c.in.Secrets }

// RPCHTTPAddress returns the Erlang workerd_rpc HTTP bridge address (host:port).
func (c *RenderContext) RPCHTTPAddress() string { return c.in.RPCHTTPAddress }

// RPCAuthToken returns the optional operator shared token for Erlang RPC authentication.
func (c *RenderContext) RPCAuthToken() string { return c.in.RPCAuthToken }

// RPCAuthHeaders returns the authentication headers to inject on ExternalServer requests to Erlang RPC.
func (c *RenderContext) RPCAuthHeaders() map[string]string {
	if c.in.RPCAuthToken == "" {
		return map[string]string{}
	}
	return map[string]string{
		"X-Workerd-Operator-Token": c.in.RPCAuthToken,
	}
}

// ClusterDomain returns the Kubernetes cluster DNS suffix (e.g. "svc.cluster.local").
func (c *RenderContext) ClusterDomain() string { return c.clusterDomain }

// QuoteCapnp encodes s as a Cap'n Proto double-quoted text literal.
func (c *RenderContext) QuoteCapnp(s string) string { return quoteCapnp(s) }
