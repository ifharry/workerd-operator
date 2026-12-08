export default {
  async fetch(request, env, ctx) {
    const url = new URL(request.url);
    console.log(`[hello-custom-binding] ${request.method} ${url.pathname}`);

    if (url.pathname === "/health") {
      return Response.json({ ok: true, worker: "hello-custom-binding" });
    }

    // Invoke Erlang-backed custom bindings via workerd wrapped Proxy bindings
    const hits = await env.STATE.incr("hits", 1);
    const echo = await env.ECHO.echo("hello", { path: url.pathname, hits });
    const sum = await env.ECHO.add(hits, 41);

    return Response.json({
      greeting: env.GREETING,
      hasSecret: Boolean(env.API_SECRET),
      hits,
      sum,
      echo,
    });
  },
};
