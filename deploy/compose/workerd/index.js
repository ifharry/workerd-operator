export default {
  async fetch(request, env) {
    const url = new URL(request.url);
    console.log(`[hello-custom-binding] ${request.method} ${url.pathname}`);

    const hits = await env.STATE.incr("hits", 1);
    const echo = await env.ECHO.echo("hello", { path: url.pathname, hits });
    const sum = await env.ECHO.add(hits, 41);

    return Response.json({
      greeting: env.GREETING,
      hits,
      sum,
      echo,
    });
  },
};
