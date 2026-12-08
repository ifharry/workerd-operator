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
	Worker          *v1alpha1.Worker
	Modules         []ModuleFile
	Secrets         map[string]string
	CustomBindings  map[string]*v1alpha1.CustomBinding // keyed by CustomBinding.Spec.BindingType
	RPCHTTPAddress  string
	RPCAuthToken    string
	ShutdownDelayMs uint32
	BaseDir         string
	HTTPAddress     string
	HealthAddress   string
	ClusterDomain   string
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

// Render generates a deterministic config.capnp and associated internal extension shims.
func Render(in RenderInput) (*RenderOutput, error) {
	if in.Worker == nil {
		return nil, errors.New("capnpgen: worker is nil")
	}
	if len(in.Modules) == 0 {
		return nil, errors.New("capnpgen: worker has no modules")
	}

	if baseDir := in.BaseDir; baseDir != "" {
		_ = baseDir // reserved for custom layouts; Cap'n Proto embed paths are relative to config.capnp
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

	extensions := map[string][]byte{
		HealthWorkerFile: []byte(HealthWorkerJS),
	}

	tailEnabled := in.Worker.IsTailEnabled() && in.RPCHTTPAddress != ""
	if tailEnabled {
		extensions[TailWorkerFile] = []byte(TailWorkerJS)
	}

	var extraExternals []externalServiceDef
	extModulesMap := map[string]extensionDef{}
	needsErlangRPC := tailEnabled

	var renderedBindings []string
	for idx, b := range in.Worker.Spec.Bindings {
		if b.Name == "" {
			return nil, fmt.Errorf("capnpgen: binding[%d] has empty name", idx)
		}
		if b.Type == "" {
			return nil, fmt.Errorf("capnpgen: binding %q has empty type", b.Name)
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

		case v1alpha1.BindingTypeData:
			rawBytes, err := decodeDataBinding(b.Data)
			if err != nil {
				return nil, fmt.Errorf("capnpgen: data binding %q: %w", b.Name, err)
			}
			renderedBindings = append(renderedBindings, fmt.Sprintf(
				"    ( name = %s, data = 0x%q ),",
				quoteCapnp(b.Name), hex.EncodeToString(rawBytes),
			))

		case v1alpha1.BindingTypeService:
			if b.Service == "" {
				return nil, fmt.Errorf("capnpgen: service binding %q missing target service", b.Name)
			}
			svcName := fmt.Sprintf("svc-%d-%s", idx, SanitizeIdentifier(b.Service))
			targetAddr := b.Service
			if !strings.Contains(targetAddr, ":") {
				targetAddr = fmt.Sprintf("worker-%s.%s.%s:8080", b.Service, workerNS, clusterDomain)
			}
			extraExternals = append(extraExternals, externalServiceDef{
				Name:    svcName,
				Address: targetAddr,
			})
			if b.Entrypoint != "" && b.Entrypoint != "default" {
				renderedBindings = append(renderedBindings, fmt.Sprintf(
					"    ( name = %s, service = ( name = %s, entrypoint = %s ) ),",
					quoteCapnp(b.Name), quoteCapnp(svcName), quoteCapnp(b.Entrypoint),
				))
			} else {
				renderedBindings = append(renderedBindings, fmt.Sprintf(
					"    ( name = %s, service = %s ),",
					quoteCapnp(b.Name), quoteCapnp(svcName),
				))
			}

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
					extModulesMap[moduleName] = extensionDef{
						ModuleName: moduleName,
						FileName:   fileName,
						Content:    []byte(cb.Spec.ClientShim),
					}
					extensions[fileName] = []byte(cb.Spec.ClientShim)
				}
			}

			if moduleName == DefaultRPCBindingModule {
				extModulesMap[DefaultRPCBindingModule] = extensionDef{
					ModuleName: DefaultRPCBindingModule,
					FileName:   DefaultRPCBindingFile,
					Content:    []byte(RPCBindingShimJS),
				}
				extensions[DefaultRPCBindingFile] = []byte(RPCBindingShimJS)
			}

			workerCfg, err := b.ConfigMap()
			if err != nil {
				return nil, fmt.Errorf("capnpgen: binding %q config: %w", b.Name, err)
			}
			for k, v := range workerCfg {
				mergedCfg[k] = v
			}

			metaBytes, err := json.Marshal(wrappedMeta{
				Worker:      workerName,
				Namespace:   workerNS,
				BindingType: b.Type,
				BindingName: b.Name,
				Config:      mergedCfg,
			})
			if err != nil {
				return nil, fmt.Errorf("capnpgen: marshal meta for %q: %w", b.Name, err)
			}

			renderedBindings = append(renderedBindings, fmt.Sprintf(
				"    (\n"+
					"      name = %s,\n"+
					"      wrapped = (\n"+
					"        moduleName = %s,\n"+
					"        innerBindings = [\n"+
					"          ( name = \"rpc\", service = \"erlang-rpc\" ),\n"+
					"          ( name = \"meta\", json = %s ),\n"+
					"        ],\n"+
					"      ),\n"+
					"    ),",
				quoteCapnp(b.Name),
				quoteCapnp(moduleName),
				quoteCapnp(string(metaBytes)),
			))
		}
	}

	// Sort modules so mainModule is strictly FIRST (required by workerd) and all remaining modules are sorted.
	orderedModules, err := orderModules(in.Modules, in.Worker.Spec.MainModule)
	if err != nil {
		return nil, err
	}

	// Build Cap'n Proto document deterministically.
	var sb strings.Builder
	sb.WriteString("using Workerd = import \"/workerd/workerd.capnp\";\n\n")
	sb.WriteString("const config :Workerd.Config = (\n")

	// Services
	sb.WriteString("  services = [\n")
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
	sb.WriteString("  ],\n\n")

	// Sockets
	sb.WriteString("  sockets = [\n")
	sb.WriteString(fmt.Sprintf(
		"    (\n"+
			"      name = \"http\",\n"+
			"      address = %s,\n"+
			"      http = (\n"+
			"        forwardedProtoHeader = \"X-Forwarded-Proto\",\n"+
			"      ),\n"+
			"      service = \"main\",\n"+
			"    ),\n",
		quoteCapnp(httpAddr),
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
