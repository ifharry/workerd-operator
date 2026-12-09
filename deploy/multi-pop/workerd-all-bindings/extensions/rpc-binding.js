// Internal extension module: "workerd-operator:rpc-binding" (internal = true)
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
