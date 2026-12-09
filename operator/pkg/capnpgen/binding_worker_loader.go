package capnpgen

import (
	"fmt"

	"github.com/ifharry/workerd-operator/operator/api/v1alpha1"
)

const (
	// WorkerLoaderBindingKey is the canonical Helm toggle key (bindings.worker_loader.enabled).
	WorkerLoaderBindingKey = "worker_loader"
	// WorkerLoaderBindingType is the Wrangler metadata type for [[worker_loaders]].
	WorkerLoaderBindingType = "worker_loader"
	// WorkerLoaderBindingModule is the internal workerd extension module specifier.
	WorkerLoaderBindingModule = "workerd-operator:worker_loader-binding"
	// WorkerLoaderBindingFile is the extension filename materialized under <BaseDir>/extensions/.
	WorkerLoaderBindingFile = "worker_loader-binding.js"
)

func init() {
	RegisterNativeBinding(workerLoaderBindingPlugin{})
}

type workerLoaderBindingPlugin struct{}

func (workerLoaderBindingPlugin) Key() string {
	return WorkerLoaderBindingKey
}

func (workerLoaderBindingPlugin) WranglerTypes() []string {
	return []string{WorkerLoaderBindingType}
}

func (workerLoaderBindingPlugin) Render(ctx *RenderContext, _ int, b v1alpha1.BindingSpec) (string, error) {
	cfgMap, err := b.ConfigMap()
	if err != nil {
		return "", fmt.Errorf("capnpgen: worker_loader binding %q config: %w", b.Name, err)
	}

	compatDate := DefaultCompatibilityDate
	if w := ctx.Worker(); w != nil && w.Spec.CompatibilityDate != "" {
		compatDate = w.Spec.CompatibilityDate
	}

	ctx.RegisterExtension(WorkerLoaderBindingModule, WorkerLoaderBindingFile, []byte(WorkerLoaderBindingShimJS))

	return ctx.RenderWrappedBinding(b.Name, WorkerLoaderBindingModule, true, map[string]any{
		"worker":            ctx.WorkerName(),
		"namespace":         ctx.WorkerNamespace(),
		"bindingName":       b.Name,
		"version":           ctx.ActiveVersionID(),
		"compatibilityDate": compatDate,
		"config":            cfgMap,
	})
}

