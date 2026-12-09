package capnpgen

import (
	"fmt"

	"github.com/ifharry/workerd-operator/operator/api/v1alpha1"
)

const (
	// ImagesBindingKey is the canonical Helm toggle key for Cloudflare Images (docs/BINDINGS_MATRIX.md).
	ImagesBindingKey = "images"

	// ImagesBindingModule is the internal ES module name mounted into workerd.
	ImagesBindingModule = "workerd-operator:images-binding"

	// ImagesBindingFile is the extension filename stored under <BaseDir>/extensions/.
	ImagesBindingFile = "images-binding.js"
)

func init() {
	RegisterNativeBinding(imagesBindingRenderer{})
}

type imagesBindingRenderer struct{}

func (imagesBindingRenderer) Key() string {
	return ImagesBindingKey
}

func (imagesBindingRenderer) WranglerTypes() []string {
	return []string{"images"}
}

func (imagesBindingRenderer) Render(ctx *RenderContext, _ int, b v1alpha1.BindingSpec) (string, error) {
	cfgMap, err := b.ConfigMap()
	if err != nil {
		return "", fmt.Errorf("capnpgen: images binding %q config: %w", b.Name, err)
	}

	ctx.RegisterExtension(ImagesBindingModule, ImagesBindingFile, []byte(ImagesBindingShimJS))

	return ctx.RenderWrappedBinding(b.Name, ImagesBindingModule, true, map[string]any{
		"worker":      ctx.WorkerName(),
		"namespace":   ctx.WorkerNamespace(),
		"bindingName": b.Name,
		"config":      cfgMap,
	})
}

