package wrangler

import (
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"io"
	"mime"
	"mime/multipart"
	"net/http"
	"strings"

	"github.com/ifharry/workerd-operator/api/internal/model"
	"github.com/ifharry/workerd-operator/api/internal/store"
)

const maxUploadBytes = 64 * 1024 * 1024 // 64 MiB

// parseWorkerUpload parses both Wrangler's multipart/form-data upload
// (metadata JSON + typed module parts) and plain JS script uploads.
func parseWorkerUpload(r *http.Request, accountID, scriptName, defaultEmail string) (store.UploadRequest, error) {
	req := store.UploadRequest{
		AccountID:   accountID,
		Name:        scriptName,
		Source:      "wrangler",
		AuthorEmail: defaultEmail,
		Annotations: map[string]string{},
	}

	ct := r.Header.Get("Content-Type")
	mediaType, params, err := mime.ParseMediaType(ct)
	if err != nil {
		// Allow plain JS uploads with missing/simple Content-Type
		body, readErr := io.ReadAll(io.LimitReader(r.Body, maxUploadBytes))
		if readErr != nil {
			return req, fmt.Errorf("read upload body: %w", readErr)
		}
		if len(body) == 0 {
			return req, fmt.Errorf("empty worker upload body")
		}
		req.Format = "esm"
		req.MainModule = "index.js"
		req.Modules = []model.Module{{
			Name:        "index.js",
			Type:        "esm",
			ContentType: "application/javascript+module",
			Content:     body,
			Text:        string(body),
		}}
		req.RawETag = hashBytes(body)
		return req, nil
	}

	// Non-multipart single script upload (e.g. direct raw JS upload)
	if !strings.HasPrefix(mediaType, "multipart/") {
		body, readErr := io.ReadAll(io.LimitReader(r.Body, maxUploadBytes))
		if readErr != nil {
			return req, fmt.Errorf("read upload body: %w", readErr)
		}
		if len(body) == 0 {
			return req, fmt.Errorf("empty worker upload body")
		}
		modType := moduleTypeFromMIME(mediaType)
		format := "esm"
		if modType == "cjs" {
			format = "sw"
		}
		req.Format = format
		req.MainModule = "index.js"
		req.Modules = []model.Module{{
			Name:        "index.js",
			Type:        modType,
			ContentType: mediaType,
			Content:     body,
			Text:        string(body),
		}}
		req.RawETag = hashBytes(body)
		return req, nil
	}

	boundary := params["boundary"]
	if boundary == "" {
		return req, fmt.Errorf("missing multipart boundary")
	}

	mr := multipart.NewReader(io.LimitReader(r.Body, maxUploadBytes), boundary)
	var rawMeta []byte
	var modules []model.Module
	hasher := sha256.New()

	for {
		part, err := mr.NextPart()
		if err == io.EOF {
			break
		}
		if err != nil {
			return req, fmt.Errorf("read multipart part: %w", err)
		}
		partBytes, err := io.ReadAll(part)
		_ = part.Close()
		if err != nil {
			return req, fmt.Errorf("read part %q: %w", part.FormName(), err)
		}
		_, _ = hasher.Write([]byte(part.FormName()))
		_, _ = hasher.Write(partBytes)

		name := part.FormName()
		if name == "metadata" {
			rawMeta = partBytes
			continue
		}

		modName := name
		if modName == "" {
			modName = part.FileName()
		}
		partCT := part.Header.Get("Content-Type")
		partMediaType, _, _ := mime.ParseMediaType(partCT)
		modType := moduleTypeFromMIME(partMediaType)
		if modType == "" {
			modType = inferModuleTypeFromName(modName)
		}

		m := model.Module{
			Name:        modName,
			Type:        modType,
			ContentType: partMediaType,
			Content:     partBytes,
		}
		if !m.IsBinary() {
			m.Text = string(partBytes)
		}
		modules = append(modules, m)
	}

	if len(rawMeta) == 0 && len(modules) == 0 {
		return req, fmt.Errorf("multipart upload contained neither metadata nor modules")
	}

	if len(rawMeta) > 0 {
		if err := parseMetadataJSON(rawMeta, &req); err != nil {
			return req, fmt.Errorf("parse metadata json: %w", err)
		}
	}

	if len(modules) == 0 {
		return req, fmt.Errorf("worker upload contained no script or module parts")
	}
	req.Modules = modules

	// Determine format & main module if not explicitly set
	if req.MainModule == "" {
		req.MainModule = modules[0].Name
	}
	if req.Format == "" {
		req.Format = "esm"
		for _, m := range modules {
			if m.Name == req.MainModule && m.Type == "cjs" {
				req.Format = "sw"
				break
			}
		}
	}

	req.RawETag = hex.EncodeToString(hasher.Sum(nil))[:32]
	return req, nil
}

