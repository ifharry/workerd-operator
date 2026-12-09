import type {
  AnalyticsDataPoint,
  AuthMeResponse,
  AuthProvidersResponse,
  AuthUser,
  BindingTestRequest,
  BindingTestResponse,
  BrandingConfig,
  ClusterDetailResponse,
  ClusterPopInfo,
  ClustersResponse,
  CreateBindingRequest,
  CreateTokenResponse,
  CreateWorkerRequest,
  CustomBinding,
  D1DatabaseInfo,
  D1QueryResult,
  DurableObjectNamespaceInfo,
  HealthResponse,
  InvokeWorkerRequest,
  InvokeWorkerResponse,
  KvKeyEntry,
  KvNamespaceInfo,
  OAuthConsentRequestInfo,
  PersonalAccessToken,
  PopPeerInfo,
  PopStatusResponse,
  QueueInfo,
  R2BackingConfig,
  R2BucketInfo,
  R2ObjectEntry,
  RegionLagEntry,
  ReplicatedWorkerVersion,
  RpcStatusResponse,
  StorageBackendsResponse,
  TraceItem,
  UserRole,
  WorkerDetail,
  WorkerSummary,
} from './types';
import { DEFAULT_BRANDING } from './types';

const START_TIME = Date.now() - 4 * 3600 * 1000 - 27 * 60 * 1000;

interface MockState {
  workers: Map<string, WorkerDetail>;
  secrets: Map<string, Map<string, string>>;
  bindings: Map<string, CustomBinding>;
  logs: Map<string, TraceItem[]>;
  kvStore: Map<string, unknown>;
  pubsubTopics: Map<string, Array<{ seq: number; timestamp_ms: number; worker: string; payload: unknown }>>;
  hitCounter: number;
  // Phase 4 Auth
  currentUser: AuthUser | null;
  users: AuthUser[];
  tokens: PersonalAccessToken[];
  // Phase 4 Native Resources
  kvNamespaces: Map<string, { info: KvNamespaceInfo; entries: Map<string, KvKeyEntry> }>;
  r2Buckets: Map<string, { info: R2BucketInfo; objects: Map<string, R2ObjectEntry> }>;
  d1Databases: Map<string, { info: D1DatabaseInfo; rows: Record<string, unknown>[] }>;
  doNamespaces: DurableObjectNamespaceInfo[];
  queues: Map<string, QueueInfo>;
  analytics: Map<string, AnalyticsDataPoint[]>;
  // Phase 4 Multi-POP Federation
  popStatus: PopStatusResponse;
  replicatedVersions: ReplicatedWorkerVersion[];
  storageBackends: StorageBackendsResponse;
  // Phase 5 Branding & Multi-Region Clusters
  branding: BrandingConfig;
  requestsByPop: Record<string, number>;
}

const HELLO_WORKER_CODE = `export default {
  async fetch(request, env, ctx) {
    const url = new URL(request.url);
    console.log(\`[hello-custom-binding] \${request.method} \${url.pathname}\`);

    if (url.pathname === "/health") {
      return Response.json({ ok: true, worker: "hello-custom-binding" });
    }

    // Native KV (HLC CRDT replicated across POPs) + Erlang Custom Bindings
    const cached = await env.APP_KV.get("feature:banner");
    const hits = await env.STATE.incr("hits", 1);
    const echo = await env.ECHO.echo("hello", { path: url.pathname, hits });

    return Response.json({
      greeting: env.GREETING,
      banner: cached,
      hasSecret: Boolean(env.API_SECRET),
      hits,
      echo,
    });
  },
  async scheduled(controller, env, ctx) {
    console.info("[hello-custom-binding] cron tick:", controller.cron);
  },
};`;

const AUTH_WORKER_CODE = `export default {
  async fetch(request, env) {
    const token = request.headers.get("authorization") || "";
    const url = new URL(request.url);
    const { success } = await env.API_LIMITER.limit({ key: request.headers.get("cf-connecting-ip") || "anon" });
    if (!success) return Response.json({ error: "rate_limited" }, { status: 429 });

    const session = await env.REDIS_CACHE.get(\`session:\${token.slice(7, 19) || "anon"}\`);
    env.METRICS.writeDataPoint({
      blobs: [url.pathname, request.method],
      doubles: [1, 2.4],
      indexes: ["edge-auth-gateway"],
    });
    return Response.json({
      authenticated: Boolean(token.startsWith("Bearer ")),
      region: env.EDGE_REGION,
      session: session ?? { role: "guest", ttl: 300 },
      path: url.pathname,
    });
  },
};`;

const STOREFRONT_WORKER_CODE = `export default {
  async fetch(request, env) {
    const url = new URL(request.url);
    if (url.pathname.startsWith("/assets/")) {
      return env.ASSETS.fetch(request);
    }
    const { results } = await env.ORDERS_DB.prepare(
      "SELECT id, customer, status, total_cents FROM orders ORDER BY id DESC LIMIT 5"
    ).all();
    const logo = await env.MEDIA_BUCKET.head("brand/logo.svg");
    return Response.json({ orders: results, logoSize: logo?.size ?? 0 });
  },
};`;

const WEBHOOK_WORKER_CODE = `export default {
  async fetch(request, env) {
    if (request.method !== "POST") {
      return Response.json({ service: "webhook-fanout", hint: "Send POST with JSON event" });
    }
    const payload = await request.json().catch(() => ({ raw: true }));
    await env.EMAIL_QUEUE.send({ type: "webhook.received", payload });
    const pub = await env.EVENTS.publish("webhooks.inbound", payload);
    return Response.json({ accepted: true, ...pub }, { status: 202 });
  },
  async queue(batch, env) {
    for (const msg of batch.messages) {
      console.log("[webhook-fanout] consumed queued message:", msg.id);
      msg.ack();
    }
  },
};`;

