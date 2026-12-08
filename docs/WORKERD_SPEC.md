# `cloudflare/workerd` Runtime Specification for `workerd-operator`

Verified directly against [`cloudflare/workerd`](https://github.com/cloudflare/workerd) release **`v1.20261207.1`** (`HEAD` checked out in `/tmp/workerd-research/repo`), GitHub Releases API, npm registry (`workerd@1.20261207.1`), and Docker Hub (`docker.io/cloudflare/workerd`).

---

## 1. Linux Distribution, Container Images, and Kubernetes Pod Requirements

### 1.1 Official Distribution Channels

| Channel | Artifact / Coordinates | Platforms | Notes |
| --- | --- | --- | --- |
| **Official Docker/OCI Image** (Recommended for K8s) | `docker.io/cloudflare/workerd:1.20261207.1` (tags: `<VERSION>`, `latest`, `beta`) | `linux/amd64` (~63.0 MB), `linux/arm64` (~62.8 MB) | Signed with Sigstore Cosign keyless signing + SBOM/provenance. Verified live on Docker Hub. |
| **GitHub Release Binaries** | `https://github.com/cloudflare/workerd/releases/download/v1.20261207.1/workerd-linux-{64,arm64}.gz` | `linux-64` (50.8 MB gz), `linux-arm64` (49.7 MB gz) | Single gzip-compressed ELF binary (`gunzip` -> `chmod +x`). |
| **npm Packages** | `workerd@1.20261207.1` with optional deps `@cloudflare/workerd-linux-64`, `@cloudflare/workerd-linux-arm64` | `x86_64`, `arm64` | Node `>=16` wrapper bin; same underlying Linux binary. |

### 1.2 Runtime / OS / Base Image Requirements

From `README.md`, `docker/Dockerfile`, and `docker/README.md`:

- **Base image used officially:** `gcr.io/distroless/cc-debian13:nonroot`
  - **CRITICAL:** Must use `cc` (not `base`), because `glibc`'s `backtrace()` (called by `workerd` for stack traces) dynamically loads `libgcc_s.so.1`, which is present in `cc-debian13` but absent in `base-debian13`.
  - Contains: `/usr/local/bin/workerd`, empty `/data` owned by `65532:65532`, C/C++ runtime libs (`glibc`, `libgcc_s`), CA certificates, tzdata. No shell, no package manager.
- **glibc & CPU requirements:**
  - Linux **glibc 2.35+** (Debian 12/13, Ubuntu 22.04+, RHEL/Rocky 9+ — **NOT Alpine/musl**).
  - CPU ISA: `x86_64` with **SSE4.2 + CLMUL**, or `arm64` with **CRC (`armv8.1-a`)**.
- **Default Entrypoint of `docker.io/cloudflare/workerd`:**
  ```dockerfile
  USER 65532:65532
  EXPOSE 8787
  ENTRYPOINT ["/usr/local/bin/workerd", "serve", "/app", "--socket-addr=http=*:8787"]
  ```
- **Overriding Entrypoint in Kubernetes (for Cap'n Proto configs):**
  ```yaml
  containers:
    - name: workerd
      image: docker.io/cloudflare/workerd:1.20261207.1
      command:
        - /usr/local/bin/workerd
        - serve
        - /etc/workerd/config.capnp
        - --experimental          # if using workerLoader, bundled kv/r2, cluster, etc.
        - --verbose               # optional stderr diagnostics
      securityContext:
        runAsNonRoot: true
        runAsUser: 65532
        runAsGroup: 65532
        allowPrivilegeEscalation: false
        readOnlyRootFilesystem: true
        capabilities:
          drop: ["ALL"]
  ```
- **Graceful Shutdown in Kubernetes (`workerd.capnp` `Config.shutdownDelayMs`):**
  - On `SIGTERM`, `workerd` waits `WORKERD_SHUTDOWN_DELAY_MS` (or `Config.shutdownDelayMs`, default `0`) while continuing to serve traffic (so kube-proxy / LB endpoints drain cleanly), then stops accepting new connections and drains in-flight requests.
  - A second `SIGTERM` drains immediately; `SIGINT` exits immediately.
  - Set `terminationGracePeriodSeconds` > `WORKERD_SHUTDOWN_DELAY_MS` + drain/stop timeout (e.g., `40`s for `20000`ms delay + `8000`ms stop timeout, per `samples/kubernetes/kubernetes.yaml`).
- **No external Cap'n Proto compiler needed:**
  - `src/workerd/server/schema-file.c++` embeds `/workerd/workerd.capnp` and `/capnp/c++.capnp` directly inside the `workerd` binary!
  - `workerd serve /etc/workerd/config.capnp` parses text `.capnp` files directly at startup (or `-b /path/config.bin` / `-b -` for pre-encoded binary Cap'n Proto via stdin).

---

## 2. Cap'n Proto Config Format (`src/workerd/server/workerd.capnp`)

A text `.capnp` config starts with `using Workerd = import "/workerd/workerd.capnp";` and defines a top-level constant of type `Workerd.Config`. (If only one `Workerd.Config` constant exists, `workerd serve config.capnp` picks it automatically; otherwise pass the constant name as the second positional arg.)

### 2.1 Top-Level `Config` Struct

```capnp
struct Config {
  services @0 :List(Service);           # Named services (private internal graph)
  sockets @1 :List(Socket);             # Listening sockets exposed externally
  v8Flags @2 :List(Text);               # Optional V8 flags (avoid in prod)
  extensions @3 :List(Extension);       # Custom JS extension modules (public or internal)
  autogates @4 :List(Text);             # Feature gates
  structuredLogging @5 :Bool = false;   # Deprecated; use `logging.structuredLogging`
  logging @6 :LoggingOptions;           # structuredLogging, stdoutPrefix, stderrPrefix
  cluster @7 :ClusterConfig;            # Optional experimental multi-pod DO cluster
  tracing @8 :TracingOptions;           # OTLP traces & logs export (/v1/traces, /v1/logs)
  shutdownDelayMs @9 :UInt32 = 0;       # Pre-drain SIGTERM delay (or WORKERD_SHUTDOWN_DELAY_MS)
}
```

> **Implicit `"internet"` service:** If `services` does not define a service named `"internet"`, `workerd` implicitly defines one with `network = (allow = ["public"], tlsOptions = (trustBrowserCas = true))`. Workers use `"internet"` as their default `globalOutbound`.

### 2.2 `Socket` Struct

```capnp
sockets = [
  (
    name = "http",                      # Overrideable via --socket-addr http=*:8080 or --socket-fd http=3
    address = "*:8080",                 # "*:8080", "0.0.0.0:8080", "[::]:8080", "unix:/path", "unix-abstract:name"
    http = (
      style = host,                     # host (default) | proxy
      forwardedProtoHeader = "X-Forwarded-Proto",
      cfBlobHeader = "CF-Request-Metadata",
      injectRequestHeaders = [(name = "X-Runtime", value = "workerd-operator")],
      injectResponseHeaders = [(name = "Server", value = "workerd-operator")],
      capnpConnectHost = "capnp.internal:8080",  # Optional Cap'n Proto RPC over HTTP CONNECT
    ),
    # Alternatives to `http`: `https = (options = (...), tlsOptions = (...))`, `tcp = (...)`, `udp = (...)`
    service = "router",                 # ServiceDesignator (string shorthand for name = "router")
  ),
]
```

> **Note:** `Socket` does NOT natively map hostnames/paths to different services (see comment in `workerd.capnp:540`). Multi-worker routing by hostname/subdomain/path/header is performed either by a lightweight router/dispatcher Worker inside `workerd`, by Kubernetes Ingress/Gateway API -> per-worker Service, or both.

### 2.3 `Service` Union Variants

Each entry in `Config.services` has `name @0 :Text` and one of:
- `worker @2 :Worker` — A JavaScript/Wasm/Python Worker.
- `external @4 :ExternalServer` — Fixed backend server (`address`, union of `http :HttpOptions`, `https :group { options, tlsOptions, certificateHost }`, `tcp :group { tlsOptions, certificateHost }`). Supports DNS names (`erlang-rpc.workerd-system.svc.cluster.local:8081`), IPs, `unix:/path`, `unix-abstract:name`, and CLI override `--external-addr <name>=<addr>`. **All `fetch()` calls on a binding to an `ExternalServer` go to that exact backend regardless of the URL's host/scheme**, preserving the original `Host` header or injecting custom auth headers via `HttpOptions.injectRequestHeaders`.
- `network @3 :Network` — Arbitrary network access filtered by `allow` / `deny` CIDR lists + special tokens (`"public"`, `"private"`, `"local"`, `"network"`, `"unix"`, `"unix-abstract"`) + `tlsOptions`. Prevents SSRF by default (`allow = ["public"]`).
- `disk @5 :DiskDirectory` — Local filesystem HTTP GET/HEAD/(optional PUT if `writable = true`) service (`path`, `writable`, `allowDotfiles`). Overrideable via `--directory-path <name>=<dir>`.
- `bucket @6 :ClusterBucket` — Experimental (`--experimental`) S3/GCS or `localDisk` object API used by R2.
- `assets @7 :AssetsService` — Experimental (`--experimental`) static assets router matching Wrangler `assets`.
- `cache @8 :CacheDirectory` — Experimental (`--experimental`) Cache API storage backing `Worker.cacheApiOutbound`.

### 2.4 `ServiceDesignator`

Referenced by sockets, service bindings, `globalOutbound`, `tails`, `kvNamespace`, `r2Bucket`, `queue`, etc.:

```capnp
# String shorthand (default entrypoint, empty props):
service = "my-service"

# Full form (named entrypoint + ctx.props JSON):
service = (
  name = "my-service",
  entrypoint = "NamedEntrypoint",   # Optional; default is `export default`
  props = (json = "{\"tenant\":\"acme\"}"),  # Delivered as `ctx.props` in target Worker
)
```

### 2.5 `Worker` Struct

```capnp
const myWorker :Workerd.Worker = (
  # Exactly ONE of: `modules`, `serviceWorkerScript`, or `inherit`
  modules = [
    # First module is the main entrypoint module!
    ( name = "index.js",      esModule = embed "index.js" ),        # or inline string "..."
    ( name = "legacy.cjs",    commonJsModule = "...", namedExports = ["foo"] ),
    ( name = "template.txt",  text = "hello" ),                     # imports as string
    ( name = "blob.bin",      data = 0x"deadbeef" ),                # imports as ArrayBuffer (or embed)
    ( name = "module.wasm",   wasm = embed "module.wasm" ),         # imports as WebAssembly.Module
    ( name = "cfg.json",      json = "{\"k\":1}" ),                 # imports as parsed JS value
    # Also: `pythonModule :Text`, `bundled :Text` (experimental: "/workerd/kv.js", "/workerd/r2.js", etc.)
  ],
  # OR legacy Service Worker format:
  # serviceWorkerScript = embed "sw.js",
  # OR Worker inheritance (shares same V8 isolate, overrides bindings/globalOutbound):
  # inherit = "base-worker-service",

  compatibilityDate = "2026-10-01",        # Required (unless inheriting)
  compatibilityFlags = ["nodejs_compat"],  # Optional
  bindings = [ ... ],                      # Delivered via `env` (ESM) or globals (SW)
  globalOutbound = "internet",             # Default "internet"; set to a custom service/Worker to control egress
  cacheApiOutbound = "cache-svc",          # Optional CacheDirectory service
  durableObjectNamespaces = [
    ( className = "Counter", uniqueKey = "stable-id-123", enableSql = true ),
  ],
  durableObjectStorage = (localDisk = "do-disk"),  # or `none = void` / `inMemory = void`
  tails = ["tail-collector"],              # List(ServiceDesignator) for tail() events
);
```

---

## 3. Complete `workerd` Binding Types Reference

From `Worker.Binding` in `src/workerd/server/workerd.capnp:861-1001`:

| Binding Field | Cap'n Proto Type | JS Value in `env.<NAME>` | Experimental? | Notes |
| --- | --- | --- | --- | --- |
| `text` | `Text` | `string` | No | Plain text vars & secrets (`plain_text` / `secret_text`). |
| `data` | `Data` | `ArrayBuffer` | No | Binary data blobs. |
| `json` | `Text` (JSON) | Parsed JS value | No | Structured JSON config (`json`). |
| `wasmModule` | `Data` | `WebAssembly.Module` | No | Deprecated; SW-only (ESM uses `modules[].wasm`). |
| `cryptoKey` | `CryptoKey` | `CryptoKey` | No | `raw`/`hex`/`base64`/`pkcs8`/`spki`/`jwk`, `algorithm`, `extractable`, `usages`. |
| `service` | `ServiceDesignator` | `Fetcher` (+ JS RPC stub) | No | Calls another Worker or `ExternalServer`. Supports `.fetch()`, `.connect()`, and JS RPC methods (compat >= `2024-04-03` or `rpc` flag). |
| `wrapped` | `WrappedBinding` | Any JS value returned by internal extension module | No | **Primary mechanism for Custom Bindings!** See Section 4. |
| `kvNamespace` | `ServiceDesignator` | `KVNamespace` | No | Converts KV ops to HTTP (`GET/PUT/DELETE /<key>`, `GET /?prefix=&cursor=`, `POST /bulk`) against target service! |
| `r2Bucket` | `ServiceDesignator` | `R2Bucket` | No | Converts R2 ops to HTTP/Cap'n Proto (`r2-api.capnp`) against target service. |
| `queue` | `ServiceDesignator` | `Queue` | No | Converts `send()`/`sendBatch()` to HTTP `POST https://fake-host/message` & `/batch` (`X-Msg-Fmt`, `X-Msg-Delay-Secs`). |
| `durableObjectNamespace` | `DurableObjectNamespaceDesignator` | `DurableObjectNamespace` | No | `{ className, serviceName? }` (or string shorthand `"ClassName"`). |
| `durableObjectClass` | `ServiceDesignator` | `DurableObjectClass` | Yes | For Facets (child DOs without storage namespace). |
| `parameter` | `{ type, optional }` | Filled by inheriting Worker | No | Abstract template Workers (`inherit`). |
| `fromEnvironment` | `Text` | `string \| null` | No | Reads `getenv(name)` from pod env (disallowed in cluster bucket deploys). |
| `analyticsEngine` | `ServiceDesignator` | `AnalyticsEngineDataset` | Yes | Forwards events over HTTP. |
| `hyperdrive` | `{ designator, database, user, password, scheme }` | `Hyperdrive` | No | Postgres pooling proxy binding. |
| `unsafeEval` | `Void` | `UnsafeEval` | Yes | Enables `eval()` / `new Function()`. |
| `memoryCache` | `{ id, limits }` | `MemoryCache` | Yes | Shared in-process cache across isolates. |
| `workerLoader` | `{ id? }` | `WorkerLoader` | Yes | **Dynamic Worker loading & caching!** See Section 5. |
| `workerdDebugPort` | `Void` | `WorkerdDebugPortConnector` | Yes | Local dev/testing only. |

> **Important insight for built-in bindings (`kvNamespace`, `queue`, `r2Bucket`):** Because `workerd` translates `kvNamespace` and `queue` operations into simple HTTP calls against ANY named `ServiceDesignator`, we can point `kvNamespace` and `queue` directly at our **Erlang RPC HTTP bridge** (`ExternalServer`) OR at workerd's built-in `/workerd/kv.js` / `/workerd/r2.js` Workers!

---

## 4. Custom Bindings Architecture (`wrapped` Bindings + `Extension` + Erlang RPC)

`workerd` provides a first-class, capability-secure mechanism for arbitrary custom bindings without modifying or recompiling `workerd`: **`Config.extensions` + `Worker.Binding.wrapped` + `ExternalServer`**.

### 4.1 How `wrapped` Bindings Work in `workerd` (Verified in `workerd-api.c++:730-763`)

1. **`Config.extensions`** registers ES modules globally for the `workerd` process:
   ```capnp
   extensions = [
     (
       modules = [
         (
           name = "workerd-operator:rpc-binding",  # MUST be a valid non-file: URL scheme (required by new_module_registry!)
           internal = true,                        # MUST be `true` for wrapped bindings; user code CANNOT import it directly
           esModule = embed "rpc-binding.js",
         ),
       ]
     )
   ]
   ```
   - `internal = true` enforces **capability security**: user Worker code cannot `import "workerd-operator:rpc-binding"` and cannot access the inner `ExternalServer` (Erlang RPC endpoint) directly — only through the object returned to `env.<BINDING_NAME>`.
2. **`Worker.Binding.wrapped`** binds an instance into the Worker's `env`:
   ```capnp
   bindings = [
     (
       name = "MY_REDIS",
       wrapped = (
         moduleName = "workerd-operator:rpc-binding",
         entrypoint = "default",   # Optional; defaults to "default"
         innerBindings = [
           ( name = "rpc", service = "erlang-rpc" ),
           ( name = "meta", json = "{\"bindingType\":\"redis\",\"bindingName\":\"MY_REDIS\",\"worker\":\"my-app\",\"config\":{\"prefix\":\"app:\"}}" ),
         ],
       ),
     ),
   ]
   ```
3. **Initialization (`workerd-api.c++:730-758`):**
   - `workerd` resolves the internal module `moduleName`, builds a private `env` JS object containing `innerBindings`, invokes `moduleNs[entrypoint](env)`, and places the **returned JS value** on the user Worker's `env.MY_REDIS`.
   - For standard Cap'n Proto `wrapped` bindings, the entrypoint can return **any JS value** — including a custom class instance OR a JavaScript **`Proxy`**!

### 4.2 Generic `Proxy`-Based Custom Binding Shim (Zero-Code-Per-Method!)

With a single internal extension module `"workerd-operator:rpc-binding"`, **any** custom binding type registered in Kubernetes works automatically:

```js
// Internal extension module: "workerd-operator:rpc-binding" (internal = true)
export default function createCustomBinding(innerEnv) {
  const { rpc, meta } = innerEnv;
  // meta = { bindingType, bindingName, worker, namespace, config }

  const invoke = async (method, args) => {
    const res = await rpc.fetch("http://erlang-rpc.internal/rpc/v1/binding/invoke", {
      method: "POST",
      headers: {
        "content-type": "application/json",
        "x-worker-name": meta.worker,
        "x-binding-type": meta.bindingType,
        "x-binding-name": meta.bindingName,
      },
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

    if (!res.ok) {
      const errText = await res.text();
      throw new Error(`CustomBinding(${meta.bindingName}.${method}) RPC failed (${res.status}): ${errText}`);
    }
    const envelope = await res.json();
    if (!envelope.ok) {
      const err = new Error(envelope.error?.message || "RPC binding error");
      if (envelope.error?.code) err.code = envelope.error.code;
      throw err;
    }
    return envelope.result;
  };

  // Dynamic Proxy: ANY `await env.MY_BINDING.doThing(a, b)` maps straight to Erlang RPC!
  return new Proxy(Object.create(null), {
    get(_target, prop) {
      if (prop === "then" || typeof prop === "symbol") return undefined;
      if (prop === "__bindingMeta") return meta;
      return (...args) => invoke(String(prop), args);
    },
  });
}
```

### 4.3 Custom JS Shims per Binding Type + RPC-Serializable `WrappedBinding`

1. **Custom JS Client Shims (Optional):** A Kubernetes `BindingProvider` / `CustomBindingType` CRD can optionally supply a custom ES module (`clientModule`) for rich ergonomics (e.g., streaming responses, `ArrayBuffer`/base64 encoding, typed helpers, local validation). The operator embeds it as an additional internal module in `Config.extensions` (e.g., `"workerd-operator:binding-redis"`).
2. **Serializable `WrappedBinding` (for `workerLoader` / JS RPC transfer):**
   - Verified in `src/workerd/api/wrapped-binding.h` and `src/workerd/api/wrapped-binding.c++`:
   - If a wrapped binding needs to be passed into a **dynamically loaded Worker** via `workerLoader`'s `env` object (or over JS RPC / `ctx.props`), its wrapper class MUST:
     1. Import `wrappedBinding` from `"cloudflare-internal:wrapped-binding"` and extend `wrappedBinding.WrappedBinding`, passing `env.fetcher` to `super(env.fetcher)`.
     2. Have a **single** inner binding named `"fetcher"` pointing to a `ServiceDesignator` (carrying per-binding metadata in `props = (json = "...")` or a dispatcher `WorkerEntrypoint` stub!).
     3. Export `default` as the factory function.
   - When serialized across isolate boundaries (e.g. from the dispatcher Worker into a dynamic Worker's `env`), `workerd` serializes `(fetcher, moduleName)` and automatically re-instantiates the wrapper inside the dynamic Worker's isolate!
   - **Alternative for `workerLoader`:** Pass a `WorkerEntrypoint` stub via `ctx.exports.CustomBindingProxy({ props: { ... } })` into `code.env`. Note that `WorkerEntrypoint` requires known method names (e.g., `call(method, ...args)` or `fetch()`), whereas a `WrappedBinding` subclass (or a `CustomBindingType`-specific `WorkerEntrypoint` class) can expose idiomatic method names like `env.MY_BINDING.get(key)` / `env.MY_BINDING.doThing(...)`.

### 4.4 End-to-End Flow: `wrangler.toml` -> K8s CRD -> `workerd` -> Erlang RPC -> Backend

1. **Platform admin registers a custom binding provider** in K8s (e.g., `CustomBinding` / `BindingType` CRD: `type: "redis"` or `type: "http-proxy"` or `type: "erlang-module"`, specifying backend target/config/Erlang handler module and optional JS shim).
2. **Developer declares the binding in `wrangler.toml` / `wrangler.jsonc`** (e.g., `[[unsafe.bindings]]` with `name = "MY_CACHE"`, `type = "redis"`, `instance = "shared-redis"` — exact Wrangler pass-through fields confirmed by `@wrangler-re`).
3. **Developer runs `wrangler deploy`** -> hits our Wrangler-compatible API -> stores Worker bundle + bindings -> creates/updates K8s `Worker` CR (and pushes bundle/binding metadata via Erlang RPC).
4. **User Worker calls `await env.MY_CACHE.doThing("foo", 42)`**:
   - `workerd` runs the internal `wrapped` binding shim -> `innerEnv.rpc.fetch("http://erlang-rpc.internal/rpc/v1/binding/invoke", ...)` over the `ExternalServer` service (`http = (injectRequestHeaders = [(name = "Authorization", value = "Bearer <pod-token>")])`).
   - **Erlang RPC layer** receives the HTTP/RPC invocation, routes across the Erlang cluster (distributed Erlang / `gen_server` / supervisor tree per binding provider!), executes the binding backend (Redis, Postgres, K8s Service HTTP, custom Erlang module, KV/Mnesia/ETS, etc.), and returns the JSON/binary result.

---

## 5. Multi-Worker Hosting, Dynamic Dispatch, and Clean Reloading

`workerd` supports **three** distinct multi-worker execution models. Understanding the exact trade-offs lets `workerd-operator` pick the best model (or combine them).

### Option A: Multi-Tenant Dynamic Dispatch Pool via `workerLoader` (`--experimental`)

- **How it works:** A Kubernetes `Deployment` of `workerd` pool pods runs a single static Cap'n Proto config containing:
  - One `router` / `dispatcher` Worker with `bindings = [(name = "LOADER", workerLoader = (id = "pool")), (name = "ERLANG_RPC", service = "erlang-rpc")]`.
  - One `ExternalServer` (`"erlang-rpc"`) pointing at the Erlang RPC sidecar or K8s Service.
  - `Config.extensions` containing internal `WrappedBinding` modules for custom bindings.
- **Routing & Hot Swapping:**
  - On each incoming HTTP request, the dispatcher determines the target Worker by hostname (`<worker>.workers.local`), path prefix (`/w/<worker>/...`), or header (`X-Worker-Name`).
  - Dispatcher queries `ERLANG_RPC` (with short in-isolate cache or push invalidation / version check) for `{ workerId, versionId, compatibilityDate, compatibilityFlags, mainModule, modules, bindings }`.
  - Calls `const stub = env.LOADER.get(`${workerId}:${versionId}`, async () => ({ compatibilityDate, compatibilityFlags, mainModule, modules, env: buildEnv(...), globalOutbound, tails }))`.
  - Calls `return stub.getEntrypoint().fetch(request)`.
  - **Version swap is atomic & zero-downtime:** Bumping `versionId` causes `env.LOADER.get()` to load the new isolate immediately while old requests finish cleanly on the previous isolate (and GC/idle eviction unloads unused isolates).
- **Exact `WorkerLoader` API & Limits (verified in `worker-loader.h`, `worker-loader.c++`, `loader.rs`):**
  - Requires `--experimental` CLI flag on `workerd serve`.
  - `env.LOADER.get(name, async () => WorkerCode)` caches by `name`; `env.LOADER.load(WorkerCode)` creates an uncached isolate.
  - `WorkerCode`: `{ compatibilityDate, compatibilityFlags?, allowExperimental?, limits?, mainModule, modules, env?, globalOutbound?, tails?, streamingTails? }`.
  - `modules` supports `{ js }`, `{ cjs }`, `{ text }`, `{ data: Uint8Array }`, `{ json }`, `{ wasm: Uint8Array | WebAssembly.Module }`, `{ py }`.
  - **Limits:** `MAX_DYNAMIC_WORKER_CODE_SIZE = 64 MiB`, `MAX_DYNAMIC_WORKER_ENV_SIZE = 1 MiB`.
  - **Caveats:**
    - Only supports **ES Modules** (not legacy `serviceWorkerScript`, unless wrapped in a tiny ESM adapter).
    - Dynamic worker `env` can only receive RPC-serializable values (`string`, `number`, JSON, `Fetcher`, `WorkerEntrypoint` stubs, and `WrappedBinding` subclasses — **not** arbitrary non-serializable JS `Proxy` objects!).
    - All Workers in the pool share pod memory/CPU limits (less hard isolation than per-Worker pods).

### Option B: Per-Worker Kubernetes `Deployment` (Dedicated Cap'n Proto Config per `Worker` CRD)

- **How it works:** For each `Worker` Custom Resource, the Go operator reconciles:
  - A `ConfigMap` / `Secret` (or ephemeral volume populated by an init container / sidecar fetching from Erlang RPC) containing `config.capnp` + module files.
  - A Kubernetes `Deployment` running `docker.io/cloudflare/workerd` with `command: ["/usr/local/bin/workerd", "serve", "/etc/workerd/config.capnp"]`.
  - A Kubernetes `Service` (and optional `Ingress` / route entry registered with the Erlang RPC / gateway router).
- **Advantages:**
  - **No `--experimental` flag required** for core Workers + `wrapped` bindings!
  - Full support for **both** `modules` (ESM/CJS/Wasm/Text/Data/JSON) **and** legacy `serviceWorkerScript`.
  - **Unrestricted `wrapped` bindings** (including the zero-boilerplate generic `Proxy` shim from Section 4.2, arbitrary `innerBindings`, custom per-CRD JS shims).
  - True Kubernetes pod-level isolation (CPU/memory requests & limits, HPA autoscaling, NetworkPolicies, SecurityContext, separate pod logs).
  - Clean zero-downtime updates via standard Kubernetes **RollingUpdate** (changing config hash annotation on PodTemplate triggers rolling replacement, combined with `WORKERD_SHUTDOWN_DELAY_MS` + `readinessProbe`).
  - Optional instant in-pod reload for dev mode via `workerd serve --watch` (verified in `cli/watch.rs` + `cli/process.rs`: 500ms debounce settle timer, then `exec`s itself keeping inherited sockets).
- **Trade-off:** Cold deploy latency is K8s pod startup time (~1–3s for already-cached distroless image) vs ~10ms for `workerLoader`.

### Option C: Hybrid / Recommended Architecture for `workerd-operator`

- **Recommended primary mode (Option B — Per-Worker Deployment with Erlang RPC Gateway/Sidecar)** OR **Dual-mode (`executionMode: dedicated | pool`)**:
  - **Dedicated Deployment per Worker (`Worker` CR -> K8s `Deployment` + `Service`)** gives true Kubernetes-native operator semantics (`kubectl get workers`, per-worker pods/logs/metrics/HPA, unrestricted `Proxy`-based `wrapped` bindings without needing `--experimental`, full ESM + Service Worker support, clean rolling rollouts).
  - A lightweight **HTTP Gateway / Edge Router** (in Go or a `workerd` router pod, backed by Erlang RPC routing table) routes `<worker>.<domain>` / `/workers/<worker>/*` to each Worker's K8s Service (or in `pool` mode, dispatches dynamically via `workerLoader`).
  - **Note on upstream `workerd` Cluster Mode (`Config.cluster`):** Useful if/when adding distributed Durable Objects over S3/GCS later, but note its bucket catalog (`deploy/catalog.json`) is read **only at startup** (requires pod restart to serve new deployments) and peer traffic is unencrypted.

---

## 6. Logging, `console.log`, Inspector, Tail Workers, and Execution Errors

Verified in `src/workerd/io/worker.c++`, `src/workerd/server/json-logger.c++`, `src/workerd/server/log-schema.capnp`, `src/node/internal/internal_inspect.ts`, `src/workerd/server/server/listen/mod.rs`, and `samples/tail-workers/`.

### 6.1 `console.*` and Structured JSON Logging

- **Default (unstructured) mode (`logging.structuredLogging = false`):**
  - `console.debug`, `console.info`, `console.log` -> **`stdout`**.
  - `console.warn`, `console.error` -> **`stderr`**.
  - Runtime/KJ logs & uncaught exceptions -> **`stderr`** (more detail with `--verbose`).
- **Structured JSON logging mode (`logging = (structuredLogging = true)` in `workerd.capnp`):**
  - **All** JS console logs AND KJ runtime logs are emitted as newline-delimited JSON to **`stdout`** (atomic per-line via `flockfile` in `json-logger.c++:77-105`!).
  - **JS `console.*` JSON shape** (`internal_inspect.ts:3019-3023`):
    ```json
    {"timestamp":1765215882123,"level":"log","message":"hello world"}
    ```
    Levels: `"debug"`, `"info"`, `"log"`, `"warn"`, `"error"`.
  - **KJ / runtime / exception JSON shape** (`log-schema.capnp`):
    ```json
    {"timestamp":1765215882123,"level":"error","source":"listen/mod.rs:393","message":"Uncaught exception: ..."}
    ```
    Levels: `"debug"`, `"info"`, `"warn"`, `"error"`, `"fatal"`.
  - **Caveat:** `structuredLogging` does not apply to legacy Service Worker syntax workers using the old module registry (`workerd.capnp:92`).
  - **Kubernetes benefit:** Enables clean structured log ingestion via `kubectl logs` or log collectors AND easy parsing for our Web UI / `wrangler tail`.

### 6.2 Worker Execution Errors

- When a Worker's `fetch()` throws an uncaught JS exception (or rejects):
  - `workerd` logs `Uncaught exception: <exception text + stack>` (to `stderr`, or structured JSON `stdout`).
  - The HTTP client receives a bare **`HTTP/1.1 500 Internal Server Error`** (`Content-Length: 21`, body: `Internal Server Error`) — stack traces are NOT leaked to external HTTP clients (`listen/mod.rs:389`).
  - If an inspector is attached, `Runtime.exceptionThrown` CDP events are emitted.
  - If a Tail Worker is configured, `event.exceptions` contains `{ name, message, timestamp }` and `event.outcome` is `"exception"`.

### 6.3 Tail Workers & OpenTelemetry Export (`wrangler tail` / Live Logs)

`workerd` gives us **two** clean ways to stream logs & traces into our Erlang RPC layer (powering both `wrangler tail` WebSockets and our Web UI live log viewer):

1. **Tail Worker (`Worker.tails = ["operator-tail"]`):**
   - Attach a built-in `operator-tail` Worker to every deployed user Worker's `tails` list in `config.capnp`.
   - After every request, `workerd` invokes `tail(events, env, ctx)` on `operator-tail` where each `TraceItem` has:
     - `scriptName`, `event` (request URL, method, headers, response status), `eventTimestamp`, `logs` (`[{ timestamp, level, message }]`), `exceptions` (`[{ timestamp, name, message }]`), `outcome` (`"ok" | "exception" | "exceededCpu" | ...`).
   - `operator-tail` forwards the batch via `env.ERLANG_RPC.fetch("http://erlang-rpc.internal/rpc/v1/tail", { method: "POST", body: JSON.stringify({ worker, events }) })`!
   - Erlang pub/sub (`pg` process groups) fans out live tail events immediately to connected `wrangler tail` WebSocket clients and the Web UI!
   - *(Avoid `streamingTails` — marked deprecated in `workerd.capnp:1288`: "will be deleted in a future refactor".)*
2. **Native OTLP Export (`Config.tracing`):**
   - `tracing = (otlp = "otel-collector", exportLogs = true, protocol = httpJson)` exports invocation spans (`/v1/traces`) and `console.*` + uncaught exception logs (`/v1/logs`) directly to an `ExternalServer` (or via env vars `OTEL_EXPORTER_OTLP_ENDPOINT` / `OTEL_EXPORTER_OTLP_PROTOCOL=http/json`).

### 6.4 V8 DevTools Inspector (`--inspector-addr`)

- Pass `-i 127.0.0.1:9229` (or `--inspector-addr`) to expose Chrome DevTools Protocol (CDP):
  - `GET /json/list` lists active Worker isolates (including dynamically loaded `workerLoader` isolates) and their `webSocketDebuggerUrl`.
  - Supports `Runtime.enable`, `Runtime.exceptionThrown`, `Runtime.consoleAPICalled`, `Runtime.getHeapUsage`, `Debugger.*`, CPU profiling.
  - Also supports `--control-fd <fd>` which writes JSON events `{"event":"listen","socket":"...","port":...}` and `{"event":"listen-inspector","port":...}` when binding ephemeral ports (`*:0`).
  - **Security:** Keep `--inspector-addr` disabled in production pods or bound strictly to `127.0.0.1` for `kubectl port-forward` / debug sessions.

---

## 7. Complete Example Generated `config.capnp` for `workerd-operator`

```capnp
using Workerd = import "/workerd/workerd.capnp";

const config :Workerd.Config = (
  services = [
    ( name = "main", worker = .userWorker ),
    ( name = "operator-tail", worker = .tailWorker ),
    (
      name = "erlang-rpc",
      external = (
        address = "workerd-rpc.workerd-system.svc.cluster.local:8081",
        http = (
          injectRequestHeaders = [
            ( name = "X-Workerd-Operator-Token", value = "REPLACE_PER_POD_TOKEN" ),
          ],
        ),
      ),
    ),
  ],

  sockets = [
    (
      name = "http",
      address = "*:8080",
      http = (
        forwardedProtoHeader = "X-Forwarded-Proto",
      ),
      service = "main",
    ),
  ],

  extensions = [
    (
      modules = [
        (
          name = "workerd-operator:rpc-binding",
          internal = true,
          esModule = embed "/etc/workerd/extensions/rpc-binding.js",
        ),
      ],
    ),
  ],

  logging = (
    structuredLogging = true,
  ),

  shutdownDelayMs = 5000,
);

const userWorker :Workerd.Worker = (
  modules = [
    ( name = "index.js", esModule = embed "/etc/workerd/modules/index.js" ),
  ],
  compatibilityDate = "2026-10-01",
  compatibilityFlags = ["nodejs_compat"],
  bindings = [
    ( name = "API_ENV", text = "production" ),
    ( name = "MY_KV", kvNamespace = ( name = "erlang-rpc", props = ( json = "{\"namespace\":\"kv-123\"}" ) ) ),
    (
      name = "MY_CUSTOM",
      wrapped = (
        moduleName = "workerd-operator:rpc-binding",
        innerBindings = [
          ( name = "rpc", service = "erlang-rpc" ),
          (
            name = "meta",
            json = "{\"worker\":\"my-worker\",\"namespace\":\"default\",\"bindingType\":\"redis\",\"bindingName\":\"MY_CUSTOM\",\"config\":{\"instance\":\"cache-1\"}}",
          ),
        ],
      ),
    ),
  ],
  tails = ["operator-tail"],
);

const tailWorker :Workerd.Worker = (
  modules = [
    ( name = "tail.js", esModule = embed "/etc/workerd/extensions/tail-worker.js" ),
  ],
  compatibilityDate = "2026-10-01",
  bindings = [
    ( name = "ERLANG_RPC", service = "erlang-rpc" ),
    ( name = "WORKER_NAME", text = "my-worker" ),
  ],
);
```

---

## 8. Key Caveats & Pitfalls Verified from Source

1. **Extension module names MUST be valid non-`file:` URLs** (e.g., `"workerd-operator:rpc-binding"`, NOT `"rpc-binding.js"`), otherwise Workers with `new_module_registry` reject them (`workerd.capnp:1643`).
2. **Wrapped binding modules MUST have `internal = true`** (`workerd-api.c++:734`).
3. **Never use Alpine/musl** for `workerd` containers; use `docker.io/cloudflare/workerd:<VERSION>` (distroless `cc-debian13:nonroot`, glibc 2.35+, `libgcc_s.so.1`, UID/GID `65532`).
4. **Cap'n Proto string escaping:** When Go generates `.capnp` files, use `embed "/abs/path"` for module code (avoids escaping JS source) and strictly escape any inline JSON strings (`"`, `\`, newlines).
5. **Readiness probe:** For non-cluster mode, expose a lightweight health path (or TCP socket probe on `:8080`, or a tiny dedicated health socket/service returning `200 OK`) because `/ready` on the cluster port only exists in `--cluster-addr` mode.
6. **KV binding via `ExternalServer`:** When pointing `kvNamespace` directly at an `ExternalServer`, note `ExternalServer` does NOT receive `ServiceDesignator.props` over HTTP headers — use `ExternalServer` with `HttpOptions.injectRequestHeaders = [(name = "X-KV-Namespace", value = "<id>")]` (one `ExternalServer` per KV namespace, or route through a tiny internal Worker that forwards `ctx.props.namespace` as a header to `erlang-rpc`)!