// knownMetadataKeys lists standard Wrangler upload metadata keys so any additional keys
// injected via [unsafe.metadata] (such as x_workerd_operator) are preserved cleanly.
var knownMetadataKeys = map[string]bool{
	"main_module":         true,
	"body_part":           true,
	"bindings":            true,
	"compatibility_date":  true,
	"compatibility_flags": true,
	"keep_bindings":       true,
	"usage_model":         true,
	"limits":              true,
	"placement":           true,
	"logpush":             true,
	"tail_consumers":      true,
	"annotations":         true,
	"observability":       true,
	"tags":                true,
	"migrations":          true,
	"assets":              true,
	"keep_assets":         true,
	"routes":              true,
	"custom_domains":      true,
	"custom_domain":       true,
	"scaling":             true,
}

func parseMetadataJSON(raw []byte, req *store.UploadRequest) error {
	var top map[string]json.RawMessage
	if err := json.Unmarshal(raw, &top); err != nil {
		return err
	}

	if v, ok := top["main_module"]; ok {
		var s string
		if err := json.Unmarshal(v, &s); err == nil && s != "" {
			req.MainModule = s
			req.Format = "esm"
		}
	}
	if v, ok := top["body_part"]; ok {
		var s string
		if err := json.Unmarshal(v, &s); err == nil && s != "" {
			req.MainModule = s
			req.Format = "sw"
		}
	}
	if v, ok := top["compatibility_date"]; ok {
		_ = json.Unmarshal(v, &req.CompatibilityDate)
	}
	if v, ok := top["compatibility_flags"]; ok {
		_ = json.Unmarshal(v, &req.CompatibilityFlags)
	}
	if v, ok := top["keep_bindings"]; ok {
		_ = json.Unmarshal(v, &req.KeepBindings)
	}
	if v, ok := top["usage_model"]; ok {
		_ = json.Unmarshal(v, &req.UsageModel)
	}
	if v, ok := top["limits"]; ok {
		_ = json.Unmarshal(v, &req.Limits)
	}
	if v, ok := top["placement"]; ok {
		var plStr string
		if err := json.Unmarshal(v, &plStr); err == nil && plStr != "" {
			req.Placement = plStr
		} else {
			var plObj struct {
				Mode string `json:"mode"`
			}
			if err := json.Unmarshal(v, &plObj); err == nil && plObj.Mode != "" {
				req.Placement = plObj.Mode
			}
		}
	}
	if v, ok := top["scaling"]; ok {
		var sc model.IsolateScalingConfig
		if err := json.Unmarshal(v, &sc); err == nil {
			req.Scaling = &sc
		}
	}
	if v, ok := top["routes"]; ok {
		var rawRoutes []json.RawMessage
		if err := json.Unmarshal(v, &rawRoutes); err == nil {
			for _, rr := range rawRoutes {
				var patStr string
				if err := json.Unmarshal(rr, &patStr); err == nil && strings.TrimSpace(patStr) != "" {
					req.Routes = append(req.Routes, model.CustomRoute{
						WorkerName: req.Name,
						Pattern:    strings.TrimSpace(patStr),
					})
					continue
				}
				var obj struct {
					Pattern             string `json:"pattern"`
					ZoneName            string `json:"zone_name"`
					Priority            int    `json:"priority"`
					CustomDomain        bool   `json:"custom_domain"`
					TLSSecretRef        string `json:"tls_secret_ref"`
					OverrideExistingDNS bool   `json:"override_existing_dns"`
				}
				if err := json.Unmarshal(rr, &obj); err == nil && strings.TrimSpace(obj.Pattern) != "" {
					if obj.CustomDomain {
						req.CustomDomains = append(req.CustomDomains, model.CustomDomain{
							WorkerName:          req.Name,
							Hostname:            strings.TrimSpace(obj.Pattern),
							ZoneName:            obj.ZoneName,
							TLSSecretRef:        obj.TLSSecretRef,
							OverrideExistingDNS: obj.OverrideExistingDNS,
						})
					} else {
						req.Routes = append(req.Routes, model.CustomRoute{
							WorkerName:   req.Name,
							Pattern:      strings.TrimSpace(obj.Pattern),
							ZoneName:     obj.ZoneName,
							Priority:     obj.Priority,
							CustomDomain: false,
						})
					}
				}
			}
		}
	}
	if v, ok := top["custom_domains"]; ok {
		var rawDoms []json.RawMessage
		if err := json.Unmarshal(v, &rawDoms); err == nil {
			for _, rd := range rawDoms {
				var host string
				if err := json.Unmarshal(rd, &host); err == nil && strings.TrimSpace(host) != "" {
					req.CustomDomains = append(req.CustomDomains, model.CustomDomain{
						WorkerName: req.Name,
						Hostname:   strings.TrimSpace(host),
					})
					continue
				}
				var dom model.CustomDomain
				if err := json.Unmarshal(rd, &dom); err == nil && strings.TrimSpace(dom.Hostname) != "" {
					dom.WorkerName = req.Name
					req.CustomDomains = append(req.CustomDomains, dom)
				}
			}
		}
	}
	if v, ok := top["custom_domain"]; ok {
		var host string
		if err := json.Unmarshal(v, &host); err == nil && strings.TrimSpace(host) != "" {
			req.CustomDomains = append(req.CustomDomains, model.CustomDomain{
				WorkerName: req.Name,
				Hostname:   strings.TrimSpace(host),
			})
		}
	}
	if v, ok := top["logpush"]; ok {
		var b bool
		if err := json.Unmarshal(v, &b); err == nil {
			req.Logpush = &b
		}
	}
	if v, ok := top["tail_consumers"]; ok {
		_ = json.Unmarshal(v, &req.TailConsumers)
	}
	if v, ok := top["observability"]; ok {
		_ = json.Unmarshal(v, &req.Observability)
	}
	if v, ok := top["tags"]; ok {
		_ = json.Unmarshal(v, &req.Tags)
	}
	if v, ok := top["annotations"]; ok {
		_ = json.Unmarshal(v, &req.Annotations)
	}
	if v, ok := top["migrations"]; ok {
		var mig model.Migration
		if err := json.Unmarshal(v, &mig); err == nil {
			req.Migrations = &mig
		}
	}
	if v, ok := top["bindings"]; ok {
		var rawBindings []map[string]json.RawMessage
		if err := json.Unmarshal(v, &rawBindings); err != nil {
			return fmt.Errorf("parse metadata.bindings: %w", err)
		}
		req.Bindings = make([]model.Binding, 0, len(rawBindings))
		for _, rb := range rawBindings {
			req.Bindings = append(req.Bindings, parseBindingMap(rb))
		}
	}

	// Preserve all [unsafe.metadata] top-level keys (e.g. x_workerd_operator).
	unsafeMeta := make(map[string]any)
	for k, v := range top {
		if knownMetadataKeys[k] {
			continue
		}
		var val any
		if err := json.Unmarshal(v, &val); err == nil {
			unsafeMeta[k] = val
		}
	}
	if len(unsafeMeta) > 0 {
		req.UnsafeMetadata = unsafeMeta
	}
	return nil
}