function createInitialState(): MockState {
  const origin = typeof window !== 'undefined' ? window.location.origin : 'http://localhost:8787';
  const now = Date.now();

  const workers = new Map<string, WorkerDetail>([
    [
      'hello-custom-binding',
      {
        name: 'hello-custom-binding',
        namespace: 'default',
        format: 'esm',
        main_module: 'index.js',
        compatibility_date: '2026-10-01',
        compatibility_flags: ['nodejs_compat'],
        phase: 'Ready',
        replicas: 2,
        ready_replicas: 2,
        active_version_id: 'a7c0659e-b091-48be-9f92-e6431e4ba565',
        service_url: 'http://worker-hello-custom-binding.default.svc.cluster.local:8080',
        public_url: `${origin}/w/hello-custom-binding`,
        origin_pop: 'pop-us-east',
        crons: ['*/5 * * * *'],
        bindings: [
          { name: 'GREETING', type: 'plain_text', text: 'Hello from workerd-operator on Kubernetes!' },
          { name: 'API_SECRET', type: 'secret_text' },
          { name: 'APP_KV', type: 'kv_namespace', namespaceId: 'app-kv-prod' },
          { name: 'ECHO', type: 'custom_echo', config: { label: 'k8s-demo' } },
          { name: 'STATE', type: 'custom_kv', config: { prefix: 'hello-demo:' } },
        ],
        secret_names: ['API_SECRET', 'SIGNING_KEY'],
        updated_at: new Date(now - 6 * 60 * 1000).toISOString(),
        message: 'Deployment ready (2/2 replicas)',
        modules: [{ name: 'index.js', type: 'esm', content: HELLO_WORKER_CODE }],
        versions: [
          { id: 'a7c0659e-b091-48be-9f92-e6431e4ba565', number: 4, origin_pop: 'pop-us-east', created_on: new Date(now - 6 * 60 * 1000).toISOString() },
          { id: '4f18d21a-7c4e-41e0-98a4-12904ac8b001', number: 3, origin_pop: 'pop-us-west', created_on: new Date(now - 84 * 60 * 1000).toISOString() },
        ],
        deployments: [
          {
            id: 'dep-9921-a7c0',
            created_on: new Date(now - 6 * 60 * 1000).toISOString(),
            source: 'wrangler',
            versions: [{ version_id: 'a7c0659e-b091-48be-9f92-e6431e4ba565', percentage: 100 }],
          },
        ],
      },
    ],
    [
      'edge-auth-gateway',
      {
        name: 'edge-auth-gateway',
        namespace: 'default',
        format: 'esm',
        main_module: 'worker.mjs',
        compatibility_date: '2026-10-01',
        compatibility_flags: ['nodejs_compat'],
        phase: 'Ready',
        replicas: 3,
        ready_replicas: 3,
        active_version_id: 'e31b890f-9a21-4d33-bc19-0018a912cd41',
        service_url: 'http://worker-edge-auth-gateway.default.svc.cluster.local:8080',
        public_url: `${origin}/w/edge-auth-gateway`,
        origin_pop: 'pop-us-east',
        bindings: [
          { name: 'EDGE_REGION', type: 'plain_text', text: 'us-east-k8s-1' },
          { name: 'JWT_SECRET', type: 'secret_text' },
          { name: 'API_LIMITER', type: 'ratelimit', namespaceId: 'rl-auth', simple: { limit: 120, period: 60 } },
          { name: 'METRICS', type: 'analytics_engine', dataset: 'edge_requests' },
          { name: 'CHAT_ROOM', type: 'durable_object_namespace', className: 'RateLimiterDO', enableSql: true },
          { name: 'REDIS_CACHE', type: 'custom_redis', config: { keyPrefix: 'auth:' } },
        ],
        secret_names: ['JWT_SECRET'],
        updated_at: new Date(now - 28 * 60 * 1000).toISOString(),
        message: 'Deployment ready (3/3 replicas)',
        modules: [{ name: 'worker.mjs', type: 'esm', content: AUTH_WORKER_CODE }],
      },
    ],
    [
      'edge-storefront',
      {
        name: 'edge-storefront',
        namespace: 'default',
        format: 'esm',
        main_module: 'index.js',
        compatibility_date: '2026-10-01',
        phase: 'Ready',
        replicas: 2,
        ready_replicas: 2,
        active_version_id: '77b12c9a-310e-4d19-b530-91a30f8e1201',
        service_url: 'http://worker-edge-storefront.default.svc.cluster.local:8080',
        public_url: `${origin}/w/edge-storefront`,
        origin_pop: 'pop-us-west',
        bindings: [
          { name: 'ORDERS_DB', type: 'd1', databaseId: 'd1-orders-prod', databaseName: 'orders-db' },
          { name: 'MEDIA_BUCKET', type: 'r2_bucket', bucketName: 'media-assets' },
          { name: 'AUTH_SVC', type: 'service', service: 'edge-auth-gateway', entrypoint: 'AuthEntrypoint', props: { tier: 'storefront' } },
          { name: 'ASSETS', type: 'assets', directory: '/etc/workerd/assets' },
          { name: 'PG_POOL', type: 'hyperdrive', id: 'hd-analytics-pg', config: { database: 'analytics', host: 'pg.db.svc', port: 5432 } },
        ],
        secret_names: [],
        updated_at: new Date(now - 52 * 60 * 1000).toISOString(),
        message: 'Deployment ready (replicated from pop-us-west)',
        modules: [{ name: 'index.js', type: 'esm', content: STOREFRONT_WORKER_CODE }],
      },
    ],
    [
      'webhook-fanout',
      {
        name: 'webhook-fanout',
        namespace: 'default',
        format: 'esm',
        main_module: 'index.js',
        compatibility_date: '2026-09-15',
        phase: 'Ready',
        replicas: 1,
        ready_replicas: 1,
        active_version_id: '9c044fa1-552e-4f10-8102-772b0f3e1911',
        service_url: 'http://worker-webhook-fanout.default.svc.cluster.local:8080',
        public_url: `${origin}/w/webhook-fanout`,
        origin_pop: 'pop-eu-west',
        bindings: [
          { name: 'EMAIL_QUEUE', type: 'queue', queueName: 'email-jobs' },
          { name: 'EVENTS', type: 'custom_pubsub', config: { namespace: 'webhooks' } },
          { name: 'WEBHOOK_HMAC', type: 'secret_text' },
        ],
        secret_names: ['WEBHOOK_HMAC'],
        updated_at: new Date(now - 2 * 3600 * 1000).toISOString(),
        message: 'Deployment ready (1/1 replicas)',
        modules: [{ name: 'index.js', type: 'esm', content: WEBHOOK_WORKER_CODE }],
      },
    ],
  ]);

  const secrets = new Map<string, Map<string, string>>([
    ['hello-custom-binding', new Map([['API_SECRET', 'sk_live_demo_123'], ['SIGNING_KEY', 'hmac_k8s_992']])],
    ['edge-auth-gateway', new Map([['JWT_SECRET', 'jwt_super_secret']])],
    ['edge-storefront', new Map()],
    ['webhook-fanout', new Map([['WEBHOOK_HMAC', 'whsec_demo_441']])],
  ]);

  const bindings = new Map<string, CustomBinding>([
    [
      'custom-echo',
      {
        name: 'custom-echo',
        namespace: 'workerd-system',
        binding_type: 'custom_echo',
        description: 'Built-in Erlang/OTP echo, arithmetic & node diagnostic binding',
        provider_kind: 'echo',
        endpoint: '',
        timeout_ms: 5000,
        default_config: { label: 'cluster-default' },
        methods: ['ping', 'echo', 'add', 'info'],
        registered: true,
        builtin: true,
        phase: 'Ready',
      },
    ],
    [
      'custom-kv',
      {
        name: 'custom-kv',
        namespace: 'workerd-system',
        binding_type: 'custom_kv',
        description: 'Built-in Erlang ETS-backed low-latency KV store with TTL & atomic counters',
        provider_kind: 'kv',
        endpoint: '',
        timeout_ms: 5000,
        default_config: { prefix: 'app:' },
        methods: ['get', 'put', 'delete', 'incr', 'list'],
        registered: true,
        builtin: true,
        phase: 'Ready',
      },
    ],
    [
      'custom-pubsub',
      {
        name: 'custom-pubsub',
        namespace: 'workerd-system',
        binding_type: 'custom_pubsub',
        description: 'Erlang pg process-group pub/sub with ring-buffer topic history',
        provider_kind: 'pubsub',
        endpoint: '',
        timeout_ms: 5000,
        default_config: {},
        methods: ['publish', 'history', 'topics'],
        registered: true,
        builtin: true,
        phase: 'Ready',
      },
    ],
    [
      'custom-redis',
      {
        name: 'custom-redis',
        namespace: 'default',
        binding_type: 'custom_redis',
        description: 'RESP2 Redis cache cluster bridged via supervised Erlang gen_tcp workers',
        provider_kind: 'redis',
        endpoint: 'redis://redis-master.cache.svc.cluster.local:6379',
        timeout_ms: 3000,
        default_config: { keyPrefix: 'cache:', mode: 'memory' },
        methods: ['get', 'set', 'del', 'incr', 'expire', 'cmd'],
        registered: true,
        builtin: false,
        phase: 'Ready',
      },
    ],
    [
      'billing-service-rpc',
      {
        name: 'billing-service-rpc',
        namespace: 'default',
        binding_type: 'custom_billing_http',
        description: 'Internal Kubernetes Billing microservice exposed as a Worker capability binding',
        provider_kind: 'http_service',
        endpoint: 'http://billing-svc.payments.svc.cluster.local:8080/rpc',
        headers: { 'X-Caller': 'workerd-operator' },
        timeout_ms: 4000,
        default_config: { mode: 'rpc', region: 'us-east' },
        methods: ['getQuote', 'checkEntitlement', 'recordUsage'],
        registered: true,
        builtin: false,
        phase: 'Ready',
      },
    ],
  ]);

  const logs = new Map<string, TraceItem[]>([
    [
      'hello-custom-binding',
      [
        {
          scriptName: 'hello-custom-binding',
          outcome: 'ok',
          eventTimestamp: now - 54000,
          event: { request: { method: 'GET', url: `${origin}/w/hello-custom-binding/` }, response: { status: 200 } },
          logs: [
            { level: 'log', message: ['[hello-custom-binding] GET /'], timestamp: now - 53990 },
            { level: 'info', message: ['RPC env.STATE.incr("hits", 1) -> 41 (0.8ms)'], timestamp: now - 53985 },
          ],
          exceptions: [],
        },
        {
          scriptName: 'hello-custom-binding',
          outcome: 'ok',
          eventTimestamp: now - 12000,
          event: { request: { method: 'GET', url: `${origin}/w/hello-custom-binding/health` }, response: { status: 200 } },
          logs: [{ level: 'log', message: ['[hello-custom-binding] GET /health'], timestamp: now - 11994 }],
          exceptions: [],
        },
      ],
    ],
  ]);

  const kvStore = new Map<string, unknown>([
    ['demo:hits', 42],
    ['demo:greeting', 'hello from Erlang ETS'],
  ]);

  const pubsubTopics = new Map([
    [
      'webhooks.inbound',
      [{ seq: 1, timestamp_ms: now - 120000, worker: 'webhook-fanout', payload: { event: 'deploy.succeeded' } }],
    ],
  ]);

  // Phase 4 Auth state
  const adminUser: AuthUser = {
    id: 'usr-admin-01',
    username: 'admin',
    email: 'admin@workerd.local',
    display_name: 'Platform Admin',
    role: 'admin',
    provider: 'oidc',
    groups: ['workerd-admins', 'platform-eng'],
    created_at: new Date(now - 14 * 86400 * 1000).toISOString(),
  };

  const users: AuthUser[] = [
    adminUser,
    {
      id: 'usr-dev-02',
      username: 'alice',
      email: 'alice@acme.io',
      display_name: 'Alice Chen',
      role: 'developer',
      provider: 'local',
      groups: ['workerd-devs'],
      created_at: new Date(now - 5 * 86400 * 1000).toISOString(),
    },
    {
      id: 'usr-view-03',
      username: 'sre-bot',
      email: 'sre-viewer@acme.io',
      display_name: 'SRE Observer',
      role: 'viewer',
      provider: 'saml',
      groups: ['sre-readonly'],
      created_at: new Date(now - 2 * 86400 * 1000).toISOString(),
    },
  ];

  const tokens: PersonalAccessToken[] = [
    {
      id: 'pat-01',
      name: 'github-actions-deploy',
      prefix: 'wkd_pat_8a9f',
      role: 'developer',
      created_at: new Date(now - 10 * 86400 * 1000).toISOString(),
      expires_at: new Date(now + 80 * 86400 * 1000).toISOString(),
      last_used_at: new Date(now - 18 * 60 * 1000).toISOString(),
    },
    {
      id: 'pat-02',
      name: 'wrangler-cli-laptop',
      prefix: 'wkd_pat_3c12',
      role: 'admin',
      created_at: new Date(now - 3 * 86400 * 1000).toISOString(),
      expires_at: new Date(now + 27 * 86400 * 1000).toISOString(),
      last_used_at: new Date(now - 4 * 60 * 1000).toISOString(),
    },
  ];

  // Phase 4 Native Resources state
  const kvNamespaces = new Map<string, { info: KvNamespaceInfo; entries: Map<string, KvKeyEntry> }>([
    [
      'app-kv-prod',
      {
        info: { id: 'app-kv-prod', title: 'APP_KV (Global CRDT)', key_count: 4 },
        entries: new Map<string, KvKeyEntry>([
          [
            'feature:banner',
            {
              name: 'feature:banner',
              value: JSON.stringify({ enabled: true, text: 'Multi-POP Edge Federation Live' }),
              origin_pop: 'pop-us-east',
              hlc: { wall_ms: now - 120000, logical: 2, pop_id: 'pop-us-east' },
            },
          ],
          [
            'config:rate-limit',
            {
              name: 'config:rate-limit',
              value: '{"rpm": 1200, "burst": 200}',
              origin_pop: 'pop-us-west',
              hlc: { wall_ms: now - 48000, logical: 0, pop_id: 'pop-us-west' },
            },
          ],
          [
            'pricing:currency-eur',
            {
              name: 'pricing:currency-eur',
              value: '0.924',
              origin_pop: 'pop-us-west',
              hlc: { wall_ms: now - 19000, logical: 1, pop_id: 'pop-us-west' },
            },
          ],
          [
            'edge:canary-cohort',
            {
              name: 'edge:canary-cohort',
              value: 'apac-beta-2026',
              origin_pop: 'pop-eu-west',
              hlc: { wall_ms: now - 6500, logical: 0, pop_id: 'pop-eu-west' },
            },
          ],
        ]),
      },
    ],
    [
      'sessions-kv',
      {
        info: { id: 'sessions-kv', title: 'SESSIONS_KV', key_count: 2 },
        entries: new Map<string, KvKeyEntry>([
          [
            'sess:9f21a0',
            {
              name: 'sess:9f21a0',
              value: '{"user":"alice@acme.io","role":"developer"}',
              expiration: Math.floor(now / 1000) + 3600,
              origin_pop: 'pop-us-east',
              hlc: { wall_ms: now - 90000, logical: 0, pop_id: 'pop-us-east' },
            },
          ],
          [
            'sess:4c88b2',
            {
              name: 'sess:4c88b2',
              value: '{"user":"bob@acme.io","role":"viewer"}',
              expiration: Math.floor(now / 1000) + 1800,
              origin_pop: 'pop-eu-west',
              hlc: { wall_ms: now - 31000, logical: 3, pop_id: 'pop-eu-west' },
            },
          ],
        ]),
      },
    ],
  ]);

  const r2Buckets = new Map<string, { info: R2BucketInfo; objects: Map<string, R2ObjectEntry> }>([
    [
      'media-assets',
      {
        info: {
          name: 'media-assets',
          creation_date: new Date(now - 9 * 86400 * 1000).toISOString(),
          object_count: 3,
          total_bytes: 18420,
          backing: {
            configured: true,
            provider: 's3',
            endpoint: 'https://s3.us-east-1.amazonaws.com',
            region: 'us-east-1',
            backing_bucket: 'corp-edge-media',
            prefix: 'media-assets/',
          },
        },
        objects: new Map<string, R2ObjectEntry>([
          [
            'brand/logo.svg',
            {
              key: 'brand/logo.svg',
              size: 1420,
              etag: 'd41d8cd98f00b204',
              content_type: 'image/svg+xml',
              uploaded: new Date(now - 3600 * 1000).toISOString(),
              body: '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 32 32"><path fill="#f6821f" d="M17.5 5L8 18h7l-1.5 9L24 14h-7z"/></svg>',
            },
          ],
          [
            'manifests/catalog.json',
            {
              key: 'manifests/catalog.json',
              size: 4820,
              etag: '88fa10bc91a20e31',
              content_type: 'application/json',
              uploaded: new Date(now - 18 * 60 * 1000).toISOString(),
              body: JSON.stringify({ version: '2026.12', skus: ['edge-pro', 'edge-enterprise', 'kv-global'] }, null, 2),
            },
          ],
          [
            'docs/welcome.txt',
            {
              key: 'docs/welcome.txt',
              size: 12180,
              etag: '11c9a0e4f29018ba',
              content_type: 'text/plain',
              uploaded: new Date(now - 4 * 60 * 1000).toISOString(),
              body: 'Welcome to workerd-operator R2 object storage backed by AWS SigV4 S3!',
            },
          ],
        ]),
      },
    ],
    [
      'worker-backups',
      {
        info: {
          name: 'worker-backups',
          creation_date: new Date(now - 2 * 86400 * 1000).toISOString(),
          object_count: 1,
          total_bytes: 2048,
          backing: {
            configured: true,
            provider: 'filesystem',
            path: '/data/r2/worker-backups',
          },
        },
        objects: new Map<string, R2ObjectEntry>([
          [
            'snapshots/2026-12-08.json',
            {
              key: 'snapshots/2026-12-08.json',
              size: 2048,
              etag: '551e9a81cc103f29',
              content_type: 'application/json',
              uploaded: new Date(now - 90 * 60 * 1000).toISOString(),
              body: JSON.stringify({ snapshot: '2026-12-08', pops: ['pop-us-east', 'pop-us-west', 'pop-eu-west'] }, null, 2),
            },
          ],
        ]),
      },
    ],
    [
      'user-uploads',
      {
        info: {
          name: 'user-uploads',
          creation_date: new Date(now - 20 * 60 * 1000).toISOString(),
          object_count: 0,
          total_bytes: 0,
          backing: null,
        },
        objects: new Map<string, R2ObjectEntry>(),
      },
    ],
  ]);

  const d1Databases = new Map<string, { info: D1DatabaseInfo; rows: Record<string, unknown>[] }>([
    [
      'd1-orders-prod',
      {
        info: { uuid: 'd1-orders-prod', name: 'orders-db', version: 'production', tables: ['orders', 'customers'] },
        rows: [
          { id: 1042, customer: 'acme-corp', region: 'us-east', status: 'paid', total_cents: 24900 },
          { id: 1043, customer: 'nordic-cloud', region: 'eu-west', status: 'paid', total_cents: 89000 },
          { id: 1044, customer: 'tokyo-labs', region: 'ap-northeast', status: 'processing', total_cents: 15900 },
          { id: 1045, customer: 'vertex-ai', region: 'us-east', status: 'paid', total_cents: 49900 },
        ],
      },
    ],
    [
      'd1-users-prod',
      {
        info: { uuid: 'd1-users-prod', name: 'users-db', version: 'production', tables: ['accounts', 'audit_log'] },
        rows: [
          { id: 1, email: 'admin@workerd.local', plan: 'enterprise', active: 1 },
          { id: 2, email: 'alice@acme.io', plan: 'pro', active: 1 },
        ],
      },
    ],
  ]);

  const doNamespaces: DurableObjectNamespaceInfo[] = [
    {
      id: 'do-ratelimiter',
      name: 'API_LIMITER_DO',
      class_name: 'RateLimiterDO',
      script_name: 'edge-auth-gateway',
      backend: 'sqlite',
      active_objects: 14,
      object_ids: ['tenant:acme-corp', 'tenant:nordic-cloud', 'ip:203.0.113.42'],
    },
    {
      id: 'do-chatroom',
      name: 'CHAT_ROOM',
      class_name: 'ChatRoom',
      script_name: 'realtime-collab',
      backend: 'rpc',
      active_objects: 6,
      object_ids: ['room:general', 'room:incident-42', 'room:deploy-feed'],
    },
  ];

  const queues = new Map<string, QueueInfo>([
    ['email-jobs', { name: 'email-jobs', producers: ['webhook-fanout', 'edge-storefront'], consumers: ['webhook-fanout'], depth: 3, delivered: 1428, dead_letter: 0 }],
    ['audit-events', { name: 'audit-events', producers: ['edge-auth-gateway'], consumers: ['audit-sink'], depth: 12, delivered: 8912, dead_letter: 1 }],
  ]);

  const analytics = new Map<string, AnalyticsDataPoint[]>([
    [
      'edge_requests',
      [
        { dataset: 'edge_requests', timestamp_ms: now - 4000, indexes: ['edge-auth-gateway'], blobs: ['/v1/me', 'GET', 'pop-us-east'], doubles: [200, 1.4] },
        { dataset: 'edge_requests', timestamp_ms: now - 9500, indexes: ['edge-storefront'], blobs: ['/checkout', 'POST', 'pop-us-west'], doubles: [201, 4.8] },
        { dataset: 'edge_requests', timestamp_ms: now - 16000, indexes: ['hello-custom-binding'], blobs: ['/', 'GET', 'pop-eu-west'], doubles: [200, 0.9] },
        { dataset: 'edge_requests', timestamp_ms: now - 24000, indexes: ['edge-auth-gateway'], blobs: ['/v1/token', 'POST', 'pop-us-east'], doubles: [429, 0.5] },
      ],
    ],
  ]);

  // Phase 4 & 5 Multi-POP Federation state (East Coast Primary Ingress + West Coast + EU West Edge POPs)
  const popStatus: PopStatusResponse = {
    pop_id: 'pop-us-east',
    region: 'us-east-1',
    priority: 100,
    public_url: origin,
    federation_enabled: true,
    local_leader: 'workerd_rpc@rpc-east-0.us-east-1.svc.cluster.local',
    is_local_leader: true,
    local_term: 4,
    global_leader_pop: 'pop-us-east',
    is_global_leader: true,
    global_term: 9,
    lease_expires_at_ms: now + 14500,
    peers: [
      {
        id: 'pop-us-west',
        region: 'us-west-2',
        endpoint: 'http://rpc-west.us-west-2.svc.cluster.local:8081',
        priority: 90,
        status: 'healthy',
        latency_ms: 38,
        last_seen_ms: now - 900,
        is_global_leader: false,
        kv_digest: 'sha256:9f2a8c1e',
        kv_lag_ms: 42,
        replicated_versions: 4,
      },
      {
        id: 'pop-eu-west',
        region: 'eu-west-2',
        endpoint: 'http://rpc-eu.eu-west-2.svc.cluster.local:8081',
        priority: 80,
        status: 'healthy',
        latency_ms: 76,
        last_seen_ms: now - 1400,
        is_global_leader: false,
        kv_digest: 'sha256:9f2a8c1e',
        kv_lag_ms: 84,
        replicated_versions: 4,
      },
    ],
    kv_stats: {
      entries: 6,
      tombstones: 1,
      sync_count: 248,
      digest: 'sha256:9f2a8c1e',
      last_sync_ms: now - 1200,
    },
    version_count: 4,
  };

  const replicatedVersions: ReplicatedWorkerVersion[] = [
    {
      script_name: 'hello-custom-binding',
      namespace: 'default',
      version_id: 'a7c0659e-b091-48be-9f92-e6431e4ba565',
      format: 'esm',
      origin_pop: 'pop-us-east',
      hlc: { wall_ms: now - 6 * 60 * 1000, logical: 1, pop_id: 'pop-us-east' },
      replicas: 2,
    },
    {
      script_name: 'edge-auth-gateway',
      namespace: 'default',
      version_id: 'e31b890f-9a21-4d33-bc19-0018a912cd41',
      format: 'esm',
      origin_pop: 'pop-us-east',
      hlc: { wall_ms: now - 28 * 60 * 1000, logical: 0, pop_id: 'pop-us-east' },
      replicas: 3,
    },
    {
      script_name: 'edge-storefront',
      namespace: 'default',
      version_id: '77b12c9a-310e-4d19-b530-91a30f8e1201',
      format: 'esm',
      origin_pop: 'pop-us-west',
      hlc: { wall_ms: now - 52 * 60 * 1000, logical: 2, pop_id: 'pop-us-west' },
      replicas: 2,
    },
    {
      script_name: 'webhook-fanout',
      namespace: 'default',
      version_id: '9c044fa1-552e-4f10-8102-772b0f3e1911',
      format: 'esm',
      origin_pop: 'pop-eu-west',
      hlc: { wall_ms: now - 2 * 3600 * 1000, logical: 0, pop_id: 'pop-eu-west' },
      replicas: 1,
    },
  ];

  const storageBackends: StorageBackendsResponse = {
    kv: 'redis',
    r2: 's3',
    r2_require_backing_bucket: true,
    d1: 'sqlite',
    do: 'redis',
    queues: 'redis',
    kv_redis_url: 'redis://redis-master.cache.svc.cluster.local:6379',
    d1_data_dir: '/data/d1',
    r2_data_dir: '/data/r2',
  };

  const branding: BrandingConfig = {
    ...DEFAULT_BRANDING,
    company_name: 'workerd-operator',
    tagline: 'Multi-POP Edge Workers Control Plane',
    primary_domain: 'edge.workerd.local',
    accent_color: '#f6821f',
    support_url: 'https://github.com/ifharry/workerd-operator',
  };

  return {
    workers,
    secrets,
    bindings,
    logs,
    kvStore,
    pubsubTopics,
    hitCounter: 42,
    currentUser: adminUser,
    users,
    tokens,
    kvNamespaces,
    r2Buckets,
    d1Databases,
    doNamespaces,
    queues,
    analytics,
    popStatus,
    replicatedVersions,
    storageBackends,
    branding,
    requestsByPop: {
      'pop-us-east': 18420,
      'pop-us-west': 14290,
      'pop-eu-west': 6810,
    },
  };
}

