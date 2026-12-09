package capnpgen

import (
	"fmt"

	"github.com/ifharry/workerd-operator/operator/api/v1alpha1"
)

const (
	// MediaBindingKey is the canonical Helm/config toggle key for Cloudflare Media Transformations.
	MediaBindingKey = "media"
	// MediaBindingModule is the internal workerd extension module specifier for env.MEDIA.
	MediaBindingModule = "workerd-operator:media-binding"
	// MediaBindingFile is the embedded JS filename under <BaseDir>/extensions/.
	MediaBindingFile = "media-binding.js"
)

// MediaBindingShimJS implements the Cloudflare Workers Media Transformations binding API
// (env.MEDIA.input(stream).transform(opts).output({ mode, format, time, duration, quality }))
// over the Erlang RPC HTTP bridge (/rpc/v1/native/media/*).
const MediaBindingShimJS = `// Internal extension module: "workerd-operator:media-binding" (internal = true)
export default function createMediaBinding(innerEnv) {
  const { rpc, meta } = innerEnv;
  const baseUrl = "http://erlang-rpc.internal/rpc/v1/native/media";

  const inferContentType = (outputOpts) => {
    const mode = String((outputOpts && outputOpts.mode) || "video").toLowerCase().trim();
    const format = String((outputOpts && outputOpts.format) || "").toLowerCase().trim();
    if (mode === "frame" || mode === "spritesheet") {
      if (format === "png") return "image/png";
      if (format === "webp") return "image/webp";
      return "image/jpeg";
    }
    if (mode === "audio") {
      if (format === "mp3") return "audio/mpeg";
      if (format === "wav") return "audio/wav";
      if (format === "ogg") return "audio/ogg";
      if (format === "aac") return "audio/aac";
      return "audio/mp4";
    }
    if (format === "webm") return "video/webm";
    if (format === "mov") return "video/quicktime";
    if (format === "hls" || format === "m3u8") return "application/vnd.apple.mpegurl";
    return "video/mp4";
  };

  const readInput = async (input) => {
    if (input == null) {
      throw new TypeError("MEDIA.input() requires a ReadableStream, ArrayBuffer, TypedArray, Blob, Response, or URL string");
    }
    if (typeof input === "string") {
      if (/^https?:\/\//i.test(input.trim())) {
        return { kind: "url", url: input.trim(), contentType: "application/octet-stream" };
      }
      return {
        kind: "bytes",
        bytes: new TextEncoder().encode(input),
        contentType: "application/octet-stream",
      };
    }
    if (input instanceof ArrayBuffer) {
      return { kind: "bytes", bytes: new Uint8Array(input), contentType: "application/octet-stream" };
    }
    if (ArrayBuffer.isView(input)) {
      return {
        kind: "bytes",
        bytes: new Uint8Array(input.buffer, input.byteOffset, input.byteLength),
        contentType: "application/octet-stream",
      };
    }
    if (typeof Response !== "undefined" && input instanceof Response) {
      const ct = input.headers.get("content-type") || "application/octet-stream";
      const buf = await input.arrayBuffer();
      return { kind: "bytes", bytes: new Uint8Array(buf), contentType: ct };
    }
    if (typeof Blob !== "undefined" && input instanceof Blob) {
      const buf = await input.arrayBuffer();
      return { kind: "bytes", bytes: new Uint8Array(buf), contentType: input.type || "application/octet-stream" };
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
          : ArrayBuffer.isView(value)
            ? new Uint8Array(value.buffer, value.byteOffset, value.byteLength)
            : new Uint8Array(value);
        chunks.push(u8);
        total += u8.byteLength;
      }
      const out = new Uint8Array(total);
      let offset = 0;
      for (const c of chunks) {
        out.set(c, offset);
        offset += c.byteLength;
      }
      return { kind: "bytes", bytes: out, contentType: "application/octet-stream" };
    }
    if (typeof input === "object" && typeof input.url === "string") {
      return { kind: "url", url: input.url, contentType: input.contentType || "application/octet-stream" };
    }
    throw new TypeError("Unsupported media input type");
  };

  const decodeBase64 = (b64) => {
    const binStr = atob(String(b64));
    const bytes = new Uint8Array(binStr.length);
    for (let i = 0; i < binStr.length; i++) {
      bytes[i] = binStr.charCodeAt(i);
    }
    return bytes;
  };

  const baseHeaders = () => ({
    "x-worker-name": String(meta.worker || ""),
    "x-worker-namespace": String(meta.namespace || "default"),
    "x-binding-name": String(meta.bindingName || "MEDIA"),
  });

  const throwRpcError = async (op, res) => {
    const text = await res.text();
    let code = "";
    let msg = text || ("MEDIA." + op + " failed with HTTP " + res.status);
    try {
      const parsed = JSON.parse(text);
      if (parsed && parsed.error) {
        if (parsed.error.code) code = String(parsed.error.code);
        if (parsed.error.message) msg = String(parsed.error.message);
      }
    } catch (_) {}
    const err = new Error(msg);
    err.status = res.status;
    if (code) err.code = code;
    throw err;
  };

  const makePipeline = (sourceInput, transforms) => ({
    transform(options = {}) {
      const next = transforms.concat(options && typeof options === "object" ? [options] : []);
      return makePipeline(sourceInput, next);
    },

    output(outputOptions = {}) {
      const outOpts = outputOptions && typeof outputOptions === "object" ? { ...outputOptions } : {};
      let resolvedContentType = inferContentType(outOpts);
      let executionPromise = null;

      const execute = () => {
        if (executionPromise) return executionPromise;
        executionPromise = (async () => {
          const parsedInput = await readInput(sourceInput);
          let res;
          if (parsedInput.kind === "url") {
            res = await rpc.fetch(baseUrl + "/transform", {
              method: "POST",
              headers: {
                ...baseHeaders(),
                "content-type": "application/json",
              },
              body: JSON.stringify({
                source_url: parsedInput.url,
                content_type: parsedInput.contentType,
                transforms,
                output: outOpts,
              }),
            });
          } else {
            const ct = parsedInput.contentType && !parsedInput.contentType.toLowerCase().includes("json")
              ? parsedInput.contentType
              : "application/octet-stream";
            res = await rpc.fetch(baseUrl + "/transform", {
              method: "POST",
              headers: {
                ...baseHeaders(),
                "content-type": ct,
                "x-media-transforms": JSON.stringify(transforms),
                "x-media-output": JSON.stringify(outOpts),
              },
              body: parsedInput.bytes,
            });
          }

          if (!res.ok) {
            await throwRpcError("transform", res);
          }

          const respCT = (res.headers.get("content-type") || "").toLowerCase();
          if (respCT.includes("application/json")) {
            const envelope = await res.json();
            if (envelope && envelope.ok === false) {
              const err = new Error((envelope.error && envelope.error.message) || "MEDIA transform error");
              if (envelope.error && envelope.error.code) err.code = envelope.error.code;
              throw err;
            }
            const result = envelope && "result" in envelope ? envelope.result : envelope;
            if (result && result.content_type) {
              resolvedContentType = String(result.content_type);
            }
            const bytes = result && result.data_base64
              ? decodeBase64(result.data_base64)
              : new TextEncoder().encode(JSON.stringify(result || {}));
            return {
              bytes,
              contentType: resolvedContentType,
              headers: res.headers,
            };
          }

          const rawBuf = await res.arrayBuffer();
          const hdrCT = res.headers.get("content-type");
          if (hdrCT) resolvedContentType = hdrCT;
          return {
            bytes: new Uint8Array(rawBuf),
            contentType: resolvedContentType,
            headers: res.headers,
          };
        })();
        return executionPromise;
      };

      return {
        async response() {
          const out = await execute();
          const hdrs = new Headers();
          hdrs.set("content-type", out.contentType);
          const provider = out.headers && out.headers.get("x-media-provider");
          if (provider) hdrs.set("x-media-provider", provider);
          const mode = out.headers && out.headers.get("x-media-mode");
          if (mode) hdrs.set("x-media-mode", mode);
          return new Response(out.bytes.slice(), { status: 200, headers: hdrs });
        },

        async media() {
          const out = await execute();
          const copy = out.bytes.slice();
          return new ReadableStream({
            start(controller) {
              controller.enqueue(copy);
              controller.close();
            },
          });
        },

        contentType() {
          return resolvedContentType;
        },
      };
    },
  });

  return {
    input(stream) {
      return makePipeline(stream, []);
    },

    async probe(stream) {
      const parsedInput = await readInput(stream);
      let res;
      if (parsedInput.kind === "url") {
        res = await rpc.fetch(baseUrl + "/probe", {
          method: "POST",
          headers: {
            ...baseHeaders(),
            "content-type": "application/json",
          },
          body: JSON.stringify({ source_url: parsedInput.url }),
        });
      } else {
        const ct = parsedInput.contentType && !parsedInput.contentType.toLowerCase().includes("json")
          ? parsedInput.contentType
          : "application/octet-stream";
        res = await rpc.fetch(baseUrl + "/probe", {
          method: "POST",
          headers: {
            ...baseHeaders(),
            "content-type": ct,
          },
          body: parsedInput.bytes,
        });
      }
      if (!res.ok) {
        await throwRpcError("probe", res);
      }
      const envelope = await res.json();
      if (envelope && envelope.ok === false) {
        const err = new Error((envelope.error && envelope.error.message) || "MEDIA probe error");
        if (envelope.error && envelope.error.code) err.code = envelope.error.code;
        throw err;
      }
      return envelope && "result" in envelope ? envelope.result : envelope;
    },
  };
}
`

type mediaBindingRenderer struct{}

func (mediaBindingRenderer) Key() string { return MediaBindingKey }

func (mediaBindingRenderer) WranglerTypes() []string { return []string{"media"} }

func (mediaBindingRenderer) Render(ctx *RenderContext, _ int, b v1alpha1.BindingSpec) (string, error) {
	cfgMap, err := b.ConfigMap()
	if err != nil {
		return "", fmt.Errorf("capnpgen: media binding %q config: %w", b.Name, err)
	}
	ctx.RegisterExtension(MediaBindingModule, MediaBindingFile, []byte(MediaBindingShimJS))
	return ctx.RenderWrappedBinding(b.Name, MediaBindingModule, true, map[string]any{
		"worker":      ctx.WorkerName(),
		"namespace":   ctx.WorkerNamespace(),
		"bindingName": b.Name,
		"config":      cfgMap,
	})
}

func init() {
	RegisterNativeBinding(mediaBindingRenderer{})
}
