# Helm Chart Values

The `workerd-operator` Helm chart lives at `deploy/helm/workerd-operator` (`Chart.yaml` version `0.1.0`) and deploys:
- The `Worker`, `CustomBinding`, and `WorkerdCluster` CRDs (`crds/`)
- RBAC roles and service accounts (`templates/rbac.yaml`)
- `workerd-rpc` Erlang/OTP StatefulSet & headless/federation Services (`templates/rpc.yaml`)
- `workerd-operator` Go Kubernetes controller Deployment (`templates/operator.yaml`)
- `workerd-api` Wrangler v4 / gRPC-Web / Edge Gateway / Web UI Deployment (`templates/api.yaml`)
- Optional `anycast-router` Deployment (`templates/anycast-router.yaml`)
- Bindings ConfigMap (`templates/bindings-configmap.yaml`) and default `WorkerdCluster` + built-in `CustomBinding` CRs (`templates/default-resources.yaml`)

## Installing & Upgrading

```bash
helm upgrade --install workerd-operator deploy/helm/workerd-operator \
  --namespace workerd-system \
  --create-namespace \
  -f my-values.yaml \
  --wait
```

---

## Global & POP Identity

| Key | Default | Description |
| --- | --- | --- |
| `global.imagePullPolicy` | `IfNotPresent` | Container image pull policy across all components |
| `global.imagePullSecrets` | `[]` | Image pull secret references |
| `workersNamespace` | `"default"` | Default Kubernetes namespace for deployed `Worker` workloads |
| `defaultResources.enabled` | `true` | Create default `WorkerdCluster` and built-in `CustomBinding` CRs |
| `pop.id` | `"pop-local"` | Unique POP identifier (e.g. `pop-us-east`, `pop-us-west`) |
| `pop.name` | `"Local POP"` | Human-friendly POP display name |
| `pop.region` | `"us-east-1"` | Region label (e.g. `us-east-1`, `us-west-2`) |
| `pop.coast` | `""` | Optional geo grouping (`east`, `west`, or `""`) |
| `pop.role` | `"edge"` | Anycast ingress role: `primary_ingress` or `edge` |
| `pop.priority` | `100` | Global Leader election priority (higher value preferred) |
| `pop.publicURL` | `""` | Externally reachable base URL for this POP |

---

## Anycast & Global Router

| Key | Default | Description |
| --- | --- | --- |
| `anycast.enabled` | `false` | Advertise this POP as part of a global Anycast fleet |
| `anycast.role` | `"edge"` | `primary_ingress` or `edge` |
| `anycast.singleDomain` | `"edge.workerd.local"` | Shared global Anycast domain |
| `anycast.vips` | `[]` | Shared Anycast VIPs (e.g. `["198.51.100.10", "203.0.113.10"]`) |
| `anycast.routerURL` | `""` | URL of an upstream `anycast-router` for status & geo-invoke |
| `anycast.router.enabled` | `false` | Deploy the in-cluster `anycast-router` Deployment & Service |
| `anycast.router.replicas` | `2` | `anycast-router` replica count |
| `anycast.router.port` | `8787` | `anycast-router` container listen port |
| `anycast.router.pops` | `""` | Compact pipe-delimited or JSON POP list (`ANYCAST_POPS`) |
| `anycast.router.service.type` | `LoadBalancer` | Kubernetes Service type for `anycast-router` |
| `anycast.router.service.port` | `80` | Kubernetes Service port |
| `anycast.router.service.annotations` | `{}` | Service annotations (e.g. MetalLB / cloud LB annotations) |

---

## Federation (Multi-POP)

| Key | Default | Description |
| --- | --- | --- |
| `federation.enabled` | `false` | Enable WAN HTTP/JSON Multi-POP federation |
| `federation.sharedSecret` | `"workerd-dev-federation-secret"` | Shared token sent in `X-Workerd-Federation-Token` |
| `federation.syncIntervalSeconds` | `5` | Global Leader heartbeat and anti-entropy sync interval |
| `federation.leaseDurationSeconds` | `15` | Global Leader lease TTL before failover election |
| `federation.peers` | `[]` | List of peer POPs (`id`, `region`, `endpoint`, `priority`) |

Example `federation.peers`:

```yaml
federation:
  enabled: true
  sharedSecret: "replace-with-strong-secret"
  syncIntervalSeconds: 5
  leaseDurationSeconds: 15
  peers:
    - id: "pop-us-west"
      region: "us-west-2"
      endpoint: "https://west-rpc.edge.example.com:8081"
      priority: 90
```

---

## White-Label Branding

