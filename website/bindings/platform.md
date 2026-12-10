# Platform Runtime Bindings

Four official Cloudflare platform bindings run natively inside `workerd-operator`'s operator + Erlang runtime (`enabled: true` by default) with zero external services required: **Dispatcher (Workers for Platforms)**, **Dynamic Worker Loaders**, **Version Metadata**, and **Workflows**.

---

## 1. Dispatcher — Workers for Platforms (`dispatcher`)

Build multi-tenant platforms where a dispatch Worker routes requests dynamically to customer-uploaded user Workers in a dispatch namespace.

### Configuration

```toml
# wrangler.toml
[[dispatch_namespaces]]
binding = "DISPATCHER"
namespace = "customer-workers"
```

### Worker Usage

```js
export default {
  async fetch(request, env) {
    const tenant = new URL(request.url).hostname.split(".")[0];
    const userWorker = env.DISPATCHER.get(tenant, {
      props: { tenantId: tenant, plan: "enterprise" },
    });
    return userWorker.fetch(request);
  },
};
```

### How It Works
- `workerd_binding_dispatcher.erl` maintains a dispatch namespace → script routing table in ETS and falls back to matching deployed Workers in `workerd_rpc_registry` (`<scriptName>` or `<namespace>--<scriptName>`).
- Injects `X-Workerd-Dispatch-Namespace`, `X-Workerd-Dispatch-Script`, and base64-encoded JSON `X-Workerd-Props` headers on every dispatched request.
- Throws an Error if the target script is not registered in the namespace.

Helm toggle: `bindings.dispatcher.enabled: true`.

---

## 2. Dynamic Worker Loaders (`worker_loader`)

Dynamically load and execute untrusted or AI-generated JavaScript/ESM Workers on demand inside an isolated sandbox.

### Configuration

```toml
# wrangler.toml
[[worker_loaders]]
binding = "LOADER"
```

```yaml
# Helm values.yaml
bindings:
  worker_loader:
    enabled: true
    workerdBinary: ""        # Optional path to local workerd binary for ephemeral sandbox processes
    maxCachedIsolates: 64
```

### Worker Usage

```js
export default {
  async fetch(request, env) {
    // Cached by ID (callback runs lazily on cache miss)
    const stub = env.LOADER.get("calc-v1", async () => ({
      compatibilityDate: "2026-10-01",
      mainModule: "index.js",
      modules: {
        "index.js": `
          export default {
            fetch(req) {
              return Response.json({ ok: true, path: new URL(req.url).pathname });
            }
          };
        `,
      },
      globalOutbound: null, // Block outbound internet access
    }));

    return stub.fetch(request);
  },
};
```

Also supports `env.LOADER.load(code)` for uncached ephemeral sandboxes and `stub.getEntrypoint(name?, options?)`.

When `WORKER_LOADER_WORKERD_BIN` (`bindings.worker_loader.workerdBinary`) is configured, `workerd_binding_worker_loader.erl` spawns ephemeral sandboxed `workerd` processes on loopback ports with `globalOutbound` enforcement and caches definitions in ETS with LRU/TTL eviction.

---

## 3. Version Metadata (`version_metadata`)

Injects deployment version identity directly into the Worker isolate as a zero-overhead synchronous `json` binding populated by `capnpgen` from `Worker.spec.activeVersionId`, `Worker.spec.annotations["workers/tag"]`, and the deploy timestamp.

### Configuration

```toml
# wrangler.toml
[version_metadata]
binding = "CF_VERSION_METADATA"
```

### Worker Usage

```js
export default {
  async fetch(request, env) {
    return Response.json({
      id: env.CF_VERSION_METADATA.id,
      tag: env.CF_VERSION_METADATA.tag,
      timestamp: env.CF_VERSION_METADATA.timestamp,
    });
  },
};
```

Helm toggle: `bindings.version_metadata.enabled: true`.

---

## 4. Workflows (`workflows`)

Durable multi-step execution with automatic step memoization, idempotent retries, sleep timers, pause/resume/terminate/restart lifecycle controls, and external event waiting.

### Configuration

```toml
# wrangler.toml
[[workflows]]
name = "order-fulfillment"
binding = "ORDER_WORKFLOW"
class_name = "OrderWorkflow"
```

```yaml
# Helm values.yaml
bindings:
  workflows:
    enabled: true
    provider: "native"   # native (Erlang durable ETS state machine) | temporal
    endpoint: ""         # Optional Temporal endpoint when provider=temporal
```

### Worker Usage

```js
import { WorkflowEntrypoint } from "cloudflare:workers";

export class OrderWorkflow extends WorkflowEntrypoint {
  async run(event, step) {
    const order = await step.do("validate-order", async () => {
      return { orderId: event.payload.orderId, valid: true };
    });

    await step.sleep("cool-off", "10 seconds");

    const approval = await step.waitForEvent("payment-confirmed", {
      type: "payment.succeeded",
      timeout: "1 hour",
    });

    return { order, approval };
  }
}

export default {
  async fetch(request, env) {
    const instance = await env.ORDER_WORKFLOW.create({
      params: { orderId: "ord_123" },
    });
    const status = await instance.status();
    return Response.json({ id: instance.id, status });
  },
};
```

Supported instance operations: `create()`, `createBatch()`, `get(id)`, `instance.status()`, `pause()`, `resume()`, `terminate()`, `restart()`, and `sendEvent({ type, payload })`. The Erlang workflow runner dispatches workflow runs via `POST http://worker-<name>:8080/__workerd_workflow` with memoized step persistence.
