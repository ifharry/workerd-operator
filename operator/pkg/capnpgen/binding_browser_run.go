package capnpgen

import (
	"fmt"

	"github.com/ifharry/workerd-operator/operator/api/v1alpha1"
)

const (
	// BrowserRunBindingKey is the canonical Helm/config key for Browser Run (docs/BINDINGS_MATRIX.md).
	BrowserRunBindingKey = "browser_run"
	// BrowserRunBindingModule is the internal workerd extension module name for Browser Run.
	BrowserRunBindingModule = "workerd-operator:browser-run-binding"
	// BrowserRunBindingFile is the extension filename stored under <BaseDir>/extensions/.
	BrowserRunBindingFile = "browser-run-binding.js"
)

func init() {
	RegisterNativeBinding(browserRunBindingRenderer{})
}

type browserRunBindingRenderer struct{}

func (browserRunBindingRenderer) Key() string {
	return BrowserRunBindingKey
}

func (browserRunBindingRenderer) WranglerTypes() []string {
	return []string{"browser"}
}

func (browserRunBindingRenderer) Render(ctx *RenderContext, _ int, b v1alpha1.BindingSpec) (string, error) {
	cfgMap, err := b.ConfigMap()
	if err != nil {
		return "", fmt.Errorf("capnpgen: browser_run binding %q config: %w", b.Name, err)
	}
	ctx.RegisterExtension(BrowserRunBindingModule, BrowserRunBindingFile, []byte(BrowserRunBindingShimJS))
	return ctx.RenderWrappedBinding(b.Name, BrowserRunBindingModule, true, map[string]any{
		"bindingName": b.Name,
		"bindingType": b.Type,
		"worker":      ctx.WorkerName(),
		"namespace":   ctx.WorkerNamespace(),
		"config":      cfgMap,
	})
}