| Key | Default | Description |
| --- | --- | --- |
| `branding.companyName` | `"Workerd Cloud"` | Displayed in navbar, login screen, OAuth consent, and `<title>` |
| `branding.tagline` | `"Self-Hosted Cloudflare Workers Platform"` | Subtitle on login & consent pages |
| `branding.logoURL` | `""` | Light-mode logo URL (falls back to built-in SVG emblem) |
| `branding.logoDarkURL` | `""` | Dark-mode logo URL (falls back to `logoURL`) |
| `branding.faviconURL` | `""` | Custom browser favicon URL |
| `branding.primaryDomain` | `"edge.workerd.local"` | Primary Worker subdomain shown in UI |
| `branding.accentColor` | `"#F6821F"` | Hex accent color (`#RRGGBB`) |
| `branding.supportURL` | `""` | Optional support or status page link |

---

## Authentication & SSO

| Key | Default | Description |
| --- | --- | --- |
| `auth.mode` | `"optional"` | `disabled`, `optional`, or `required` |
| `auth.apiToken` | `"dev-token"` | Static admin Bearer token for CI/Wrangler |
| `auth.rpcAuthToken` | `"workerd-dev-rpc-token"` | Shared control-plane token for `workerd-rpc` |
| `auth.erlangCookie` | `"workerd-operator-erlang-cookie"` | Erlang distribution cluster cookie across RPC replicas |
| `auth.adminUser` | `"admin"` | Bootstrap local admin username |
| `auth.adminEmail` | `"admin@workerd.local"` | Bootstrap local admin email |
| `auth.adminPassword` | `"admin"` | Bootstrap local admin password (override in production) |
| `auth.oidc.enabled` | `false` | Enable OIDC / Okta SSO |
| `auth.oidc.name` | `"Okta"` | Button label on login page |
| `auth.oidc.oktaDomain` | `""` | Shortcut: derives `https://<oktaDomain>/oauth2/default` |
| `auth.oidc.issuerURL` | `""` | Full OIDC issuer URL (for generic OIDC providers) |
| `auth.oidc.clientID` | `""` | OIDC client ID |
| `auth.oidc.clientSecret` | `""` | OIDC client secret |
| `auth.oidc.redirectURL` | `""` | Callback URL (defaults to `<publicBaseURL>/auth/oidc/callback`) |
| `auth.oidc.scopes` | `"openid profile email groups"` | Space-delimited OIDC scopes |
| `auth.oidc.groupsClaim` | `"groups"` | ID-token/UserInfo claim containing group names |
| `auth.oidc.adminGroups` | `"workerd-admins"` | CSV of groups mapped to `admin` role |
| `auth.oidc.devGroups` | `"workerd-devs"` | CSV of groups mapped to `developer` role |
| `auth.saml.enabled` | `false` | Enable SAML 2.0 Service Provider |
| `auth.saml.name` | `"Okta SAML"` | Button label on login page |
| `auth.saml.entityID` | `""` | SP Entity ID (defaults to `<publicBaseURL>/auth/saml/metadata`) |
| `auth.saml.acsURL` | `""` | Assertion Consumer Service URL |
| `auth.saml.idpSSOURL` | `""` | IdP Single Sign-On URL |
| `auth.saml.idpCertPEM` | `""` | IdP X.509 signing certificate PEM |
| `auth.saml.groupsAttr` | `"groups"` | SAML Attribute name containing group names |
| `auth.saml.adminGroups` | `"workerd-admins"` | CSV of SAML groups mapped to `admin` role |
| `auth.saml.devGroups` | `"workerd-devs"` | CSV of SAML groups mapped to `developer` role |

---

## Runtime & Storage Backends

| Key | Default | Description |
| --- | --- | --- |
| `workerd.image` | `"docker.io/cloudflare/workerd:1.20261207.1"` | Default `cloudflare/workerd` image for Worker pods |
| `workerd.shutdownDelayMs` | `5000` | Graceful drain delay (`WORKERD_SHUTDOWN_DELAY_MS`) |
| `storage.kv.backend` | `"ets"` | `ets` or `redis` |
| `storage.kv.redisURL` | `""` | Redis connection URL when `storage.kv.backend=redis` |
| `storage.r2.backend` | `"s3"` | `s3`, `filesystem`, or `memory` |
| `storage.r2.requireBackingBucket` | `true` | Require explicit backing bucket before R2 operations |
| `storage.r2.dataDir` | `"/data/r2"` | Filesystem data directory when using `filesystem` |
| `storage.r2.defaultS3.*` | `""` / `"us-east-1"` | Default S3 `endpoint`, `region`, `backingBucket`, `prefix`, `accessKeyId`, `secretAccessKey` |
| `storage.r2.buckets` | `[]` | Per-bucket backing overrides (`name`, `provider`, `endpoint`, `region`, `backingBucket`, `prefix`) |
| `storage.d1.backend` | `"sqlite"` | `sqlite` or `memory` |
| `storage.d1.dataDir` | `"/data/d1"` | SQLite database storage directory |
| `storage.durableObjects.backend` | `"ets"` | `ets`, `redis`, or `filesystem` |
| `storage.durableObjects.dataDir` | `"/data/do"` | Directory when using `filesystem` |
| `storage.queues.backend` | `"ets"` | `ets` or `redis` |
| `storage.persistence.enabled` | `false` | Mount a PersistentVolumeClaim on `workerd-rpc` StatefulSet |
| `storage.persistence.storageClassName` | `""` | Kubernetes StorageClass for the PVC |
| `storage.persistence.size` | `5Gi` | PVC size |

