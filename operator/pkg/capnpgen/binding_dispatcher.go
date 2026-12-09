package capnpgen

import (
	"fmt"
	"strings"

	"github.com/ifharry/workerd-operator/operator/api/v1alpha1"
)

const (
	// DispatcherBindingKey is the canonical Helm/config key (bindings.dispatcher.enabled).
	DispatcherBindingKey = "dispatcher"
	// BindingTypeDispatchNamespace is the official Wrangler metadata binding type for [[dispatch_namespaces]].
	BindingTypeDispatchNamespace = "dispatch_namespace"
	// DispatcherBindingModule is the internal ES module name registered in workerd config.capnp.
	DispatcherBindingModule = "workerd-operator:dispatcher-binding"
	// DispatcherBindingFile is the extension filename materialized under <BaseDir>/extensions/.
	DispatcherBindingFile = "dispatcher-binding.js"
)

type dispatcherBindingRenderer struct{}

func init() {
	RegisterNativeBinding(dispatcherBindingRenderer{})
}

func (dispatcherBindingRenderer) Key() string {
	return DispatcherBindingKey
}

func (dispatcherBindingRenderer) WranglerTypes() []string {
	return []string{BindingTypeDispatchNamespace}
}

func (dispatcherBindingRenderer) Render(ctx *RenderContext, _ int, b v1alpha1.BindingSpec) (string, error) {
	cfg, err := b.ConfigMap()
	if err != nil {
		return "", fmt.Errorf("capnpgen: decode config for dispatcher binding %q: %w", b.Name, err)
	}

	dispatchNS := resolveDispatchNamespace(b, cfg)
	ctx.RegisterExtension(DispatcherBindingModule, DispatcherBindingFile, []byte(DispatcherBindingShimJS))

	meta := map[string]any{
		"worker":            ctx.WorkerName(),
		"namespace":         ctx.WorkerNamespace(),
		"bindingName":       b.Name,
		"bindingType":       b.Type,
		"dispatchNamespace": dispatchNS,
	}
	if outbound, ok := cfg["outbound"]; ok && outbound != nil {
		meta["outbound"] = outbound
	}
	if limits, ok := cfg["limits"]; ok && limits != nil {
		meta["limits"] = limits
	}

	return ctx.RenderWrappedBinding(b.Name, DispatcherBindingModule, true, meta)
}

func resolveDispatchNamespace(b v1alpha1.BindingSpec, cfg map[string]any) string {
	if ns := strings.TrimSpace(b.Namespace); ns != "" {
		return ns
	}
	if ns := strings.TrimSpace(b.NamespaceID); ns != "" {
		return ns
	}
	if raw, ok := cfg["namespace"].(string); ok {
		if ns := strings.TrimSpace(raw); ns != "" {
			return ns
		}
	}
	if name := strings.TrimSpace(b.Name); name != "" {
		return name
	}
	return "default"
}