// BrowserRunBindingShimJS implements the Cloudflare Workers Browser Rendering / Browser Run JS API
// (env.BROWSER) over the Erlang RPC native binding endpoint (/rpc/v1/native/browser_run/:op).
const BrowserRunBindingShimJS = `// Internal extension module: "workerd-operator:browser-run-binding" (internal = true)
export default function createBrowserRunBinding(innerEnv) {
  const { rpc, meta } = innerEnv;
  const baseUrl = "http://erlang-rpc.internal/rpc/v1/native/browser_run";

  const bytesToBase64 = (bytes) => {
    const view = bytes instanceof Uint8Array ? bytes : new Uint8Array(bytes);
    let binary = "";
    const chunkSize = 0x8000;
    for (let i = 0; i < view.length; i += chunkSize) {
      binary += String.fromCharCode.apply(null, view.subarray(i, i + chunkSize));
    }
    return btoa(binary);
  };

  const base64ToBytes = (b64) => {
    const binary = atob(b64);
    const out = new Uint8Array(binary.length);
    for (let i = 0; i < binary.length; i++) {
      out[i] = binary.charCodeAt(i);
    }
    return out;
  };

  const callRPC = async (op, payload = {}) => {
    const res = await rpc.fetch(baseUrl + "/" + encodeURIComponent(op), {
      method: "POST",
      headers: {
        "content-type": "application/json",
        "x-worker-name": String(meta.worker || ""),
        "x-worker-namespace": String(meta.namespace || "default"),
        "x-binding-name": String(meta.bindingName || "BROWSER"),
      },
      body: JSON.stringify(payload || {}),
    });

    let envelope = null;
    let rawText = "";
    try {
      rawText = await res.text();
      envelope = rawText ? JSON.parse(rawText) : null;
    } catch (_) {
      envelope = null;
    }

    if (!res.ok || !envelope || envelope.ok !== true) {
      const code = (envelope && envelope.error && envelope.error.code) || "browser_run_error";
      const msg =
        (envelope && envelope.error && envelope.error.message) ||
        "BrowserRun(" + op + ") HTTP " + res.status + (rawText ? ": " + rawText : "");
      const err = new Error(msg);
      err.code = code;
      err.status = res.status;
      throw err;
    }
    return envelope.result;
  };

  const unwrapQuickAction = (result) => {
    if (!result || typeof result !== "object") {
      return result;
    }
    if (result.encoding === "base64" && typeof result.data_base64 === "string") {
      return base64ToBytes(result.data_base64);
    }
    if (result.encoding === "json" && "data" in result) {
      return result.data;
    }
    if (typeof result.content === "string") {
      return result.content;
    }
    if (typeof result.text === "string") {
      return result.text;
    }
    if ("data" in result) {
      return result.data;
    }
    return result;
  };

  const quickAction = async (action, options = {}) => {
    const res = await callRPC("quick_action", {
      action: String(action),
      options: options || {},
    });
    return unwrapQuickAction(res);
  };

  return {
    async fetch(input, init) {
      let url = "/";
      let method = "GET";
      const headers = {};
      let body;
      let bodyBase64;

      if (input instanceof Request) {
        url = input.url;
        method = (init && init.method) || input.method || "GET";
        const merged = new Headers(input.headers);
        if (init && init.headers) {
          new Headers(init.headers).forEach((v, k) => merged.set(k, v));
        }
        merged.forEach((v, k) => {
          headers[k] = v;
        });
        const upperMethod = method.toUpperCase();
        if (upperMethod !== "GET" && upperMethod !== "HEAD") {
          const srcBody = init && init.body !== undefined ? init.body : input.body;
          if (srcBody !== null && srcBody !== undefined) {
            if (typeof srcBody === "string") {
              body = srcBody;
            } else {
              const buf = await new Response(srcBody).arrayBuffer();
              bodyBase64 = bytesToBase64(buf);
            }
          }
        }
      } else {
        url = input instanceof URL ? input.toString() : String(input || "/");
        method = (init && init.method) || "GET";
        if (init && init.headers) {
          new Headers(init.headers).forEach((v, k) => {
            headers[k] = v;
          });
        }
        const upperMethod = method.toUpperCase();
        if (init && init.body !== null && init.body !== undefined && upperMethod !== "GET" && upperMethod !== "HEAD") {
          if (typeof init.body === "string") {
            body = init.body;
          } else if (init.body instanceof ArrayBuffer || ArrayBuffer.isView(init.body)) {
            const view = init.body instanceof ArrayBuffer
              ? new Uint8Array(init.body)
              : new Uint8Array(init.body.buffer, init.body.byteOffset, init.body.byteLength);
            bodyBase64 = bytesToBase64(view);
          } else {
            const buf = await new Response(init.body).arrayBuffer();
            bodyBase64 = bytesToBase64(buf);
          }
        }
      }

      const payload = { url, method: method.toUpperCase(), headers };
      if (bodyBase64 !== undefined) {
        payload.body_base64 = bodyBase64;
      } else if (body !== undefined) {
        payload.body = body;
      }

      const result = await callRPC("fetch", payload);
      const status = Number((result && result.status) || 200);
      const respHeaders = new Headers();
      if (result && result.headers && typeof result.headers === "object") {
        for (const [k, v] of Object.entries(result.headers)) {
          const lk = k.toLowerCase();
          if (lk !== "content-length" && lk !== "transfer-encoding") {
            respHeaders.set(k, String(v));
          }
        }
      }

      if (status === 204 || status === 205 || status === 304) {
        return new Response(null, { status, headers: respHeaders });
      }
      if (result && typeof result.body_base64 === "string") {
        return new Response(base64ToBytes(result.body_base64), { status, headers: respHeaders });
      }
      return new Response((result && result.body) || "", { status, headers: respHeaders });
    },

    quickAction,

    async screenshot(options = {}) {
      return quickAction("screenshot", options);
    },

    async pdf(options = {}) {
      return quickAction("pdf", options);
    },

    async content(options = {}) {
      return quickAction("content", options);
    },

    async scrape(options = {}) {
      return quickAction("scrape", options);
    },

    async markdown(options = {}) {
      return quickAction("markdown", options);
    },

    async json(options = {}) {
      return quickAction("json", options);
    },

    async links(options = {}) {
      return quickAction("links", options);
    },

    async acquireSession(options = {}) {
      return callRPC("acquire_session", options || {});
    },

    async sessions() {
      const res = await callRPC("sessions", {});
      return res && Array.isArray(res.sessions) ? res.sessions : res;
    },

    async limits() {
      return callRPC("limits", {});
    },
  };
}
`
