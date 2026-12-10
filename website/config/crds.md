# Kubernetes CRDs (`workerd.io/v1alpha1`)

`workerd-operator` defines three OpenAPI-validated Kubernetes Custom Resource Definitions under API group `workerd.io/v1alpha1` (manifests in `deploy/crds/`):

| Kind | Plural | Short Name | Scope | Purpose |
| --- | --- | --- | --- | --- |
| **`Worker`** | `workers.workerd.io` | `wk` | Namespaced | Declares a Worker's modules, bindings, secrets, custom domains, wildcard routes, crons, and isolate scaling policy |
| **`CustomBinding`** | `custombindings.workerd.io` | `cb` | Namespaced | Registers a reusable custom binding provider backed by Erlang/OTP RPC or an HTTP microservice |
| **`WorkerdCluster`** | `workerdclusters.workerd.io` | `wc` | Namespaced | Configures operator-wide runtime defaults, storage backends, binding toggles, POP identity, Anycast, branding, and Multi-POP federation |

```bash
kubectl get wk,cb,wc -A
```

---

## 1. `Worker` (`workers.workerd.io`)

Supports both `status` and `scale` subresources (`kubectl scale wk/my-worker --replicas=3`).

```yaml
apiVersion: workerd.io/v1alpha1
kind: Worker
metadata:
  name: api-gateway
  namespace: default
  labels:
    workerd.io/account-id: default
    workerd.io/script-name: api-gateway
spec:
  accountId: default
  scriptName: api-gateway
  format: esm                       # "esm" | "sw"
  mainModule: index.js
  compatibilityDate: "2026-10-01"
  compatibilityFlags:
    - nodejs_compat
  replicas: 1
  image: ""                         # Optional override for cloudflare/workerd image
  subdomainEnabled: true
  tailEnabled: true
  logpush: false
  usageModel: standard              # "standard" | "bundled" | "unbound"
  placement:
    mode: "off"                     # "off" | "smart"
  activeVersionId: "a7c0659e-b091-48be-9f92-e6431e4ba565"

  # Custom Domains (reconciles a Kubernetes Ingress + TLS when tlsSecretRef is set)
  customDomains:
    - hostname: api.acme.example.com
      zoneName: acme.example.com
      tlsSecretRef: acme-api-tls
      overrideExistingDNS: false

  # Priority-ordered wildcard Custom Routes
  routes:
    - pattern: "*.acme.example.com/v1/*"
      zoneName: acme.example.com
      priority: 10
      customDomain: false

  # Per-Worker Isolate Concurrency Autoscaling
  scaling:
    minIsolates: 1                  # 0 enables scale-to-zero
    maxIsolates: 10
    maxRequestsPerIsolate: 50
    scaleUpThresholdPct: 75         # 10..100
    scaleDownCooldownSeconds: 60    # >= 5
    targetConcurrency: 0            # 0 derives from threshold * maxRequestsPerIsolate

  # Cron Triggers (dispatched by elected POP leader)
  crons:
    - "*/5 * * * *"

  # Queue Consumers
  queueConsumers:
    - queue: email-jobs
      maxBatchSize: 10
      maxBatchTimeout: 5
      maxRetries: 3
      deadLetterQueue: email-jobs-dlq

  # Module source: either bundleRef (from Wrangler/API) OR inlineModules (GitOps kubectl apply)
  inlineModules:
    - name: index.js
      type: esm                     # "esm" | "cjs" | "text" | "data" | "wasm" | "json"
      encoding: utf8                # "utf8" | "base64"
      content: |
        export default {
          async fetch(request, env) {
            return Response.json({ env: env.APP_ENV });
          }
        }

  secretsRef:
    secretName: worker-secrets-api-gateway

  bindings:
    - name: APP_ENV
      type: plain_text
      text: production
    - name: CONFIG
      type: json
      json: '{"retries":3}'
    - name: API_KEY
      type: secret_text
    - name: CACHE
      type: kv_namespace
      namespaceId: app-cache
    - name: UPLOADS
      type: r2_bucket
      bucketName: user-uploads
    - name: DB
      type: d1
      databaseId: app-db-01
      databaseName: app-db
    - name: AUTH_SVC
      type: service
      service: auth-worker
      entrypoint: default
      props:
        scope: internal
    - name: ECHO
      type: custom_echo
      config:
        label: gateway

  resources:
    requests:
      cpu: 50m
      memory: 64Mi
    limits:
      cpu: 500m
      memory: 256Mi
```

### `Worker.status` Fields

| Field | Description |
| --- | --- |
| `phase` | `Pending`, `Deploying`, `Ready`, or `Failed` |
| `readyReplicas` / `desiredReplicas` | Current and desired `workerd` pod replicas |
| `activeIsolates` / `desiredIsolates` | Active and desired concurrency-scaled isolates |
| `inFlightRequests` / `totalRequests` | Live concurrency and cumulative request count |
| `scaling` / `scaleEvents[]` | Detailed metrics (`p50Ms`, `p95Ms`, `p99Ms`, `utilizationPct`) and up to 50 recent scale transitions |
| `activeVersionId` | Active deployed version UUID |
| `serviceName` / `serviceURL` | Internal Kubernetes ClusterIP Service (`http://worker-<name>.<ns>.svc.cluster.local:8080`) |
| `publicURL` | Externally reachable gateway URL |
| `configHash` | SHA-256 hash of rendered `config.capnp` driving RollingUpdates |
| `conditions[]` | Standard Kubernetes Conditions (including `BindingDisabled` when a referenced binding is disabled in Helm) |

