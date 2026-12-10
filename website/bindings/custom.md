# Custom Bindings (`CustomBinding` CRD)

Extend Cloudflare Workers with **your own first-class bindings**—backed by built-in Erlang/OTP providers or any internal HTTP microservice—without patching `wrangler` or recompiling `workerd`.

## How Custom Bindings Work

1. A platform admin defines a `CustomBinding` CR (`workerd.io/v1alpha1`).
2. `workerd-operator` registers the binding type and provider config with `workerd-rpc` over TCP `:9090` (`binding.register`).
3. Developers attach the binding in `wrangler.toml` using standard `[[unsafe.bindings]]`.
4. When rendering `config.capnp`, `workerd-operator` injects a capability-isolated internal `wrapped` binding (`internal = true`, module `"workerd-operator:rpc-binding"` or your custom `clientShim`) onto `env.<NAME>`.
5. User Worker code calls any method (`await env.BILLING.charge("cust_123", 4900)`), which `workerd` forwards over an authenticated `ExternalServer` to `POST /rpc/v1/binding/invoke` on `workerd-rpc`.

Because the internal extension module is marked `internal = true`, untrusted Worker code can **never** import the module or contact `workerd-rpc` directly—only through the capability object bound on `env`.

---

## Built-In Erlang Providers

Five providers are built directly into `workerd-rpc` (`rpc/src/workerd_rpc_provider_*.erl`):

| `provider.kind` | Built-In `bindingType` | Methods & Behavior |
| --- | --- | --- |
| **`echo`** | `custom_echo` | `ping()`, `echo(...args)`, `add(a, b)`, `info()` — great for diagnostics & smoke tests |
| **`kv`** | `custom_kv` | `get(key)`, `put(key, val, opts?)`, `delete(key)`, `incr(key, delta?)`, `list(prefix?)` scoped by `config.prefix` |
| **`pubsub`** | `custom_pubsub` | `publish(topic, payload)`, `history(topic, limit?)`, `topics()` via Erlang `pg` + ETS |
| **`redis`** | `custom_redis` | Pure-Erlang RESP2 TCP client (`redis://host:port` or `memory://`): `get`, `set`, `del`, `incr`, `expire`, `cmd` |
| **`http_service`** | `custom_http` | Bridges to any HTTP microservice in Go, Rust, Python, Node, Java, etc. |
| **`erlang_builtin`** | *(custom)* | Invokes a custom compiled Erlang module (`provider.module`) implementing `-behaviour(workerd_rpc_binding)` |

---

## Step-by-Step: HTTP Microservice Binding

### 1. Apply a `CustomBinding` CR

```yaml
apiVersion: workerd.io/v1alpha1
kind: CustomBinding
metadata:
  name: billing-rpc
  namespace: workerd-system
spec:
  bindingType: billing_rpc
  description: "Internal billing microservice binding"
  provider:
    kind: http_service
    endpoint: "http://billing-svc.default.svc.cluster.local:8080/invoke"
    timeoutMs: 5000
    headers:
      X-Platform: workerd-operator
    secretRef:
      name: billing-api-key
      key: token
    defaultConfig:
      currency: USD
  methods:
    - charge
    - refund
    - getBalance
```

When invoked in default RPC mode, `workerd-rpc` sends `POST <endpoint>` with:

```json
{
  "worker": "checkout-worker",
  "namespace": "default",
  "binding_type": "billing_rpc",
  "binding_name": "BILLING",
  "config": { "currency": "USD", "env": "prod" },
  "method": "charge",
  "args": ["cust_123", 4900]
}
```

Your microservice returns either `{ "ok": true, "result": { ... } }` (or `{ "ok": false, "error": { "code": "...", "message": "..." } }`) or any raw JSON object directly.

::: tip Raw HTTP Mode
If `config.mode == "raw"` or the Worker calls `get`/`post`/`put`/`delete`/`request`, `http_service` sends an HTTP request to `endpoint + path` and returns `{ status, headers, body }`.
:::

### 2. Attach in `wrangler.toml`

```toml
[[unsafe.bindings]]
name = "BILLING"
type = "billing_rpc"
env = "prod"
```

### 3. Call From Your Worker

```js
export default {
  async fetch(request, env) {
    const receipt = await env.BILLING.charge("cust_123", 4900);
    const balance = await env.BILLING.getBalance("cust_123");
    return Response.json({ receipt, balance });
  },
};
```

---

## Custom JavaScript `clientShim`

By default, custom bindings use `"workerd-operator:rpc-binding"`, a JavaScript `Proxy` that forwards any async method call (`env.MY_BINDING.<method>(...args)`) to Erlang RPC.

To expose custom TypeScript/JS ergonomics (such as synchronous helpers, fluent builders, or client-side validation), supply `spec.clientShim` on your `CustomBinding` CR:

```yaml
apiVersion: workerd.io/v1alpha1
kind: CustomBinding
metadata:
  name: feature-flags
  namespace: workerd-system
spec:
  bindingType: feature_flags
  provider:
    kind: http_service
    endpoint: "http://flags.default.svc.cluster.local:8080/rpc"
  methods: ["evaluate"]
  clientShim: |
    export default function (innerEnv) {
      const meta = innerEnv.meta;
      async function call(method, args) {
        const res = await innerEnv.rpc.fetch("http://erlang-rpc.internal/rpc/v1/binding/invoke", {
          method: "POST",
          headers: { "Content-Type": "application/json" },
          body: JSON.stringify({
            worker: meta.worker,
            namespace: meta.namespace,
            binding_type: meta.bindingType,
            binding_name: meta.bindingName,
            config: meta.config,
            method,
            args,
          }),
        });
        const data = await res.json();
        if (!data.ok) throw new Error(data.error?.message || "RPC error");
        return data.result;
      }
      return {
        async isEnabled(flag, userId) {
          const out = await call("evaluate", [flag, userId]);
          return Boolean(out?.enabled);
        },
      };
    }
```

---

## Testing Custom Bindings Interactively

Test any registered `CustomBinding` without deploying a Worker—either in **Web UI → Custom Bindings → Test RPC** or via gRPC-Web:

```bash
curl -sS -X POST http://localhost:8787/grpc/workerd.v1.BindingService/TestCustomBinding \
  -H "Content-Type: application/json" \
  -H "Authorization: Bearer dev-token" \
  -d '{
    "bindingType": "custom_echo",
    "method": "add",
    "argsJson": "[19, 23]",
    "configJson": "{}"
  }' | jq
```