// parseBindingMap converts a single Wrangler metadata.bindings[] entry into model.Binding,
// preserving standard bindings, [[services]] entrypoint+props, and ALL [[unsafe.bindings]] fields!
func parseBindingMap(rb map[string]json.RawMessage) model.Binding {
	var b model.Binding
	if v, ok := rb["name"]; ok {
		_ = json.Unmarshal(v, &b.Name)
	}
	if v, ok := rb["type"]; ok {
		_ = json.Unmarshal(v, &b.Type)
	}

	switch b.Type {
	case "plain_text", "secret_text":
		if v, ok := rb["text"]; ok {
			_ = json.Unmarshal(v, &b.Text)
		}
	case "json":
		if v, ok := rb["json"]; ok {
			b.JSON = v
		}
	case "kv_namespace":
		if v, ok := rb["namespace_id"]; ok {
			_ = json.Unmarshal(v, &b.NamespaceID)
		}
	case "service":
		if v, ok := rb["service"]; ok {
			_ = json.Unmarshal(v, &b.Service)
		}
		if v, ok := rb["environment"]; ok {
			_ = json.Unmarshal(v, &b.Environment)
		}
		if v, ok := rb["entrypoint"]; ok {
			_ = json.Unmarshal(v, &b.Entrypoint)
		}
		if v, ok := rb["props"]; ok {
			_ = json.Unmarshal(v, &b.Props)
		}
	case "r2_bucket":
		if v, ok := rb["bucket_name"]; ok {
			_ = json.Unmarshal(v, &b.BucketName)
		}
		if v, ok := rb["jurisdiction"]; ok {
			_ = json.Unmarshal(v, &b.Jurisdiction)
		}
	case "d1":
		if v, ok := rb["database_id"]; ok {
			_ = json.Unmarshal(v, &b.DatabaseID)
		}
		if v, ok := rb["database_name"]; ok {
			_ = json.Unmarshal(v, &b.DatabaseName)
		}
	case "durable_object_namespace":
		if v, ok := rb["class_name"]; ok {
			_ = json.Unmarshal(v, &b.ClassName)
		}
		if v, ok := rb["script_name"]; ok {
			_ = json.Unmarshal(v, &b.ScriptName)
		}
		if v, ok := rb["environment"]; ok {
			_ = json.Unmarshal(v, &b.Environment)
		}
		if v, ok := rb["unique_key"]; ok {
			_ = json.Unmarshal(v, &b.UniqueKey)
		}
		if v, ok := rb["enable_sql"]; ok {
			_ = json.Unmarshal(v, &b.EnableSQL)
		}
	case "queue":
		if v, ok := rb["queue_name"]; ok {
			_ = json.Unmarshal(v, &b.QueueName)
		}
		if v, ok := rb["delivery_delay"]; ok {
			var d int
			if err := json.Unmarshal(v, &d); err == nil {
				b.DeliveryDelay = &d
			}
		}
	case "analytics_engine":
		if v, ok := rb["dataset"]; ok {
			_ = json.Unmarshal(v, &b.Dataset)
		}
	case "hyperdrive":
		if v, ok := rb["id"]; ok {
			_ = json.Unmarshal(v, &b.ID)
		}
		if v, ok := rb["config"]; ok {
			_ = json.Unmarshal(v, &b.Config)
		}
	case "ratelimit":
		if v, ok := rb["namespace_id"]; ok {
			_ = json.Unmarshal(v, &b.NamespaceID)
		}
		if v, ok := rb["simple"]; ok {
			_ = json.Unmarshal(v, &b.Simple)
		}
	case "crypto_key":
		if v, ok := rb["crypto_key"]; ok {
			_ = json.Unmarshal(v, &b.CryptoKey)
		} else {
			b.CryptoKey = extractExtraConfig(rb)
		}
	case "assets":
		if v, ok := rb["directory"]; ok {
			_ = json.Unmarshal(v, &b.Directory)
		}
	case "wasm_module", "text_blob", "data_blob", "data":
		if v, ok := rb["part"]; ok {
			_ = json.Unmarshal(v, &b.Part)
		}
		if v, ok := rb["data"]; ok {
			_ = json.Unmarshal(v, &b.Data)
		}
		if v, ok := rb["text"]; ok {
			_ = json.Unmarshal(v, &b.Text)
		}
	case "version_metadata", "inherit", "secret_key":
		// Preserve any extra keys in Config if present.
		cfg := extractExtraConfig(rb)
		if len(cfg) > 0 {
			b.Config = cfg
		}
	default:
		// Custom binding (from [[unsafe.bindings]]): preserve ALL arbitrary fields in Config!
		b.Config = extractExtraConfig(rb)
	}
	return b
}

