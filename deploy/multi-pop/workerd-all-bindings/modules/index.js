import addWasm from "./add.wasm";

// Module-level counters for Queue consumer & Cron verification.
let queueBatchesProcessed = 0;
let queueMessagesProcessed = 0;
let lastQueueBatch = null;
let cronRuns = 0;
let lastCron = null;

// Real cloudflare/workerd Durable Object with transactional state storage.
export class EdgeCounter {
  constructor(state, env) {
    this.state = state;
    this.env = env;
  }

  async fetch(request) {
    const url = new URL(request.url);
    const delta = Number(url.searchParams.get("delta") || "1");
    let count = (await this.state.storage.get("count")) || 0;
    if (url.pathname === "/reset") {
      count = 0;
    } else if (url.pathname !== "/get") {
      count += Number.isFinite(delta) ? delta : 1;
    }
    await this.state.storage.put("count", count);
    return new Response(
      JSON.stringify({
        count,
        pop: this.env.POP_ID,
        region: this.env.POP_REGION,
      }),
      { status: 200, headers: { "content-type": "application/json" } }
    );
  }
}

function jsonResponse(payload, env, status = 200) {
  return new Response(JSON.stringify(payload, null, 2), {
    status,
    headers: {
      "content-type": "application/json; charset=utf-8",
      "x-workerd-pop": env.POP_ID || "unknown",
      "x-workerd-region": env.POP_REGION || "unknown",
      "x-workerd-role": env.POP_ROLE || "edge",
    },
  });
}

function toHex(buffer) {
  return [...new Uint8Array(buffer)]
    .map((b) => b.toString(16).padStart(2, "0"))
    .join("");
}

async function runKV(env, url) {
  const key = (url && url.searchParams.get("key")) || "showcase:last-writer";
  const readOnly = Boolean(url && url.searchParams.get("read_only") === "1");
  const writtenVal =
    (url && url.searchParams.get("value")) ||
    `${env.POP_ID}@${new Date().toISOString()}`;

  if (!readOnly) {
    await env.APP_KV.put(key, writtenVal);
  }
  const readBack = await env.APP_KV.get(key);
  const listed = await env.APP_KV.list({ prefix: "showcase:" });
  const ok = readOnly ? readBack !== null : readBack === writtenVal;

  return {
    ok,
    binding: "kv_namespace (APP_KV)",
    pop: env.POP_ID,
    key,
    read_only: readOnly,
    written: readOnly ? undefined : writtenVal,
    read_back: readBack,
    keys_count: Array.isArray(listed.keys) ? listed.keys.length : 0,
  };
}

async function runDO(env, url) {
  const counterName = (url && url.searchParams.get("name")) || "global-counter";
  const id = env.COUNTER.idFromName(counterName);
  const stub = env.COUNTER.get(id);
  const res = await stub.fetch("http://do.internal/increment");
  const data = await res.json();
  return {
    ok: res.ok && typeof data.count === "number" && data.count >= 1,
    binding: "durable_object_namespace (COUNTER -> EdgeCounter)",
    pop: env.POP_ID,
    object_name: counterName,
    count: data.count,
  };
}

async function runR2(env, url) {
  const key = (url && url.searchParams.get("key")) || `showcase/${env.POP_ID}.txt`;
  const payload = `R2 object written by ${env.POP_ID} (${env.POP_REGION}) at ${new Date().toISOString()}`;
  const putRes = await env.ASSETS_BUCKET.put(key, payload, {
    httpMetadata: { contentType: "text/plain; charset=utf-8" },
    customMetadata: { pop: env.POP_ID, region: env.POP_REGION },
  });
  const got = await env.ASSETS_BUCKET.get(key);
  const gotText = got ? await got.text() : null;
  const head = await env.ASSETS_BUCKET.head(key);
  const list = await env.ASSETS_BUCKET.list({ prefix: "showcase/" });

  return {
    ok: gotText === payload && head !== null && Array.isArray(list.objects) && list.objects.length >= 1,
    binding: "r2_bucket (ASSETS_BUCKET -> assets-bucket)",
    pop: env.POP_ID,
    bucket: "assets-bucket",
    key,
    size: got ? got.size : 0,
    etag: (putRes && putRes.etag) || (head && head.etag) || "",
    content_matches: gotText === payload,
    listed_count: list.objects ? list.objects.length : 0,
  };
}