// WorkerLoaderBindingShimJS implements the Cloudflare Dynamic Worker Loaders JS API
// (https://developers.cloudflare.com/dynamic-workers/api-reference/):
//   - env.LOADER.get(id, getCodeCallback) -> WorkerStub { id, getEntrypoint(name?, opts?), fetch(req, init?), evict() }
//   - env.LOADER.load(code) -> ephemeral uncached WorkerStub
//   - env.LOADER.list(opts?) / env.LOADER.evict(id)
const WorkerLoaderBindingShimJS = `// Internal extension module: "workerd-operator:worker_loader-binding" (internal = true)
export default function createWorkerLoaderBinding(innerEnv) {
  const { rpc, meta } = innerEnv;
  const baseUrl = "http://erlang-rpc.internal/rpc/v1/native/worker_loader";
  const loadedIds = new Set();

  const callNative = async (op, payload) => {
    const res = await rpc.fetch(baseUrl + "/" + encodeURIComponent(op), {
      method: "POST",
      headers: {
        "content-type": "application/json",
        "x-worker-name": String(meta.worker || ""),
        "x-worker-namespace": String(meta.namespace || "default"),
        "x-binding-name": String(meta.bindingName || "LOADER"),
      },
      body: JSON.stringify(payload || {}),
    });

    const text = await res.text();
    let envelope = null;
    try {
      envelope = text ? JSON.parse(text) : null;
    } catch (_) {
      envelope = null;
    }

    if (!res.ok || (envelope && envelope.ok === false)) {
      const code = (envelope && envelope.error && envelope.error.code) || ("http_" + res.status);
      const message =
        (envelope && envelope.error && envelope.error.message) ||
        text ||
        ("worker_loader." + op + " failed with HTTP " + res.status);
      const err = new Error("WorkerLoader(" + meta.bindingName + "." + op + "): " + message);
      err.code = code;
      err.status = res.status;
      throw err;
    }

    return envelope && "result" in envelope ? envelope.result : envelope;
  };

  const toBase64 = (bytes) => {
    let bin = "";
    for (let i = 0; i < bytes.length; i++) {
      bin += String.fromCharCode(bytes[i]);
    }
    return btoa(bin);
  };

  const fromBase64 = (b64) => {
    const bin = atob(b64);
    const out = new Uint8Array(bin.length);
    for (let i = 0; i < bin.length; i++) {
      out[i] = bin.charCodeAt(i);
    }
    return out;
  };

  const serializeRequest = async (input, init) => {
    const req = input instanceof Request ? input : new Request(input, init);
    const headers = {};
    req.headers.forEach((value, key) => {
      headers[key] = value;
    });
    let body;
    let bodyBase64;
    if (req.method !== "GET" && req.method !== "HEAD" && req.body !== null) {
      const buf = new Uint8Array(await req.arrayBuffer());
      if (buf.byteLength > 0) {
        bodyBase64 = toBase64(buf);
        try {
          body = new TextDecoder("utf-8", { fatal: true }).decode(buf);
        } catch (_) {
          body = "";
        }
      }
    }
    return {
      method: req.method,
      url: req.url,
      headers,
      body: body !== undefined ? body : "",
      bodyBase64: bodyBase64 || "",
    };
  };

  const buildResponse = (result) => {
    const status = Number((result && result.status) || 200);
    const headers = new Headers((result && result.headers) || {});
    if (status === 204 || status === 205 || status === 304) {
      return new Response(null, { status, headers });
    }
    if (result && typeof result.bodyBase64 === "string" && result.bodyBase64.length > 0) {
      return new Response(fromBase64(result.bodyBase64), { status, headers });
    }
    const body = result && result.body !== undefined && result.body !== null ? String(result.body) : "";
    return new Response(body, { status, headers });
  };

  const normalizeCode = (rawCode) => {
    if (!rawCode || typeof rawCode !== "object") {
      throw new Error("WorkerLoader getCodeCallback must return a WorkerCode object");
    }
    return {
      compatibilityDate: rawCode.compatibilityDate || meta.compatibilityDate || "2026-10-01",
      compatibilityFlags: Array.isArray(rawCode.compatibilityFlags) ? rawCode.compatibilityFlags : [],
      mainModule: rawCode.mainModule || "index.js",
      modules: rawCode.modules || {},
      env: rawCode.env || {},
      ...(Object.prototype.hasOwnProperty.call(rawCode, "globalOutbound")
        ? { globalOutbound: rawCode.globalOutbound }
        : {}),
      ...(rawCode.serviceUrl ? { serviceUrl: rawCode.serviceUrl } : {}),
      ...(rawCode.version !== undefined ? { version: rawCode.version } : {}),
      ...(rawCode.ttlMs !== undefined ? { ttlMs: rawCode.ttlMs } : {}),
    };
  };

  const makeWorkerStub = (id, getCodeCallback, isEphemeral) => {
    const idStr = String(id);
    let inflightLoad = null;

    const ensureLoaded = async (forceReload = false) => {
      if (isEphemeral) {
        return normalizeCode(
          typeof getCodeCallback === "function" ? await getCodeCallback() : getCodeCallback
        );
      }
      if (!forceReload && loadedIds.has(idStr)) {
        return null;
      }
      if (inflightLoad && !forceReload) {
        await inflightLoad;
        return null;
      }
      inflightLoad = (async () => {
        if (!forceReload) {
          const lookup = await callNative("get", { id: idStr });
          if (lookup && lookup.found) {
            loadedIds.add(idStr);
            return;
          }
        }
        if (typeof getCodeCallback !== "function") {
          return;
        }
        const rawCode = await getCodeCallback();
        const code = normalizeCode(rawCode);
        await callNative("load", { id: idStr, code });
        loadedIds.add(idStr);
      })();
      try {
        await inflightLoad;
      } finally {
        inflightLoad = null;
      }
      return null;
    };

    const invokeWithRetry = async (payloadBuilder) => {
      const inlineCode = await ensureLoaded(false);
      const basePayload = payloadBuilder(inlineCode);
      try {
        return await callNative("invoke", basePayload);
      } catch (err) {
        if (!isEphemeral && err && (err.code === "not_found" || err.status === 404) && typeof getCodeCallback === "function") {
          loadedIds.delete(idStr);
          await ensureLoaded(true);
          return await callNative("invoke", payloadBuilder(null));
        }
        throw err;
      }
    };

    const getEntrypoint = (name = "default", options = {}) => {
      const entrypointName = name ? String(name) : "default";
      const props = options && Object.prototype.hasOwnProperty.call(options, "props") ? options.props : undefined;

      const baseTarget = {
        async fetch(input, init) {
          const reqPayload = await serializeRequest(input, init);
          const result = await invokeWithRetry((inlineCode) => ({
            id: idStr,
            entrypoint: entrypointName,
            ...(props !== undefined ? { props } : {}),
            ...(isEphemeral ? { ephemeral: true } : {}),
            ...(inlineCode ? { code: inlineCode } : {}),
            request: reqPayload,
          }));
          return buildResponse(result);
        },
      };

      return new Proxy(baseTarget, {
        get(target, prop, receiver) {
          if (prop in target) {
            return Reflect.get(target, prop, receiver);
          }
          if (prop === "then" || prop === "catch" || prop === "finally" || typeof prop === "symbol") {
            return undefined;
          }
          return async (...rpcArgs) => {
            const result = await invokeWithRetry((inlineCode) => ({
              id: idStr,
              entrypoint: entrypointName,
              ...(props !== undefined ? { props } : {}),
              ...(isEphemeral ? { ephemeral: true } : {}),
              ...(inlineCode ? { code: inlineCode } : {}),
              rpcMethod: String(prop),
              rpcArgs,
            }));
            return result && "result" in result ? result.result : result;
          };
        },
      });
    };

    return {
      id: idStr,
      getEntrypoint,
      fetch(input, init) {
        return getEntrypoint("default").fetch(input, init);
      },
      async evict() {
        loadedIds.delete(idStr);
        return callNative("evict", { id: idStr });
      },
    };
  };

  return {
    get(id, getCodeCallback) {
      if (id === undefined || id === null || String(id).trim() === "") {
        throw new Error("WorkerLoader.get(id, getCodeCallback) requires a non-empty string id");
      }
      return makeWorkerStub(String(id), getCodeCallback, false);
    },
    load(code) {
      const ephemeralId = "ephemeral-" + crypto.randomUUID();
      return makeWorkerStub(ephemeralId, () => code, true);
    },
    async list(options = {}) {
      return callNative("list", options || {});
    },
    async evict(id) {
      if (typeof id === "string" && id.trim() !== "") {
        loadedIds.delete(id);
        return callNative("evict", { id });
      }
      loadedIds.clear();
      return callNative("evict", { all: true });
    },
  };
}
`