// DispatcherBindingShimJS implements the Cloudflare Workers for Platforms Dispatcher binding
// ("workerd-operator:dispatcher-binding", internal = true):
//
//	const userWorker = env.DISPATCHER.get(scriptName, args?, options?);
//	const response = await userWorker.fetch(requestOrUrl, init?);
//
// Requests are proxied through Erlang workerd_binding_dispatcher at
// /rpc/v1/native/dispatcher/proxy/:namespace/:script/* with dispatch context headers.
const DispatcherBindingShimJS = `// Internal extension module: "workerd-operator:dispatcher-binding" (internal = true)
export default function createDispatcherBinding(innerEnv) {
  const { rpc, meta } = innerEnv;
  const dispatchNamespace = String(
    (meta && (meta.dispatchNamespace || meta.namespace)) || "default"
  );

  const encodeBase64JSON = (value) => {
    const json = JSON.stringify(value);
    const bytes = new TextEncoder().encode(json);
    let binary = "";
    for (let i = 0; i < bytes.length; i++) {
      binary += String.fromCharCode(bytes[i]);
    }
    return btoa(binary);
  };

  const normalizeTargetUrl = (input) => {
    if (input instanceof Request) {
      return input.url;
    }
    const raw = String(input || "/");
    if (raw.startsWith("http://") || raw.startsWith("https://")) {
      return raw;
    }
    if (raw.startsWith("/")) {
      return "https://dispatch.internal" + raw;
    }
    return "https://dispatch.internal/" + raw;
  };

  return {
    get(scriptName, args, options) {
      const targetScript = String(scriptName || "").trim();
      if (!targetScript) {
        throw new Error("Dispatcher.get(scriptName): scriptName must be a non-empty string");
      }

      const callArgs = args && typeof args === "object" ? args : undefined;
      const callOpts = options && typeof options === "object" ? options : {};
      const props =
        callOpts.props !== undefined
          ? callOpts.props
          : callArgs && callArgs.props !== undefined
            ? callArgs.props
            : undefined;
      const limits = callOpts.limits || (meta && meta.limits) || undefined;
      const outbound = callOpts.outbound || (meta && meta.outbound) || undefined;

      return {
        scriptName: targetScript,
        namespace: dispatchNamespace,
        async fetch(input, init) {
          const req =
            input instanceof Request
              ? init
                ? new Request(input, init)
                : input
              : new Request(normalizeTargetUrl(input), init);

          let parsedUrl;
          try {
            parsedUrl = new URL(req.url);
          } catch (_) {
            parsedUrl = new URL("https://dispatch.internal/");
          }

          const headers = new Headers(req.headers);
          headers.set("x-worker-name", String((meta && meta.worker) || ""));
          headers.set("x-worker-namespace", String((meta && meta.namespace) || "default"));
          headers.set("x-binding-name", String((meta && meta.bindingName) || "DISPATCHER"));
          headers.set("x-workerd-dispatch-namespace", dispatchNamespace);
          headers.set("x-workerd-dispatch-script", targetScript);
          headers.set("x-workerd-dispatch-target-url", req.url);

          if (props !== undefined) {
            headers.set("x-workerd-props", encodeBase64JSON(props));
          }
          if (callArgs !== undefined) {
            headers.set("x-workerd-dispatch-args", encodeBase64JSON(callArgs));
          }
          if (limits && typeof limits === "object") {
            headers.set("x-workerd-dispatch-limits", JSON.stringify(limits));
            if (limits.cpuMs !== undefined) {
              headers.set("x-workerd-limit-cpu-ms", String(limits.cpuMs));
            }
            if (limits.subRequests !== undefined) {
              headers.set("x-workerd-limit-subrequests", String(limits.subRequests));
            }
          }
          if (outbound !== undefined) {
            headers.set("x-workerd-dispatch-outbound", JSON.stringify(outbound));
          }

          const pathSuffix = parsedUrl.pathname === "/" ? "" : parsedUrl.pathname;
          const proxyUrl =
            "http://erlang-rpc.internal/rpc/v1/native/dispatcher/proxy/" +
            encodeURIComponent(dispatchNamespace) +
            "/" +
            encodeURIComponent(targetScript) +
            pathSuffix +
            parsedUrl.search;

          const method = (req.method || "GET").toUpperCase();
          const hasBody = method !== "GET" && method !== "HEAD";
          const res = await rpc.fetch(proxyUrl, {
            method,
            headers,
            body: hasBody ? req.body : undefined,
          });

          const dispatchErr = res.headers.get("x-workerd-dispatch-error");
          if (dispatchErr) {
            let msg = "Dispatcher error (" + dispatchErr + ") for script '" + targetScript + "'";
            try {
              const payload = await res.json();
              if (payload && payload.error && payload.error.message) {
                msg = payload.error.message;
              }
            } catch (_) {}
            const err = new Error(msg);
            err.code = dispatchErr;
            throw err;
          }

          if (res.status === 403) {
            const ct = (res.headers.get("content-type") || "").toLowerCase();
            if (ct.includes("application/json")) {
              try {
                const payload = await res.clone().json();
                if (
                  payload &&
                  payload.ok === false &&
                  payload.error &&
                  payload.error.code === "binding_disabled"
                ) {
                  const err = new Error(
                    payload.error.message || "Dispatcher binding is disabled"
                  );
                  err.code = "binding_disabled";
                  throw err;
                }
              } catch (e) {
                if (e && e.code === "binding_disabled") {
                  throw e;
                }
              }
            }
          }

          return res;
        },
      };
    },
  };
}
`
