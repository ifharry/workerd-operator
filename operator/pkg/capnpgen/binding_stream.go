package capnpgen

import (
	"fmt"

	"github.com/ifharry/workerd-operator/operator/api/v1alpha1"
)

const (
	// StreamBindingKey is the canonical Helm toggle key (bindings.stream.enabled).
	StreamBindingKey = "stream"
	// StreamBindingModule is the internal workerd ES module name for Cloudflare Stream.
	StreamBindingModule = "workerd-operator:stream-binding"
	// StreamBindingFile is the extension filename stored under <BaseDir>/extensions/.
	StreamBindingFile = "stream-binding.js"
)

func init() {
	RegisterNativeBinding(streamBindingRenderer{})
}

type streamBindingRenderer struct{}

func (streamBindingRenderer) Key() string { return StreamBindingKey }

func (streamBindingRenderer) WranglerTypes() []string { return []string{"stream"} }

func (streamBindingRenderer) Render(ctx *RenderContext, _ int, b v1alpha1.BindingSpec) (string, error) {
	cfgMap, err := b.ConfigMap()
	if err != nil {
		return "", fmt.Errorf("capnpgen: stream binding %q config: %w", b.Name, err)
	}
	ctx.RegisterExtension(StreamBindingModule, StreamBindingFile, []byte(StreamBindingShimJS))
	return ctx.RenderWrappedBinding(b.Name, StreamBindingModule, true, map[string]any{
		"worker":      ctx.WorkerName(),
		"namespace":   ctx.WorkerNamespace(),
		"bindingName": b.Name,
		"bindingType": b.Type,
		"config":      cfgMap,
	})
}

// StreamBindingShimJS implements the Cloudflare Workers Stream binding API (`env.STREAM`)
// proxied through Erlang workerd_binding_stream (`POST /rpc/v1/native/stream/:op`).
const StreamBindingShimJS = `// Internal extension module: "workerd-operator:stream-binding" (internal = true)
export default function createStreamBinding(innerEnv) {
  const { rpc, meta } = innerEnv;
  const baseUrl = "http://erlang-rpc.internal/rpc/v1/native/stream/";

  const callStream = async (op, payload = {}) => {
    const res = await rpc.fetch(baseUrl + encodeURIComponent(op), {
      method: "POST",
      headers: {
        "content-type": "application/json",
        "x-worker-name": String(meta.worker || ""),
        "x-worker-namespace": String(meta.namespace || "default"),
        "x-binding-name": String(meta.bindingName || "STREAM"),
      },
      body: JSON.stringify(payload || {}),
    });

    let envelope = null;
    try {
      envelope = await res.json();
    } catch (_) {
      envelope = null;
    }

    if (!res.ok || !envelope || envelope.ok !== true) {
      const errObj = envelope && envelope.error ? envelope.error : {};
      const msg =
        errObj.message ||
        "Stream(" + meta.bindingName + "." + op + ") RPC HTTP " + res.status;
      const err = new Error(msg);
      err.status = res.status;
      if (errObj.code) {
        err.code = errObj.code;
      }
      throw err;
    }
    return envelope.result;
  };

  const bytesToBase64 = (bytes) => {
    const chunkSize = 8192;
    let binary = "";
    for (let i = 0; i < bytes.length; i += chunkSize) {
      const slice = bytes.subarray(i, Math.min(i + chunkSize, bytes.length));
      binary += String.fromCharCode(...slice);
    }
    return btoa(binary);
  };

  const isURLString = (v) =>
    typeof v === "string" && (v.startsWith("http://") || v.startsWith("https://"));

  const isBinaryInput = (v) =>
    v instanceof ArrayBuffer ||
    ArrayBuffer.isView(v) ||
    (typeof Blob !== "undefined" && v instanceof Blob) ||
    (typeof ReadableStream !== "undefined" && v instanceof ReadableStream) ||
    (typeof Response !== "undefined" && v instanceof Response);

  const normalizeUploadPayload = async (dataOrUrl, opts = {}) => {
    const options = opts && typeof opts === "object" ? opts : {};
    if (isURLString(dataOrUrl)) {
      return { ...options, url: dataOrUrl };
    }
    if (dataOrUrl && typeof dataOrUrl === "object" && !isBinaryInput(dataOrUrl)) {
      return { ...dataOrUrl, ...options };
    }
    let bytes;
    let detectedType = options.contentType || options.content_type || "video/mp4";
    if (dataOrUrl instanceof ArrayBuffer) {
      bytes = new Uint8Array(dataOrUrl);
    } else if (ArrayBuffer.isView(dataOrUrl)) {
      bytes = new Uint8Array(dataOrUrl.buffer, dataOrUrl.byteOffset, dataOrUrl.byteLength);
    } else if (typeof Blob !== "undefined" && dataOrUrl instanceof Blob) {
      if (dataOrUrl.type && !options.contentType && !options.content_type) {
        detectedType = dataOrUrl.type;
      }
      bytes = new Uint8Array(await dataOrUrl.arrayBuffer());
    } else if (typeof dataOrUrl === "string") {
      bytes = new TextEncoder().encode(dataOrUrl);
    } else if (dataOrUrl != null) {
      bytes = new Uint8Array(await new Response(dataOrUrl).arrayBuffer());
    } else {
      bytes = new Uint8Array(0);
    }
    return {
      ...options,
      data_base64: bytesToBase64(bytes),
      content_type: detectedType,
      size: bytes.byteLength,
    };
  };

  return {
    async upload(dataOrUrl, opts = {}) {
      const payload = await normalizeUploadPayload(dataOrUrl, opts);
      return callStream("upload", payload);
    },

    async get(uid) {
      return callStream("video_get", { uid: String(uid) });
    },

    async update(uid, metaUpdate = {}) {
      return callStream("video_update", { ...(metaUpdate || {}), uid: String(uid) });
    },

    async list(opts = {}) {
      return callStream("list", opts || {});
    },

    async delete(uid) {
      return callStream("video_delete", { uid: String(uid) });
    },

    async createDirectUpload(opts = {}) {
      return callStream("create_direct_upload", opts || {});
    },

    async createSignedToken(uid, opts = {}) {
      return callStream("video_sign", { ...(opts || {}), uid: String(uid) });
    },

    async createLiveInput(opts = {}) {
      return callStream("create_live_input", opts || {});
    },

    async getLiveInput(uid) {
      return callStream("live_input_get", { uid: String(uid) });
    },

    async listLiveInputs(opts = {}) {
      return callStream("live_input_list", opts || {});
    },

    async deleteLiveInput(uid) {
      return callStream("live_input_delete", { uid: String(uid) });
    },

    video(uid) {
      const id = String(uid);
      return {
        uid: id,
        get: () => callStream("video_get", { uid: id }),
        update: (metaUpdate = {}) =>
          callStream("video_update", { ...(metaUpdate || {}), uid: id }),
        delete: () => callStream("video_delete", { uid: id }),
        createSignedToken: (opts = {}) =>
          callStream("video_sign", { ...(opts || {}), uid: id }),
      };
    },

    watermarks: {
      list: (opts = {}) => callStream("watermarks_list", opts || {}),
      create: (opts = {}) => callStream("watermarks_create", opts || {}),
      delete: (uid) => callStream("watermarks_delete", { uid: String(uid) }),
    },

    liveInputs: {
      create: (opts = {}) => callStream("create_live_input", opts || {}),
      get: (uid) => callStream("live_input_get", { uid: String(uid) }),
      list: (opts = {}) => callStream("live_input_list", opts || {}),
      delete: (uid) => callStream("live_input_delete", { uid: String(uid) }),
    },
  };
}
`
