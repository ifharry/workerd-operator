export default {
  async tail(events, env) {
    try {
      await env.ERLANG_RPC.fetch(`http://erlang-rpc.internal/rpc/v1/tail`, {
        method: "POST",
        headers: { "content-type": "application/json" },
        body: JSON.stringify({
          worker: env.WORKER_NAME,
          namespace: "default",
          events,
        }),
      });
    } catch (err) {
      console.error("tail forward failed:", err?.message || String(err));
    }
  },
};
