package capnpgen

const (
	// Internal extension module names (all MUST use a valid non-file: URL scheme and internal = true).
	DefaultRPCBindingModule = "workerd-operator:rpc-binding"
	DOBindingModule         = "workerd-operator:do-binding"
	R2BindingModule         = "workerd-operator:r2-binding"
	D1BindingModule         = "workerd-operator:d1-binding"
	AnalyticsBindingModule  = "workerd-operator:analytics-binding"
	HyperdriveBindingModule = "workerd-operator:hyperdrive-binding"
	RateLimitBindingModule  = "workerd-operator:ratelimit-binding"
	AssetsBindingModule     = "workerd-operator:assets-binding"

	// Filenames stored under <BaseDir>/extensions/.
	DefaultRPCBindingFile = "rpc-binding.js"
	DOBindingFile         = "do-binding.js"
	R2BindingFile         = "r2-binding.js"
	D1BindingFile         = "d1-binding.js"
	AnalyticsBindingFile  = "analytics-binding.js"
	HyperdriveBindingFile = "hyperdrive-binding.js"
	RateLimitBindingFile  = "ratelimit-binding.js"
	AssetsBindingFile     = "assets-binding.js"
	IngressWorkerFile     = "ingress-worker.js"
	HealthWorkerFile      = "health-worker.js"
	TailWorkerFile        = "tail-worker.js"
)

// RPCBindingShimJS is the built-in internal ES module shim ("workerd-operator:rpc-binding", internal = true).
// It exposes a capability-secure JS Proxy on env.<BINDING_NAME> that dispatches arbitrary method calls
// to the Erlang RPC HTTP bridge at POST /rpc/v1/binding/invoke.
const RPCBindingShimJS = `// Internal extension module: "workerd-operator:rpc-binding" (internal = true)
export default function createCustomBinding(innerEnv) {
  const { rpc, meta } = innerEnv;

  const invoke = async (method, args) => {
    const res = await rpc.fetch("http://erlang-rpc.internal/rpc/v1/binding/invoke", {
      method: "POST",
      headers: {
        "content-type": "application/json",
        "x-worker-name": String(meta.worker || ""),
        "x-binding-type": String(meta.bindingType || ""),
        "x-binding-name": String(meta.bindingName || ""),
      },
      body: JSON.stringify({
        worker: meta.worker,
        namespace: meta.namespace,
        binding_type: meta.bindingType,
        binding_name: meta.bindingName,
        config: meta.config || {},
        method,
        args,
      }),
    });

    if (!res.ok) {
      const errText = await res.text();
      throw new Error(
        "CustomBinding(" + meta.bindingName + "." + method + ") RPC HTTP " + res.status + ": " + errText
      );
    }

    const envelope = await res.json();
    if (!envelope || envelope.ok !== true) {
      const msg = (envelope && envelope.error && envelope.error.message) || "RPC binding error";
      const err = new Error(msg);
      if (envelope && envelope.error && envelope.error.code) {
        err.code = envelope.error.code;
      }
      throw err;
    }
    return envelope.result;
  };

  return new Proxy(Object.create(null), {
    get(_target, prop) {
      if (prop === "then" || typeof prop === "symbol") {
        return undefined;
      }
      if (prop === "__bindingMeta") {
        return meta;
      }
      return (...args) => invoke(String(prop), args);
    },
  });
}
`

