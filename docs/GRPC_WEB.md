# gRPC-Web Management API Specification (`workerd-operator`)

`workerd-operator` exposes its full management control plane as a native **gRPC-Web + Connect-Web** API directly inside `workerd-api` (`:8787`) — with **zero Envoy sidecar required** — defined canonically in [proto/workerd/v1/management.proto](../proto/workerd/v1/management.proto).

The legacy `/api/v1/*` REST routes remain mounted for backward compatibility, while the Phase 6 Web UI (`ui/`) uses the typed gRPC-Web client (`ui/src/lib/grpc.ts`) as its primary transport.

---

## 1. URL Routing & Service Mount

Every unary RPC in `proto/workerd/v1/management.proto` is mounted at:

```
POST /grpc/workerd.v1.<Service>/<Method>
```

Examples:
- `POST /grpc/workerd.v1.WorkerService/ListWorkers`
- `POST /grpc/workerd.v1.WorkerService/UpdateWorkerScaling`
- `POST /grpc/workerd.v1.WorkerService/GetWorkerMetrics`
- `POST /grpc/workerd.v1.TriggerService/AddCustomDomain`
- `POST /grpc/workerd.v1.TriggerService/AddCustomRoute`
- `POST /grpc/workerd.v1.BindingService/ListBindingCatalog`
- `POST /grpc/workerd.v1.ResourceService/QueryD1`
- `POST /grpc/workerd.v1.ClusterService/GetLagMatrix`
- `POST /grpc/workerd.v1.PlatformService/GetBranding`

The `/grpc/` prefix is also registered in `api/internal/anycast/router.go` so Anycast frontends route management calls to the East Coast Primary Ingress POP cleanly.

---

## 2. Wire Protocol & Content-Type Negotiation

The Go handler (`api/internal/grpcweb/`) speaks **both** official **gRPC-Web framing** and **Connect-Web unary JSON**, negotiated via the `Content-Type` header:

| Request `Content-Type` | Wire Format | Response `Content-Type` | Trailer Delivery |
| --- | --- | --- | --- |
| `application/grpc-web` / `application/grpc-web+proto` | 5-byte length-prefixed binary Protobuf frame | `application/grpc-web+proto` | In-body trailer frame (`flags = 0x80`) |
| `application/grpc-web-text` / `application/grpc-web-text+proto` | Base64-encoded 5-byte length-prefixed binary Protobuf frame | `application/grpc-web-text+proto` | Base64-encoded in-body trailer frame (`flags = 0x80`) |
| `application/grpc-web+json` | 5-byte length-prefixed UTF-8 Proto3 JSON frame | `application/grpc-web+json` | In-body trailer frame (`flags = 0x80`) |
| `application/grpc-web-text+json` | Base64-encoded 5-byte length-prefixed UTF-8 Proto3 JSON frame | `application/grpc-web-text+json` | Base64-encoded in-body trailer frame (`flags = 0x80`) |
| `application/json` (Connect-Web unary) | Raw UTF-8 Proto3 JSON body | `application/json` | HTTP response headers `Grpc-Status`, `Grpc-Message` |

### 2.1 gRPC-Web 5-Byte Frame Layout