---

## Core Component Deployments (`rpc`, `operator`, `api`)

| Section | Key | Default | Description |
| --- | --- | --- | --- |
| `rpc` | `replicas` | `1` | StatefulSet replicas (Erlang clusters automatically over headless DNS) |
| `rpc` | `image.repository` / `tag` | `workerd-operator/rpc:latest` | Erlang RPC container image |
| `rpc` | `tcpPort` / `httpPort` | `9090` / `8081` | TCP JSON-RPC and HTTP/SSE bridge ports |
| `rpc` | `simulatedWanRttMs` | `0` | Optional simulated WAN RTT (ms) for local multi-POP testing |
| `rpc` | `federationService.type` | `ClusterIP` | Set `LoadBalancer` to expose `/rpc/v1/federation/*` across clusters |
| `operator` | `replicas` | `1` | Operator replicas (HA supported via `leaderElection.enabled: true`) |
| `operator` | `leaderElection.enabled` | `true` | Enable POP-scoped Kubernetes Lease leader election |
| `operator` | `image.repository` / `tag` | `workerd-operator/operator:latest` | Go operator container image |
| `operator` | `healthPort` | `8082` | Health and readiness probe port |
| `api` | `replicas` | `1` | Wrangler API / gRPC-Web / Edge Gateway replicas |
| `api` | `image.repository` / `tag` | `workerd-operator/api:latest` | API + Web UI container image |
| `api` | `port` | `8787` | HTTP/WS listen port |
| `api` | `accountId` / `accountName` | `"default"` / `"workerd-operator"` | Cloudflare account metadata reported to Wrangler |
| `api` | `subdomain` | `"workerd-local"` | Default Wrangler `workers.dev` preview subdomain |
| `api` | `publicBaseURL` / `publicDomain` | `""` / `""` | External base URL and wildcard subdomain for deployed Workers |
| `api` | `clusterPeerAPIs` | `""` | CSV of `popId=url` entries for `/api/v1/clusters` fan-out |
| `api` | `service.type` / `port` | `LoadBalancer` / `80` | External Service config (`loadBalancerIP`, `externalTrafficPolicy`, `annotations`) |

---

## All 26 Binding Feature Toggles & Downstream Connectors

Every one of the 26 official Cloudflare Workers bindings is toggled under `bindings.<key>.enabled` and rendered into a ConfigMap (`<release>-bindings`) mounted into `workerd-rpc`, `workerd-operator`, and `workerd-api`:

- **16 Native Operator-Runtime Bindings** default to `enabled: true`: `vars`, `secrets`, `kv`, `r2`, `d1`, `durable_objects`, `services`, `assets`, `dispatcher`, `worker_loader`, `workflows`, `queues`, `hyperdrive`, `rate_limiting`, `analytics_engine`, `version_metadata`.
- **10 Downstream-Backed Bindings** default to `enabled: false` and require a configured downstream service: `ai`, `ai_search`, `analytics_sql`, `browser_run`, `images`, `media`, `stream`, `vectorize`, `mtls`, `secrets_store`.

```yaml
bindings:
  # Example: enable AI, ClickHouse Analytics SQL, and Qdrant Vectorize
  ai:
    enabled: true
    baseUrl: "https://api.openai.com/v1"
    apiKeySecretRef:
      name: "openai-creds"
      key: "apiKey"
    models:
      "@cf/meta/llama-3.1-8b-instruct":
        provider: "openai"
        endpoint: "https://api.openai.com/v1"
        model: "gpt-4o-mini"
  analytics_sql:
    enabled: true
    provider: "clickhouse"
    clickhouseUrl: "http://clickhouse.obs.svc:8123"
    database: "default"
    username: "default"
    passwordSecretRef:
      name: "clickhouse-creds"
      key: "password"
  vectorize:
    enabled: true
    provider: "qdrant"
    endpoint: "http://qdrant.ai.svc:6333"
    apiKeySecretRef:
      name: "qdrant-creds"
      key: "apiKey"
  worker_loader:
    enabled: true
    workerdBinary: ""
    maxCachedIsolates: 64
  workflows:
    enabled: true
    provider: "native"   # native | temporal
    endpoint: ""
  analytics_engine:
    enabled: true
    clickhouseUrl: ""    # optional ClickHouse sink
    otlpEndpoint: ""     # optional OTLP sink
```

See [All 26 Official Bindings](/bindings/) and [Downstream-Backed Bindings](/bindings/downstream) for full connector schemas and Secret examples.