let state: MockState | null = null;
function getState(): MockState {
  if (!state) state = createInitialState();
  return state;
}

const delay = (ms: number) => new Promise((r) => setTimeout(r, ms));

export const mockApi = {
  getInitialSnapshot() {
    const s = getState();
    const origin = typeof window !== 'undefined' ? window.location.origin : 'http://localhost:8787';
    const routes = Array.from(s.workers.values()).map((w) => ({
      worker: w.name,
      namespace: w.namespace,
      account_id: 'default',
      service_url: w.service_url,
      public_url: w.public_url,
      version_id: w.active_version_id,
      ready: w.phase === 'Ready',
    }));
    const health: HealthResponse = {
      status: 'ok',
      backend: 'k8s',
      rpc: {
        connected: true,
        node: 'workerd_rpc@workerd-rpc-0.workerd-system.svc.cluster.local',
        otp_release: '29',
        uptime_ms: Date.now() - START_TIME,
        processes: 128 + s.workers.size * 3,
        registered_bindings: s.bindings.size,
        active_routes: s.workers.size,
        tail_subscribers: 2,
      },
      wrangler: {
        api_base_url: `${origin}/client/v4`,
        account_id: 'default',
        subdomain: 'workerd-local',
        public_base_url: origin,
        public_domain: 'workers.k8s.local',
        auth_url: `${origin}/oauth2/auth`,
        token_url: `${origin}/oauth2/token`,
        revoke_url: `${origin}/oauth2/revoke`,
      },
      pop: {
        pop_id: s.popStatus.pop_id,
        region: s.popStatus.region,
        is_global_leader: s.popStatus.is_global_leader,
      },
    };
    const rpcStatus: RpcStatusResponse = {
      connected: true,
      status: {
        node: 'workerd_rpc@workerd-rpc-0.workerd-system.svc.cluster.local',
        otp_release: '29',
        uptime_ms: Date.now() - START_TIME,
        processes: 128 + s.workers.size * 3,
        registered_bindings: s.bindings.size,
        active_routes: routes.length,
        tail_subscribers: 2,
        connected_nodes: [
          'workerd_rpc@workerd-rpc-0.workerd-system.svc.cluster.local',
          'workerd_rpc@workerd-rpc-1.workerd-system.svc.cluster.local',
        ],
      },
      routes,
    };
    const workers: WorkerSummary[] = Array.from(s.workers.values()).map(
      ({ modules: _m, versions: _v, deployments: _d, ...summary }) => summary
    );
    const bindings: CustomBinding[] = Array.from(s.bindings.values());
    const authProviders: AuthProvidersResponse = {
      auth_enabled: true,
      auth_mode: 'optional',
      local: true,
      oidc: { enabled: true, name: 'Okta SSO', login_url: '/auth/oidc/login' },
      saml: {
        enabled: true,
        name: 'Okta SAML 2.0',
        login_url: '/auth/saml/login',
        metadata_url: '/auth/saml/metadata',
      },
      wrangler_oauth: {
        auth_url: `${origin}/oauth2/auth`,
        token_url: `${origin}/oauth2/token`,
        revoke_url: `${origin}/oauth2/revoke`,
      },
    };
    const authMe: AuthMeResponse = {
      authenticated: Boolean(s.currentUser),
      auth_enabled: true,
      auth_mode: 'optional',
      user: s.currentUser,
    };
    return {
      health,
      rpcStatus,
      workers,
      bindings,
      authProviders,
      authMe,
      popStatus: { ...s.popStatus, lease_expires_at_ms: Date.now() + 13200 },
      replicatedVersions: [...s.replicatedVersions],
      storageBackends: { ...s.storageBackends },
      branding: { ...s.branding },
      clusters: this.getClustersSync(),
    };
  },

  async getHealth(): Promise<HealthResponse> {
    return this.getInitialSnapshot().health;
  },

  async getRpcStatus(): Promise<RpcStatusResponse> {
    return this.getInitialSnapshot().rpcStatus;
  },

  async listWorkers(): Promise<WorkerSummary[]> {
    return this.getInitialSnapshot().workers;
  },

  getWorkerSync(name: string): WorkerDetail | null {
    const w = getState().workers.get(name);
    if (!w) return null;
    const secMap = getState().secrets.get(name);
    return {
      ...w,
      secret_names: secMap ? Array.from(secMap.keys()) : w.secret_names,
    };
  },

  async getWorker(name: string): Promise<WorkerDetail> {
    const w = this.getWorkerSync(name);
    if (!w) throw new Error(`Worker "${name}" not found`);
    return w;
  },

  async saveWorker(req: CreateWorkerRequest): Promise<WorkerDetail> {
    await delay(140);
    const s = getState();
    const origin = typeof window !== 'undefined' ? window.location.origin : 'http://localhost:8787';
    const existing = s.workers.get(req.name);
    const versionId = crypto.randomUUID ? crypto.randomUUID() : `ver-${Date.now().toString(16)}`;
    const mainModule = req.main_module || existing?.main_module || 'index.js';
    const modules =
      req.modules && req.modules.length > 0
        ? req.modules
        : [{ name: mainModule, type: req.format || 'esm', content: req.code }];

    const secMap = s.secrets.get(req.name) ?? new Map<string, string>();
    s.secrets.set(req.name, secMap);

    const updated: WorkerDetail = {
      name: req.name,
      namespace: existing?.namespace || 'default',
      format: req.format || existing?.format || 'esm',
      main_module: mainModule,
      compatibility_date: req.compatibility_date || existing?.compatibility_date || '2026-10-01',
      compatibility_flags: req.compatibility_flags || existing?.compatibility_flags || ['nodejs_compat'],
      phase: 'Ready',
      replicas: req.replicas ?? existing?.replicas ?? 1,
      ready_replicas: req.replicas ?? existing?.replicas ?? 1,
      active_version_id: versionId,
      service_url: `http://worker-${req.name}.default.svc.cluster.local:8080`,
      public_url: `${origin}/w/${req.name}`,
      origin_pop: s.popStatus.pop_id,
      bindings: req.bindings ?? existing?.bindings ?? [],
      crons: req.crons ?? existing?.crons ?? [],
      secret_names: Array.from(secMap.keys()),
      updated_at: new Date().toISOString(),
      message: 'Deployment ready',
      modules,
      versions: [
        { id: versionId, number: (existing?.versions?.length ?? 0) + 1, origin_pop: s.popStatus.pop_id, created_on: new Date().toISOString() },
        ...(existing?.versions ?? []),
      ],
      deployments: [
        {
          id: `dep-${Date.now().toString(36)}`,
          created_on: new Date().toISOString(),
          source: 'web-ui',
          versions: [{ version_id: versionId, percentage: 100 }],
        },
        ...(existing?.deployments ?? []),
      ],
    };

    s.workers.set(req.name, updated);
    if (!s.logs.has(req.name)) s.logs.set(req.name, []);
    // Replicate version across POPs
    s.replicatedVersions = [
      {
        script_name: updated.name,
        namespace: updated.namespace,
        version_id: versionId,
        format: updated.format,
        origin_pop: s.popStatus.pop_id,
        hlc: { wall_ms: Date.now(), logical: 0, pop_id: s.popStatus.pop_id },
        replicas: updated.replicas,
      },
      ...s.replicatedVersions.filter((v) => v.script_name !== updated.name),
    ];
    s.popStatus.version_count = s.replicatedVersions.length;
    return updated;
  },

  async deleteWorker(name: string): Promise<void> {
    await delay(100);
    const s = getState();
    s.workers.delete(name);
    s.secrets.delete(name);
    s.logs.delete(name);
  },

  async invokeWorker(name: string, req: InvokeWorkerRequest): Promise<InvokeWorkerResponse> {
    const start = performance.now();
    await delay(35 + Math.floor(Math.random() * 45));
    const s = getState();
    const w = s.workers.get(name);
    if (!w) {
      return {
        status: 404,
        headers: { 'content-type': 'application/json' },
        body: JSON.stringify({ error: `Worker ${name} not found` }, null, 2),
        duration_ms: Math.round(performance.now() - start),
      };
    }

    s.hitCounter += 1;
    const path = req.path.startsWith('/') ? req.path : `/${req.path}`;
    const hdrEntries = Object.entries(req.headers ?? {});
    const regionHdr = hdrEntries.find(([k]) => k.toLowerCase() === 'x-client-region')?.[1]?.toLowerCase() || '';
    const servedPop =
      regionHdr.includes('west') && !regionHdr.includes('eu')
        ? { id: 'pop-us-west', region: 'us-west-2', role: 'edge', vip: '203.0.113.10', rtt: '38' }
        : regionHdr.includes('eu')
          ? { id: 'pop-eu-west', region: 'eu-west-2', role: 'edge', vip: '203.0.113.10', rtt: '76' }
          : { id: 'pop-us-east', region: 'us-east-1', role: 'primary_ingress', vip: '198.51.100.10', rtt: '4' };

    s.requestsByPop[servedPop.id] = (s.requestsByPop[servedPop.id] ?? 0) + 1;

    const payload =
      path === '/health'
        ? { ok: true, worker: name, pop: servedPop.id, region: servedPop.region }
        : {
            worker: name,
            pop: servedPop.id,
            region: servedPop.region,
            ingressRole: servedPop.role,
            anycastDomain: s.branding.primary_domain || 'edge.workerd.local',
            method: req.method.toUpperCase(),
            path,
            hits: s.hitCounter,
            bindingsCount: w.bindings.length,
            runtime: 'cloudflare/workerd:1.20261207.1',
          };

    const duration_ms = Math.max(2, Math.round(performance.now() - start));
    const trace: TraceItem = {
      scriptName: name,
      outcome: 'ok',
      eventTimestamp: Date.now(),
      event: {
        request: { method: req.method.toUpperCase(), url: `${w.public_url}${path}`, headers: req.headers },
        response: { status: 200 },
      },
      logs: [{ level: 'log', message: [`[${name}] ${req.method.toUpperCase()} ${path} via ${servedPop.id} (${duration_ms}ms)`], timestamp: Date.now() }],
      exceptions: [],
    };
    const list = s.logs.get(name) ?? [];
    list.push(trace);
    s.logs.set(name, list.slice(-100));

    return {
      status: 200,
      headers: {
        'content-type': 'application/json; charset=utf-8',
        'x-workerd-worker': name,
        'x-anycast-ip': servedPop.vip,
        'x-served-by-pop': servedPop.id,
        'x-pop-region': servedPop.region,
        'x-ingress-role': servedPop.role,
        'x-anycast-failover': 'false',
        'x-edge-rtt-ms': servedPop.rtt,
      },
      body: JSON.stringify(payload, null, 2),
      duration_ms,
    };
  },

  async listSecrets(name: string): Promise<string[]> {
    const secMap = getState().secrets.get(name);
    return secMap ? Array.from(secMap.keys()) : [];
  },

  async putSecret(name: string, key: string, value: string): Promise<void> {
    const s = getState();
    const secMap = s.secrets.get(name) ?? new Map<string, string>();
    secMap.set(key, value);
    s.secrets.set(name, secMap);
    const w = s.workers.get(name);
    if (w) {
      w.secret_names = Array.from(secMap.keys());
      if (!w.bindings.some((b) => b.name === key && b.type === 'secret_text')) {
        w.bindings = [...w.bindings, { name: key, type: 'secret_text' }];
      }
    }
  },

  async deleteSecret(name: string, key: string): Promise<void> {
    const s = getState();
    const secMap = s.secrets.get(name);
    if (secMap) {
      secMap.delete(key);
      const w = s.workers.get(name);
      if (w) {
        w.secret_names = Array.from(secMap.keys());
        w.bindings = w.bindings.filter((b) => !(b.name === key && b.type === 'secret_text'));
      }
    }
  },

  async getLogs(name: string): Promise<TraceItem[]> {
    return [...(getState().logs.get(name) ?? [])];
  },

  subscribeLogs(name: string, onEvent: (item: TraceItem) => void): () => void {
    const paths = ['/', '/health', '/api/v1/status'];
    const timer = window.setInterval(() => {
      const s = getState();
      const w = s.workers.get(name);
      const p = paths[Math.floor(Math.random() * paths.length)];
      const item: TraceItem = {
        scriptName: name,
        outcome: 'ok',
        eventTimestamp: Date.now(),
        event: {
          request: { method: 'GET', url: `${w?.public_url || `http://localhost:8787/w/${name}`}${p}` },
          response: { status: 200 },
        },
        logs: [{ level: 'info', message: [`[${name}] handled GET ${p} in ${s.popStatus.pop_id} (1.1ms)`], timestamp: Date.now() }],
        exceptions: [],
      };
      const existing = s.logs.get(name) ?? [];
      existing.push(item);
      s.logs.set(name, existing.slice(-100));
      onEvent(item);
    }, 4500);
    return () => window.clearInterval(timer);
  },

  async listBindings(): Promise<CustomBinding[]> {
    return Array.from(getState().bindings.values());
  },

  async saveBinding(req: CreateBindingRequest): Promise<CustomBinding> {
    await delay(100);
    const s = getState();
    const existing = s.bindings.get(req.name);
    const created: CustomBinding = {
      name: req.name,
      namespace: existing?.namespace || 'default',
      binding_type: req.binding_type,
      description: req.description,
      provider_kind: req.provider_kind,
      endpoint: req.endpoint || '',
      headers: req.headers || {},
      timeout_ms: req.timeout_ms || 5000,
      default_config: req.default_config || {},
      methods: req.methods && req.methods.length > 0 ? req.methods : ['ping', 'call'],
      client_shim: req.client_shim || '',
      registered: true,
      builtin: existing?.builtin ?? false,
      phase: 'Ready',
    };
    s.bindings.set(created.name, created);
    return created;
  },

  async deleteBinding(name: string): Promise<void> {
    getState().bindings.delete(name);
  },

  async testBinding(bindingTypeOrName: string, req: BindingTestRequest): Promise<BindingTestResponse> {
    const start = performance.now();
    await delay(18);
    const s = getState();
    const binding =
      Array.from(s.bindings.values()).find(
        (b) => b.binding_type === bindingTypeOrName || b.name === bindingTypeOrName
      ) ?? null;
    if (!binding) {
      return {
        ok: false,
        error: { code: 'binding_not_found', message: `Unknown custom binding: ${bindingTypeOrName}` },
        duration_ms: Math.max(1, Math.round(performance.now() - start)),
      };
    }
    const args = Array.isArray(req.args) ? req.args : [];
    const method = req.method;
    let result: unknown;
    if (binding.provider_kind === 'echo') {
      if (method === 'ping') result = { pong: true, node: s.popStatus.local_leader, pop: s.popStatus.pop_id, timestamp_ms: Date.now() };
      else if (method === 'add') result = Number(args[0] ?? 0) + Number(args[1] ?? 0);
      else result = { args, worker: req.worker || 'ui-tester', binding: binding.binding_type, config: req.config || {} };
    } else if (binding.provider_kind === 'kv' || binding.provider_kind === 'redis') {
      const key = String(args[0] ?? 'demo:key');
      if (method === 'get') result = s.kvStore.has(key) ? s.kvStore.get(key) : null;
      else if (method === 'put' || method === 'set') { s.kvStore.set(key, args[1] ?? ''); result = true; }
      else if (method === 'delete' || method === 'del') { s.kvStore.delete(key); result = true; }
      else if (method === 'incr') { const next = Number(s.kvStore.get(key) ?? 0) + Number(args[1] ?? 1); s.kvStore.set(key, next); result = next; }
      else result = Array.from(s.kvStore.keys());
    } else if (binding.provider_kind === 'pubsub') {
      if (method === 'topics') result = Array.from(s.pubsubTopics.keys());
      else if (method === 'publish') {
        const topic = String(args[0] ?? 'events');
        const list = s.pubsubTopics.get(topic) ?? [];
        const seq = list.length + 1;
        list.push({ seq, timestamp_ms: Date.now(), worker: 'ui-tester', payload: args[1] ?? {} });
        s.pubsubTopics.set(topic, list);
        result = { published: true, topic, seq };
      } else result = s.pubsubTopics.get(String(args[0] ?? 'webhooks.inbound')) ?? [];
    } else {
      result = { dispatched: true, provider: binding.provider_kind, method, args, timestamp_ms: Date.now() };
    }
    return { ok: true, result, duration_ms: Math.max(1, Math.round(performance.now() - start)) };
  },

  /* ==================== Phase 4 Auth ==================== */
  async getAuthProviders(): Promise<AuthProvidersResponse> {
    return this.getInitialSnapshot().authProviders;
  },

  async getAuthMe(): Promise<AuthMeResponse> {
    return this.getInitialSnapshot().authMe;
  },

  async login(username: string, password: string): Promise<AuthUser> {
    await delay(120);
    if (!username.trim() || !password) throw new Error('Username and password are required');
    const s = getState();
    const existing = s.users.find((u) => u.username === username.trim() || u.email === username.trim());
    const user: AuthUser = existing ?? {
      id: `usr-${Date.now()}`,
      username: username.trim(),
      email: `${username.trim()}@workerd.local`,
      display_name: username.trim(),
      role: 'admin',
      provider: 'local',
      groups: ['workerd-admins'],
    };
    s.currentUser = user;
    return user;
  },

  async logout(): Promise<void> {
    getState().currentUser = null;
  },

  async listUsers(): Promise<AuthUser[]> {
    return [...getState().users];
  },

  async createUser(req: { username: string; email: string; display_name: string; password: string; role: UserRole }): Promise<AuthUser> {
    const s = getState();
    const created: AuthUser = {
      id: `usr-${Date.now().toString(36)}`,
      username: req.username,
      email: req.email,
      display_name: req.display_name || req.username,
      role: req.role,
      provider: 'local',
      groups: req.role === 'admin' ? ['workerd-admins'] : ['workerd-devs'],
      created_at: new Date().toISOString(),
    };
    s.users = [...s.users, created];
    return created;
  },

  async updateUser(id: string, patch: { role?: UserRole; display_name?: string; password?: string }): Promise<AuthUser> {
    const s = getState();
    let updated: AuthUser | null = null;
    s.users = s.users.map((u) => {
      if (u.id !== id) return u;
      updated = { ...u, role: patch.role ?? u.role, display_name: patch.display_name ?? u.display_name };
      return updated;
    });
    if (!updated) throw new Error('User not found');
    return updated;
  },

  async deleteUser(id: string): Promise<void> {
    const s = getState();
    s.users = s.users.filter((u) => u.id !== id);
  },

  async listTokens(): Promise<PersonalAccessToken[]> {
    return [...getState().tokens];
  },

  async createToken(name: string, expiresInDays = 90): Promise<CreateTokenResponse> {
    const s = getState();
    const rand = Math.random().toString(36).slice(2) + Math.random().toString(36).slice(2);
    const secret = `wkd_pat_${rand.slice(0, 28)}`;
    const token: PersonalAccessToken = {
      id: `pat-${Date.now().toString(36)}`,
      name,
      prefix: secret.slice(0, 12),
      role: s.currentUser?.role || 'admin',
      created_at: new Date().toISOString(),
      expires_at: new Date(Date.now() + expiresInDays * 86400 * 1000).toISOString(),
    };
    s.tokens = [token, ...s.tokens];
    return { token, secret };
  },

  async deleteToken(id: string): Promise<void> {
    const s = getState();
    s.tokens = s.tokens.filter((t) => t.id !== id);
  },

  getOAuthConsentSync(requestId: string): OAuthConsentRequestInfo {
    const s = getState();
    return {
      request_id: requestId || 'demo-req-wrangler',
      client_id: '54d11594-84e4-41aa-b438-e81b8fa78ee7',
      client_name: 'Wrangler CLI',
      scopes: [
        'account:read',
        'user:read',
        'workers:write',
        'workers_kv:write',
        'workers_r2:write',
        'd1:write',
        'workers_tail:read',
      ],
      redirect_uri: 'http://localhost:8976/oauth/callback',
      state: 'demo-pkce-state',
      user: s.currentUser,
    };
  },

  async getOAuthConsent(requestId: string): Promise<OAuthConsentRequestInfo> {
    return this.getOAuthConsentSync(requestId);
  },

  getDemoResourcesSnapshot() {
    const s = getState();
    const kvNamespaces: KvNamespaceInfo[] = Array.from(s.kvNamespaces.values()).map((ns) => ({
      ...ns.info,
      key_count: ns.entries.size,
    }));
    const firstKvId = kvNamespaces[0]?.id || '';
    const kvKeys: KvKeyEntry[] = firstKvId
      ? Array.from(s.kvNamespaces.get(firstKvId)!.entries.values())
      : [];
    const d1Dbs: D1DatabaseInfo[] = Array.from(s.d1Databases.values()).map((d) => d.info);
    const firstD1 = d1Dbs[0]?.uuid || '';
    const d1SampleRows = firstD1 ? [...(s.d1Databases.get(firstD1)?.rows ?? [])] : [];
    const r2Buckets: R2BucketInfo[] = Array.from(s.r2Buckets.values()).map((b) => {
      let total = 0;
      b.objects.forEach((o) => (total += o.size));
      return { ...b.info, object_count: b.objects.size, total_bytes: total };
    });
    const firstBucket = r2Buckets[0]?.name || '';
    const r2Objects: R2ObjectEntry[] = firstBucket
      ? Array.from(s.r2Buckets.get(firstBucket)!.objects.values())
      : [];
    return {
      kvNamespaces,
      firstKvId,
      kvKeys,
      d1Dbs,
      firstD1,
      d1SampleRows,
      r2Buckets,
      firstBucket,
      r2Objects,
      storageBackends: { ...s.storageBackends },
    };
  },

  async submitOAuthConsent(requestId: string, action: 'approve' | 'deny'): Promise<{ redirect_url: string }> {
    await delay(120);
    if (action === 'deny') {
      return { redirect_url: `http://localhost:8976/oauth/callback?error=access_denied&state=${encodeURIComponent(requestId)}` };
    }
    return { redirect_url: `http://localhost:8976/oauth/callback?code=wkd_code_demo_${Date.now().toString(36)}&state=${encodeURIComponent(requestId)}` };
  },

  /* ==================== Phase 4 Native Resources ==================== */
  async listKvNamespaces(): Promise<KvNamespaceInfo[]> {
    return Array.from(getState().kvNamespaces.values()).map((ns) => ({
      ...ns.info,
      key_count: ns.entries.size,
    }));
  },

  async listKvKeys(nsId: string): Promise<KvKeyEntry[]> {
    const ns = getState().kvNamespaces.get(nsId);
    return ns ? Array.from(ns.entries.values()) : [];
  },

  async putKvValue(nsId: string, key: string, value: string, ttlSec?: number): Promise<void> {
    const s = getState();
    let ns = s.kvNamespaces.get(nsId);
    if (!ns) {
      ns = { info: { id: nsId, title: nsId }, entries: new Map() };
      s.kvNamespaces.set(nsId, ns);
    }
    ns.entries.set(key, {
      name: key,
      value,
      expiration: ttlSec ? Math.floor(Date.now() / 1000) + ttlSec : undefined,
      origin_pop: s.popStatus.pop_id,
      hlc: { wall_ms: Date.now(), logical: 0, pop_id: s.popStatus.pop_id },
    });
    s.popStatus.kv_stats.entries += 1;
    s.popStatus.kv_stats.sync_count += 1;
  },

  async deleteKvValue(nsId: string, key: string): Promise<void> {
    const s = getState();
    const ns = s.kvNamespaces.get(nsId);
    if (ns) {
      ns.entries.delete(key);
      s.popStatus.kv_stats.tombstones += 1;
    }
  },

  async listR2Buckets(): Promise<R2BucketInfo[]> {
    return Array.from(getState().r2Buckets.values()).map((b) => {
      let total = 0;
      b.objects.forEach((o) => (total += o.size));
      return { ...b.info, object_count: b.objects.size, total_bytes: total };
    });
  },

  async listR2Objects(bucket: string): Promise<R2ObjectEntry[]> {
    const b = getState().r2Buckets.get(bucket);
    return b ? Array.from(b.objects.values()) : [];
  },

  async getStorageBackends(): Promise<StorageBackendsResponse> {
    return { ...getState().storageBackends };
  },

  async getR2Backing(bucket: string): Promise<R2BackingConfig | null> {
    return getState().r2Buckets.get(bucket)?.info.backing ?? null;
  },

  async configureR2Backing(bucket: string, cfg: R2BackingConfig): Promise<R2BackingConfig> {
    await delay(100);
    const s = getState();
    let b = s.r2Buckets.get(bucket);
    if (!b) {
      b = { info: { name: bucket, creation_date: new Date().toISOString() }, objects: new Map() };
      s.r2Buckets.set(bucket, b);
    }
    const saved: R2BackingConfig = { ...cfg, configured: true };
    b.info.backing = saved;
    return saved;
  },

  async putR2Object(bucket: string, key: string, body: string, contentType = 'text/plain'): Promise<void> {
    const s = getState();
    let b = s.r2Buckets.get(bucket);
    if (!b) {
      b = { info: { name: bucket, creation_date: new Date().toISOString() }, objects: new Map() };
      s.r2Buckets.set(bucket, b);
    }
    if (s.storageBackends.r2_require_backing_bucket && !b.info.backing) {
      throw new Error(
        `R2 bucket '${bucket}' has no backing bucket configured; attach an S3/MinIO/filesystem backing bucket via WorkerdCluster CRD, Helm, or the Web UI`
      );
    }
    b.objects.set(key, {
      key,
      size: new Blob([body]).size,
      etag: Math.random().toString(16).slice(2, 18),
      content_type: contentType,
      uploaded: new Date().toISOString(),
      body,
    });
  },

  async deleteR2Object(bucket: string, key: string): Promise<void> {
    getState().r2Buckets.get(bucket)?.objects.delete(key);
  },

  async listD1Databases(): Promise<D1DatabaseInfo[]> {
    return Array.from(getState().d1Databases.values()).map((d) => d.info);
  },

  async queryD1(dbId: string, sql: string): Promise<D1QueryResult> {
    const start = performance.now();
    await delay(25);
    const db = getState().d1Databases.get(dbId);
    if (!db) return { success: false, results: [], error: `D1 database ${dbId} not found` };
    const trimmed = sql.trim().toLowerCase();
    if (trimmed.startsWith('insert')) {
      const nextId = (db.rows.length ? Number(db.rows[db.rows.length - 1].id ?? 1000) : 1000) + 1;
      db.rows.push({ id: nextId, customer: 'web-ui-insert', region: getState().popStatus.region, status: 'paid', total_cents: 9900 });
      return { success: true, results: [], meta: { duration_ms: Math.max(1, Math.round(performance.now() - start)), changes: 1, rows_written: 1 } };
    }
    if (trimmed.includes('sqlite_master')) {
      const tbls = (db.info.tables ?? ['orders']).map((t) => ({ type: 'table', name: t, tbl_name: t }));
      return { success: true, results: tbls, columns: ['type', 'name', 'tbl_name'], meta: { duration_ms: 1, rows_read: tbls.length } };
    }
    const cols = db.rows.length > 0 ? Object.keys(db.rows[0]) : [];
    return {
      success: true,
      results: [...db.rows],
      columns: cols,
      meta: { duration_ms: Math.max(1, Math.round(performance.now() - start)), rows_read: db.rows.length, changes: 0 },
    };
  },

  async listDoNamespaces(): Promise<DurableObjectNamespaceInfo[]> {
    return [...getState().doNamespaces];
  },

  async listQueues(): Promise<QueueInfo[]> {
    return Array.from(getState().queues.values());
  },

  async enqueueMessage(queueName: string, _body: unknown): Promise<void> {
    const s = getState();
    const q = s.queues.get(queueName);
    if (q) {
      q.depth += 1;
    } else {
      s.queues.set(queueName, { name: queueName, depth: 1, delivered: 0, producers: ['web-ui'], consumers: [] });
    }
  },

  async listAnalyticsDatasets(): Promise<string[]> {
    return Array.from(getState().analytics.keys());
  },

  async queryAnalytics(dataset: string): Promise<AnalyticsDataPoint[]> {
    return [...(getState().analytics.get(dataset) ?? [])];
  },

  /* ==================== Phase 4 Multi-POP Federation ==================== */
  async getPopStatus(): Promise<PopStatusResponse> {
    const s = getState();
    return { ...s.popStatus, lease_expires_at_ms: Date.now() + 13400 };
  },

  async getPopVersions(): Promise<ReplicatedWorkerVersion[]> {
    return [...getState().replicatedVersions];
  },

  async addPopPeer(peer: { id: string; region: string; endpoint: string; priority: number }): Promise<void> {
    const s = getState();
    const next: PopPeerInfo = {
      ...peer,
      status: 'healthy',
      latency_ms: 62,
      last_seen_ms: Date.now(),
      is_global_leader: false,
      kv_digest: s.popStatus.kv_stats.digest,
      kv_lag_ms: 48,
      replicated_versions: s.replicatedVersions.length,
    };
    s.popStatus.peers = [...s.popStatus.peers.filter((p) => p.id !== peer.id), next];
  },

  async deletePopPeer(id: string): Promise<void> {
    const s = getState();
    s.popStatus.peers = s.popStatus.peers.filter((p) => p.id !== id);
  },

  async triggerPopSync(): Promise<{ synced_peers: number; entries_applied: number }> {
    await delay(160);
    const s = getState();
    s.popStatus.kv_stats.sync_count += s.popStatus.peers.length;
    s.popStatus.kv_stats.last_sync_ms = Date.now();
    s.popStatus.peers = s.popStatus.peers.map((p) => ({
      ...p,
      last_seen_ms: Date.now(),
      kv_lag_ms: Math.max(12, Math.floor((p.latency_ms ?? 60) * 0.9)),
      kv_digest: s.popStatus.kv_stats.digest,
      replicated_versions: s.replicatedVersions.length,
    }));
    return { synced_peers: s.popStatus.peers.length, entries_applied: s.popStatus.kv_stats.entries };
  },

  async triggerPopFailover(): Promise<PopStatusResponse> {
    await delay(200);
    const s = getState();
    s.popStatus.global_term += 1;
    const allIds = [s.popStatus.pop_id, ...s.popStatus.peers.map((p) => p.id)];
    const curIdx = allIds.indexOf(s.popStatus.global_leader_pop);
    const nextLeader = allIds[(curIdx + 1) % allIds.length];
    s.popStatus.global_leader_pop = nextLeader;
    s.popStatus.is_global_leader = nextLeader === s.popStatus.pop_id;
    s.popStatus.lease_expires_at_ms = Date.now() + 15000;
    s.popStatus.peers = s.popStatus.peers.map((p) => ({
      ...p,
      is_global_leader: p.id === nextLeader,
      last_seen_ms: Date.now(),
    }));
    return { ...s.popStatus };
  },

  /* ==================== Phase 5 Branding ==================== */
  getBrandingSync(): BrandingConfig {
    return { ...getState().branding };
  },

  async getBranding(): Promise<BrandingConfig> {
    return { ...getState().branding };
  },

  async updateBranding(cfg: BrandingConfig): Promise<BrandingConfig> {
    await delay(110);
    const s = getState();
    s.branding = { ...s.branding, ...cfg };
    return { ...s.branding };
  },

  /* ==================== Phase 5 Clusters & Inter-Region Lag ==================== */
  getClustersSync(): ClustersResponse {
    const s = getState();
    const now = Date.now();
    const leaderId = s.popStatus.global_leader_pop || 'pop-us-east';
    const domain = s.branding.primary_domain || 'edge.workerd.local';
    const vips = ['198.51.100.10', '203.0.113.10'];

    const storageEast = {
      kv: s.storageBackends.kv,
      r2: 'filesystem',
      d1: s.storageBackends.d1,
      do: 'ets',
      queues: s.storageBackends.queues,
    };
    const storageWest = {
      kv: s.storageBackends.kv,
      r2: 'filesystem',
      d1: s.storageBackends.d1,
      do: 'ets',
      queues: s.storageBackends.queues,
    };
    const storageEu = {
      kv: s.storageBackends.kv,
      r2: 's3',
      d1: s.storageBackends.d1,
      do: 'redis',
      queues: s.storageBackends.queues,
    };

    const peerWest = s.popStatus.peers.find((p) => p.id === 'pop-us-west');
    const peerEu = s.popStatus.peers.find((p) => p.id === 'pop-eu-west');
    const westRtt = peerWest?.latency_ms ?? 38;
    const westKvLag = peerWest?.kv_lag_ms ?? 42;
    const euRtt = peerEu?.latency_ms ?? 76;
    const euKvLag = peerEu?.kv_lag_ms ?? 84;

    const eastCluster: ClusterPopInfo = {
      pop_id: 'pop-us-east',
      name: 'US East (Virginia)',
      region: 'us-east-1',
      coast: 'east',
      role: 'primary_ingress',
      status: 'healthy',
      public_url: `https://us-east.${domain}`,
      api_url: 'http://localhost:8788',
      anycast_ips: vips,
      is_global_leader: leaderId === 'pop-us-east',
      global_leader_pop: leaderId,
      global_term: s.popStatus.global_term,
      intra_pop_leader: 'workerd_rpc@rpc-east-0.us-east-1.svc.cluster.local',
      is_local_leader: true,
      local_term: s.popStatus.local_term,
      lease_expires_at_ms: now + 14200,
      erlang_nodes: [
        'workerd_rpc@rpc-east-0.us-east-1.svc.cluster.local',
        'workerd_rpc@rpc-east-1.us-east-1.svc.cluster.local',
      ],
      workerd_healthy: true,
      active_workers: s.workers.size,
      replicated_versions: s.replicatedVersions.length,
      kv_keys: s.popStatus.kv_stats.entries,
      storage_backends: storageEast,
      lag_behind_leader_ms: leaderId === 'pop-us-east' ? 0 : westRtt,
      kv_lag_ms: leaderId === 'pop-us-east' ? 0 : westKvLag,
      version_lag_ms: leaderId === 'pop-us-east' ? 0 : westRtt + 5,
      hlc_drift_ms: 0,
      peers: [
        {
          pop_id: 'pop-us-west',
          region: 'us-west-2',
          url: 'http://rpc-west:8081',
          status: peerWest?.status ?? 'healthy',
          rtt_ms: westRtt,
          kv_lag_ms: westKvLag,
          kv_pending_keys: 0,
          hlc_drift_ms: 2,
          version_lag_ms: westRtt + 6,
          version_parity: true,
          missing_versions: 0,
          last_sync_ms: now - 900,
        },
        {
          pop_id: 'pop-eu-west',
          region: 'eu-west-2',
          url: 'http://rpc-eu:8081',
          status: peerEu?.status ?? 'healthy',
          rtt_ms: euRtt,
          kv_lag_ms: euKvLag,
          kv_pending_keys: 0,
          hlc_drift_ms: 4,
          version_lag_ms: euRtt + 9,
          version_parity: true,
          missing_versions: 0,
          last_sync_ms: now - 1400,
        },
      ],
    };

    const westCluster: ClusterPopInfo = {
      pop_id: 'pop-us-west',
      name: 'US West (Oregon)',
      region: 'us-west-2',
      coast: 'west',
      role: 'edge',
      status: peerWest?.status ?? 'healthy',
      public_url: `https://us-west.${domain}`,
      api_url: 'http://localhost:8789',
      anycast_ips: vips,
      is_global_leader: leaderId === 'pop-us-west',
      global_leader_pop: leaderId,
      global_term: s.popStatus.global_term,
      intra_pop_leader: 'workerd_rpc@rpc-west-0.us-west-2.svc.cluster.local',
      is_local_leader: true,
      local_term: 3,
      lease_expires_at_ms: now + 13900,
      erlang_nodes: [
        'workerd_rpc@rpc-west-0.us-west-2.svc.cluster.local',
        'workerd_rpc@rpc-west-1.us-west-2.svc.cluster.local',
      ],
      workerd_healthy: true,
      active_workers: s.workers.size,
      replicated_versions: s.replicatedVersions.length,
      kv_keys: s.popStatus.kv_stats.entries,
      storage_backends: storageWest,
      lag_behind_leader_ms: leaderId === 'pop-us-west' ? 0 : westKvLag,
      kv_lag_ms: leaderId === 'pop-us-west' ? 0 : westKvLag,
      version_lag_ms: leaderId === 'pop-us-west' ? 0 : westRtt + 6,
      hlc_drift_ms: 2,
      peers: [
        {
          pop_id: 'pop-us-east',
          region: 'us-east-1',
          url: 'http://rpc-east:8081',
          status: 'healthy',
          rtt_ms: westRtt + 1,
          kv_lag_ms: westKvLag + 2,
          kv_pending_keys: 0,
          hlc_drift_ms: -2,
          version_lag_ms: westRtt + 5,
          version_parity: true,
          missing_versions: 0,
          last_sync_ms: now - 850,
        },
        {
          pop_id: 'pop-eu-west',
          region: 'eu-west-2',
          url: 'http://rpc-eu:8081',
          status: peerEu?.status ?? 'healthy',
          rtt_ms: 112,
          kv_lag_ms: 124,
          kv_pending_keys: 0,
          hlc_drift_ms: 5,
          version_lag_ms: 128,
          version_parity: true,
          missing_versions: 0,
          last_sync_ms: now - 1700,
        },
      ],
    };

    const euCluster: ClusterPopInfo = {
      pop_id: 'pop-eu-west',
      name: 'EU West (London)',
      region: 'eu-west-2',
      coast: 'eu',
      role: 'edge',
      status: peerEu?.status ?? 'healthy',
      public_url: `https://eu-west.${domain}`,
      api_url: 'http://localhost:8790',
      anycast_ips: vips,
      is_global_leader: leaderId === 'pop-eu-west',
      global_leader_pop: leaderId,
      global_term: s.popStatus.global_term,
      intra_pop_leader: 'workerd_rpc@rpc-eu-0.eu-west-2.svc.cluster.local',
      is_local_leader: true,
      local_term: 2,
      lease_expires_at_ms: now + 13500,
      erlang_nodes: ['workerd_rpc@rpc-eu-0.eu-west-2.svc.cluster.local'],
      workerd_healthy: true,
      active_workers: s.workers.size,
      replicated_versions: s.replicatedVersions.length,
      kv_keys: s.popStatus.kv_stats.entries,
      storage_backends: storageEu,
      lag_behind_leader_ms: leaderId === 'pop-eu-west' ? 0 : euKvLag,
      kv_lag_ms: leaderId === 'pop-eu-west' ? 0 : euKvLag,
      version_lag_ms: leaderId === 'pop-eu-west' ? 0 : euRtt + 9,
      hlc_drift_ms: 4,
      peers: [
        {
          pop_id: 'pop-us-east',
          region: 'us-east-1',
          url: 'http://rpc-east:8081',
          status: 'healthy',
          rtt_ms: euRtt,
          kv_lag_ms: euKvLag,
          kv_pending_keys: 0,
          hlc_drift_ms: -4,
          version_lag_ms: euRtt + 8,
          version_parity: true,
          missing_versions: 0,
          last_sync_ms: now - 1300,
        },
        {
          pop_id: 'pop-us-west',
          region: 'us-west-2',
          url: 'http://rpc-west:8081',
          status: peerWest?.status ?? 'healthy',
          rtt_ms: 114,
          kv_lag_ms: 129,
          kv_pending_keys: 0,
          hlc_drift_ms: -3,
          version_lag_ms: 132,
          version_parity: true,
          missing_versions: 0,
          last_sync_ms: now - 1900,
        },
      ],
    };

    const clusters = [eastCluster, westCluster, euCluster];
    const lag_matrix: RegionLagEntry[] = [];
    for (const c of clusters) {
      for (const p of c.peers) {
        lag_matrix.push({
          from_pop: c.pop_id,
          from_region: c.region,
          to_pop: p.pop_id,
          to_region: p.region,
          rtt_ms: p.rtt_ms,
          kv_lag_ms: p.kv_lag_ms,
          version_lag_ms: p.version_lag_ms,
          hlc_drift_ms: p.hlc_drift_ms,
          version_parity: p.version_parity,
          missing_versions: p.missing_versions ?? 0,
          status: p.status,
        });
      }
    }

    const healthyCount = clusters.filter((c) => c.status === 'healthy').length;
    return {
      primary_ingress_pop: 'pop-us-east',
      single_domain: domain,
      anycast: {
        enabled: true,
        vips,
        single_domain: domain,
        primary_ingress_pop: 'pop-us-east',
        router_url: typeof window !== 'undefined' ? window.location.origin : 'http://localhost:8787',
        healthy_pops: healthyCount,
        total_pops: clusters.length,
        routing_policy: 'East Coast Primary Ingress + Geo-Nearest Data Plane',
        requests_by_pop: { ...s.requestsByPop },
      },
      clusters,
      lag_matrix,
      measured_at_ms: now,
    };
  },

  async getClusters(): Promise<ClustersResponse> {
    return this.getClustersSync();
  },

  getClusterDetailSync(popId: string): ClusterDetailResponse | null {
    const all = this.getClustersSync();
    const cluster = all.clusters.find((c) => c.pop_id === popId);
    if (!cluster) return null;
    return {
      cluster,
      anycast: all.anycast,
      lag_from_pop: all.lag_matrix.filter((e) => e.from_pop === popId),
      lag_to_pop: all.lag_matrix.filter((e) => e.to_pop === popId),
      versions: [...getState().replicatedVersions],
    };
  },

  async getClusterDetail(popId: string): Promise<ClusterDetailResponse> {
    const detail = this.getClusterDetailSync(popId);
    if (!detail) throw new Error(`Cluster POP "${popId}" not found`);
    return detail;
  },
};