Every gRPC-Web message frame follows the official [gRPC-Web Protocol Spec](https://github.com/grpc/grpc/blob/master/doc/PROTOCOL-WEB.md):

```
+---------------+-----------------------------------+-------------------------+
| Flags (1 B)   | Payload Length (4 B, big-endian)  | Payload (Length bytes)  |
+---------------+-----------------------------------+-------------------------+
```

- **Data Frame (`Flags = 0x00`)**: Contains the serialized Proto3 binary or Proto3 canonical JSON message payload.
- **Trailer Frame (`Flags = 0x80`)**: Contains ASCII HTTP/1.1-style trailer lines separated by `\r\n`:
  ```
  grpc-status: 0\r\n
  grpc-message: \r\n
  ```
- For `application/grpc-web-text*`, the concatenated Data + Trailer frames are standard Base64-encoded.
- For `application/grpc-web+proto`, Go encodes/decodes standard wire-format Proto3 using our deterministic lightweight proto3 codec (matching exact field numbers in `management.proto`) or `google.golang.org/protobuf` — zero `protoc` build-time dependency required for contributors!

### 2.2 JSON Field Naming

Per Proto3 canonical JSON mapping, the Go gRPC-Web JSON codec accepts **both** `camelCase` (`minIsolates`, `maxRequestsPerIsolate`) and `snake_case` (`min_isolates`, `max_requests_per_isolate`) on input, and emits consistent `camelCase` Proto3 JSON (matching TypeScript interfaces in `ui/src/lib/grpc.ts`).

---

## 3. gRPC Status Codes & Error Mapping

| gRPC Code | Name | HTTP Status (Connect JSON) | Meaning in `workerd-operator` |
| --- | --- | --- | --- |
| `0` | `OK` | `200` | Success |
| `3` | `INVALID_ARGUMENT` | `400` | Validation error (invalid hostname, cron, scaling bounds, malformed payload) |
| `5` | `NOT_FOUND` | `404` | Worker, domain, route, binding, or resource not found |
| `6` | `ALREADY_EXISTS` | `409` | Duplicate custom domain, username, or resource ID |
| `7` | `PERMISSION_DENIED` | `403` | Viewer role attempting mutation, non-admin calling admin RPC, or disabled Helm binding (`bindings.<key>.enabled=false`) |
| `9` | `FAILED_PRECONDITION` | `412` | Missing R2 backing bucket, or invalid state transition |
| `12` | `UNIMPLEMENTED` | `501` | Unknown service or RPC method |
| `13` | `INTERNAL` | `500` | Unexpected server/K8s/Erlang RPC error |
| `14` | `UNAVAILABLE` | `503` | Erlang RPC or upstream peer POP unreachable |
| `16` | `UNAUTHENTICATED` | `401` | Missing or invalid session cookie / Bearer token when `AUTH_MODE=required` |

For gRPC-Web framed responses (`application/grpc-web*`), HTTP status is always `200 OK` (per gRPC-Web spec) with `grpc-status` and URL-encoded `grpc-message` inside the `0x80` trailer frame (and mirrored on HTTP headers when trailer-only).

---

## 4. Authentication, RBAC & CORS

- **Authentication:** Reuses `api/internal/auth.Manager` identically to `/api/v1/*`:
  - Browser session cookie (`workerd_session`) sent automatically via `credentials: "include"`.
  - Bearer token (`Authorization: Bearer <API_TOKEN | wkd_pat_... | wkd_oa_...>`) for CLI/automation/SDKs.
- **Public RPCs** (accessible without authentication even when `AUTH_MODE=required`):
  - `PlatformService/GetBranding`
  - `PlatformService/GetAuthProviders`
  - `PlatformService/GetCurrentUser`
  - `PlatformService/Login`
- **Admin-Only RPCs:**
  - `PlatformService/UpdateBranding`, `ListUsers`, `CreateUser`, `UpdateUser`, `DeleteUser`
  - `ClusterService/TriggerSync`, `TriggerFailover`
  - `ResourceService/ConfigureR2Backing`
- **Developer/Admin Mutation RPCs:** All other mutating RPCs reject `viewer` role with `PERMISSION_DENIED (7)`.
- **CORS Headers:**
  ```http
  Access-Control-Allow-Origin: <origin or *>
  Access-Control-Allow-Methods: POST, OPTIONS
  Access-Control-Allow-Headers: Content-Type, Authorization, X-Grpc-Web, X-User-Agent, Grpc-Timeout, Connect-Protocol-Version
  Access-Control-Expose-Headers: grpc-status, grpc-message, grpc-status-details-bin
  ```

---

## 5. TypeScript Client Contract (`ui/src/lib/grpc.ts`)

The Web UI implements a zero-dependency typed gRPC-Web transport in `ui/src/lib/grpc.ts`:

```ts
export async function grpcUnary<Req, Res>(
  service: string,
  method: string,
  request: Req,
  opts?: { signal?: AbortSignal }
): Promise<Res>;
```

- Encodes the JSON request into a real **5-byte gRPC-Web data frame** (`0x00` + uint32 big-endian length + UTF-8 JSON payload) and sends `POST /grpc/workerd.v1.${service}/${method}` with:
  - `Content-Type: application/grpc-web+json`
  - `X-Grpc-Web: 1`
  - `credentials: "include"`
- Parses both the `0x00` data frame and the `0x80` trailer frame; throws a typed `GrpcWebError(code, message)` whenever `grpc-status !== 0`.
- Exposes typed service clients:
  - `workerClient` (`WorkerService`)
  - `triggerClient` (`TriggerService`)
  - `bindingClient` (`BindingService`)
  - `resourceClient` (`ResourceService`)
  - `clusterClient` (`ClusterService`)
  - `platformClient` (`PlatformService`)

---

## 6. CLI / `curl` Verification Examples

### Connect-Web JSON unary call
```bash
curl -sS -X POST http://localhost:8787/grpc/workerd.v1.BindingService/ListBindingCatalog \
  -H "Content-Type: application/json" \
  -H "Authorization: Bearer dev-token" \
  -d '{}' | jq '.bindings | length'
```

### Framed `application/grpc-web+json` call (Python / curl)
```bash
python3 -c '
import struct, urllib.request, json
payload = b"{}"
frame = struct.pack(">BI", 0x00, len(payload)) + payload
req = urllib.request.Request(
    "http://localhost:8787/grpc/workerd.v1.WorkerService/ListWorkers",
    data=frame,
    headers={"Content-Type": "application/grpc-web+json", "X-Grpc-Web": "1"},
)
raw = urllib.request.urlopen(req).read()
flags, length = struct.unpack(">BI", raw[:5])
print("DATA:", json.loads(raw[5:5+length]))
tflags, tlen = struct.unpack(">BI", raw[5+length:10+length])
print("TRAILERS:", raw[10+length:10+length+tlen].decode())
'
```
