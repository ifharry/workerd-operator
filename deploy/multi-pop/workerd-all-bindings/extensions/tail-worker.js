export default {
  async tail(events, env) {
    try {
      await env.ERLANG_RPC.fetch("http://erlang-rpc.internal/rpc/v1/tail", {
        method: "POST",
        headers: {
          "content-type": "application/json",
          "x-worker-name": String(env.WORKER_NAME || ""),
          "x-worker-namespace": String(env.WORKER_NAMESPACE || "default"),
        },
        body: JSON.stringify({
          worker: env.WORKER_NAME,
          namespace: env.WORKER_NAMESPACE || "default",
          events,
        }),
      });
    } catch (_) {
      // Never fail user requests if tail delivery is temporarily unreachable.
    }
  },
};
