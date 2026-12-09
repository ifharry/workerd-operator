export default {
  async fetch(request, env) {
    const url = new URL(request.url);
    if (url.pathname === "/__workerd_cron" || url.pathname === "/__scheduled") {
      let cron = url.searchParams.get("cron") || "* * * * *";
      let scheduledTime = Date.now();
      if (request.method === "POST") {
        try {
          const body = await request.json();
          if (body && body.cron) cron = String(body.cron);
          if (body && body.scheduledTime) scheduledTime = Number(body.scheduledTime);
        } catch (_) {}
      }
      await env.TARGET.scheduled({ cron, scheduledTime });
      return new Response(
        JSON.stringify({ ok: true, cron, scheduledTime }),
        { status: 200, headers: { "content-type": "application/json" } }
      );
    }
    if (url.pathname === "/__workerd_queue" || request.headers.get("x-workerd-queue-batch") === "true") {
      const payload = await request.json();
      const batch = {
        queue: (payload && payload.queue) || "default",
        messages: (payload && payload.messages) || [],
      };
      await env.TARGET.queue(batch);
      return new Response(
        JSON.stringify({ ok: true, queue: batch.queue, delivered: batch.messages.length }),
        { status: 200, headers: { "content-type": "application/json" } }
      );
    }
    return env.TARGET.fetch(request);
  },
};
