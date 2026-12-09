// Package capnpgen deterministically renders workerd Cap'n Proto configurations
// (config.capnp) and internal ES module shims verified against cloudflare/workerd v1.20261207.1.
package capnpgen

import (
	"crypto/sha256"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"path"
	"sort"
	"strings"

	"github.com/ifharry/workerd-operator/operator/api/v1alpha1"
)

const (
	DefaultBaseDir           = "/etc/workerd"
	DefaultHTTPAddress       = "*:8080"
	DefaultHealthAddress     = "*:8081"
	DefaultCompatibilityDate = "2026-10-01"
	DefaultShutdownDelayMs   = uint32(5000)
	DefaultClusterDomain     = "svc.cluster.local"
)

// ModuleFile describes a single Worker module mounted at <BaseDir>/modules/<SafeKey>.
type ModuleFile struct {
	Name    string // Original module specifier (e.g. "index.js" or "chunks/util.js")
	SafeKey string // Safe filesystem/ConfigMap key (e.g. "chunks__util.js")
	Type    string // "esm" | "cjs" | "text" | "data" | "wasm" | "json"
	Data    []byte // Raw module bytes used for deterministic config hashing & inline secret materialization
}

// RenderInput contains all resolved inputs required to render a deterministic config.capnp.
type RenderInput struct {
	Worker           *v1alpha1.Worker
	Modules          []ModuleFile
	Secrets          map[string]string
	CustomBindings   map[string]*v1alpha1.CustomBinding // keyed by CustomBinding.Spec.BindingType
	DisabledBindings map[string]bool                    // canonical binding keys explicitly disabled (e.g. "ai": true)
	BindingToggles   map[string]bool                    // canonical binding key -> enabled override (e.g. from WorkerdCluster.spec.bindings)
	RPCHTTPAddress   string
	RPCAuthToken     string
	ShutdownDelayMs  uint32
	BaseDir          string
	HTTPAddress      string
	HealthAddress    string
	ClusterDomain    string
}

// RenderOutput contains the rendered config.capnp, auxiliary extension files, and content hash.
type RenderOutput struct {
	ConfigCapnp string
	Extensions  map[string][]byte // filename -> JS bytes (mounted under <BaseDir>/extensions/)
	ConfigHash  string            // "sha256-<hex>"
}

type externalServiceDef struct {
	Name    string
	Address string
	Headers []headerPair
}

type diskServiceDef struct {
	Name string
	Path string
}

type durableObjectNamespaceDef struct {
	ClassName string
	UniqueKey string
	EnableSQL bool
}

type headerPair struct {
	Name  string
	Value string
}

type extensionDef struct {
	ModuleName string
	FileName   string
	Content    []byte
}

type wrappedMeta struct {
	Worker      string         `json:"worker"`
	Namespace   string         `json:"namespace"`
	BindingType string         `json:"bindingType"`
	BindingName string         `json:"bindingName"`
	Config      map[string]any `json:"config"`
}

// SafeModuleKey converts a module path (potentially containing slashes) into a valid
// Kubernetes ConfigMap/Secret key and flat filename.
func SafeModuleKey(moduleName string) string {
	cleaned := strings.TrimPrefix(moduleName, "./")
	cleaned = strings.TrimPrefix(cleaned, "/")
	var b strings.Builder
	for _, r := range cleaned {
		switch {
		case (r >= 'a' && r <= 'z') || (r >= 'A' && r <= 'Z') || (r >= '0' && r <= '9') || r == '-' || r == '_' || r == '.':
			b.WriteRune(r)
		case r == '/':
			b.WriteString("__")
		default:
			b.WriteByte('_')
		}
	}
	res := b.String()
	if res == "" {
		return "index.js"
	}
	return res
}

// SanitizeIdentifier normalizes an arbitrary binding type or name for Cap'n Proto identifiers and URLs.
func SanitizeIdentifier(raw string) string {
	var b strings.Builder
	for _, r := range strings.ToLower(raw) {
		if (r >= 'a' && r <= 'z') || (r >= '0' && r <= '9') || r == '-' {
			b.WriteRune(r)
		} else {
			b.WriteByte('-')
		}
	}
	res := strings.Trim(b.String(), "-")
	if res == "" {
		return "custom"
	}
	return res
}

// Generate is an alias for Render that generates a deterministic config.capnp and
// dispatches registered NativeBindingRenderer plugins.
func Generate(in RenderInput) (*RenderOutput, error) {
	return Render(in)
}