// DOBindingShimJS implements an Erlang-RPC-backed DurableObjectNamespace shim for cross-worker
// or cluster-coordinated Durable Objects ("workerd-operator:do-binding").
const DOBindingShimJS = `// Internal extension module: "workerd-operator:do-binding" (internal = true)
export default function createDOBinding(innerEnv) {
  const { rpc, meta } = innerEnv;
  const ns = encodeURIComponent(meta.namespaceName || meta.className || meta.bindingName);

  const makeId = (rawId, name) => ({
    toString: () => String(rawId),
    equals: (other) => Boolean(other && String(other.toString()) === String(rawId)),
    name: name || undefined,
  });

  const rpcStorageCall = async (idStr, op, body) => {
    const res = await rpc.fetch(
      "http://erlang-rpc.internal/rpc/v1/do/" + ns + "/" + encodeURIComponent(idStr) + "/storage/" + op,
      {
        method: "POST",
        headers: { "content-type": "application/json" },
        body: JSON.stringify(body || {}),
      }
    );
    if (!res.ok) {
      throw new Error("DO storage." + op + " failed (" + res.status + "): " + (await res.text()));
    }
    const env = await res.json();
    if (env && env.ok === false) {
      throw new Error((env.error && env.error.message) || "DO storage error");
    }
    return env && "result" in env ? env.result : env;
  };

  return {
    idFromName(name) {
      return makeId("name:" + String(name), String(name));
    },
    idFromString(hexId) {
      return makeId(String(hexId));
    },
    newUniqueId() {
      return makeId(crypto.randomUUID().replace(/-/g, ""));
    },
    get(id) {
      const idStr = typeof id === "string" ? id : id.toString();
      return {
        id: typeof id === "string" ? makeId(id) : id,
        async fetch(input, init) {
          const req = input instanceof Request ? input : new Request(input, init);
          const headers = new Headers(req.headers);
          headers.set("x-do-namespace", meta.namespaceName || meta.className || "");
          headers.set("x-do-id", idStr);
          return rpc.fetch(
            "http://erlang-rpc.internal/rpc/v1/do/" + ns + "/" + encodeURIComponent(idStr) + "/fetch",
            {
              method: req.method,
              headers,
              body: req.method === "GET" || req.method === "HEAD" ? undefined : req.body,
            }
          );
        },
        storage: {
          get: (key) => rpcStorageCall(idStr, "get", { key }),
          put: (key, value) => rpcStorageCall(idStr, "put", { key, value }),
          delete: (key) => rpcStorageCall(idStr, "delete", { key }),
          list: (opts) => rpcStorageCall(idStr, "list", opts || {}),
          setAlarm: (scheduledTime) =>
            rpcStorageCall(idStr, "alarm", {
              action: "set",
              scheduled_time_ms: scheduledTime instanceof Date ? scheduledTime.getTime() : Number(scheduledTime),
            }),
          getAlarm: () => rpcStorageCall(idStr, "alarm", { action: "get" }),
          deleteAlarm: () => rpcStorageCall(idStr, "alarm", { action: "delete" }),
        },
      };
    },
  };
}
`

// R2BindingShimJS implements the Cloudflare Workers R2Bucket API over Erlang RPC (/rpc/v1/r2/:bucket/objects/*).
const R2BindingShimJS = `// Internal extension module: "workerd-operator:r2-binding" (internal = true)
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

    async createMultipartUpload(key, options = {}) {
      const uploadId = crypto.randomUUID();
      const parts = new Map();
      const self = this;
      return {
        key: String(key),
        uploadId,
        async uploadPart(partNumber, value) {
          const buf = value instanceof ArrayBuffer
            ? new Uint8Array(value)
            : typeof value === "string"
              ? new TextEncoder().encode(value)
              : new Uint8Array(await new Response(value).arrayBuffer());
          parts.set(Number(partNumber), buf);
          return { partNumber: Number(partNumber), etag: "part-" + partNumber + "-" + buf.byteLength };
        },
        async complete(uploadedParts) {
          const ordered = [...uploadedParts].sort((a, b) => a.partNumber - b.partNumber);
          let total = 0;
          for (const p of ordered) total += (parts.get(p.partNumber) || new Uint8Array(0)).byteLength;
          const merged = new Uint8Array(total);
          let offset = 0;
          for (const p of ordered) {
            const chunk = parts.get(p.partNumber) || new Uint8Array(0);
            merged.set(chunk, offset);
            offset += chunk.byteLength;
          }
          return self.put(key, merged, options);
        },
        async abort() {
          parts.clear();
        },
      };
    },
  };
}
`

