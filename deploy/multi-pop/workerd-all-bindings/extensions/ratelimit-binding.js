// Internal extension module: "workerd-operator:ratelimit-binding" (internal = true)
export default function createRateLimitBinding(innerEnv) {
  const { rpc, meta } = innerEnv;
  const ns = encodeURIComponent(meta.namespaceId || meta.bindingName);
  const checkUrl = "http://erlang-rpc.internal/rpc/v1/ratelimit/" + ns + "/check";

  return {
    async limit(opts = {}) {
      const res = await rpc.fetch(checkUrl, {
        method: "POST",
        headers: { "content-type": "application/json" },
        body: JSON.stringify({
          key: String(opts.key || ""),
          limit: Number(meta.limit || 100),
          period: Number(meta.period || 60),
          worker: meta.worker,
          namespace: meta.namespace,
        }),
      });
      if (!res.ok) {
        throw new Error("RateLimit.limit failed (" + res.status + "): " + (await res.text()));
      }
      const env = await res.json();
      const result = env && env.result ? env.result : env;
      return {
        success: Boolean(result && result.success),
        remaining: result && result.remaining,
        resetAtMs: result && result.reset_at_ms,
      };
    },
  };
}
