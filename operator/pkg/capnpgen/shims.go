package capnpgen

const (
	// DefaultRPCBindingModule is the built-in internal extension module name for custom wrapped bindings.
	DefaultRPCBindingModule = "workerd-operator:rpc-binding"
	// DefaultRPCBindingFile is the filename under <BaseDir>/extensions/ for the default wrapped shim.
	DefaultRPCBindingFile = "rpc-binding.js"
	// HealthWorkerFile is the filename under <BaseDir>/extensions/ for the dedicated health socket worker.
	HealthWorkerFile = "health-worker.js"
	// TailWorkerFile is the filename under <BaseDir>/extensions/ for the operator tail forwarding worker.
	TailWorkerFile = "tail-worker.js"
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