// D1BindingShimJS implements the Cloudflare Workers D1Database API over Erlang RPC (/rpc/v1/d1/:db/*).
const D1BindingShimJS = `// Internal extension module: "workerd-operator:d1-binding" (internal = true)
export default function createD1Binding(innerEnv) {
  const { rpc, meta } = innerEnv;
  const db = encodeURIComponent(meta.databaseId || meta.databaseName || meta.bindingName);
  const baseUrl = "http://erlang-rpc.internal/rpc/v1/d1/" + db;

  const post = async (endpoint, body) => {
    const res = await rpc.fetch(baseUrl + endpoint, {
      method: "POST",
      headers: { "content-type": "application/json" },
      body: JSON.stringify(body),
    });
    if (!res.ok) {
      throw new Error("D1(" + db + endpoint + ") HTTP " + res.status + ": " + (await res.text()));
    }
    const env = await res.json();
    if (env && env.ok === false) {
      throw new Error((env.error && env.error.message) || "D1 query error");
    }
    return env && "result" in env ? env.result : env;
  };

  class D1PreparedStatement {
    constructor(sql, params = []) {
      this._sql = sql;
      this._params = params;
    }
    bind(...values) {
      return new D1PreparedStatement(this._sql, values);
    }
    async all() {
      const res = await post("/query", { sql: this._sql, params: this._params });
      return {
        results: (res && res.results) || [],
        success: res && "success" in res ? Boolean(res.success) : true,
        meta: (res && res.meta) || {},
      };
    }
    async run() {
      return this.all();
    }
    async first(colName) {
      const { results } = await this.all();
      if (!results || results.length === 0) return null;
      const row = results[0];
      if (colName !== undefined) {
        return row && colName in row ? row[colName] : null;
      }
      return row;
    }
    async raw(options = {}) {
      const { results } = await this.all();
      if (!results || results.length === 0) return [];
      const cols = Object.keys(results[0]);
      const rows = results.map((r) => cols.map((c) => r[c]));
      if (options.columnNames) {
        return [cols, ...rows];
      }
      return rows;
    }
  }

  return {
    prepare(sql) {
      return new D1PreparedStatement(String(sql), []);
    },
    async batch(statements) {
      const payload = statements.map((s) => ({ sql: s._sql, params: s._params || [] }));
      const res = await post("/batch", { statements: payload });
      return Array.isArray(res) ? res : (res && res.results) || [];
    },
    async exec(sql) {
      return post("/exec", { sql: String(sql) });
    },
  };
}
`

// AnalyticsBindingShimJS implements Cloudflare Workers AnalyticsEngineDataset over Erlang RPC.
const AnalyticsBindingShimJS = `// Internal extension module: "workerd-operator:analytics-binding" (internal = true)
export default function createAnalyticsBinding(innerEnv) {
  const { rpc, meta } = innerEnv;
  const dataset = encodeURIComponent(meta.dataset || meta.bindingName);
  const writeUrl = "http://erlang-rpc.internal/rpc/v1/analytics/" + dataset + "/write";

  return {
    writeDataPoint(point = {}) {
      return rpc.fetch(writeUrl, {
        method: "POST",
        headers: { "content-type": "application/json" },
        body: JSON.stringify({
          worker: meta.worker,
          namespace: meta.namespace,
          dataset: meta.dataset || meta.bindingName,
          blobs: point.blobs || [],
          doubles: point.doubles || [],
          indexes: point.indexes || [],
          timestamp_ms: Date.now(),
        }),
      }).catch(() => {});
    },
  };
}
`

// HyperdriveBindingShimJS exposes Cloudflare Hyperdrive connection properties in-isolate.
const HyperdriveBindingShimJS = `// Internal extension module: "workerd-operator:hyperdrive-binding" (internal = true)
export default function createHyperdriveBinding(innerEnv) {
  const { meta } = innerEnv;
  const cfg = meta.config || {};
  let connectionString = cfg.connectionString || "";
  let host = cfg.host || "localhost";
  let port = Number(cfg.port || 5432);
  let user = cfg.user || "postgres";
  let password = cfg.password || "";
  let database = cfg.database || "postgres";
  const scheme = cfg.scheme || "postgres";

  if (connectionString) {
    try {
      const parsed = new URL(connectionString);
      if (parsed.hostname) host = parsed.hostname;
      if (parsed.port) port = Number(parsed.port);
      if (parsed.username) user = decodeURIComponent(parsed.username);
      if (parsed.password) password = decodeURIComponent(parsed.password);
      if (parsed.pathname && parsed.pathname.length > 1) database = parsed.pathname.slice(1);
    } catch (_) {}
  } else {
    const auth = password ? encodeURIComponent(user) + ":" + encodeURIComponent(password) : encodeURIComponent(user);
    connectionString = scheme + "://" + auth + "@" + host + ":" + port + "/" + database;
  }

  return Object.freeze({
    id: meta.id || meta.bindingName,
    connectionString,
    host,
    port,
    user,
    password,
    database,
  });
}
`

