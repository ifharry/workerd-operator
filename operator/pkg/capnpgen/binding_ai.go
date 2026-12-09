package capnpgen

import (
	"fmt"

	"github.com/ifharry/workerd-operator/operator/api/v1alpha1"
)

const (
	// AIBindingModule is the internal workerd extension module specifier for Cloudflare Workers AI ([ai]).
	AIBindingModule = "workerd-operator:ai-binding"
	// AIBindingFile is the extension filename stored under <BaseDir>/extensions/.
	AIBindingFile = "ai-binding.js"
)

type aiBindingRenderer struct{}

func init() {
	RegisterNativeBinding(aiBindingRenderer{})
}

func (aiBindingRenderer) Key() string {
	return "ai"
}

func (aiBindingRenderer) WranglerTypes() []string {
	return []string{"ai"}
}

func (aiBindingRenderer) Render(ctx *RenderContext, _ int, b v1alpha1.BindingSpec) (string, error) {
	cfgMap, err := b.ConfigMap()
	if err != nil {
		return "", fmt.Errorf("capnpgen: ai binding %q config: %w", b.Name, err)
	}
	ctx.RegisterExtension(AIBindingModule, AIBindingFile, []byte(AIBindingShimJS))
	return ctx.RenderWrappedBinding(b.Name, AIBindingModule, true, map[string]any{
		"worker":      ctx.WorkerName(),
		"namespace":   ctx.WorkerNamespace(),
		"bindingName": b.Name,
		"config":      cfgMap,
	})
}

// AIBindingShimJS implements the official Cloudflare Workers AI JS API (env.AI.run, env.AI.models,
// env.AI.gateway) forwarding requests to Erlang RPC /rpc/v1/native/ai/:op.
const AIBindingShimJS = `// Internal extension module: "workerd-operator:ai-binding" (internal = true)
export default function createAIBinding(innerEnv) {
  const { rpc, meta } = innerEnv;
  const baseUrl = "http://erlang-rpc.internal/rpc/v1/native/ai";

  const callRPC = async (op, payload) => {
    const res = await rpc.fetch(baseUrl + "/" + encodeURIComponent(op), {
      method: "POST",
      headers: {
        "content-type": "application/json",
        "x-worker-name": String((meta && meta.worker) || ""),
        "x-binding-name": String((meta && meta.bindingName) || "AI"),
      },
      body: JSON.stringify(payload || {}),
    });

    let envelope = null;
    const rawText = await res.text();
    if (rawText) {
      try {
        envelope = JSON.parse(rawText);
      } catch (_) {
        envelope = null;
      }
    }

    if (!res.ok || (envelope && envelope.ok === false)) {
      const code =
        (envelope && envelope.error && envelope.error.code) ||
        (res.status === 412 ? "downstream_not_configured" : "ai_rpc_error");
      const message =
        (envelope && envelope.error && envelope.error.message) ||
        ("AI." + op + " failed (HTTP " + res.status + "): " + rawText);
      const err = new Error(message);
      err.code = code;
      err.status = res.status;
      throw err;
    }

    return envelope && "result" in envelope ? envelope.result : envelope;
  };

  return {
    async run(model, inputs = {}, options = {}) {
      if (typeof model !== "string" || model.trim() === "") {
        throw new TypeError("AI.run(model, inputs, options): model must be a non-empty string");
      }
      const opts = options && typeof options === "object" ? { ...options } : {};
      if (!opts.gateway && meta && meta.config && meta.config.gateway) {
        opts.gateway = meta.config.gateway;
      }
      const result = await callRPC("run", {
        model: model.trim(),
        inputs: inputs && typeof inputs === "object" ? inputs : {},
        options: opts,
        worker: meta && meta.worker,
        namespace: meta && meta.namespace,
        binding_name: meta && meta.bindingName,
      });
      if (opts.returnRawResponse === true) {
        return new Response(JSON.stringify(result), {
          status: 200,
          headers: { "content-type": "application/json" },
        });
      }
      return result;
    },

    async models(params = {}) {
      const result = await callRPC("models", params && typeof params === "object" ? params : {});
      if (result && Array.isArray(result.models)) {
        return result.models;
      }
      return result;
    },

    gateway(gatewayId) {
      if (typeof gatewayId !== "string" || gatewayId.trim() === "") {
        throw new TypeError("AI.gateway(gatewayId): gatewayId must be a non-empty string");
      }
      const gwId = gatewayId.trim();
      const accountOrNs = (meta && meta.namespace) || "default";
      const customBase = meta && meta.config && typeof meta.config.gatewayBaseUrl === "string"
        ? meta.config.gatewayBaseUrl.replace(/\/+$/, "")
        : "";
      return {
        async getLog(id) {
          return callRPC("gateway_log", {
            action: "get",
            gateway_id: gwId,
            log_id: String(id),
          });
        },
        async patchLog(id, data = {}) {
          return callRPC("gateway_log", {
            action: "patch",
            gateway_id: gwId,
            log_id: String(id),
            data: data && typeof data === "object" ? data : {},
          });
        },
        async listLogs() {
          return callRPC("gateway_log", {
            action: "list",
            gateway_id: gwId,
          });
        },
        async getUrl(provider) {
          const base = customBase || ("https://gateway.ai.cloudflare.com/v1/" + encodeURIComponent(accountOrNs) + "/" + encodeURIComponent(gwId));
          if (provider && String(provider).trim() !== "") {
            return base + "/" + encodeURIComponent(String(provider).trim());
          }
          return base;
        },
      };
    },
  };
}
`