// ImagesBindingShimJS implements the official Cloudflare Workers Images binding API:
//   - env.IMAGES.info(stream) -> Promise<{ format, fileSize?, width?, height? }>
//   - env.IMAGES.input(stream).transform(opts).draw(overlay, opts).output({ format, quality })
//     -> Promise<{ response(), image(), contentType() }>
//
// All operations are forwarded over Erlang RPC (/rpc/v1/native/images/:op) to the configured
// real downstream image service (imgproxy / Thumbor / Imaginary / sharp), propagating HTTP 412
// downstream_not_configured when no downstream endpoint is configured.
const ImagesBindingShimJS = `// Internal extension module: "workerd-operator:images-binding" (internal = true)
export default function createImagesBinding(innerEnv) {
  const { rpc, meta } = innerEnv;
  const baseUrl = "http://erlang-rpc.internal/rpc/v1/native/images";

  const detectInputContentType = (input) => {
    if (input && typeof input === "object") {
      if (typeof input.type === "string" && input.type) {
        return input.type;
      }
      if (input.headers && typeof input.headers.get === "function") {
        const ct = input.headers.get("content-type");
        if (ct) return ct;
      }
    }
    return "";
  };

  const toBytes = async (input) => {
    if (input == null) {
      throw new TypeError("Images binding requires a non-null image stream or buffer");
    }
    if (input instanceof Uint8Array) {
      return input;
    }
    if (input instanceof ArrayBuffer) {
      return new Uint8Array(input);
    }
    if (ArrayBuffer.isView(input)) {
      return new Uint8Array(input.buffer, input.byteOffset, input.byteLength);
    }
    if (typeof Blob !== "undefined" && input instanceof Blob) {
      return new Uint8Array(await input.arrayBuffer());
    }
    if (typeof Response !== "undefined" && input instanceof Response) {
      return new Uint8Array(await input.arrayBuffer());
    }
    if (typeof input.getReader === "function") {
      const reader = input.getReader();
      const chunks = [];
      let total = 0;
      while (true) {
        const { done, value } = await reader.read();
        if (done) break;
        const u8 = value instanceof Uint8Array
          ? value
          : value instanceof ArrayBuffer
            ? new Uint8Array(value)
            : ArrayBuffer.isView(value)
              ? new Uint8Array(value.buffer, value.byteOffset, value.byteLength)
              : new Uint8Array(value);
        chunks.push(u8);
        total += u8.byteLength;
      }
      const merged = new Uint8Array(total);
      let offset = 0;
      for (const chunk of chunks) {
        merged.set(chunk, offset);
        offset += chunk.byteLength;
      }
      return merged;
    }
    if (typeof input === "string") {
      return new TextEncoder().encode(input);
    }
    return new Uint8Array(await new Response(input).arrayBuffer());
  };

  const bytesToBase64 = (bytes) => {
    const chunkSize = 0x8000;
    let binary = "";
    for (let i = 0; i < bytes.length; i += chunkSize) {
      const slice = bytes.subarray(i, Math.min(i + chunkSize, bytes.length));
      binary += String.fromCharCode.apply(null, slice);
    }
    return btoa(binary);
  };

  const base64ToBytes = (b64) => {
    const binary = atob(String(b64 || ""));
    const bytes = new Uint8Array(binary.length);
    for (let i = 0; i < binary.length; i++) {
      bytes[i] = binary.charCodeAt(i);
    }
    return bytes;
  };

  const makeInputSource = (rawInput) => {
    if (rawInput == null) {
      throw new TypeError("Images.input() requires a ReadableStream or binary image buffer");
    }
    const contentType = detectInputContentType(rawInput);
    let cachedPromise = null;
    return {
      contentType,
      getBytes() {
        if (!cachedPromise) {
          cachedPromise = toBytes(rawInput);
        }
        return cachedPromise;
      },
    };
  };

  const postNative = async (op, payload) => {
    const res = await rpc.fetch(baseUrl + "/" + encodeURIComponent(op), {
      method: "POST",
      headers: {
        "content-type": "application/json",
        "x-worker-name": String(meta.worker || ""),
        "x-worker-namespace": String(meta.namespace || ""),
        "x-binding-name": String(meta.bindingName || ""),
      },
      body: JSON.stringify(payload),
    });

    let envelope = null;
    let rawText = "";
    try {
      rawText = await res.text();
      envelope = rawText ? JSON.parse(rawText) : null;
    } catch (_) {
      envelope = null;
    }

    if (!res.ok || (envelope && envelope.ok === false)) {
      const errObj = envelope && envelope.error ? envelope.error : {};
      const msg = errObj.message || rawText || ("Images." + op + " failed with HTTP " + res.status);
      const err = new Error(msg);
      err.status = res.status;
      if (errObj.code) {
        err.code = errObj.code;
      }
      throw err;
    }

    return envelope && "result" in envelope ? envelope.result : envelope;
  };

  class ImageTransformer {
    constructor(inputSource, transforms = [], overlays = []) {
      this._isImageTransformer = true;
      this._inputSource = inputSource;
      this._transforms = transforms;
      this._overlays = overlays;
    }

    transform(options = {}) {
      const nextTransforms = [...this._transforms, { ...(options || {}) }];
      return new ImageTransformer(this._inputSource, nextTransforms, [...this._overlays]);
    }

    draw(overlay, options = {}) {
      if (overlay == null) {
        throw new TypeError("Images.draw() requires an overlay stream or ImageTransformer");
      }
      const overlayEntry = overlay && overlay._isImageTransformer
        ? { transformer: overlay, options: { ...(options || {}) } }
        : { source: makeInputSource(overlay), options: { ...(options || {}) } };
      return new ImageTransformer(
        this._inputSource,
        [...this._transforms],
        [...this._overlays, overlayEntry]
      );
    }

    async output(options = {}) {
      const opts = options || {};
      const baseBytes = await this._inputSource.getBytes();
      const serializedOverlays = [];
      for (const ov of this._overlays) {
        if (ov.transformer) {
          const ovBytes = await ov.transformer._inputSource.getBytes();
          serializedOverlays.push({
            image_base64: bytesToBase64(ovBytes),
            content_type: ov.transformer._inputSource.contentType || undefined,
            transforms: ov.transformer._transforms,
            options: ov.options,
          });
        } else {
          const ovBytes = await ov.source.getBytes();
          serializedOverlays.push({
            image_base64: bytesToBase64(ovBytes),
            content_type: ov.source.contentType || undefined,
            transforms: [],
            options: ov.options,
          });
        }
      }

      const payload = {
        image_base64: bytesToBase64(baseBytes),
        transforms: this._transforms,
        overlays: serializedOverlays,
        output: opts,
      };
      if (this._inputSource.contentType) {
        payload.content_type = this._inputSource.contentType;
      }

      const result = await postNative("transform", payload);
      const outBytes = base64ToBytes(result && result.image_base64);
      const outContentType =
        (result && (result.content_type || result.format)) ||
        opts.format ||
        "application/octet-stream";

      return {
        contentType() {
          return outContentType;
        },
        image() {
          const copy = outBytes.slice(0);
          return new ReadableStream({
            start(controller) {
              controller.enqueue(copy);
              controller.close();
            },
          });
        },
        response() {
          return new Response(outBytes.slice(0), {
            status: 200,
            headers: {
              "content-type": outContentType,
            },
          });
        },
      };
    }
  }

  return {
    input(stream) {
      return new ImageTransformer(makeInputSource(stream));
    },

    async info(stream) {
      const contentType = detectInputContentType(stream);
      const bytes = await toBytes(stream);
      const payload = {
        image_base64: bytesToBase64(bytes),
      };
      if (contentType) {
        payload.content_type = contentType;
      }
      const res = await postNative("info", payload);
      const format = (res && res.format) || contentType || "application/octet-stream";
      if (format === "image/svg+xml") {
        const out = { format };
        if (res && typeof res.width === "number") out.width = res.width;
        if (res && typeof res.height === "number") out.height = res.height;
        return out;
      }
      return {
        format,
        fileSize: res && typeof res.fileSize === "number" ? res.fileSize : bytes.byteLength,
        width: res && typeof res.width === "number" ? res.width : 0,
        height: res && typeof res.height === "number" ? res.height : 0,
      };
    },
  };
}
`