// Render generates a deterministic config.capnp and associated internal extension shims.
func Render(in RenderInput) (*RenderOutput, error) {
	if in.Worker == nil {
		return nil, errors.New("capnpgen: worker is nil")
	}
	if len(in.Modules) == 0 {
		return nil, errors.New("capnpgen: worker has no modules")
	}

	if baseDir := in.BaseDir; baseDir != "" {
		_ = baseDir // Cap'n Proto embed paths are relative to config.capnp
	}
	httpAddr := in.HTTPAddress
	if httpAddr == "" {
		httpAddr = DefaultHTTPAddress
	}
	healthAddr := in.HealthAddress
	if healthAddr == "" {
		healthAddr = DefaultHealthAddress
	}
	clusterDomain := in.ClusterDomain
	if clusterDomain == "" {
		clusterDomain = DefaultClusterDomain
	}
	shutdownDelay := in.ShutdownDelayMs
	if shutdownDelay == 0 {
		shutdownDelay = DefaultShutdownDelayMs
	}

	workerName := in.Worker.EffectiveScriptName()
	workerNS := in.Worker.Namespace
	if workerNS == "" {
		workerNS = "default"
	}
	compatDate := in.Worker.Spec.CompatibilityDate
	if compatDate == "" {
		compatDate = DefaultCompatibilityDate
	}
	format := in.Worker.Spec.Format
	if format == "" {
		format = v1alpha1.WorkerFormatESM
	}

	// Sort modules so mainModule is strictly FIRST (required by workerd) and all remaining modules are sorted.
	orderedModules, err := orderModules(in.Modules, in.Worker.Spec.MainModule)
	if err != nil {
		return nil, err
	}
	modByName := make(map[string]ModuleFile, len(orderedModules))
	for _, m := range orderedModules {
		modByName[m.Name] = m
	}

	extensions := map[string][]byte{
		HealthWorkerFile: []byte(HealthWorkerJS),
	}

	// Use operator-ingress for ESM workers to bridge /__workerd_cron (/__scheduled) and /__workerd_queue
	// directly to userWorker.scheduled() / userWorker.queue() while forwarding all normal HTTP to userWorker.fetch().
	useIngress := format != v1alpha1.WorkerFormatSW
	if useIngress {
		extensions[IngressWorkerFile] = []byte(IngressWorkerJS)
	}

	tailEnabled := in.Worker.IsTailEnabled() && in.RPCHTTPAddress != ""
	if tailEnabled {
		extensions[TailWorkerFile] = []byte(TailWorkerJS)
	}

	var extraExternals []externalServiceDef
	var diskServices []diskServiceDef
	var doNamespaces []durableObjectNamespaceDef
	doSeen := map[string]struct{}{}
	extModulesMap := map[string]extensionDef{}
	needsErlangRPC := tailEnabled

	rctx := &RenderContext{
		in:              in,
		workerName:      workerName,
		workerNamespace: workerNS,
		clusterDomain:   clusterDomain,
		extensions:      extensions,
		extModulesMap:   extModulesMap,
		extraExternals:  &extraExternals,
		diskServices:    &diskServices,
		needsErlangRPC:  &needsErlangRPC,
	}

	registerExt := rctx.RegisterExtension
	renderWrappedBinding := rctx.RenderWrappedBinding

	var renderedBindings []string
	for idx, b := range in.Worker.Spec.Bindings {
		if b.Name == "" {
			return nil, fmt.Errorf("capnpgen: binding[%d] has empty name", idx)
		}
		if b.Type == "" {
			return nil, fmt.Errorf("capnpgen: binding %q has empty type", b.Name)
		}

		// 1. Dispatch through modular NativeBindingRenderer plugins first (Phase 6 registry).
		if plugin, ok := LookupNativeBinding(b.Type); ok {
			key := NormalizeBindingKey(plugin.Key())
			if !rctx.IsBindingEnabled(key) {
				return nil, &BindingDisabledError{
					BindingName: b.Name,
					BindingType: b.Type,
					Key:         key,
				}
			}
			line, err := plugin.Render(rctx, idx, b)
			if err != nil {
				return nil, err
			}
			if line != "" {
				renderedBindings = append(renderedBindings, line)
			}
			continue
		}

		// 2. Enforce feature toggles for standard built-in bindings as well.
		if key := CanonicalBindingKey(b.Type); key != "" && !rctx.IsBindingEnabled(key) {
			return nil, &BindingDisabledError{
				BindingName: b.Name,
				BindingType: b.Type,
				Key:         key,
			}
		}

		switch b.Type {
		case v1alpha1.BindingTypePlainText:
			renderedBindings = append(renderedBindings, fmt.Sprintf(
				"    ( name = %s, text = %s ),",
				quoteCapnp(b.Name), quoteCapnp(b.Text),
			))

		case v1alpha1.BindingTypeSecretText:
			val := b.Text
			if in.Secrets != nil {
				if secretVal, ok := in.Secrets[b.Name]; ok {
					val = secretVal
				}
			}
			renderedBindings = append(renderedBindings, fmt.Sprintf(
				"    ( name = %s, text = %s ),",
				quoteCapnp(b.Name), quoteCapnp(val),
			))

		case v1alpha1.BindingTypeJSON:
			rawJSON := strings.TrimSpace(b.JSON)
			if rawJSON == "" {
				if b.Config != nil && len(b.Config.Raw) > 0 {
					rawJSON = string(b.Config.Raw)
				} else {
					rawJSON = "{}"
				}
			}
			if !json.Valid([]byte(rawJSON)) {
				return nil, fmt.Errorf("capnpgen: json binding %q contains invalid JSON", b.Name)
			}
			renderedBindings = append(renderedBindings, fmt.Sprintf(
				"    ( name = %s, json = %s ),",
				quoteCapnp(b.Name), quoteCapnp(rawJSON),
			))

		case v1alpha1.BindingTypeData, v1alpha1.BindingTypeDataBlob:
			if b.Part != "" {
				partKey := resolvePartSafeKey(b.Part, modByName)
				renderedBindings = append(renderedBindings, fmt.Sprintf(
					"    ( name = %s, data = embed %s ),",
					quoteCapnp(b.Name), quoteCapnp(path.Join("modules", partKey)),
				))
			} else {
				rawBytes, err := decodeDataBinding(b.Data)
				if err != nil {
					return nil, fmt.Errorf("capnpgen: data binding %q: %w", b.Name, err)
				}
				renderedBindings = append(renderedBindings, fmt.Sprintf(
					"    ( name = %s, data = 0x%q ),",
					quoteCapnp(b.Name), hex.EncodeToString(rawBytes),
				))
			}

		case v1alpha1.BindingTypeTextBlob:
			if b.Part != "" {
				partKey := resolvePartSafeKey(b.Part, modByName)
				renderedBindings = append(renderedBindings, fmt.Sprintf(
					"    ( name = %s, text = embed %s ),",
					quoteCapnp(b.Name), quoteCapnp(path.Join("modules", partKey)),
				))
			} else {
				renderedBindings = append(renderedBindings, fmt.Sprintf(
					"    ( name = %s, text = %s ),",
					quoteCapnp(b.Name), quoteCapnp(b.Text),
				))
			}

		case v1alpha1.BindingTypeWasmModule:
			// workerd only allows Worker.Binding.wasmModule on legacy Service Workers;
			// ESM scripts import Wasm via modules[].wasm (and optionally read raw bytes if bound as data).
			if format == v1alpha1.WorkerFormatSW {
				if b.Part != "" {
					partKey := resolvePartSafeKey(b.Part, modByName)
					renderedBindings = append(renderedBindings, fmt.Sprintf(
						"    ( name = %s, wasmModule = embed %s ),",
						quoteCapnp(b.Name), quoteCapnp(path.Join("modules", partKey)),
					))
				} else {
					rawBytes, err := decodeDataBinding(b.Data)
					if err != nil {
						return nil, fmt.Errorf("capnpgen: wasm_module binding %q: %w", b.Name, err)
					}
					renderedBindings = append(renderedBindings, fmt.Sprintf(
						"    ( name = %s, wasmModule = 0x%q ),",
						quoteCapnp(b.Name), hex.EncodeToString(rawBytes),
					))
				}
			} else if b.Part == "" && b.Data != "" {
				rawBytes, err := decodeDataBinding(b.Data)
				if err != nil {
					return nil, fmt.Errorf("capnpgen: wasm_module binding %q: %w", b.Name, err)
				}
				renderedBindings = append(renderedBindings, fmt.Sprintf(
					"    ( name = %s, data = 0x%q ),",
					quoteCapnp(b.Name), hex.EncodeToString(rawBytes),
				))
			}

		case v1alpha1.BindingTypeCryptoKey:
			ckLine, err := renderCryptoKeyBinding(b)
			if err != nil {
				return nil, fmt.Errorf("capnpgen: crypto_key binding %q: %w", b.Name, err)
			}
			renderedBindings = append(renderedBindings, ckLine)

		case v1alpha1.BindingTypeService:
			if b.Service == "" {
				return nil, fmt.Errorf("capnpgen: service binding %q missing target service", b.Name)
			}
			svcName := fmt.Sprintf("svc-%d-%s", idx, SanitizeIdentifier(b.Service))
			targetAddr := b.Service
			if !strings.Contains(targetAddr, ":") {
				targetAddr = fmt.Sprintf("worker-%s.%s.%s:8080", b.Service, workerNS, clusterDomain)
			}
			var svcHeaders []headerPair
			if b.Entrypoint != "" && b.Entrypoint != "default" {
				svcHeaders = append(svcHeaders, headerPair{Name: "X-Workerd-Entrypoint", Value: b.Entrypoint})
			}
			if b.Props != nil && len(b.Props.Raw) > 0 {
				svcHeaders = append(svcHeaders, headerPair{
					Name:  "X-Workerd-Props",
					Value: base64.StdEncoding.EncodeToString(b.Props.Raw),
				})
			}
			extraExternals = append(extraExternals, externalServiceDef{
				Name:    svcName,
				Address: targetAddr,
				Headers: svcHeaders,
			})
			renderedBindings = append(renderedBindings, fmt.Sprintf(
				"    ( name = %s, service = %s ),",
				quoteCapnp(b.Name), quoteCapnp(svcName),
			))

		case v1alpha1.BindingTypeKVNamespace:
			if in.RPCHTTPAddress == "" {
				return nil, fmt.Errorf("capnpgen: kv_namespace binding %q requires RPCHTTPAddress", b.Name)
			}
			nsID := b.NamespaceID
			if nsID == "" {
				nsID = b.Name
			}
			kvSvcName := fmt.Sprintf("kv-%d", idx)
			headers := []headerPair{
				{Name: "X-KV-Namespace", Value: nsID},
				{Name: "X-Workerd-Binding-Namespace", Value: nsID},
			}
			if in.RPCAuthToken != "" {
				headers = append(headers, headerPair{Name: "X-Workerd-Operator-Token", Value: in.RPCAuthToken})
			}
			extraExternals = append(extraExternals, externalServiceDef{
				Name:    kvSvcName,
				Address: in.RPCHTTPAddress,
				Headers: headers,
			})
			renderedBindings = append(renderedBindings, fmt.Sprintf(
				"    ( name = %s, kvNamespace = %s ),",
				quoteCapnp(b.Name), quoteCapnp(kvSvcName),
			))

		case v1alpha1.BindingTypeDurableObjectNamespace:
			className := b.ClassName
			if className == "" {
				className = b.Name
			}
			cfgMap, err := b.ConfigMap()
			if err != nil {
				return nil, fmt.Errorf("capnpgen: durable_object_namespace %q config: %w", b.Name, err)
			}
			isCrossWorker := b.ScriptName != "" && b.ScriptName != workerName
			useRPCBackend := cfgMap["backend"] == "rpc" || isCrossWorker

			if useRPCBackend {
				if in.RPCHTTPAddress == "" {
					return nil, fmt.Errorf("capnpgen: RPC-backed durable_object_namespace %q requires RPCHTTPAddress", b.Name)
				}
				needsErlangRPC = true
				registerExt(DOBindingModule, DOBindingFile, []byte(DOBindingShimJS))
				nsName := b.UniqueKey
				if nsName == "" {
					targetScript := b.ScriptName
					if targetScript == "" {
						targetScript = workerName
					}
					nsName = targetScript + ":" + className
				}
				rb, err := renderWrappedBinding(b.Name, DOBindingModule, true, map[string]any{
					"worker":        workerName,
					"namespace":     workerNS,
					"bindingName":   b.Name,
					"className":     className,
					"scriptName":    b.ScriptName,
					"namespaceName": nsName,
				})
				if err != nil {
					return nil, err
				}
				renderedBindings = append(renderedBindings, rb)
			} else {
				uniqueKey := b.UniqueKey
				if uniqueKey == "" {
					uniqueKey = fmt.Sprintf("%s/%s/%s", workerNS, workerName, className)
				}
				if _, exists := doSeen[className]; !exists {
					doSeen[className] = struct{}{}
					doNamespaces = append(doNamespaces, durableObjectNamespaceDef{
						ClassName: className,
						UniqueKey: uniqueKey,
						EnableSQL: b.EnableSQL,
					})
				}
				renderedBindings = append(renderedBindings, fmt.Sprintf(
					"    ( name = %s, durableObjectNamespace = ( className = %s ) ),",
					quoteCapnp(b.Name), quoteCapnp(className),
				))
			}

		case v1alpha1.BindingTypeR2Bucket:
			if in.RPCHTTPAddress == "" {
				return nil, fmt.Errorf("capnpgen: r2_bucket binding %q requires RPCHTTPAddress", b.Name)
			}
			needsErlangRPC = true
			registerExt(R2BindingModule, R2BindingFile, []byte(R2BindingShimJS))
			bucketName := b.BucketName
			if bucketName == "" {
				bucketName = b.Name
			}
			rb, err := renderWrappedBinding(b.Name, R2BindingModule, true, map[string]any{
				"worker":       workerName,
				"namespace":    workerNS,
				"bindingName":  b.Name,
				"bucketName":   bucketName,
				"jurisdiction": b.Jurisdiction,
			})
			if err != nil {
				return nil, err
			}
			renderedBindings = append(renderedBindings, rb)

		case v1alpha1.BindingTypeD1:
			if in.RPCHTTPAddress == "" {
				return nil, fmt.Errorf("capnpgen: d1 binding %q requires RPCHTTPAddress", b.Name)
			}
			needsErlangRPC = true
			registerExt(D1BindingModule, D1BindingFile, []byte(D1BindingShimJS))
			dbID := b.DatabaseID
			if dbID == "" {
				dbID = b.DatabaseName
			}
			if dbID == "" {
				dbID = b.Name
			}
			rb, err := renderWrappedBinding(b.Name, D1BindingModule, true, map[string]any{
				"worker":       workerName,
				"namespace":    workerNS,
				"bindingName":  b.Name,
				"databaseId":   dbID,
				"databaseName": b.DatabaseName,
			})
			if err != nil {
				return nil, err
			}
			renderedBindings = append(renderedBindings, rb)

		case v1alpha1.BindingTypeQueue:
			if in.RPCHTTPAddress == "" {
				return nil, fmt.Errorf("capnpgen: queue binding %q requires RPCHTTPAddress", b.Name)
			}
			queueName := b.QueueName
			if queueName == "" {
				queueName = b.Name
			}
			qSvcName := fmt.Sprintf("queue-%d", idx)
			headers := []headerPair{
				{Name: "X-Queue-Name", Value: queueName},
			}
			if in.RPCAuthToken != "" {
				headers = append(headers, headerPair{Name: "X-Workerd-Operator-Token", Value: in.RPCAuthToken})
			}
			extraExternals = append(extraExternals, externalServiceDef{
				Name:    qSvcName,
				Address: in.RPCHTTPAddress,
				Headers: headers,
			})
			renderedBindings = append(renderedBindings, fmt.Sprintf(
				"    ( name = %s, queue = %s ),",
				quoteCapnp(b.Name), quoteCapnp(qSvcName),
			))

		case v1alpha1.BindingTypeAnalyticsEngine:
			if in.RPCHTTPAddress == "" {
				return nil, fmt.Errorf("capnpgen: analytics_engine binding %q requires RPCHTTPAddress", b.Name)
			}
			needsErlangRPC = true
			registerExt(AnalyticsBindingModule, AnalyticsBindingFile, []byte(AnalyticsBindingShimJS))
			dataset := b.Dataset
			if dataset == "" {
				dataset = b.Name
			}
			rb, err := renderWrappedBinding(b.Name, AnalyticsBindingModule, true, map[string]any{
				"worker":      workerName,
				"namespace":   workerNS,
				"bindingName": b.Name,
				"dataset":     dataset,
			})
			if err != nil {
				return nil, err
			}
			renderedBindings = append(renderedBindings, rb)

		case v1alpha1.BindingTypeHyperdrive:
			registerExt(HyperdriveBindingModule, HyperdriveBindingFile, []byte(HyperdriveBindingShimJS))
			cfgMap, err := b.ConfigMap()
			if err != nil {
				return nil, fmt.Errorf("capnpgen: hyperdrive binding %q config: %w", b.Name, err)
			}
			rb, err := renderWrappedBinding(b.Name, HyperdriveBindingModule, false, map[string]any{
				"id":          b.ID,
				"bindingName": b.Name,
				"config":      cfgMap,
			})
			if err != nil {
				return nil, err
			}
			renderedBindings = append(renderedBindings, rb)

		case v1alpha1.BindingTypeRateLimit:
			if in.RPCHTTPAddress == "" {
				return nil, fmt.Errorf("capnpgen: ratelimit binding %q requires RPCHTTPAddress", b.Name)
			}
			needsErlangRPC = true
			registerExt(RateLimitBindingModule, RateLimitBindingFile, []byte(RateLimitBindingShimJS))
			nsID := b.NamespaceID
			if nsID == "" {
				nsID = b.Name
			}
			limit := int64(100)
			period := int64(60)
			if b.Simple != nil {
				if b.Simple.Limit > 0 {
					limit = b.Simple.Limit
				}
				if b.Simple.Period > 0 {
					period = b.Simple.Period
				}
			}
			rb, err := renderWrappedBinding(b.Name, RateLimitBindingModule, true, map[string]any{
				"worker":      workerName,
				"namespace":   workerNS,
				"bindingName": b.Name,
				"namespaceId": nsID,
				"limit":       limit,
				"period":      period,
			})
			if err != nil {
				return nil, err
			}
			renderedBindings = append(renderedBindings, rb)

		case v1alpha1.BindingTypeAssets:
			if b.AssetConfigMap != "" || b.Directory != "" {
				diskName := fmt.Sprintf("assets-%d", idx)
				diskPath := b.Directory
				if diskPath == "" {
					diskPath = "/etc/workerd/assets"
				}
				diskServices = append(diskServices, diskServiceDef{
					Name: diskName,
					Path: diskPath,
				})
				renderedBindings = append(renderedBindings, fmt.Sprintf(
					"    ( name = %s, service = %s ),",
					quoteCapnp(b.Name), quoteCapnp(diskName),
				))
			} else {
				if in.RPCHTTPAddress == "" {
					return nil, fmt.Errorf("capnpgen: assets binding %q requires directory/assetConfigMap or RPCHTTPAddress", b.Name)
				}
				needsErlangRPC = true
				registerExt(AssetsBindingModule, AssetsBindingFile, []byte(AssetsBindingShimJS))
				rb, err := renderWrappedBinding(b.Name, AssetsBindingModule, true, map[string]any{
					"worker":      workerName,
					"namespace":   workerNS,
					"bindingName": b.Name,
				})
				if err != nil {
					return nil, err
				}
				renderedBindings = append(renderedBindings, rb)
			}

		default:
			// Custom Binding (CRD-defined or inline [[unsafe.bindings]]) -> wrapped binding via Erlang RPC!
			if in.RPCHTTPAddress == "" {
				return nil, fmt.Errorf("capnpgen: custom binding %q (type=%q) requires RPCHTTPAddress", b.Name, b.Type)
			}
			needsErlangRPC = true

			mergedCfg := map[string]any{}
			moduleName := DefaultRPCBindingModule

			if cb, ok := in.CustomBindings[b.Type]; ok && cb != nil {
				defCfg, err := cb.Spec.Provider.DefaultConfigMap()
				if err != nil {
					return nil, fmt.Errorf("capnpgen: custom binding %q defaultConfig: %w", b.Type, err)
				}
				for k, v := range defCfg {
					mergedCfg[k] = v
				}
				if strings.TrimSpace(cb.Spec.ClientShim) != "" {
					sanitized := SanitizeIdentifier(b.Type)
					moduleName = "workerd-operator:binding-" + sanitized
					fileName := "shim-" + sanitized + ".js"
					registerExt(moduleName, fileName, []byte(cb.Spec.ClientShim))
				}
			}

			if moduleName == DefaultRPCBindingModule {
				registerExt(DefaultRPCBindingModule, DefaultRPCBindingFile, []byte(RPCBindingShimJS))
			}

			workerCfg, err := b.ConfigMap()
			if err != nil {
				return nil, fmt.Errorf("capnpgen: binding %q config: %w", b.Name, err)
			}
			for k, v := range workerCfg {
				mergedCfg[k] = v
			}

			rb, err := renderWrappedBinding(b.Name, moduleName, true, wrappedMeta{
				Worker:      workerName,
				Namespace:   workerNS,
				BindingType: b.Type,
				BindingName: b.Name,
				Config:      mergedCfg,
			})
			if err != nil {
				return nil, err
			}
			renderedBindings = append(renderedBindings, rb)
		}
	}

	if needsErlangRPC && in.RPCHTTPAddress == "" {
		return nil, errors.New("capnpgen: rendered bindings require RPCHTTPAddress for erlang-rpc service")
	}

	// Build Cap'n Proto document deterministically.
	var sb strings.Builder
	sb.WriteString("using Workerd = import \"/workerd/workerd.capnp\";\n\n")
	sb.WriteString("const config :Workerd.Config = (\n")

	// Services
	sb.WriteString("  services = [\n")
	if useIngress {
		sb.WriteString("    ( name = \"operator-ingress\", worker = .ingressWorker ),\n")
	}
	sb.WriteString("    ( name = \"main\", worker = .userWorker ),\n")
	sb.WriteString("    ( name = \"operator-health\", worker = .healthWorker ),\n")
	if tailEnabled {
		sb.WriteString("    ( name = \"operator-tail\", worker = .tailWorker ),\n")
	}
	if needsErlangRPC {
		var rpcHeaders []headerPair
		if in.RPCAuthToken != "" {
			rpcHeaders = append(rpcHeaders, headerPair{Name: "X-Workerd-Operator-Token", Value: in.RPCAuthToken})
		}
		writeExternalService(&sb, externalServiceDef{
			Name:    "erlang-rpc",
			Address: in.RPCHTTPAddress,
			Headers: rpcHeaders,
		})
	}
	for _, ext := range extraExternals {
		writeExternalService(&sb, ext)
	}
	for _, ds := range diskServices {
		sb.WriteString(fmt.Sprintf(
			"    ( name = %s, disk = ( path = %s, writable = false ) ),\n",
			quoteCapnp(ds.Name), quoteCapnp(ds.Path),
		))
	}
	sb.WriteString("  ],\n\n")

	// Sockets
	httpService := "main"
	if useIngress {
		httpService = "operator-ingress"
	}
	sb.WriteString("  sockets = [\n")
	sb.WriteString(fmt.Sprintf(
		"    (\n"+
			"      name = \"http\",\n"+
			"      address = %s,\n"+
			"      http = (\n"+
			"        forwardedProtoHeader = \"X-Forwarded-Proto\",\n"+
			"      ),\n"+
			"      service = %s,\n"+
			"    ),\n",
		quoteCapnp(httpAddr), quoteCapnp(httpService),
	))
	sb.WriteString(fmt.Sprintf(
		"    (\n"+
			"      name = \"health\",\n"+
			"      address = %s,\n"+
			"      http = (),\n"+
			"      service = \"operator-health\",\n"+
			"    ),\n",
		quoteCapnp(healthAddr),
	))
	sb.WriteString("  ],\n\n")

	// Extensions (sorted by ModuleName for determinism)
	if len(extModulesMap) > 0 {
		extNames := make([]string, 0, len(extModulesMap))
		for k := range extModulesMap {
			extNames = append(extNames, k)
		}
		sort.Strings(extNames)

		sb.WriteString("  extensions = [\n")
		sb.WriteString("    (\n")
		sb.WriteString("      modules = [\n")
		for _, modName := range extNames {
			def := extModulesMap[modName]
			extPath := path.Join("extensions", def.FileName)
			sb.WriteString(fmt.Sprintf(
				"        (\n"+
					"          name = %s,\n"+
					"          internal = true,\n"+
					"          esModule = embed %s,\n"+
					"        ),\n",
				quoteCapnp(def.ModuleName),
				quoteCapnp(extPath),
			))
		}
		sb.WriteString("      ],\n")
		sb.WriteString("    ),\n")
		sb.WriteString("  ],\n\n")
	}

	// Logging + ShutdownDelayMs
	sb.WriteString("  logging = (\n")
	sb.WriteString("    structuredLogging = true,\n")
	sb.WriteString("  ),\n\n")
	sb.WriteString(fmt.Sprintf("  shutdownDelayMs = %d,\n", shutdownDelay))
	sb.WriteString(");\n\n")

	// ingressWorker (bridges HTTP + /__workerd_cron + /__workerd_queue to userWorker)
	if useIngress {
		ingressPath := path.Join("extensions", IngressWorkerFile)
		sb.WriteString("const ingressWorker :Workerd.Worker = (\n")
		sb.WriteString("  modules = [\n")
		sb.WriteString(fmt.Sprintf("    ( name = \"ingress.js\", esModule = embed %s ),\n", quoteCapnp(ingressPath)))
		sb.WriteString("  ],\n")
		sb.WriteString(fmt.Sprintf("  compatibilityDate = %s,\n", quoteCapnp(DefaultCompatibilityDate)))
		sb.WriteString("  bindings = [\n")
		sb.WriteString("    ( name = \"TARGET\", service = \"main\" ),\n")
		sb.WriteString("  ],\n")
		sb.WriteString(");\n\n")
	}

	// userWorker
	sb.WriteString("const userWorker :Workerd.Worker = (\n")
	if format == v1alpha1.WorkerFormatSW {
		mainMod := orderedModules[0]
		modPath := path.Join("modules", mainMod.safeKey())
		sb.WriteString(fmt.Sprintf("  serviceWorkerScript = embed %s,\n", quoteCapnp(modPath)))
	} else {
		sb.WriteString("  modules = [\n")
		for _, m := range orderedModules {
			modPath := path.Join("modules", m.safeKey())
			field, err := moduleCapnpField(m.Type)
			if err != nil {
				return nil, fmt.Errorf("capnpgen: module %q: %w", m.Name, err)
			}
			sb.WriteString(fmt.Sprintf(
				"    ( name = %s, %s = embed %s ),\n",
				quoteCapnp(m.Name), field, quoteCapnp(modPath),
			))
		}
		sb.WriteString("  ],\n")
	}
	sb.WriteString(fmt.Sprintf("  compatibilityDate = %s,\n", quoteCapnp(compatDate)))
	if len(in.Worker.Spec.CompatibilityFlags) > 0 {
		flags := make([]string, len(in.Worker.Spec.CompatibilityFlags))
		for i, f := range in.Worker.Spec.CompatibilityFlags {
			flags[i] = quoteCapnp(f)
		}
		sb.WriteString(fmt.Sprintf("  compatibilityFlags = [%s],\n", strings.Join(flags, ", ")))
	}
	if len(doNamespaces) > 0 {
		sb.WriteString("  durableObjectNamespaces = [\n")
		for _, ns := range doNamespaces {
			if ns.EnableSQL {
				sb.WriteString(fmt.Sprintf(
					"    ( className = %s, uniqueKey = %s, enableSql = true ),\n",
					quoteCapnp(ns.ClassName), quoteCapnp(ns.UniqueKey),
				))
			} else {
				sb.WriteString(fmt.Sprintf(
					"    ( className = %s, uniqueKey = %s ),\n",
					quoteCapnp(ns.ClassName), quoteCapnp(ns.UniqueKey),
				))
			}
		}
		sb.WriteString("  ],\n")
		sb.WriteString("  durableObjectStorage = ( inMemory = void ),\n")
	}
	if len(renderedBindings) > 0 {
		sb.WriteString("  bindings = [\n")
		for _, rb := range renderedBindings {
			sb.WriteString(rb)
			sb.WriteByte('\n')
		}
		sb.WriteString("  ],\n")
	}
	if tailEnabled {
		sb.WriteString("  tails = [\"operator-tail\"],\n")
	}
	sb.WriteString(");\n\n")

	// healthWorker
	healthPath := path.Join("extensions", HealthWorkerFile)
	sb.WriteString("const healthWorker :Workerd.Worker = (\n")
	sb.WriteString("  modules = [\n")
	sb.WriteString(fmt.Sprintf("    ( name = \"health.js\", esModule = embed %s ),\n", quoteCapnp(healthPath)))
	sb.WriteString("  ],\n")
	sb.WriteString(fmt.Sprintf("  compatibilityDate = %s,\n", quoteCapnp(DefaultCompatibilityDate)))
	sb.WriteString("  bindings = [\n")
	sb.WriteString(fmt.Sprintf("    ( name = \"WORKER_NAME\", text = %s ),\n", quoteCapnp(workerName)))
	sb.WriteString(fmt.Sprintf("    ( name = \"WORKER_NAMESPACE\", text = %s ),\n", quoteCapnp(workerNS)))
	sb.WriteString(fmt.Sprintf("    ( name = \"WORKER_VERSION\", text = %s ),\n", quoteCapnp(in.Worker.Spec.ActiveVersionID)))
	sb.WriteString("  ],\n")
	sb.WriteString(");\n")

	// tailWorker
	if tailEnabled {
		tailPath := path.Join("extensions", TailWorkerFile)
		sb.WriteString("\nconst tailWorker :Workerd.Worker = (\n")
		sb.WriteString("  modules = [\n")
		sb.WriteString(fmt.Sprintf("    ( name = \"tail.js\", esModule = embed %s ),\n", quoteCapnp(tailPath)))
		sb.WriteString("  ],\n")
		sb.WriteString(fmt.Sprintf("  compatibilityDate = %s,\n", quoteCapnp(DefaultCompatibilityDate)))
		sb.WriteString("  bindings = [\n")
		sb.WriteString("    ( name = \"ERLANG_RPC\", service = \"erlang-rpc\" ),\n")
		sb.WriteString(fmt.Sprintf("    ( name = \"WORKER_NAME\", text = %s ),\n", quoteCapnp(workerName)))
		sb.WriteString(fmt.Sprintf("    ( name = \"WORKER_NAMESPACE\", text = %s ),\n", quoteCapnp(workerNS)))
		sb.WriteString("  ],\n")
		sb.WriteString(");\n")
	}

	configStr := sb.String()
	hash := computeConfigHash(configStr, extensions, orderedModules)

	return &RenderOutput{
		ConfigCapnp: configStr,
		Extensions:  extensions,
		ConfigHash:  hash,
	}, nil
}

