# gRPC-Web Management API

`workerd-api` (`:8787`) serves its complete management control plane as a native **gRPC-Web + Connect-Web** API—with **zero Envoy sidecar required**—canonically defined in [`proto/workerd/v1/management.proto`](https://github.com/ifharry/workerd-operator/blob/main/proto/workerd/v1/management.proto).

Every unary RPC is mounted at:

```text
POST /grpc/workerd.v1.<Service>/<Method>
```

---

## 1. All 6 Management Services

### `WorkerService` (14 RPCs)
`ListWorkers`, `GetWorker`, `DeployWorker`, `DeleteWorker`, `UpdateWorkerSettings`, `UpdateWorkerScaling`, `ListDeployments`, `RollbackDeployment`, `InvokeWorker`, `GetWorkerMetrics`, `ListWorkerSecrets`, `UpsertWorkerSecret`, `DeleteWorkerSecret`, `GetWorkerLogs`.

### `TriggerService` (9 RPCs)
`ListCustomDomains`, `AddCustomDomain`, `DeleteCustomDomain`, `ListCustomRoutes`, `AddCustomRoute`, `DeleteCustomRoute`, `ListCronTriggers`, `UpdateCronTriggers`, `TriggerCronNow`.

### `BindingService` (7 RPCs)
`ListBindingCatalog`, `ListWorkerBindings`, `UpdateWorkerBindings`, `ListCustomBindings`, `UpsertCustomBinding`, `DeleteCustomBinding`, `TestCustomBinding`.

### `ResourceService` (36 RPCs)
- **Backends:** `GetStorageBackends`
- **KV:** `ListKVNamespaces`, `CreateKVNamespace`, `DeleteKVNamespace`, `ListKVKeys`, `GetKVValue`, `PutKVValue`, `DeleteKVValue`
- **R2:** `ListR2Buckets`, `CreateR2Bucket`, `DeleteR2Bucket`, `GetR2Backing`, `ConfigureR2Backing`, `ListR2Objects`, `GetR2Object`, `PutR2Object`, `DeleteR2Object`
- **D1:** `ListD1Databases`, `CreateD1Database`, `DeleteD1Database`, `QueryD1`
- **Durable Objects:** `ListDurableObjectNamespaces`, `InspectDurableObject`
- **Queues:** `ListQueues`, `CreateQueue`, `SendQueueMessage`, `GetQueueStats`
- **Analytics & SQL:** `ListAnalyticsDatasets`, `QueryAnalytics`, `QueryAnalyticsSQL`
- **Vectorize:** `ListVectorizeIndexes`, `QueryVectorize`
- **Workflows:** `ListWorkflows`, `TriggerWorkflow`
- **Secrets Store:** `ListSecretsStoreSecrets`, `PutSecretsStoreSecret`, `DeleteSecretsStoreSecret`
- **Generic Native Binding Invoke:** `InvokeNativeBinding`

### `ClusterService` (6 RPCs)
`GetClusters`, `GetClusterDetail`, `GetLagMatrix`, `TriggerSync`, `TriggerFailover`, `GetAnycastStatus`.

### `PlatformService` (13 RPCs)
`GetBranding`, `UpdateBranding`, `GetAuthProviders`, `GetCurrentUser`, `Login`, `Logout`, `ListUsers`, `CreateUser`, `UpdateUser`, `DeleteUser`, `ListTokens`, `CreateToken`, `DeleteToken`.

---

## 2. Wire Framing & Content-Type Negotiation

The server negotiates wire format via the HTTP `Content-Type` header:

| Request `Content-Type` | Wire Format | Trailer Delivery |
| --- | --- | --- |
| `application/grpc-web` / `application/grpc-web+proto` | 5-byte length-prefixed binary Proto3 frame | In-body trailer frame (`0x80`) |
| `application/grpc-web-text` / `application/grpc-web-text+proto` | Base64-encoded 5-byte binary Proto3 frame | Base64 in-body trailer frame (`0x80`) |
| `application/grpc-web+json` | 5-byte length-prefixed UTF-8 Proto3 JSON frame | In-body trailer frame (`0x80`) |
| `application/grpc-web-text+json` | Base64-encoded 5-byte UTF-8 Proto3 JSON frame | Base64 in-body trailer frame (`0x80`) |
| `application/json` (Connect-Web unary) | Raw UTF-8 Proto3 JSON body | HTTP headers `Grpc-Status`, `Grpc-Message` |

### 5-Byte gRPC-Web Frame Layout

```text
+---------------+-----------------------------------+-------------------------+
| Flags (1 B)   | Payload Length (4 B, big-endian)  | Payload (Length bytes)  |
+---------------+-----------------------------------+-------------------------+
```

- **Data Frame (`0x00`):** Serialized Proto3 binary or Proto3 JSON message.
- **Trailer Frame (`0x80`):** ASCII HTTP/1.1 trailer lines (`grpc-status: 0\r\ngrpc-message: \r\n`).
- Input JSON accepts both `camelCase` (`minIsolates`) and `snake_case` (`min_isolates`); responses always emit canonical `camelCase` Proto3 JSON.

---

## 3. Status Codes & RBAC

| gRPC Code | Name | Connect HTTP | Meaning |
| --- | --- | --- | --- |
| `0` | `OK` | `200` | Success |
| `3` | `INVALID_ARGUMENT` | `400` | Validation error (hostname, cron, scaling bounds, payload) |
| `5` | `NOT_FOUND` | `404` | Worker, domain, route, binding, or resource not found |
| `6` | `ALREADY_EXISTS` | `409` | Duplicate custom domain, username, or resource ID |
| `7` | `PERMISSION_DENIED` | `403` | Insufficient RBAC role or disabled Helm binding |
| `9` | `FAILED_PRECONDITION` | `412` | Missing R2 backing bucket or unconfigured downstream binding |
| `12` | `UNIMPLEMENTED` | `501` | Unknown service or RPC method |
| `13` | `INTERNAL` | `500` | Unexpected server, Kubernetes, or Erlang RPC error |
| `14` | `UNAVAILABLE` | `503` | Erlang RPC or peer POP unreachable |
| `16` | `UNAUTHENTICATED` | `401` | Missing or invalid session cookie / Bearer token (`AUTH_MODE=required`) |

**Public RPCs (no auth required):** `PlatformService/{GetBranding,GetAuthProviders,GetCurrentUser,Login}`.
**Admin-only RPCs:** `PlatformService/{UpdateBranding,ListUsers,CreateUser,UpdateUser,DeleteUser}`, `ClusterService/{TriggerSync,TriggerFailover}`, `ResourceService/ConfigureR2Backing`.

---

## 4. `curl` & TypeScript Examples

### Connect-Web JSON (`curl`)

```bash
# List all 26 bindings and their live Helm toggle status
curl -sS -X POST http://localhost:8787/grpc/workerd.v1.BindingService/ListBindingCatalog \
  -H "Content-Type: application/json" \
  -H "Authorization: Bearer dev-token" \
  -d '{}' | jq '.bindings | length'

# Query Worker latency percentiles & scaling telemetry
curl -sS -X POST http://localhost:8787/grpc/workerd.v1.WorkerService/GetWorkerMetrics \
  -H "Content-Type: application/json" \
  -H "Authorization: Bearer dev-token" \
  -d '{"name":"api-gateway","window":"1h"}' | jq
```

### Real 5-Byte Framed gRPC-Web (`TypeScript`)

```ts
export async function grpcUnary<Req, Res>(
  service: string,
  method: string,
  request: Req,
  token?: string
): Promise<Res> {
  const payload = new TextEncoder().encode(JSON.stringify(request));
  const frame = new Uint8Array(5 + payload.length);
  const view = new DataView(frame.buffer);
  view.setUint8(0, 0x00); // Data frame
  view.setUint32(1, payload.length, false); // Big-endian uint32
  frame.set(payload, 5);

  const res = await fetch(`/grpc/workerd.v1.${service}/${method}`, {
    method: "POST",
    credentials: "include",
    headers: {
      "Content-Type": "application/grpc-web+json",
      "X-Grpc-Web": "1",
      ...(token ? { Authorization: `Bearer ${token}` } : {}),
    },
    body: frame,
  });

  const buf = new Uint8Array(await res.arrayBuffer());
  const dv = new DataView(buf.buffer, buf.byteOffset, buf.byteLength);
  let offset = 0;
  let data: Res | undefined;
  let grpcStatus = 0;
  let grpcMessage = "";

  while (offset + 5 <= buf.length) {
    const flags = dv.getUint8(offset);
    const len = dv.getUint32(offset + 1, false);
    const slice = buf.subarray(offset + 5, offset + 5 + len);
    offset += 5 + len;
    if (flags === 0x00) {
      data = JSON.parse(new TextDecoder().decode(slice));
    } else if (flags === 0x80) {
      for (const line of new TextDecoder().decode(slice).split("\r\n")) {
        const [k, ...rest] = line.split(":");
        if (k?.trim().toLowerCase() === "grpc-status") grpcStatus = Number(rest.join(":").trim());
        if (k?.trim().toLowerCase() === "grpc-message") grpcMessage = decodeURIComponent(rest.join(":").trim());
      }
    }
  }

  if (grpcStatus !== 0) throw new Error(`gRPC error ${grpcStatus}: ${grpcMessage}`);
  return data as Res;
}
```