async function runD1(env) {
  await env.APP_DB.exec(
    "CREATE TABLE IF NOT EXISTS showcase_events (id INTEGER PRIMARY KEY AUTOINCREMENT, pop TEXT, region TEXT, ts INTEGER)"
  );
  const now = Date.now();
  await env.APP_DB.prepare(
    "INSERT INTO showcase_events (pop, region, ts) VALUES (?, ?, ?)"
  )
    .bind(env.POP_ID, env.POP_REGION, now)
    .run();

  const query = await env.APP_DB.prepare(
    "SELECT id, pop, region, ts FROM showcase_events ORDER BY id DESC LIMIT 5"
  ).all();

  const rows = query.results || [];
  return {
    ok: Boolean(query.success) && rows.length >= 1,
    binding: "d1 (APP_DB -> sqlite)",
    pop: env.POP_ID,
    database: "edge-showcase-db",
    row_count: rows.length,
    latest_row: rows[0] || null,
  };
}

async function runQueue(env) {
  const msg = {
    pop: env.POP_ID,
    region: env.POP_REGION,
    job: "edge-showcase-event",
    ts: Date.now(),
  };
  await env.JOBS_QUEUE.send(msg);
  return {
    ok: true,
    binding: "queue (JOBS_QUEUE -> jobs-queue)",
    pop: env.POP_ID,
    queue: "jobs-queue",
    sent_message: msg,
    consumer_batches_processed: queueBatchesProcessed,
    consumer_messages_processed: queueMessagesProcessed,
    last_consumed_batch: lastQueueBatch,
  };
}

async function runAnalytics(env, ctx) {
  const writePromise = env.METRICS.writeDataPoint({
    blobs: [env.POP_ID, env.POP_REGION, "all-bindings-showcase"],
    doubles: [1, Date.now()],
    indexes: [env.POP_ID],
  });
  if (ctx && typeof ctx.waitUntil === "function") {
    ctx.waitUntil(writePromise);
  }
  await writePromise;
  return {
    ok: true,
    binding: "analytics_engine (METRICS -> edge_metrics)",
    pop: env.POP_ID,
    dataset: "edge_metrics",
    written: true,
  };
}

async function runRateLimit(env, url) {
  const key = (url && url.searchParams.get("key")) || `showcase:${env.POP_ID}`;
  const res = await env.RATE_LIMITER.limit({ key });
  return {
    ok: typeof res.success === "boolean",
    binding: "ratelimit (RATE_LIMITER)",
    pop: env.POP_ID,
    key,
    allowed: res.success,
    remaining: res.remaining,
    reset_at_ms: res.resetAtMs,
  };
}

async function runHyperdrive(env) {
  const hd = env.PRIMARY_DB;
  return {
    ok: Boolean(hd && hd.host && hd.port && hd.database),
    binding: "hyperdrive (PRIMARY_DB)",
    pop: env.POP_ID,
    id: hd.id,
    host: hd.host,
    port: hd.port,
    database: hd.database,
    user: hd.user,
    has_connection_string: Boolean(hd.connectionString),
  };
}

async function runCrypto(env) {
  const payload = new TextEncoder().encode(`workerd-anycast:${env.POP_ID}:${env.POP_REGION}`);
  const sig = await crypto.subtle.sign("HMAC", env.HMAC_KEY, payload);
  const verified = await crypto.subtle.verify("HMAC", env.HMAC_KEY, sig, payload);
  return {
    ok: verified && sig.byteLength === 32,
    binding: "crypto_key (HMAC_KEY -> HMAC-SHA256)",
    pop: env.POP_ID,
    algorithm: "HMAC-SHA256",
    signature_bytes: sig.byteLength,
    signature_hex: toHex(sig),
    verified,
  };
}