func renderCryptoKeyBinding(b v1alpha1.BindingSpec) (string, error) {
	if b.CryptoKey == nil {
		return "", errors.New("missing cryptoKey specification")
	}
	ck := b.CryptoKey
	format := strings.ToLower(strings.TrimSpace(ck.Format))
	if format == "" {
		format = "raw"
	}

	var keyField string
	switch format {
	case "raw":
		rawBytes, err := decodeDataBinding(ck.KeyData)
		if err != nil {
			return "", fmt.Errorf("decode raw keyData: %w", err)
		}
		keyField = fmt.Sprintf("raw = 0x%q", hex.EncodeToString(rawBytes))
	case "hex":
		keyField = fmt.Sprintf("hex = %s", quoteCapnp(ck.KeyData))
	case "base64":
		keyField = fmt.Sprintf("base64 = %s", quoteCapnp(ck.KeyData))
	case "pkcs8":
		keyField = fmt.Sprintf("pkcs8 = %s", quoteCapnp(ck.KeyData))
	case "spki":
		keyField = fmt.Sprintf("spki = %s", quoteCapnp(ck.KeyData))
	case "jwk":
		keyField = fmt.Sprintf("jwk = %s", quoteCapnp(ck.KeyData))
	default:
		return "", fmt.Errorf("unsupported crypto_key format %q", ck.Format)
	}

	algField := `algorithm = ( name = "HMAC" )`
	if ck.Algorithm != nil && len(ck.Algorithm.Raw) > 0 {
		rawAlg := strings.TrimSpace(string(ck.Algorithm.Raw))
		if strings.HasPrefix(rawAlg, "{") {
			algField = fmt.Sprintf("algorithm = ( json = %s )", quoteCapnp(rawAlg))
		} else {
			var algName string
			if err := json.Unmarshal(ck.Algorithm.Raw, &algName); err == nil && algName != "" {
				algField = fmt.Sprintf("algorithm = ( name = %s )", quoteCapnp(algName))
			} else {
				algField = fmt.Sprintf("algorithm = ( json = %s )", quoteCapnp(rawAlg))
			}
		}
	}

	validUsages := map[string]bool{
		"encrypt": true, "decrypt": true, "sign": true, "verify": true,
		"deriveKey": true, "deriveBits": true, "wrapKey": true, "unwrapKey": true,
	}
	usages := make([]string, 0, len(ck.Usages))
	for _, u := range ck.Usages {
		u = strings.TrimSpace(u)
		if !validUsages[u] {
			return "", fmt.Errorf("invalid crypto_key usage %q", u)
		}
		usages = append(usages, u)
	}
	if len(usages) == 0 {
		usages = []string{"sign", "verify"}
	}

	return fmt.Sprintf(
		"    ( name = %s, cryptoKey = ( %s, %s, extractable = %t, usages = [%s] ) ),",
		quoteCapnp(b.Name),
		keyField,
		algField,
		ck.Extractable,
		strings.Join(usages, ", "),
	), nil
}

