package capnpgen

import (
	"fmt"
	"strings"

	"github.com/ifharry/workerd-operator/operator/api/v1alpha1"
)

const (
	// SecretsStoreBindingModule is the internal ES module specifier for the Secrets Store binding shim.
	SecretsStoreBindingModule = "workerd-operator:secrets_store-binding"
	// SecretsStoreBindingFile is the extension filename mounted under <BaseDir>/extensions/.
	SecretsStoreBindingFile = "secrets-store-binding.js"
)

// SecretsStoreBindingShimJS implements the Cloudflare Workers Secrets Store binding JS API
// (https://developers.cloudflare.com/secrets-store/integrations/workers/):
//
//	const value = await env.MY_SECRET.get(); // Promise<string>
//
// Dispatches live secret retrieval to the Erlang RPC bridge at
// POST /rpc/v1/native/secrets_store/get.
const SecretsStoreBindingShimJS = `// Internal extension module: "workerd-operator:secrets_store-binding" (internal = true)
export default function createSecretsStoreBinding(innerEnv) {
  const { rpc, meta } = innerEnv;

  const callNative = async (op, payload) => {
    const res = await rpc.fetch(
      "http://erlang-rpc.internal/rpc/v1/native/secrets_store/" + encodeURIComponent(op),
      {
        method: "POST",
        headers: {
          "content-type": "application/json",
          "x-worker-name": String(meta.worker || ""),
          "x-worker-namespace": String(meta.namespace || "default"),
          "x-binding-name": String(meta.bindingName || ""),
        },
        body: JSON.stringify(payload || {}),
      }
    );

    let envelope = null;
    let rawText = "";
    try {
      rawText = await res.text();
      envelope = rawText ? JSON.parse(rawText) : null;
    } catch (_) {
      envelope = null;
    }

    if (!res.ok || !envelope || envelope.ok !== true) {
      const code = (envelope && envelope.error && envelope.error.code) || ("http_" + res.status);
      const msg =
        (envelope && envelope.error && envelope.error.message) ||
        rawText ||
        ("SecretsStore." + op + " failed with HTTP " + res.status);
      const err = new Error("SecretsStore(" + (meta.secretName || meta.bindingName) + "): " + msg);
      err.code = code;
      err.status = res.status;
      throw err;
    }
    return envelope.result;
  };

  return {
    async get() {
      const payload = {
        store_id: meta.storeId || "",
        secret_name: meta.secretName || meta.bindingName || "",
      };
      if (meta.key) payload.key = meta.key;
      if (meta.mount) payload.mount = meta.mount;
      if (meta.k8sNamespace) payload.namespace = meta.k8sNamespace;

      const result = await callNative("get", payload);
      if (result && typeof result.value === "string") {
        return result.value;
      }
      if (typeof result === "string") {
        return result;
      }
      throw new Error(
        "SecretsStore(" + (meta.secretName || meta.bindingName) + "): secret value missing in RPC response"
      );
    },
  };
}
`

type secretsStoreBindingRenderer struct{}

func init() {
	RegisterNativeBinding(secretsStoreBindingRenderer{})
}

func (secretsStoreBindingRenderer) Key() string {
	return "secrets_store"
}

func (secretsStoreBindingRenderer) WranglerTypes() []string {
	return []string{"secrets_store_secret"}
}

func (secretsStoreBindingRenderer) Render(ctx *RenderContext, _ int, b v1alpha1.BindingSpec) (string, error) {
	cfgMap, err := b.ConfigMap()
	if err != nil {
		return "", fmt.Errorf("capnpgen: secrets_store_secret binding %q config: %w", b.Name, err)
	}

	storeID := strings.TrimSpace(b.StoreID)
	if storeID == "" {
		storeID = firstConfigString(cfgMap, "store_id", "storeId", "store")
	}

	secretName := strings.TrimSpace(b.SecretName)
	if secretName == "" {
		secretName = firstConfigString(cfgMap, "secret_name", "secretName", "name")
	}
	if secretName == "" {
		secretName = b.Name
	}

	meta := map[string]any{
		"worker":      ctx.WorkerName(),
		"namespace":   ctx.WorkerNamespace(),
		"bindingName": b.Name,
		"storeId":     storeID,
		"secretName":  secretName,
	}
	if fieldKey := firstConfigString(cfgMap, "key", "field"); fieldKey != "" {
		meta["key"] = fieldKey
	}
	if mount := firstConfigString(cfgMap, "mount"); mount != "" {
		meta["mount"] = mount
	}
	if k8sNs := firstConfigString(cfgMap, "namespace", "k8sNamespace"); k8sNs != "" {
		meta["k8sNamespace"] = k8sNs
	}

	ctx.RegisterExtension(SecretsStoreBindingModule, SecretsStoreBindingFile, []byte(SecretsStoreBindingShimJS))
	return ctx.RenderWrappedBinding(b.Name, SecretsStoreBindingModule, true, meta)
}

func firstConfigString(cfg map[string]any, keys ...string) string {
	for _, k := range keys {
		if raw, ok := cfg[k]; ok && raw != nil {
			if s, ok := raw.(string); ok {
				if trimmed := strings.TrimSpace(s); trimmed != "" {
					return trimmed
				}
			}
		}
	}
	return ""
}