async function runWasm(env) {
  const inst = await WebAssembly.instantiate(addWasm);
  const result = inst.exports.add(19, 23);
  return {
    ok: result === 42,
    binding: "wasm (./add.wasm)",
    pop: env.POP_ID,
    expression: "add(19, 23)",
    result,
  };
}

async function runAssets(env) {
  const txtRes = await env.STATIC_ASSETS.fetch("http://assets.internal/hello.txt");
  const jsonRes = await env.STATIC_ASSETS.fetch("http://assets.internal/manifest.json");
  const helloTxt = txtRes.ok ? (await txtRes.text()).trim() : null;
  const manifest = jsonRes.ok ? await jsonRes.json() : null;
  return {
    ok: txtRes.ok && jsonRes.ok && Boolean(helloTxt) && Boolean(manifest),
    binding: "assets (STATIC_ASSETS -> DiskDirectory)",
    pop: env.POP_ID,
    hello_txt: helloTxt,
    manifest,
  };
}

async function runService(env) {
  const res = await env.ECHO_SVC.fetch("http://svc-helper.internal/inspect", {
    headers: { "x-caller-worker": "all-bindings-showcase" },
  });
  const body = await res.json();
  return {
    ok: res.ok && body.ok === true && body.service === "svc-helper",
    binding: "service (ECHO_SVC -> svc-helper)",
    pop: env.POP_ID,
    downstream: body,
  };
}

async function runCustom(env) {
  const ping = await env.CUSTOM_ECHO.ping();
  const echo = await env.CUSTOM_ECHO.echo("hello-custom", env.POP_ID);
  const sum = await env.CUSTOM_ECHO.add(19, 23);

  const kvKey = `showcase:${env.POP_ID}`;
  await env.CUSTOM_KV.put(kvKey, `written-via-custom-kv:${env.POP_ID}`);
  const kvVal = await env.CUSTOM_KV.get(kvKey);
  const counter = await env.CUSTOM_KV.incr("showcase:hits", 1);

  return {
    ok: Boolean(ping && ping.pong === true && sum === 42 && kvVal === `written-via-custom-kv:${env.POP_ID}`),
    binding: "custom (CUSTOM_ECHO: custom_echo + CUSTOM_KV: custom_kv)",
    pop: env.POP_ID,
    custom_echo: { ping, echo, add_result: sum },
    custom_kv: { key: kvKey, value: kvVal, hits: counter },
  };
}

async function safeRun(fn) {
  const t0 = Date.now();
  try {
    const res = await fn();
    return { ...res, duration_ms: Date.now() - t0 };
  } catch (err) {
    return {
      ok: false,
      error: err && err.message ? err.message : String(err),
      duration_ms: Date.now() - t0,
    };
  }
}