func resolvePartSafeKey(part string, modByName map[string]ModuleFile) string {
	if m, ok := modByName[part]; ok {
		return m.safeKey()
	}
	return SafeModuleKey(part)
}

func (m ModuleFile) safeKey() string {
	if m.SafeKey != "" {
		return m.SafeKey
	}
	return SafeModuleKey(m.Name)
}

func orderModules(mods []ModuleFile, mainModule string) ([]ModuleFile, error) {
	copied := make([]ModuleFile, len(mods))
	copy(copied, mods)

	// Sort all modules deterministically by Name first.
	sort.Slice(copied, func(i, j int) bool {
		return copied[i].Name < copied[j].Name
	})

	mainIdx := -1
	if mainModule != "" {
		for i, m := range copied {
			if m.Name == mainModule {
				mainIdx = i
				break
			}
		}
		if mainIdx == -1 {
			return nil, fmt.Errorf("capnpgen: mainModule %q not found in bundle modules", mainModule)
		}
	} else {
		// Default to first esm module if present, else index 0.
		mainIdx = 0
		for i, m := range copied {
			if m.Type == "" || m.Type == "esm" {
				mainIdx = i
				break
			}
		}
	}

	if mainIdx > 0 {
		mainMod := copied[mainIdx]
		rest := append([]ModuleFile{}, copied[:mainIdx]...)
		rest = append(rest, copied[mainIdx+1:]...)
		copied = append([]ModuleFile{mainMod}, rest...)
	}
	return copied, nil
}

