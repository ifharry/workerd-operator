package capnpgen

import (
	"fmt"
	"strings"

	"github.com/ifharry/workerd-operator/operator/api/v1alpha1"
)

const (
	// AISearchBindingModule is the internal workerd ES module name for Cloudflare AI Search / AutoRAG.
	AISearchBindingModule = "workerd-operator:ai-search-binding"
	// AISearchBindingFile is the extension filename mounted under <BaseDir>/extensions/.
	AISearchBindingFile = "ai-search-binding.js"
)

type aiSearchBindingRenderer struct{}

func init() {
	RegisterNativeBinding(aiSearchBindingRenderer{})
}

func (aiSearchBindingRenderer) Key() string {
	return "ai_search"
}

func (aiSearchBindingRenderer) WranglerTypes() []string {
	return []string{"ai_search", "ai_search_namespace"}
}

func (aiSearchBindingRenderer) Render(ctx *RenderContext, _ int, b v1alpha1.BindingSpec) (string, error) {
	cfgMap, err := b.ConfigMap()
	if err != nil {
		return "", fmt.Errorf("capnpgen: ai_search binding %q config: %w", b.Name, err)
	}

	isNamespace := strings.EqualFold(strings.TrimSpace(b.Type), "ai_search_namespace")

	instanceName := strings.TrimSpace(b.InstanceName)
	if instanceName == "" {
		instanceName = firstNonEmptyConfigString(cfgMap, "instance_name", "instanceName", "instance")
	}
	namespace := strings.TrimSpace(b.Namespace)
	if namespace == "" {
		namespace = firstNonEmptyConfigString(cfgMap, "namespace")
	}
	if !isNamespace && instanceName == "" {
		if namespace != "" {
			instanceName = namespace
		} else {
			instanceName = b.Name
		}
	}
	if namespace == "" {
		namespace = ctx.WorkerNamespace()
	}

	ctx.RegisterExtension(AISearchBindingModule, AISearchBindingFile, []byte(AISearchBindingShimJS))

	meta := map[string]any{
		"worker":       ctx.WorkerName(),
		"namespace":    namespace,
		"bindingName":  b.Name,
		"bindingType":  b.Type,
		"isNamespace":  isNamespace,
		"instanceName": instanceName,
		"config":       cfgMap,
	}

	return ctx.RenderWrappedBinding(b.Name, AISearchBindingModule, true, meta)
}

func firstNonEmptyConfigString(m map[string]any, keys ...string) string {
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

// AISearchBindingShimJS implements the Cloudflare AI Search / AutoRAG Workers runtime API
// ("workerd-operator:ai-search-binding", internal = true):
//   - Instance binding: env.MY_SEARCH.search({...}), .aiSearch({...}), .chatCompletions({...})
//   - Namespace binding: env.AI_SEARCH.get(instanceName), .search(instanceName, {...}),
//     .aiSearch(instanceName, {...}), .chatCompletions(instanceName, {...}), .listInstances()
const AISearchBindingShimJS = `// Internal extension module: "workerd-operator:ai-search-binding" (internal = true)
export default function createAISearchBinding(innerEnv) {
  const { rpc, meta } = innerEnv;
  const defaultInstance = String(meta.instanceName || meta.bindingName || "default");

  const rpcCall = async (op, payload) => {
    const res = await rpc.fetch("http://erlang-rpc.internal/rpc/v1/native/ai_search/" + encodeURIComponent(op), {
      method: "POST",
      headers: {
        "content-type": "application/json",
        "x-worker-name": String(meta.worker || ""),
        "x-worker-namespace": String(meta.namespace || "default"),
        "x-binding-name": String(meta.bindingName || "AI_SEARCH"),
      },
      body: JSON.stringify(payload || {}),
    });

    let envelope = null;
    const rawText = await res.text();
    try {
      envelope = rawText ? JSON.parse(rawText) : null;
    } catch (_) {
      envelope = null;
    }

    if (!res.ok || !envelope || envelope.ok !== true) {
      const errObj = (envelope && envelope.error) || {};
      const msg = errObj.message || ("AI Search." + op + " failed (HTTP " + res.status + "): " + rawText);
      const err = new Error(msg);
      err.status = res.status;
      if (errObj.code) {
        err.code = errObj.code;
      }
      throw err;
    }

    return envelope.result;
  };

  const makeInstanceHandle = (instanceName) => {
    const inst = String(instanceName || defaultInstance);
    return {
      instanceName: inst,

      async search(params = {}) {
        const body = typeof params === "string" ? { query: params } : { ...(params || {}) };
        body.instance = inst;
        return rpcCall("search", body);
      },

      async aiSearch(params = {}) {
        const body = typeof params === "string" ? { query: params } : { ...(params || {}) };
        body.instance = inst;
        return rpcCall("ai_search", body);
      },

      async chatCompletions(params = {}) {
        const body = { ...(params || {}) };
        body.instance = inst;
        return rpcCall("chat_completions", body);
      },

      async indexDocument(doc = {}) {
        const body = { ...(doc || {}) };
        body.instance = inst;
        return rpcCall("index_document", body);
      },

      async deleteDocument(id) {
        const body = typeof id === "string" ? { id } : { ...(id || {}) };
        body.instance = inst;
        return rpcCall("delete_document", body);
      },
    };
  };

  const resolveArgs = (first, second) => {
    if (typeof first === "string" && second !== undefined) {
      return [first, second];
    }
    return [defaultInstance, first];
  };

  return {
    get(instanceName) {
      if (!instanceName || typeof instanceName !== "string") {
        throw new Error("AI Search.get(instanceName) requires a non-empty instance name");
      }
      return makeInstanceHandle(instanceName);
    },

    async search(first, second) {
      const [inst, params] = resolveArgs(first, second);
      return makeInstanceHandle(inst).search(params);
    },

    async aiSearch(first, second) {
      const [inst, params] = resolveArgs(first, second);
      return makeInstanceHandle(inst).aiSearch(params);
    },

    async chatCompletions(first, second) {
      const [inst, params] = resolveArgs(first, second);
      return makeInstanceHandle(inst).chatCompletions(params);
    },

    async indexDocument(first, second) {
      const [inst, doc] = resolveArgs(first, second);
      return makeInstanceHandle(inst).indexDocument(doc);
    },

    async deleteDocument(first, second) {
      if (typeof first === "string" && second !== undefined) {
        return makeInstanceHandle(first).deleteDocument(second);
      }
      return makeInstanceHandle(defaultInstance).deleteDocument(first);
    },

    async listInstances() {
      return rpcCall("list_instances", {});
    },
  };
}
`