func extractExtraConfig(rb map[string]json.RawMessage) map[string]any {
	cfg := make(map[string]any)
	for k, v := range rb {
		if k == "name" || k == "type" {
			continue
		}
		var val any
		if err := json.Unmarshal(v, &val); err == nil {
			cfg[k] = val
		}
	}
	return cfg
}

func moduleTypeFromMIME(mediaType string) string {
	switch strings.ToLower(mediaType) {
	case "application/javascript+module", "text/javascript+module":
		return "esm"
	case "application/javascript", "text/javascript":
		return "cjs"
	case "application/wasm":
		return "wasm"
	case "application/octet-stream":
		return "data"
	case "text/plain":
		return "text"
	case "application/json":
		return "json"
	case "text/x-python":
		return "python"
	case "text/x-python-requirement":
		return "python_requirement"
	case "application/source-map":
		return "source_map"
	default:
		return ""
	}
}

func inferModuleTypeFromName(name string) string {
	lower := strings.ToLower(name)
	switch {
	case strings.HasSuffix(lower, ".mjs"), strings.HasSuffix(lower, ".js"):
		return "esm"
	case strings.HasSuffix(lower, ".cjs"):
		return "cjs"
	case strings.HasSuffix(lower, ".wasm"):
		return "wasm"
	case strings.HasSuffix(lower, ".json"):
		return "json"
	case strings.HasSuffix(lower, ".txt"):
		return "text"
	case strings.HasSuffix(lower, ".map"):
		return "source_map"
	default:
		return "data"
	}
}

func hashBytes(b []byte) string {
	sum := sha256.Sum256(b)
	return hex.EncodeToString(sum[:])[:32]
}