// RateLimitBindingShimJS implements Cloudflare Workers Rate Limiting API over Erlang RPC.
const RateLimitBindingShimJS = `// Internal extension module: "workerd-operator:ratelimit-binding" (internal = true)
export default function createRateLimitBinding(innerEnv) {
  const { rpc, meta } = innerEnv;
  const ns = encodeURIComponent(meta.namespaceId || meta.bindingName);
  const checkUrl = "http://erlang-rpc.internal/rpc/v1/ratelimit/" + ns + "/check";

  return {
    async limit(opts = {}) {
      const res = await rpc.fetch(checkUrl, {
        method: "POST",
        headers: { "content-type": "application/json" },
        body: JSON.stringify({
          key: String(opts.key || ""),
          limit: Number(meta.limit || 100),
          period: Number(meta.period || 60),
          worker: meta.worker,
          namespace: meta.namespace,
        }),
      });
      if (!res.ok) {
        throw new Error("RateLimit.limit failed (" + res.status + "): " + (await res.text()));
      }
      const env = await res.json();
      const result = env && env.result ? env.result : env;
      return {
        success: Boolean(result && result.success),
        remaining: result && result.remaining,
        resetAtMs: result && result.reset_at_ms,
      };
    },
  };
}
`

// AssetsBindingShimJS serves static assets from Erlang RPC (/rpc/v1/assets/:worker/*) when no local disk mount exists.
const AssetsBindingShimJS = `// Internal extension module: "workerd-operator:assets-binding" (internal = true)
export default function createAssetsBinding(innerEnv) {
  const { rpc, meta } = innerEnv;
  const worker = encodeURIComponent(meta.worker || "");
  return {
    async fetch(input, init) {
      const req = input instanceof Request ? input : new Request(input, init);
      const url = new URL(req.url);
      const path = url.pathname.startsWith("/") ? url.pathname : "/" + url.pathname;
      return rpc.fetch("http://erlang-rpc.internal/rpc/v1/assets/" + worker + path + url.search, {
        method: req.method,
        headers: req.headers,
      });
    },
  };
}
`

// IngressWorkerJS bridges HTTP requests to userWorker.fetch() while also exposing
// /__workerd_cron (and /__scheduled) -> userWorker.scheduled() and /__workerd_queue -> userWorker.queue().
const IngressWorkerJS = `export default {
  async fetch(request, env) {
    const url = new URL(request.url);
    if (url.pathname === "/__workerd_cron" || url.pathname === "/__scheduled") {
      let cron = url.searchParams.get("cron") || "* * * * *";
      let scheduledTime = Date.now();
      if (request.method === "POST") {
        try {
          const body = await request.json();
          if (body && body.cron) cron = String(body.cron);
          if (body && body.scheduledTime) scheduledTime = Number(body.scheduledTime);
        } catch (_) {}
      }
      await env.TARGET.scheduled({ cron, scheduledTime });
      return new Response(
        JSON.stringify({ ok: true, cron, scheduledTime }),
        { status: 200, headers: { "content-type": "application/json" } }
      );
    }
    if (url.pathname === "/__workerd_queue" || request.headers.get("x-workerd-queue-batch") === "true") {
      const payload = await request.json();
      const batch = {
        queue: (payload && payload.queue) || "default",
        messages: (payload && payload.messages) || [],
      };
      await env.TARGET.queue(batch);
      return new Response(
        JSON.stringify({ ok: true, queue: batch.queue, delivered: batch.messages.length }),
        { status: 200, headers: { "content-type": "application/json" } }
      );
    }
    return env.TARGET.fetch(request);
  },
};
`

// HealthWorkerJS serves Kubernetes readiness/liveness probes on the dedicated :8081 health socket.
const HealthWorkerJS = `export default {
  async fetch(request, env) {
    const url = new URL(request.url);
    if (url.pathname === "/healthz" || url.pathname === "/readyz" || url.pathname === "/") {
      return new Response(
        JSON.stringify({
          ok: true,
          worker: env.WORKER_NAME,
          namespace: env.WORKER_NAMESPACE,
          version: env.WORKER_VERSION,
        }),
        {
          status: 200,
          headers: { "content-type": "application/json" },
        }
      );
    }
    return new Response("Not Found", { status: 404 });
  },
};
`

// TailWorkerJS forwards workerd TraceItem batches to the Erlang RPC HTTP bridge (/rpc/v1/tail).
const TailWorkerJS = `export default {
  async tail(events, env) {
    try {
      await env.ERLANG_RPC.fetch("http://erlang-rpc.internal/rpc/v1/tail", {
        method: "POST",
        headers: {
          "content-type": "application/json",
          "x-worker-name": String(env.WORKER_NAME || ""),
        },
        body: JSON.stringify({
          worker: env.WORKER_NAME,
          namespace: env.WORKER_NAMESPACE,
          events,
        }),
      });
    } catch (_err) {
      // Best-effort tail delivery: never interrupt user Worker traffic if RPC is restarting.
    }
  },
};
`