func moduleCapnpField(modType string) (string, error) {
	switch strings.ToLower(strings.TrimSpace(modType)) {
	case "", "esm", "esmodule", "javascript":
		return "esModule", nil
	case "cjs", "commonjs", "commonjsmodule":
		return "commonJsModule", nil
	case "text", "txt":
		return "text", nil
	case "data", "bin", "binary":
		return "data", nil
	case "wasm":
		return "wasm", nil
	case "json":
		return "json", nil
	default:
		return "", fmt.Errorf("unsupported module type %q", modType)
	}
}

func decodeDataBinding(raw string) ([]byte, error) {
	if raw == "" {
		return []byte{}, nil
	}
	if strings.HasPrefix(raw, "base64:") {
		return base64.StdEncoding.DecodeString(strings.TrimPrefix(raw, "base64:"))
	}
	if decoded, err := base64.StdEncoding.DecodeString(raw); err == nil {
		return decoded, nil
	}
	return []byte(raw), nil
}

func writeExternalService(sb *strings.Builder, ext externalServiceDef) {
	sb.WriteString("    (\n")
	sb.WriteString(fmt.Sprintf("      name = %s,\n", quoteCapnp(ext.Name)))
	sb.WriteString("      external = (\n")
	sb.WriteString(fmt.Sprintf("        address = %s,\n", quoteCapnp(ext.Address)))
	if len(ext.Headers) == 0 {
		sb.WriteString("        http = (),\n")
	} else {
		sb.WriteString("        http = (\n")
		sb.WriteString("          injectRequestHeaders = [\n")
		for _, h := range ext.Headers {
			sb.WriteString(fmt.Sprintf("            ( name = %s, value = %s ),\n", quoteCapnp(h.Name), quoteCapnp(h.Value)))
		}
		sb.WriteString("          ],\n")
		sb.WriteString("        ),\n")
	}
	sb.WriteString("      ),\n")
	sb.WriteString("    ),\n")
}

