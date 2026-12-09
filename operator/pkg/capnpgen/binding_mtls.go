package capnpgen

import (
	"fmt"
	"strings"

	"github.com/ifharry/workerd-operator/operator/api/v1alpha1"
)

const (
	// MTLSBindingModule is the internal ES module name for the Cloudflare mTLS Certificates binding shim.
	MTLSBindingModule = "workerd-operator:mtls-binding"
	// MTLSBindingFile is the extension filename mounted under <BaseDir>/extensions/.
	MTLSBindingFile = "mtls-binding.js"
)

// MTLSBindingShimJS implements Cloudflare Workers' [[mtls_certificates]] Fetcher binding API:
//
//	const res = await env.MTLS_CERT.fetch(input, init);
//
// Every outbound request is proxied through Erlang workerd_rpc (POST /rpc/v1/native/mtls/fetch),
// which performs a real mutual-TLS handshake using the configured client X.509 certificate and
// private key via Erlang/OTP ssl + httpc.
const MTLSBindingShimJS = `// Internal extension module: "workerd-operator:mtls-binding" (internal = true)
export default function createMTLSBinding(innerEnv) {
  const { rpc, meta } = innerEnv;
  const endpoint = "http://erlang-rpc.internal/rpc/v1/native/mtls/fetch";

  const bytesToBase64 = (bytes) => {
    let binary = "";
    const chunkSize = 0x8000;
    for (let i = 0; i < bytes.length; i += chunkSize) {
      binary += String.fromCharCode(...bytes.subarray(i, i + chunkSize));
    }
    return btoa(binary);
  };

  const base64ToBytes = (b64) => {
    if (!b64) return new Uint8Array(0);
    const binary = atob(b64);
    const out = new Uint8Array(binary.length);
    for (let i = 0; i < binary.length; i++) {
      out[i] = binary.charCodeAt(i);
    }
    return out;
  };

  const isNullBodyStatus = (status) =>
    status === 101 || status === 204 || status === 205 || status === 304;

  return {
    async fetch(input, init) {
      const req = input instanceof Request && init === undefined
        ? input
        : new Request(input, init);

      const url = req.url;
      if (!url || !url.toLowerCase().startsWith("https://")) {
        throw new TypeError("mTLS fetch requires an https:// URL");
      }

      const headers = [];
      for (const [k, v] of req.headers.entries()) {
        headers.push([k, v]);
      }

      const method = (req.method || "GET").toUpperCase();
      let bodyBase64 = null;
      if (method !== "GET" && method !== "HEAD" && req.body !== null) {
        const buf = await req.arrayBuffer();
        if (buf.byteLength > 0) {
          bodyBase64 = bytesToBase64(new Uint8Array(buf));
        }
      }

      const payload = {
        certificate_id: meta.certificateId || meta.bindingName || "",
        url,
        method,
        headers,
        redirect: (init && init.redirect) || req.redirect || "follow",
      };
      if (bodyBase64 !== null) {
        payload.body = bodyBase64;
        payload.body_encoding = "base64";
      }
      if (typeof meta.timeoutMs === "number" && meta.timeoutMs > 0) {
        payload.timeout_ms = meta.timeoutMs;
      }
      if (typeof meta.verifyPeer === "boolean") {
        payload.verify_peer = meta.verifyPeer;
      }

      const res = await rpc.fetch(endpoint, {
        method: "POST",
        headers: {
          "content-type": "application/json",
          "x-worker-name": String(meta.worker || ""),
          "x-worker-namespace": String(meta.namespace || ""),
          "x-binding-name": String(meta.bindingName || ""),
        },
        body: JSON.stringify(payload),
      });

      const rawText = await res.text();
      let envelope = null;
      try {
        envelope = rawText ? JSON.parse(rawText) : null;
      } catch (_) {
        envelope = null;
      }

      if (!res.ok || !envelope || envelope.ok !== true) {
        const errInfo = (envelope && envelope.error) || {};
        const msg =
          errInfo.message ||
          ("mTLS(" + (meta.certificateId || meta.bindingName) + ") RPC HTTP " + res.status + ": " + rawText);
        const err = new Error(msg);
        if (errInfo.code) {
          err.code = errInfo.code;
        }
        err.status = res.status;
        throw err;
      }

      const result = envelope.result || {};
      const status = Number(result.status || 200);
      const statusText = String(result.status_text || "");
      const respHeaders = new Headers();
      if (Array.isArray(result.headers)) {
        for (const pair of result.headers) {
          if (Array.isArray(pair) && pair.length >= 2) {
            respHeaders.append(String(pair[0]), String(pair[1]));
          }
        }
      } else if (result.headers && typeof result.headers === "object") {
        for (const [k, v] of Object.entries(result.headers)) {
          respHeaders.set(k, String(v));
        }
      }

      if (isNullBodyStatus(status) || method === "HEAD") {
        return new Response(null, { status, statusText, headers: respHeaders });
      }
      const respBytes = base64ToBytes(result.body_base64 || "");
      return new Response(respBytes, { status, statusText, headers: respHeaders });
    },
  };
}
`

type mtlsBindingRenderer struct{}

func init() {
	RegisterNativeBinding(mtlsBindingRenderer{})
}

func (mtlsBindingRenderer) Key() string {
	return "mtls"
}

func (mtlsBindingRenderer) WranglerTypes() []string {
	return []string{"mtls_certificate"}
}

func (mtlsBindingRenderer) Render(ctx *RenderContext, _ int, b v1alpha1.BindingSpec) (string, error) {
	if ctx.RPCHTTPAddress() == "" {
		return "", fmt.Errorf("capnpgen: mtls_certificate binding %q requires RPCHTTPAddress", b.Name)
	}

	cfgMap, err := b.ConfigMap()
	if err != nil {
		return "", fmt.Errorf("capnpgen: mtls_certificate binding %q config: %w", b.Name, err)
	}

	certID := strings.TrimSpace(b.CertificateID)
	if certID == "" {
		if raw, ok := cfgMap["certificate_id"].(string); ok && strings.TrimSpace(raw) != "" {
			certID = strings.TrimSpace(raw)
		} else if raw, ok := cfgMap["certificateId"].(string); ok && strings.TrimSpace(raw) != "" {
			certID = strings.TrimSpace(raw)
		}
	}
	if certID == "" {
		certID = b.Name
	}

	ctx.RegisterExtension(MTLSBindingModule, MTLSBindingFile, []byte(MTLSBindingShimJS))

	meta := map[string]any{
		"worker":        ctx.WorkerName(),
		"namespace":     ctx.WorkerNamespace(),
		"bindingName":   b.Name,
		"certificateId": certID,
	}
	if v, ok := cfgMap["verify_peer"].(bool); ok {
		meta["verifyPeer"] = v
	} else if v, ok := cfgMap["verifyPeer"].(bool); ok {
		meta["verifyPeer"] = v
	}
	if v, ok := cfgMap["timeout_ms"].(float64); ok && v > 0 {
		meta["timeoutMs"] = int(v)
	} else if v, ok := cfgMap["timeoutMs"].(float64); ok && v > 0 {
		meta["timeoutMs"] = int(v)
	}

	return ctx.RenderWrappedBinding(b.Name, MTLSBindingModule, true, meta)
}
