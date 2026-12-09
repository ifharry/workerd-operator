// Internal extension module: "workerd-operator:r2-binding" (internal = true)
export default function createR2Binding(innerEnv) {
  const { rpc, meta } = innerEnv;
  const bucket = encodeURIComponent(meta.bucketName || meta.bindingName);
  const baseUrl = "http://erlang-rpc.internal/rpc/v1/r2/" + bucket + "/objects";

  const objUrl = (key) => baseUrl + "/" + encodeURIComponent(String(key));

  const parseMeta = (res, key) => {
    const etag = res.headers.get("etag") || res.headers.get("x-r2-etag") || "";
    const sizeHdr = res.headers.get("content-length") || res.headers.get("x-r2-size") || "0";
    let customMetadata = {};
    const customHdr = res.headers.get("x-r2-custom-metadata");
    if (customHdr) {
      try { customMetadata = JSON.parse(customHdr); } catch (_) {}
    }
    const httpMetadata = {};
    if (res.headers.get("content-type")) httpMetadata.contentType = res.headers.get("content-type");
    if (res.headers.get("cache-control")) httpMetadata.cacheControl = res.headers.get("cache-control");
    return {
      key: String(key),
      version: etag,
      size: Number(sizeHdr) || 0,
      etag,
      httpEtag: etag,
      uploaded: new Date(),
      httpMetadata,
      customMetadata,
    };
  };

  return {
    async put(key, value, options = {}) {
      const headers = new Headers();
      if (options.httpMetadata && options.httpMetadata.contentType) {
        headers.set("content-type", options.httpMetadata.contentType);
      } else if (typeof value === "string") {
        headers.set("content-type", "text/plain; charset=utf-8");
      } else {
        headers.set("content-type", "application/octet-stream");
      }
      if (options.customMetadata) {
        headers.set("x-r2-custom-metadata", JSON.stringify(options.customMetadata));
      }
      const res = await rpc.fetch(objUrl(key), {
        method: "PUT",
        headers,
        body: value,
      });
      if (!res.ok) {
        throw new Error("R2.put(" + key + ") failed (" + res.status + "): " + (await res.text()));
      }
      try {
        const data = await res.json();
        return data && data.result ? data.result : { key: String(key), etag: data.etag || "", size: data.size || 0 };
      } catch (_) {
        return parseMeta(res, key);
      }
    },

    async get(key) {
      const res = await rpc.fetch(objUrl(key), { method: "GET" });
      if (res.status === 404) return null;
      if (!res.ok) {
        throw new Error("R2.get(" + key + ") failed (" + res.status + "): " + (await res.text()));
      }
      const bytes = await res.arrayBuffer();
      const obj = parseMeta(res, key);
      obj.size = bytes.byteLength;
      return {
        ...obj,
        body: new ReadableStream({
          start(controller) {
            controller.enqueue(new Uint8Array(bytes));
            controller.close();
          },
        }),
        bodyUsed: false,
        arrayBuffer: async () => bytes.slice(0),
        bytes: async () => new Uint8Array(bytes.slice(0)),
        text: async () => new TextDecoder().decode(bytes),
        json: async () => JSON.parse(new TextDecoder().decode(bytes)),
        blob: async () => new Blob([bytes], { type: obj.httpMetadata.contentType || "application/octet-stream" }),
      };
    },

    async head(key) {
      const res = await rpc.fetch(objUrl(key), { method: "HEAD" });
      if (res.status === 404) return null;
      if (!res.ok) {
        throw new Error("R2.head(" + key + ") failed (" + res.status + ")");
      }
      return parseMeta(res, key);
    },

    async delete(keys) {
      const list = Array.isArray(keys) ? keys : [keys];
      for (const k of list) {
        const res = await rpc.fetch(objUrl(k), { method: "DELETE" });
        if (!res.ok && res.status !== 404) {
          throw new Error("R2.delete(" + k + ") failed (" + res.status + "): " + (await res.text()));
        }
      }
    },

    async list(options = {}) {
      const params = new URLSearchParams();
      if (options.prefix) params.set("prefix", options.prefix);
      if (options.delimiter) params.set("delimiter", options.delimiter);
      if (options.cursor) params.set("cursor", options.cursor);
      if (options.limit) params.set("limit", String(options.limit));
      const qs = params.toString();
      const res = await rpc.fetch(baseUrl + (qs ? "?" + qs : ""), { method: "GET" });
      if (!res.ok) {
        throw new Error("R2.list() failed (" + res.status + "): " + (await res.text()));
      }
      const data = await res.json();
      const payload = data && data.result ? data.result : data;
      return {
        objects: payload.objects || [],
        truncated: Boolean(payload.truncated),
        cursor: payload.cursor || undefined,
        delimitedPrefixes: payload.delimitedPrefixes || payload.delimited_prefixes || [],
      };
    },
  };
}