// quoteCapnp encodes a Go string as a Cap'n Proto double-quoted text literal.
func quoteCapnp(s string) string {
	var b strings.Builder
	b.Grow(len(s) + 2)
	b.WriteByte('"')
	for i := 0; i < len(s); i++ {
		c := s[i]
		switch c {
		case '\\':
			b.WriteString(`\\`)
		case '"':
			b.WriteString(`\"`)
		case '\n':
			b.WriteString(`\n`)
		case '\r':
			b.WriteString(`\r`)
		case '\t':
			b.WriteString(`\t`)
		default:
			if c < 0x20 {
				b.WriteString(fmt.Sprintf(`\x%02x`, c))
			} else {
				b.WriteByte(c)
			}
		}
	}
	b.WriteByte('"')
	return b.String()
}

func computeConfigHash(cfg string, exts map[string][]byte, mods []ModuleFile) string {
	h := sha256.New()
	h.Write([]byte("config.capnp\x00"))
	h.Write([]byte(cfg))
	h.Write([]byte{0})

	extKeys := make([]string, 0, len(exts))
	for k := range exts {
		extKeys = append(extKeys, k)
	}
	sort.Strings(extKeys)
	for _, k := range extKeys {
		h.Write([]byte("ext:" + k + "\x00"))
		h.Write(exts[k])
		h.Write([]byte{0})
	}

	for _, m := range mods {
		h.Write([]byte("mod:" + m.Name + ":" + m.Type + "\x00"))
		h.Write(m.Data)
		h.Write([]byte{0})
	}
	return "sha256-" + hex.EncodeToString(h.Sum(nil))
}