---

## 2. `CustomBinding` (`custombindings.workerd.io`)

Looked up in the Worker's own namespace first, then the operator system namespace (`workerd-system`) for cluster-wide shared bindings.

```yaml
apiVersion: workerd.io/v1alpha1
kind: CustomBinding
metadata:
  name: billing-rpc
  namespace: workerd-system
spec:
  bindingType: billing_rpc          # Referenced in wrangler.toml [[unsafe.bindings]]
  description: "Internal billing microservice binding"
  provider:
    kind: http_service              # "echo" | "kv" | "pubsub" | "redis" | "http_service" | "erlang_builtin"
    endpoint: "http://billing-svc.default.svc.cluster.local:8080/invoke"
    module: ""                      # Optional Erlang module name when kind=erlang_builtin
    headers:
      X-Service: workerd
    secretRef:
      name: billing-api-key
      key: token
    timeoutMs: 5000                 # Minimum 100
    defaultConfig:
      currency: USD
  methods:
    - charge
    - refund
    - getBalance
  clientShim: ""                    # Optional custom ES module JS shim embedded in workerd
```

### `CustomBinding.status` Fields

- `registered` (`boolean`): Whether Erlang RPC has registered the provider
- `phase` (`Pending` | `Ready` | `Error`)
- `rpcNode`: Erlang node name that acknowledged registration
- `message` / `lastSynced` / `conditions[]`

---

## 3. `WorkerdCluster` (`workerdclusters.workerd.io`)

Configures cluster-wide defaults, storage backends, binding toggles, POP identity, Anycast metadata, white-label branding, leader election, and Multi-POP federation.

```yaml
apiVersion: workerd.io/v1alpha1
kind: WorkerdCluster
metadata:
  name: default
  namespace: workerd-system
spec:
  defaultImage: "docker.io/cloudflare/workerd:1.20261207.1"
  rpcTcpAddress: "workerd-rpc.workerd-system.svc.cluster.local:9090"
  rpcHttpAddress: "workerd-rpc.workerd-system.svc.cluster.local:8081"
  publicBaseURL: "https://east.edge.example.com"
  publicDomain: "edge.example.com"
  shutdownDelayMs: 5000

  pop:
    id: "pop-us-east"
    name: "US East (Virginia)"
    region: "us-east-1"
    coast: "east"                   # "east" | "west" | ""
    role: "primary_ingress"         # "primary_ingress" | "edge"
    priority: 100
    publicURL: "https://east.edge.example.com"

  anycast:
    enabled: true
    role: "primary_ingress"
    singleDomain: "edge.example.com"
    vips:
      - "198.51.100.10"
      - "203.0.113.10"
    routerURL: "https://edge.example.com"

  branding:
    companyName: "Acme Edge Cloud"
    tagline: "Global Workers Platform"
    primaryDomain: "edge.example.com"
    accentColor: "#F6821F"

  storage:
    kv:
      backend: redis                # "ets" | "redis"
      redisURL: "redis://redis.workerd-system.svc.cluster.local:6379/0"
    r2:
      backend: s3                   # "s3" | "filesystem" | "memory"
      requireBackingBucket: true
      dataDir: "/data/r2"
      buckets:
        - name: user-uploads
          provider: s3
          endpoint: "https://s3.us-east-1.amazonaws.com"
          region: "us-east-1"
          backingBucket: "corp-uploads-prod"
          prefix: "workerd/"
          credentialsSecretRef:
            name: r2-s3-creds
    d1:
      backend: sqlite               # "sqlite" | "memory"
      dataDir: "/data/d1"
    durableObjects:
      backend: ets                  # "ets" | "redis" | "filesystem"
      dataDir: "/data/do"
    queues:
      backend: ets                  # "ets" | "redis"

  bindings:
    vectorize:
      enabled: true
    browser_run:
      enabled: false

  leaderElection:
    enabled: true
    leaseDurationSeconds: 15
    renewDeadlineSeconds: 10

  federation:
    enabled: true
    sharedSecretRef:
      name: workerd-federation-secret
      key: token
    syncIntervalSeconds: 5
    leaseDurationSeconds: 15
    peers:
      - id: "pop-us-west"
        region: "us-west-2"
        endpoint: "https://west-rpc.edge.example.com:8081"
        priority: 90
```

### `WorkerdCluster.status` Fields

Reports `phase`, `workerCount`, `customBindingCount`, `rpcConnected`, `rpcNode`, `popId`, `region`, `localLeader`, `globalLeaderPop`, `globalLeaderTerm`, `isGlobalLeader`, `connectedPeers`, `replicatedVersions`, `leaderStatus`, and `federationPeers`.