export default {
  async fetch(request, env, ctx) {
    const url = new URL(request.url);
    const rawPath = url.pathname.replace(/\/+$/, "") || "/";
    const p = rawPath.startsWith("/api/") ? rawPath.slice(4) : rawPath;

    if (p === "/healthz") {
      return jsonResponse({ ok: true, pop: env.POP_ID, region: env.POP_REGION, role: env.POP_ROLE }, env);
    }

    if (p === "/") {
      return jsonResponse(
        {
          ok: true,
          worker: "all-bindings-showcase",
          pop: env.POP_ID,
          region: env.POP_REGION,
          coast: env.POP_COAST,
          role: env.POP_ROLE,
          greeting: env.GREETING,
          cron_runs: cronRuns,
          last_cron: lastCron,
          endpoints: [
            "/bindings/all",
            "/bindings/kv",
            "/bindings/do",
            "/bindings/r2",
            "/bindings/d1",
            "/bindings/queue",
            "/bindings/analytics",
            "/bindings/ratelimit",
            "/bindings/hyperdrive",
            "/bindings/crypto",
            "/bindings/wasm",
            "/bindings/assets",
            "/bindings/service",
            "/bindings/custom",
          ],
        },
        env
      );
    }

    switch (p) {
      case "/bindings/kv":
        return jsonResponse(await safeRun(() => runKV(env, url)), env);
      case "/bindings/do":
        return jsonResponse(await safeRun(() => runDO(env, url)), env);
      case "/bindings/r2":
        return jsonResponse(await safeRun(() => runR2(env, url)), env);
      case "/bindings/d1":
        return jsonResponse(await safeRun(() => runD1(env)), env);
      case "/bindings/queue":
        return jsonResponse(await safeRun(() => runQueue(env)), env);
      case "/bindings/analytics":
        return jsonResponse(await safeRun(() => runAnalytics(env, ctx)), env);
      case "/bindings/ratelimit":
        return jsonResponse(await safeRun(() => runRateLimit(env, url)), env);
      case "/bindings/hyperdrive":
        return jsonResponse(await safeRun(() => runHyperdrive(env)), env);
      case "/bindings/crypto":
        return jsonResponse(await safeRun(() => runCrypto(env)), env);
      case "/bindings/wasm":
        return jsonResponse(await safeRun(() => runWasm(env)), env);
      case "/bindings/assets":
        return jsonResponse(await safeRun(() => runAssets(env)), env);
      case "/bindings/service":
        return jsonResponse(await safeRun(() => runService(env)), env);
      case "/bindings/custom":
        return jsonResponse(await safeRun(() => runCustom(env)), env);
      case "/bindings/all": {
        const started = Date.now();
        const bindings = {
          kv: await safeRun(() => runKV(env, url)),
          do: await safeRun(() => runDO(env, url)),
          r2: await safeRun(() => runR2(env, url)),
          d1: await safeRun(() => runD1(env)),
          queue: await safeRun(() => runQueue(env)),
          analytics: await safeRun(() => runAnalytics(env, ctx)),
          ratelimit: await safeRun(() => runRateLimit(env, url)),
          hyperdrive: await safeRun(() => runHyperdrive(env)),
          crypto: await safeRun(() => runCrypto(env)),
          wasm: await safeRun(() => runWasm(env)),
          assets: await safeRun(() => runAssets(env)),
          service: await safeRun(() => runService(env)),
          custom: await safeRun(() => runCustom(env)),
        };
        const entries = Object.values(bindings);
        const passed = entries.filter((b) => b.ok === true).length;
        const failed = entries.length - passed;
        return jsonResponse(
          {
            ok: failed === 0,
            worker: "all-bindings-showcase",
            pop: env.POP_ID,
            region: env.POP_REGION,
            coast: env.POP_COAST,
            role: env.POP_ROLE,
            duration_ms: Date.now() - started,
            summary: { passed, failed, total: entries.length },
            bindings,
          },
          env,
          failed === 0 ? 200 : 500
        );
      }
      default:
        return jsonResponse(
          { ok: false, error: "not_found", path: p, pop: env.POP_ID },
          env,
          404
        );
    }
  },

  async scheduled(controller) {
    cronRuns += 1;
    lastCron = { cron: controller.cron, scheduledTime: controller.scheduledTime };
    console.log("all-bindings-showcase scheduled:", controller.cron, controller.scheduledTime);
  },

  async queue(batch) {
    queueBatchesProcessed += 1;
    queueMessagesProcessed += Array.isArray(batch.messages) ? batch.messages.length : 0;
    lastQueueBatch = {
      queue: batch.queue,
      count: Array.isArray(batch.messages) ? batch.messages.length : 0,
      received_at_ms: Date.now(),
    };
    console.log("all-bindings-showcase queue:", batch.queue, lastQueueBatch.count);
  },
};
