export default {
  async fetch(request, env) {
    const url = new URL(request.url);
    if (url.pathname === "/healthz" || url.pathname === "/readyz" || url.pathname === "/") {
      return new Response(
        JSON.stringify({
          ok: true,
          worker: env.WORKER_NAME,
          namespace: env.WORKER_NAMESPACE,
          version: env.WORKER_VERSION,
          pop: env.POP_ID,
          region: env.POP_REGION,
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
