export default {
  async fetch(request, env) {
    const url = new URL(request.url);
    return new Response(
      JSON.stringify({
        ok: true,
        service: "svc-helper",
        pop: env.POP_ID,
        region: env.POP_REGION,
        method: request.method,
        path: url.pathname,
        caller: request.headers.get("x-caller-worker") || "unknown",
        timestamp_ms: Date.now(),
      }),
      {
        status: 200,
        headers: {
          "content-type": "application/json",
          "x-service-binding": "svc-helper",
        },
      }
    );
  },
};
