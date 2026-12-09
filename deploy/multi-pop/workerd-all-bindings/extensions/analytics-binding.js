// Internal extension module: "workerd-operator:analytics-binding" (internal = true)
export default function createAnalyticsBinding(innerEnv) {
  const { rpc, meta } = innerEnv;
  const dataset = encodeURIComponent(meta.dataset || meta.bindingName);
  const writeUrl = "http://erlang-rpc.internal/rpc/v1/analytics/" + dataset + "/write";

  return {
    writeDataPoint(point = {}) {
      return rpc.fetch(writeUrl, {
        method: "POST",
        headers: { "content-type": "application/json" },
        body: JSON.stringify({
          worker: meta.worker,
          namespace: meta.namespace,
          dataset: meta.dataset || meta.bindingName,
          blobs: point.blobs || [],
          doubles: point.doubles || [],
          indexes: point.indexes || [],
          timestamp_ms: Date.now(),
        }),
      }).catch(() => {});
    },
  };
}
