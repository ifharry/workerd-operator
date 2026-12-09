import { OFFICIAL_BINDINGS_CATALOG } from './catalog';
import type {
  AnalyticsDataPoint,
  AuthMeResponse,
  AuthProvidersResponse,
  AuthUser,
  BindingCatalogEntry,
  BindingTestRequest,
  BindingTestResponse,
  BrandingConfig,
  ClusterDetailResponse,
  ClustersResponse,
  CreateBindingRequest,
  CreateTokenResponse,
  CreateWorkerRequest,
  CronTrigger,
  CustomBinding,
  CustomDomain,
  CustomRoute,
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
  PopStatusResponse,
  QueueInfo,
  R2BackingConfig,
  R2BucketInfo,
  R2ObjectEntry,
  ReplicatedWorkerVersion,
  RpcStatusResponse,
  SecretsStoreSecretInfo,
  StorageBackendsResponse,
  TraceItem,
  UserRole,
  VectorizeIndexInfo,
  WorkerBinding,
  WorkerDeployment,
  WorkerDetail,
  WorkerMetrics,
  WorkerScalingConfig,
  WorkerSettings,
  WorkerSummary,
  WorkflowSummaryInfo,
} from './types';

const nowIso = () => new Date().toISOString();
const minutesAgo = (m: number) => new Date(Date.now() - m * 60_000).toISOString();

let demoBranding: BrandingConfig = {
  company_name: 'Acme Edge Cloud',
  tagline: 'Workers & Pages',
  logo_url: '',
  logo_dark_url: '',
  favicon_url: '',
  primary_domain: 'edge.workerd.local',
  accent_color: '#F6821F',
  support_url: 'https://status.acme-edge.example',
};

let demoCatalog: BindingCatalogEntry[] = OFFICIAL_BINDINGS_CATALOG.map((b) => ({ ...b }));

const demoWorkers: Map<string, WorkerDetail> = new Map([
  [
    'api-gateway',
    {
      name: 'api-gateway',
      namespace: 'default',
      format: 'esm',
      main_module: 'index.js',
      compatibility_date: '2026-10-01',
      compatibility_flags: ['nodejs_compat'],
      phase: 'Ready',
      replicas: 3,
      ready_replicas: 3,
      active_version_id: 'f91a2c4b-7e11-4091-b123-88a41e09a120',
      service_url: 'http://worker-api-gateway.default.svc.cluster.local:8080',
      public_url: 'https://api-gateway.edge.workerd.local',
      settings: {
        compatibility_date: '2026-10-01',
        compatibility_flags: ['nodejs_compat'],
        placement: 'smart',
        usage_model: 'standard',
        logpush: true,
        tail_enabled: true,
        tail_consumers: ['log-sink'],
        subdomain_enabled: true,
      },
      scaling: {
        min_isolates: 2,
        max_isolates: 12,
        max_requests_per_isolate: 50,
        scale_up_threshold_pct: 75,
        scale_down_cooldown_seconds: 60,
        target_concurrency: 38,
      },
      scaling_status: {
        active_isolates: 3,
        desired_isolates: 3,
        in_flight_requests: 58,
        total_requests: 148_420,
        utilization_pct: 38.7,
        last_scale_time: minutesAgo(14),
        scale_events: [
          {
            timestamp: minutesAgo(14),
            from_isolates: 2,
            to_isolates: 3,
            reason: 'utilization 81.0% >= scaleUpThresholdPct 75%',
            in_flight_requests: 81,
            utilization_pct: 81.0,
          },
          {
            timestamp: minutesAgo(47),
            from_isolates: 4,
            to_isolates: 2,
            reason: 'cooldown elapsed (60s); utilization 26.5%',
            in_flight_requests: 53,
            utilization_pct: 26.5,
          },
          {
            timestamp: minutesAgo(82),
            from_isolates: 2,
            to_isolates: 4,
            reason: 'burst traffic spike; utilization 92.0%',
            in_flight_requests: 92,
            utilization_pct: 92.0,
          },
        ],
      },
      bindings: [
        { name: 'SESSION_KV', type: 'kv_namespace', namespace_id: 'kv-sessions-prod' },
        { name: 'ASSETS_R2', type: 'r2_bucket', bucket_name: 'edge-assets' },
        { name: 'PRIMARY_DB', type: 'd1', database_id: 'd1-app-prod', database_name: 'app_prod' },
        { name: 'API_LIMITER', type: 'ratelimit', simple: { limit: 1000, period: 60 } },
        { name: 'AI', type: 'ai' },
        { name: 'ENV_NAME', type: 'plain_text', text: 'production' },
        { name: 'FEATURE_FLAGS', type: 'json', json: '{"canary":true,"cacheTtl":120}' },
      ],
      secret_names: ['JWT_SIGNING_KEY', 'STRIPE_WEBHOOK_SECRET'],
      custom_domains: [
        {
          id: 'cd-1',
          worker_name: 'api-gateway',
          hostname: 'api.acme.example.com',
          zone_name: 'acme.example.com',
          tls_secret_ref: 'acme-api-tls',
          override_existing_dns: false,
          status: 'active',
          created_at: minutesAgo(420),
        },
      ],
      routes: [
        {
          id: 'rt-1',
          worker_name: 'api-gateway',
          pattern: '*.acme.example.com/v1/*',
          zone_name: 'acme.example.com',
          priority: 10,
          custom_domain: false,
          created_at: minutesAgo(400),
        },
        {
          id: 'rt-2',
          worker_name: 'api-gateway',
          pattern: 'acme.example.com/health',
          zone_name: 'acme.example.com',
          priority: 20,
          custom_domain: false,
          created_at: minutesAgo(380),
        },
      ],
      crons: ['*/5 * * * *', '0 0 * * *'],
      queue_consumers: ['webhook-events'],
      origin_pop: 'pop-us-east',
      requests_24h: 148_420,
      errors_24h: 42,
      updated_at: minutesAgo(18),
      created_at: minutesAgo(4320),
      modules: [
        {
          name: 'index.js',
          type: 'esm',
          content: `export default {
  async fetch(request, env, ctx) {
    const url = new URL(request.url);
    const { success } = await env.API_LIMITER.limit({ key: request.headers.get("cf-connecting-ip") || "anon" });
    if (!success) {
      return Response.json({ error: "rate_limited" }, { status: 429 });
    }

    const session = await env.SESSION_KV.get("edge:config");
    return Response.json({
      ok: true,
      worker: "api-gateway",
      env: env.ENV_NAME,
      path: url.pathname,
      host: url.hostname,
      sessionConfig: session ? JSON.parse(session) : null,
      timestamp: new Date().toISOString(),
    });
  },

  async scheduled(controller, env, ctx) {
    console.log("Running scheduled health sweep:", controller.cron);
  },
};
`,
        },
        {
          name: 'auth.js',
          type: 'esm',
          content: `export function verifyBearer(request, secret) {
  const hdr = request.headers.get("authorization") || "";
  return hdr.startsWith("Bearer ") && Boolean(secret);
}
`,
        },
      ],
      deployments: [
        {
          id: 'dep-3',
          version_id: 'f91a2c4b-7e11-4091-b123-88a41e09a120',
          version_number: 14,
          author: 'alice@acme.io',
          source: 'wrangler',
          message: 'Add rate limiter and smart placement',
          origin_pop: 'pop-us-east',
          compatibility_date: '2026-10-01',
          percentage: 100,
          active: true,
          created_at: minutesAgo(18),
        },
        {
          id: 'dep-2',
          version_id: 'b44d190c-9d22-415e-a103-77a9e01092c2',
          version_number: 13,
          author: 'ci-deploy',
          source: 'github-actions',
          message: 'Enable nodejs_compat for webhook signature verification',
          origin_pop: 'pop-us-east',
          compatibility_date: '2026-10-01',
          percentage: 0,
          active: false,
          created_at: minutesAgo(260),
        },
        {
          id: 'dep-1',
          version_id: '8a1120ef-21aa-4c88-90b2-1174dc998101',
          version_number: 12,
          author: 'bob@acme.io',
          source: 'dashboard',
          message: 'Initial custom domain routing cutover',
          origin_pop: 'pop-us-west',
          compatibility_date: '2026-09-15',
          percentage: 0,
          active: false,
          created_at: minutesAgo(1440),
        },
      ],
    },
  ],
  [
    'rag-search-worker',
    {
      name: 'rag-search-worker',
      namespace: 'default',
      format: 'esm',
      main_module: 'index.js',
      compatibility_date: '2026-10-01',
      compatibility_flags: ['nodejs_compat'],
      phase: 'Ready',
      replicas: 2,
      ready_replicas: 2,
      active_version_id: '33c9e0a1-118b-4d0e-9421-c9f00211ab11',
      service_url: 'http://worker-rag-search-worker.default.svc.cluster.local:8080',
      public_url: 'https://rag-search-worker.edge.workerd.local',
      settings: {
        compatibility_date: '2026-10-01',
        compatibility_flags: ['nodejs_compat'],
        placement: 'smart',
        usage_model: 'unbound',
        logpush: false,
        tail_enabled: true,
        tail_consumers: [],
        subdomain_enabled: true,
      },
      scaling: {
        min_isolates: 1,
        max_isolates: 8,
        max_requests_per_isolate: 25,
        scale_up_threshold_pct: 70,
        scale_down_cooldown_seconds: 90,
        target_concurrency: 18,
      },
      scaling_status: {
        active_isolates: 2,
        desired_isolates: 2,
        in_flight_requests: 19,
        total_requests: 42_190,
        utilization_pct: 38.0,
        last_scale_time: minutesAgo(35),
        scale_events: [
          {
            timestamp: minutesAgo(35),
            from_isolates: 1,
            to_isolates: 2,
            reason: 'utilization 76.0% >= scaleUpThresholdPct 70%',
            in_flight_requests: 19,
            utilization_pct: 76.0,
          },
        ],
      },
      bindings: [
        { name: 'AI', type: 'ai' },
        { name: 'DOCS_INDEX', type: 'vectorize', index_name: 'docs-embeddings-v2' },
        { name: 'AI_SEARCH', type: 'ai_search', instance_name: 'knowledge-base' },
        { name: 'VERSION', type: 'version_metadata' },
      ],
      secret_names: ['OPENAI_FALLBACK_KEY'],
      custom_domains: [
        {
          id: 'cd-2',
          worker_name: 'rag-search-worker',
          hostname: 'search.acme.example.com',
          zone_name: 'acme.example.com',
          tls_secret_ref: 'acme-search-tls',
          override_existing_dns: false,
          status: 'active',
          created_at: minutesAgo(720),
        },
      ],
      routes: [],
      crons: [],
      origin_pop: 'pop-us-west',
      requests_24h: 42_190,
      errors_24h: 7,
      updated_at: minutesAgo(55),
      modules: [
        {
          name: 'index.js',
          type: 'esm',
          content: `export default {
  async fetch(request, env) {
    const q = new URL(request.url).searchParams.get("q") || "workers bindings";
    const emb = await env.AI.run("@cf/baai/bge-base-en-v1.5", { text: [q] });
    const matches = await env.DOCS_INDEX.query(emb.data[0], { topK: 5, returnMetadata: "all" });
    return Response.json({ query: q, version: env.VERSION.id, matches });
  },
};
`,
        },
      ],
      deployments: [
        {
          id: 'dep-rag-2',
          version_id: '33c9e0a1-118b-4d0e-9421-c9f00211ab11',
          version_number: 6,
          author: 'alice@acme.io',
          source: 'wrangler',
          message: 'Switch to bge-base-en-v1.5 embeddings',
          origin_pop: 'pop-us-west',
          compatibility_date: '2026-10-01',
          percentage: 100,
          active: true,
          created_at: minutesAgo(55),
        },
        {
          id: 'dep-rag-1',
          version_id: '10ab9910-81cc-4e11-88a1-22019aa82901',
          version_number: 5,
          author: 'alice@acme.io',
          source: 'wrangler',
          message: 'Add Vectorize metadata filtering',
          origin_pop: 'pop-us-east',
          compatibility_date: '2026-10-01',
          percentage: 0,
          active: false,
          created_at: minutesAgo(900),
        },
      ],
    },
  ],
  [
    'order-workflow',
    {
      name: 'order-workflow',
      namespace: 'default',
      format: 'esm',
      main_module: 'index.js',
      compatibility_date: '2026-10-01',
      compatibility_flags: [],
      phase: 'Ready',
      replicas: 1,
      ready_replicas: 1,
      active_version_id: '7c22d910-4a12-40ab-8f12-9901881bb722',
      service_url: 'http://worker-order-workflow.default.svc.cluster.local:8080',
      public_url: 'https://order-workflow.edge.workerd.local',
      settings: {
        compatibility_date: '2026-10-01',
        compatibility_flags: [],
        placement: 'off',
        usage_model: 'standard',
        logpush: false,
        tail_enabled: true,
        tail_consumers: [],
        subdomain_enabled: true,
      },
      scaling: {
        min_isolates: 1,
        max_isolates: 6,
        max_requests_per_isolate: 100,
        scale_up_threshold_pct: 80,
        scale_down_cooldown_seconds: 120,
        target_concurrency: 80,
      },
      scaling_status: {
        active_isolates: 1,
        desired_isolates: 1,
        in_flight_requests: 6,
        total_requests: 19_840,
        utilization_pct: 6.0,
        scale_events: [],
      },
      bindings: [
        { name: 'ORDER_FLOW', type: 'workflow', class_name: 'OrderWorkflow' },
        { name: 'ORDER_QUEUE', type: 'queue', queue_name: 'order-fulfillment' },
        { name: 'LEDGER_DO', type: 'durable_object_namespace', class_name: 'LedgerActor' },
        { name: 'ANALYTICS', type: 'analytics_engine', dataset: 'order_events' },
      ],
      secret_names: ['PAYMENT_API_KEY'],
      custom_domains: [],
      routes: [
        {
          id: 'rt-3',
          worker_name: 'order-workflow',
          pattern: 'acme.example.com/orders/*',
          zone_name: 'acme.example.com',
          priority: 50,
          custom_domain: false,
          created_at: minutesAgo(1200),
        },
      ],
      crons: ['0 * * * *'],
      queue_consumers: ['order-fulfillment'],
      origin_pop: 'pop-us-east',
      requests_24h: 19_840,
      errors_24h: 2,
      updated_at: minutesAgo(180),
      modules: [
        {
          name: 'index.js',
          type: 'esm',
          content: `export default {
  async fetch(request, env) {
    const instance = await env.ORDER_FLOW.create({ params: { source: "edge" } });
    return Response.json({ instanceId: instance.id, status: await instance.status() });
  },
};
`,
        },
      ],
      deployments: [
        {
          id: 'dep-ord-1',
          version_id: '7c22d910-4a12-40ab-8f12-9901881bb722',
          version_number: 3,
          author: 'bob@acme.io',
          source: 'wrangler',
          message: 'Add Durable Object ledger reconciliation',
          origin_pop: 'pop-us-east',
          compatibility_date: '2026-10-01',
          percentage: 100,
          active: true,
          created_at: minutesAgo(180),
        },
      ],
    },
  ],
]);

let demoCustomBindings: CustomBinding[] = [
  {
    name: 'erlang-echo',
    namespace: 'default',
    binding_type: 'echo',
    description: 'Built-in Erlang/OTP echo diagnostic provider over persistent TCP RPC.',
    provider_kind: 'echo',
    timeout_ms: 3000,
    methods: ['ping', 'echo', 'inspect'],
    registered: true,
    builtin: true,
  },
  {
    name: 'billing-ledger',
    namespace: 'default',
    binding_type: 'billing_rpc',
    description: 'Internal HTTP service binding for metered usage and quota checks.',
    provider_kind: 'http_service',
    endpoint: 'http://billing-svc.internal:9000/rpc',
    timeout_ms: 5000,
    methods: ['checkQuota', 'recordUsage', 'getPlan'],
    registered: true,
    builtin: false,
  },
];

const demoKvNamespaces: KvNamespaceInfo[] = [
  { id: 'kv-sessions-prod', title: 'SESSION_KV', key_count: 3 },
  { id: 'kv-feature-flags', title: 'FEATURE_FLAGS', key_count: 2 },
];

const demoKvData: Record<string, KvKeyEntry[]> = {
  'kv-sessions-prod': [
    {
      name: 'edge:config',
      value: '{"maintenance":false,"region":"us-east-1","ttl":300}',
      origin_pop: 'pop-us-east',
      hlc: { wall_ms: Date.now() - 45_000, logical: 2, pop_id: 'pop-us-east' },
    },
    {
      name: 'session:usr_9012',
      value: '{"role":"admin","org":"acme","mfa":true}',
      expiration: Math.floor(Date.now() / 1000) + 3600,
      origin_pop: 'pop-us-west',
      hlc: { wall_ms: Date.now() - 120_000, logical: 0, pop_id: 'pop-us-west' },
    },
    {
      name: 'rate:override:vip',
      value: '{"limit":10000,"period":60}',
      origin_pop: 'pop-us-east',
      hlc: { wall_ms: Date.now() - 320_000, logical: 1, pop_id: 'pop-us-east' },
    },
  ],
  'kv-feature-flags': [
    {
      name: 'rollout:smart-placement',
      value: 'true',
      origin_pop: 'pop-us-east',
      hlc: { wall_ms: Date.now() - 90_000, logical: 0, pop_id: 'pop-us-east' },
    },
    {
      name: 'rollout:vectorize-v2',
      value: '0.5',
      origin_pop: 'pop-us-west',
      hlc: { wall_ms: Date.now() - 240_000, logical: 1, pop_id: 'pop-us-west' },
    },
  ],
};

let demoR2Buckets: R2BucketInfo[] = [
  {
    name: 'edge-assets',
    creation_date: minutesAgo(2880),
    object_count: 2,
    total_bytes: 18_420,
    backing: {
      configured: true,
      provider: 's3',
      endpoint: 'http://minio.workerd-system.svc:9000',
      region: 'us-east-1',
      backing_bucket: 'acme-prod-assets',
      prefix: 'workers/',
    },
  },
  {
    name: 'uploads-staging',
    creation_date: minutesAgo(1200),
    object_count: 0,
    total_bytes: 0,
    backing: null,
  },
];

const demoR2Objects: Record<string, R2ObjectEntry[]> = {
  'edge-assets': [
    {
      key: 'manifests/routes.json',
      size: 2048,
      etag: '"a91c082f4e11"',
      content_type: 'application/json',
      uploaded: minutesAgo(40),
      body: '{"routes":["/v1/*","/health"]}',
    },
    {
      key: 'static/robots.txt',
      size: 64,
      etag: '"772a90cd1204"',
      content_type: 'text/plain',
      uploaded: minutesAgo(620),
      body: 'User-agent: *\nAllow: /\n',
    },
  ],
  'uploads-staging': [],
};

const demoD1Databases: D1DatabaseInfo[] = [
  { uuid: 'd1-app-prod', name: 'app_prod', backend: 'sqlite', tables: ['users', 'audit_log', 'api_keys'] },
  { uuid: 'd1-analytics-meta', name: 'analytics_meta', backend: 'sqlite', tables: ['tenants', 'quotas'] },
];

const demoDoNamespaces: DurableObjectNamespaceInfo[] = [
  { id: 'do-ledger', name: 'LEDGER_DO', class_name: 'LedgerActor', script_name: 'order-workflow', backend: 'ets-actor', active_objects: 14 },
  { id: 'do-rooms', name: 'CHAT_ROOMS', class_name: 'ChatRoom', script_name: 'api-gateway', backend: 'ets-actor', active_objects: 5 },
];

const demoQueues: QueueInfo[] = [
  { name: 'webhook-events', producers: ['api-gateway'], consumers: ['api-gateway'], depth: 12, delivered: 4820, dead_letter: 1 },
  { name: 'order-fulfillment', producers: ['order-workflow'], consumers: ['order-workflow'], depth: 3, delivered: 1920, dead_letter: 0 },
];

let demoSecretsStore: SecretsStoreSecretInfo[] = [
  { store_id: 'default', name: 'STRIPE_LIVE_SECRET', updated_at: minutesAgo(310) },
  { store_id: 'default', name: 'GITHUB_APP_PRIVATE_KEY', updated_at: minutesAgo(1440) },
  { store_id: 'default', name: 'POSTGRES_READ_REPLICA_DSN', updated_at: minutesAgo(2880) },
];

let demoUsers: AuthUser[] = [
  { id: 'usr-1', username: 'admin', email: 'alice@acme.io', display_name: 'Alice Chen', role: 'admin', provider: 'oidc', groups: ['platform-admins'], created_at: minutesAgo(10000) },
  { id: 'usr-2', username: 'bob', email: 'bob@acme.io', display_name: 'Bob Martinez', role: 'developer', provider: 'local', created_at: minutesAgo(4500) },
];

let demoTokens: PersonalAccessToken[] = [
  { id: 'tok-1', name: 'GitHub Actions Deploy', prefix: 'wkd_pat_9f1a', role: 'developer', created_at: minutesAgo(4000), last_used_at: minutesAgo(18) },
  { id: 'tok-2', name: 'Local Wrangler CLI', prefix: 'wkd_pat_3c8e', role: 'admin', created_at: minutesAgo(1500), last_used_at: minutesAgo(3) },
];

let demoLeaderPop = 'pop-us-east';
let demoGlobalTerm = 4;

function buildDemoClusters(): ClustersResponse {
  const eastIsLeader = demoLeaderPop === 'pop-us-east';
  return {
    primary_ingress_pop: demoLeaderPop,
    single_domain: demoBranding.primary_domain || 'edge.workerd.local',
    anycast: {
      enabled: true,
      vips: ['198.51.100.10', '203.0.113.10'],
      single_domain: demoBranding.primary_domain || 'edge.workerd.local',
      primary_ingress_pop: demoLeaderPop,
      healthy_pops: 2,
      total_pops: 2,
      routing_policy: 'geo-nearest + primary-ingress failover',
      requests_by_pop: { 'pop-us-east': 124_800, 'pop-us-west': 85_650 },
    },
    clusters: [
      {
        pop_id: 'pop-us-east',
        name: 'US East (Virginia)',
        region: 'us-east-1',
        coast: 'east',
        role: 'primary_ingress',
        status: 'healthy',
        public_url: 'https://east.edge.workerd.local',
        anycast_ips: ['198.51.100.10'],
        is_global_leader: eastIsLeader,
        global_leader_pop: demoLeaderPop,
        global_term: demoGlobalTerm,
        intra_pop_leader: 'workerd_rpc@east-0',
        is_local_leader: true,
        local_term: 2,
        erlang_nodes: ['workerd_rpc@east-0', 'workerd_rpc@east-1'],
        workerd_healthy: true,
        active_workers: demoWorkers.size,
        replicated_versions: 14,
        kv_keys: 5,
        storage_backends: { kv: 'redis', r2: 's3', d1: 'sqlite', do: 'ets', queues: 'ets' },
        lag_behind_leader_ms: eastIsLeader ? 0 : 66,
        kv_lag_ms: eastIsLeader ? 0 : 18,
        version_lag_ms: eastIsLeader ? 0 : 42,
        hlc_drift_ms: 1,
        peers: [
          {
            pop_id: 'pop-us-west',
            region: 'us-west-2',
            status: 'healthy',
            rtt_ms: 66,
            kv_lag_ms: 18,
            hlc_drift_ms: 2,
            version_lag_ms: 42,
            version_parity: true,
            missing_versions: 0,
            last_sync_ms: Date.now() - 3200,
          },
        ],
      },
      {
        pop_id: 'pop-us-west',
        name: 'US West (Oregon)',
        region: 'us-west-2',
        coast: 'west',
        role: 'edge',
        status: 'healthy',
        public_url: 'https://west.edge.workerd.local',
        anycast_ips: ['203.0.113.10'],
        is_global_leader: !eastIsLeader,
        global_leader_pop: demoLeaderPop,
        global_term: demoGlobalTerm,
        intra_pop_leader: 'workerd_rpc@west-0',
        is_local_leader: true,
        local_term: 2,
        erlang_nodes: ['workerd_rpc@west-0'],
        workerd_healthy: true,
        active_workers: demoWorkers.size,
        replicated_versions: 14,
        kv_keys: 5,
        storage_backends: { kv: 'redis', r2: 's3', d1: 'sqlite', do: 'ets', queues: 'ets' },
        lag_behind_leader_ms: eastIsLeader ? 66 : 0,
        kv_lag_ms: eastIsLeader ? 18 : 0,
        version_lag_ms: eastIsLeader ? 42 : 0,
        hlc_drift_ms: 2,
        peers: [
          {
            pop_id: 'pop-us-east',
            region: 'us-east-1',
            status: 'healthy',
            rtt_ms: 67,
            kv_lag_ms: 19,
            hlc_drift_ms: 2,
            version_lag_ms: 44,
            version_parity: true,
            missing_versions: 0,
            last_sync_ms: Date.now() - 3400,
          },
        ],
      },
    ],
    lag_matrix: [
      {
        from_pop: 'pop-us-east',
        from_region: 'us-east-1',
        to_pop: 'pop-us-west',
        to_region: 'us-west-2',
        rtt_ms: 66,
        kv_lag_ms: 18,
        version_lag_ms: 42,
        hlc_drift_ms: 2,
        version_parity: true,
        missing_versions: 0,
        status: 'healthy',
      },
      {
        from_pop: 'pop-us-west',
        from_region: 'us-west-2',
        to_pop: 'pop-us-east',
        to_region: 'us-east-1',
        rtt_ms: 67,
        kv_lag_ms: 19,
        version_lag_ms: 44,
        hlc_drift_ms: 2,
        version_parity: true,
        missing_versions: 0,
        status: 'healthy',
      },
    ],
    measured_at_ms: Date.now(),
  };
}

function buildDemoMetrics(worker: WorkerDetail, window: '5m' | '1h' | '24h'): WorkerMetrics {
  const mult = window === '5m' ? 0.05 : window === '1h' ? 0.25 : 1;
  const baseReq = worker.requests_24h ?? 48_000;
  const totalReqs = Math.max(120, Math.round(baseReq * mult));
  const totalErrs = Math.max(0, Math.round((worker.errors_24h ?? 12) * mult));
  const points = 24;
  const stepMs = window === '5m' ? 12_500 : window === '1h' ? 150_000 : 3_600_000;
  const series = Array.from({ length: points }, (_, i) => {
    const wave = Math.sin(i * 0.45) * 0.25 + 1;
    const req = Math.max(5, Math.round((totalReqs / points) * wave));
    const err = i === 14 || i === 19 ? Math.max(1, Math.round(totalErrs * 0.3)) : 0;
    const activeIso = Math.min(
      worker.scaling.max_isolates,
      Math.max(worker.scaling.min_isolates, worker.scaling_status.active_isolates + (i > 12 && i < 18 ? 1 : 0))
    );
    return {
      timestamp: new Date(Date.now() - (points - 1 - i) * stepMs).toISOString(),
      requests: req,
      errors: err,
      p50_ms: Number((3.4 + (i % 4) * 0.4).toFixed(1)),
      p95_ms: Number((10.8 + (i % 5) * 1.1).toFixed(1)),
      p99_ms: Number((21.5 + (i % 3) * 3.2).toFixed(1)),
      active_isolates: activeIso,
      in_flight_requests: Math.round(worker.scaling_status.in_flight_requests * wave),
    };
  });

  const cap = Math.max(1, worker.scaling_status.active_isolates) * worker.scaling.max_requests_per_isolate;
  const util = Number(((worker.scaling_status.in_flight_requests * 100) / cap).toFixed(1));

  return {
    worker_name: worker.name,
    requests: totalReqs,
    errors: totalErrs,
    error_rate_pct: totalReqs > 0 ? Number(((totalErrs / totalReqs) * 100).toFixed(2)) : 0,
    p50_ms: 3.8,
    p95_ms: 12.4,
    p99_ms: 24.9,
    active_isolates: worker.scaling_status.active_isolates,
    desired_isolates: worker.scaling_status.desired_isolates,
    in_flight_requests: worker.scaling_status.in_flight_requests,
    max_requests_per_isolate: worker.scaling.max_requests_per_isolate,
    utilization_pct: util,
    scale_events: worker.scaling_status.scale_events,
    series,
  };
}

export const mockApi = {
  getInitialSnapshot() {
    return {
      branding: { ...demoBranding },
      workers: Array.from(demoWorkers.values()),
      catalog: demoCatalog,
      clusters: buildDemoClusters(),
      bindings: demoCustomBindings,
      authProviders: {
        auth_enabled: true,
        auth_mode: 'optional',
        local: true,
        oidc: { enabled: true, name: 'Okta OIDC', login_url: '/auth/oidc/login' },
        saml: { enabled: true, name: 'Okta SAML 2.0', login_url: '/auth/saml/login', metadata_url: '/auth/saml/metadata' },
      } as AuthProvidersResponse,
      authMe: {
        authenticated: true,
        auth_enabled: true,
        auth_mode: 'optional',
        user: demoUsers[0],
      } as AuthMeResponse,
    };
  },

  async getHealth(): Promise<HealthResponse> {
    return {
      status: 'ok',
      backend: 'k8s',
      rpc: { connected: true, node: 'workerd_rpc@east-0', otp_release: '29', uptime_ms: 86_400_000, processes: 214, registered_bindings: 26, active_routes: demoWorkers.size },
      wrangler: { api_base_url: 'http://localhost:8787/client/v4', account_id: 'acme-edge', subdomain: 'edge.workerd.local' },
      pop: { pop_id: 'pop-us-east', region: 'us-east-1', is_global_leader: demoLeaderPop === 'pop-us-east' },
    };
  },

  async getRpcStatus(): Promise<RpcStatusResponse> {
    return {
      connected: true,
      status: { node: 'workerd_rpc@east-0', otp_release: '29', uptime_ms: 86_400_000, processes: 214, registered_bindings: 26, active_routes: demoWorkers.size, tail_subscribers: 1, connected_nodes: ['workerd_rpc@east-0', 'workerd_rpc@west-0'] },
      routes: Array.from(demoWorkers.values()).map((w) => ({
        worker: w.name,
        namespace: w.namespace,
        service_url: w.service_url,
        public_url: w.public_url,
        version_id: w.active_version_id,
        ready: true,
      })),
    };
  },

  async listWorkers(search = ''): Promise<WorkerSummary[]> {
    const all = Array.from(demoWorkers.values());
    if (!search.trim()) return all;
    const q = search.toLowerCase();
    return all.filter((w) => w.name.toLowerCase().includes(q));
  },

  async getWorker(name: string): Promise<WorkerDetail> {
    const found = demoWorkers.get(name);
    if (!found) throw new Error(`Worker "${name}" not found`);
    return structuredClone(found);
  },

  async saveWorker(req: CreateWorkerRequest): Promise<WorkerDetail> {
    const existing = demoWorkers.get(req.name);
    const verId = crypto.randomUUID ? crypto.randomUUID() : `ver-${Date.now()}`;
    const verNum = existing ? (existing.deployments[0]?.version_number ?? 1) + 1 : 1;
    const newDep: WorkerDeployment = {
      id: `dep-${Date.now()}`,
      version_id: verId,
      version_number: verNum,
      author: 'alice@acme.io',
      source: 'dashboard',
      message: req.message || (existing ? 'Updated code from dashboard' : 'Initial deployment'),
      origin_pop: demoLeaderPop,
      compatibility_date: req.compatibility_date || existing?.compatibility_date || '2026-10-01',
      percentage: 100,
      active: true,
      created_at: nowIso(),
    };
    const next: WorkerDetail = {
      name: req.name,
      namespace: existing?.namespace || 'default',
      format: req.format || existing?.format || 'esm',
      main_module: req.main_module || existing?.main_module || 'index.js',
      compatibility_date: req.compatibility_date || existing?.compatibility_date || '2026-10-01',
      compatibility_flags: req.compatibility_flags ?? existing?.compatibility_flags ?? [],
      phase: 'Ready',
      replicas: existing?.replicas ?? req.scaling?.min_isolates ?? 1,
      ready_replicas: existing?.ready_replicas ?? req.scaling?.min_isolates ?? 1,
      active_version_id: verId,
      service_url: `http://worker-${req.name}.default.svc.cluster.local:8080`,
      public_url: `https://${req.name}.${demoBranding.primary_domain || 'edge.workerd.local'}`,
      settings: {
        compatibility_date: req.compatibility_date || existing?.settings.compatibility_date || '2026-10-01',
        compatibility_flags: req.compatibility_flags ?? existing?.settings.compatibility_flags ?? [],
        placement: req.placement || existing?.settings.placement || 'off',
        usage_model: req.usage_model || existing?.settings.usage_model || 'standard',
        logpush: existing?.settings.logpush ?? false,
        tail_enabled: existing?.settings.tail_enabled ?? true,
        tail_consumers: existing?.settings.tail_consumers ?? [],
        subdomain_enabled: existing?.settings.subdomain_enabled ?? true,
      },
      scaling: {
        min_isolates: req.scaling?.min_isolates ?? existing?.scaling.min_isolates ?? 1,
        max_isolates: req.scaling?.max_isolates ?? existing?.scaling.max_isolates ?? 10,
        max_requests_per_isolate: req.scaling?.max_requests_per_isolate ?? existing?.scaling.max_requests_per_isolate ?? 50,
        scale_up_threshold_pct: req.scaling?.scale_up_threshold_pct ?? existing?.scaling.scale_up_threshold_pct ?? 75,
        scale_down_cooldown_seconds: req.scaling?.scale_down_cooldown_seconds ?? existing?.scaling.scale_down_cooldown_seconds ?? 60,
        target_concurrency: req.scaling?.target_concurrency ?? existing?.scaling.target_concurrency ?? 38,
      },
      scaling_status: existing?.scaling_status ?? {
        active_isolates: 1,
        desired_isolates: 1,
        in_flight_requests: 0,
        total_requests: 0,
        utilization_pct: 0,
        scale_events: [],
      },
      bindings: req.bindings ?? existing?.bindings ?? [],
      secret_names: existing?.secret_names ?? [],
      custom_domains: existing?.custom_domains ?? [],
      routes: existing?.routes ?? [],
      crons: req.crons ?? existing?.crons ?? [],
      queue_consumers: existing?.queue_consumers ?? [],
      origin_pop: demoLeaderPop,
      requests_24h: existing?.requests_24h ?? 0,
      errors_24h: existing?.errors_24h ?? 0,
      updated_at: nowIso(),
      modules: req.modules?.length ? req.modules : [{ name: req.main_module || 'index.js', type: 'esm', content: req.code }],
      deployments: [
        newDep,
        ...(existing?.deployments ?? []).map((d) => ({ ...d, active: false, percentage: 0 })),
      ],
    };
    demoWorkers.set(req.name, next);
    return structuredClone(next);
  },

  async deleteWorker(name: string): Promise<void> {
    demoWorkers.delete(name);
  },

  async updateWorkerSettings(name: string, settings: WorkerSettings): Promise<WorkerSummary> {
    const w = demoWorkers.get(name);
    if (!w) throw new Error(`Worker "${name}" not found`);
    w.settings = { ...settings };
    w.compatibility_date = settings.compatibility_date;
    w.compatibility_flags = [...settings.compatibility_flags];
    w.updated_at = nowIso();
    return structuredClone(w);
  },

  async updateWorkerScaling(name: string, scaling: WorkerScalingConfig): Promise<WorkerScalingConfig> {
    const w = demoWorkers.get(name);
    if (!w) throw new Error(`Worker "${name}" not found`);
    w.scaling = { ...scaling };
    w.scaling_status.active_isolates = Math.min(
      scaling.max_isolates,
      Math.max(scaling.min_isolates, w.scaling_status.active_isolates)
    );
    w.updated_at = nowIso();
    return { ...w.scaling };
  },

  async listDeployments(workerName: string): Promise<WorkerDeployment[]> {
    return structuredClone(demoWorkers.get(workerName)?.deployments ?? []);
  },

  async rollbackDeployment(workerName: string, versionId: string): Promise<WorkerDetail> {
    const w = demoWorkers.get(workerName);
    if (!w) throw new Error(`Worker "${workerName}" not found`);
    w.active_version_id = versionId;
    w.deployments = w.deployments.map((d) => ({
      ...d,
      active: d.version_id === versionId,
      percentage: d.version_id === versionId ? 100 : 0,
    }));
    w.updated_at = nowIso();
    return structuredClone(w);
  },

  async getWorkerMetrics(name: string, window: '5m' | '1h' | '24h' = '1h'): Promise<WorkerMetrics> {
    const w = demoWorkers.get(name) ?? Array.from(demoWorkers.values())[0];
    return buildDemoMetrics(w, window);
  },

  async invokeWorker(name: string, req: InvokeWorkerRequest): Promise<InvokeWorkerResponse> {
    const region = req.headers['X-Client-Region'] || req.headers['x-client-region'] || '';
    const servedPop = region.includes('west') ? 'pop-us-west' : 'pop-us-east';
    const servedRegion = servedPop === 'pop-us-west' ? 'us-west-2' : 'us-east-1';
    const anycastIp = servedPop === 'pop-us-west' ? '203.0.113.10' : '198.51.100.10';
    return {
      status: 200,
      duration_ms: servedPop === 'pop-us-west' ? 9 : 4,
      headers: {
        'content-type': 'application/json',
        'x-served-by-pop': servedPop,
        'x-pop-region': servedRegion,
        'x-anycast-ip': anycastIp,
        'x-workerd-route-match': req.host_override ? `custom-domain:${req.host_override}` : `subdomain:${name}`,
      },
      body: JSON.stringify(
        {
          ok: true,
          worker: name,
          method: req.method,
          path: req.path,
          host: req.host_override || `${name}.${demoBranding.primary_domain}`,
          servedByPop: servedPop,
          region: servedRegion,
          timestamp: nowIso(),
        },
        null,
        2
      ),
    };
  },

  async listSecrets(name: string): Promise<string[]> {
    return [...(demoWorkers.get(name)?.secret_names ?? [])];
  },
  async putSecret(name: string, key: string, _val: string): Promise<void> {
    const w = demoWorkers.get(name);
    if (w && !w.secret_names.includes(key)) w.secret_names.push(key);
  },
  async deleteSecret(name: string, key: string): Promise<void> {
    const w = demoWorkers.get(name);
    if (w) w.secret_names = w.secret_names.filter((s) => s !== key);
  },
  async getLogs(name: string): Promise<TraceItem[]> {
    return [
      {
        scriptName: name,
        outcome: 'ok',
        eventTimestamp: Date.now() - 8000,
        event: { request: { method: 'GET', url: `https://${name}.edge.workerd.local/v1/status` }, response: { status: 200 } },
        logs: [{ level: 'info', message: ['Request served from pop-us-east (3.4ms)'], timestamp: Date.now() - 8000 }],
      },
      {
        scriptName: name,
        outcome: 'ok',
        eventTimestamp: Date.now() - 32000,
        event: { request: { method: 'POST', url: `https://${name}.edge.workerd.local/v1/events` }, response: { status: 201 } },
        logs: [{ level: 'log', message: ['Enqueued batch (4 items) to webhook-events'], timestamp: Date.now() - 32000 }],
      },
    ];
  },
  subscribeLogs(name: string, onEvent: (item: TraceItem) => void): () => void {
    const timer = window.setInterval(() => {
      onEvent({
        scriptName: name,
        outcome: 'ok',
        eventTimestamp: Date.now(),
        event: { request: { method: 'GET', url: `https://${name}.edge.workerd.local/health` }, response: { status: 200 } },
        logs: [{ level: 'info', message: [`Healthy isolate check on ${demoLeaderPop}`], timestamp: Date.now() }],
      });
    }, 6000);
    return () => window.clearInterval(timer);
  },

  async listCustomDomains(workerName: string): Promise<CustomDomain[]> {
    return structuredClone(demoWorkers.get(workerName)?.custom_domains ?? []);
  },
  async addCustomDomain(workerName: string, input: { hostname: string; zone_name: string; tls_secret_ref?: string; override_existing_dns?: boolean }): Promise<CustomDomain> {
    const w = demoWorkers.get(workerName);
    const domain: CustomDomain = {
      id: `cd-${Date.now()}`,
      worker_name: workerName,
      hostname: input.hostname.trim().toLowerCase(),
      zone_name: input.zone_name.trim(),
      tls_secret_ref: input.tls_secret_ref?.trim() || '',
      override_existing_dns: Boolean(input.override_existing_dns),
      status: 'active',
      created_at: nowIso(),
    };
    if (w) w.custom_domains = [...w.custom_domains.filter((d) => d.hostname !== domain.hostname), domain];
    return domain;
  },
  async deleteCustomDomain(workerName: string, hostname: string): Promise<void> {
    const w = demoWorkers.get(workerName);
    if (w) w.custom_domains = w.custom_domains.filter((d) => d.hostname !== hostname);
  },

  async listCustomRoutes(workerName: string): Promise<CustomRoute[]> {
    return structuredClone(demoWorkers.get(workerName)?.routes ?? []);
  },
  async addCustomRoute(workerName: string, input: { pattern: string; zone_name: string; priority: number }): Promise<CustomRoute> {
    const w = demoWorkers.get(workerName);
    const route: CustomRoute = {
      id: `rt-${Date.now()}`,
      worker_name: workerName,
      pattern: input.pattern.trim(),
      zone_name: input.zone_name.trim(),
      priority: input.priority || 100,
      custom_domain: false,
      created_at: nowIso(),
    };
    if (w) w.routes = [...w.routes, route].sort((a, b) => a.priority - b.priority);
    return route;
  },
  async deleteCustomRoute(workerName: string, id: string, pattern: string): Promise<void> {
    const w = demoWorkers.get(workerName);
    if (w) w.routes = w.routes.filter((r) => r.id !== id && r.pattern !== pattern);
  },

  async updateCronTriggers(workerName: string, crons: string[]): Promise<CronTrigger[]> {
    const w = demoWorkers.get(workerName);
    if (w) w.crons = [...crons];
    return crons.map((c) => ({ worker_name: workerName, cron: c, last_status: 'ok', last_run_at: minutesAgo(5) }));
  },
  async triggerCronNow(_workerName: string, cron: string) {
    return { triggered: true, status_code: 200, duration_ms: 11, response_body: `{"ok":true,"cron":"${cron}"}` };
  },

  async listBindingCatalog(): Promise<BindingCatalogEntry[]> {
    return demoCatalog.map((b) => ({ ...b }));
  },
  async updateWorkerBindings(workerName: string, bindings: WorkerBinding[]): Promise<WorkerBinding[]> {
    const w = demoWorkers.get(workerName);
    if (w) w.bindings = structuredClone(bindings);
    return structuredClone(bindings);
  },

  async listBindings(): Promise<CustomBinding[]> {
    return structuredClone(demoCustomBindings);
  },
  async saveBinding(req: CreateBindingRequest): Promise<CustomBinding> {
    const item: CustomBinding = {
      name: req.name,
      namespace: 'default',
      binding_type: req.binding_type,
      description: req.description,
      provider_kind: req.provider_kind,
      endpoint: req.endpoint,
      headers: req.headers,
      timeout_ms: req.timeout_ms ?? 5000,
      default_config: req.default_config,
      methods: req.methods ?? ['invoke'],
      client_shim: req.client_shim,
      registered: true,
      builtin: false,
    };
    demoCustomBindings = [...demoCustomBindings.filter((b) => b.name !== req.name), item];
    return item;
  },
  async deleteBinding(name: string): Promise<void> {
    demoCustomBindings = demoCustomBindings.filter((b) => b.name !== name);
  },
  async testBinding(bindingType: string, req: BindingTestRequest): Promise<BindingTestResponse> {
    return {
      ok: true,
      duration_ms: 4,
      result: { provider: bindingType, method: req.method, args: req.args, node: 'workerd_rpc@east-0', ts: nowIso() },
    };
  },

  async getStorageBackends(): Promise<StorageBackendsResponse> {
    return { kv: 'redis', r2: 's3', r2_require_backing_bucket: true, d1: 'sqlite', do: 'ets', queues: 'ets' };
  },
  async listKvNamespaces(): Promise<KvNamespaceInfo[]> {
    return structuredClone(demoKvNamespaces);
  },
  async listKvKeys(nsId: string): Promise<KvKeyEntry[]> {
    return structuredClone(demoKvData[nsId] ?? []);
  },
  async getKvValue(nsId: string, key: string): Promise<KvKeyEntry> {
    return (demoKvData[nsId] ?? []).find((k) => k.name === key) ?? { name: key, value: '' };
  },
  async putKvValue(nsId: string, key: string, value: string, ttlSec?: number): Promise<void> {
    const list = demoKvData[nsId] ?? [];
    const next: KvKeyEntry = {
      name: key,
      value,
      expiration: ttlSec ? Math.floor(Date.now() / 1000) + ttlSec : undefined,
      origin_pop: demoLeaderPop,
      hlc: { wall_ms: Date.now(), logical: 0, pop_id: demoLeaderPop },
    };
    demoKvData[nsId] = [...list.filter((k) => k.name !== key), next];
  },
  async deleteKvValue(nsId: string, key: string): Promise<void> {
    demoKvData[nsId] = (demoKvData[nsId] ?? []).filter((k) => k.name !== key);
  },

  async listR2Buckets(): Promise<R2BucketInfo[]> {
    return structuredClone(demoR2Buckets);
  },
  async configureR2Backing(bucket: string, cfg: R2BackingConfig): Promise<R2BackingConfig> {
    const next = { ...cfg, configured: true };
    demoR2Buckets = demoR2Buckets.map((b) => (b.name === bucket ? { ...b, backing: next } : b));
    return next;
  },
  async listR2Objects(bucket: string): Promise<R2ObjectEntry[]> {
    return structuredClone(demoR2Objects[bucket] ?? []);
  },
  async putR2Object(bucket: string, key: string, body: string, contentType = 'text/plain'): Promise<void> {
    const list = demoR2Objects[bucket] ?? [];
    const obj: R2ObjectEntry = { key, size: body.length, etag: `"${Date.now().toString(16)}"`, content_type: contentType, uploaded: nowIso(), body };
    demoR2Objects[bucket] = [...list.filter((o) => o.key !== key), obj];
  },
  async deleteR2Object(bucket: string, key: string): Promise<void> {
    demoR2Objects[bucket] = (demoR2Objects[bucket] ?? []).filter((o) => o.key !== key);
  },

  async listD1Databases(): Promise<D1DatabaseInfo[]> {
    return structuredClone(demoD1Databases);
  },
  async queryD1(_dbId: string, sql: string): Promise<D1QueryResult> {
    if (sql.toLowerCase().includes('sqlite_master')) {
      return {
        success: true,
        results: [
          { type: 'table', name: 'users' },
          { type: 'table', name: 'audit_log' },
          { type: 'table', name: 'api_keys' },
        ],
        meta: { duration_ms: 1.4, rows_read: 3 },
      };
    }
    return {
      success: true,
      results: [
        { id: 1, email: 'alice@acme.io', role: 'admin', region: 'us-east-1' },
        { id: 2, email: 'bob@acme.io', role: 'developer', region: 'us-west-2' },
      ],
      meta: { duration_ms: 2.1, rows_read: 2 },
    };
  },

  async listDoNamespaces(): Promise<DurableObjectNamespaceInfo[]> {
    return structuredClone(demoDoNamespaces);
  },
  async listQueues(): Promise<QueueInfo[]> {
    return structuredClone(demoQueues);
  },
  async enqueueMessage(queueName: string, _body: unknown): Promise<void> {
    const q = demoQueues.find((x) => x.name === queueName);
    if (q) q.depth += 1;
  },
  async listAnalyticsDatasets(): Promise<string[]> {
    return ['edge_requests', 'order_events'];
  },
  async queryAnalytics(dataset: string): Promise<AnalyticsDataPoint[]> {
    return [
      { dataset, timestamp_ms: Date.now() - 12_000, indexes: ['pop-us-east'], blobs: ['GET', '/v1/status', '200'], doubles: [3.4, 1] },
      { dataset, timestamp_ms: Date.now() - 45_000, indexes: ['pop-us-west'], blobs: ['POST', '/v1/search', '200'], doubles: [11.2, 1] },
    ];
  },
  async listVectorizeIndexes(): Promise<VectorizeIndexInfo[]> {
    return [
      { name: 'docs-embeddings-v2', dimensions: 384, metric: 'cosine', vector_count: 12_480 },
      { name: 'support-kb', dimensions: 768, metric: 'dot-product', vector_count: 4_120 },
    ];
  },
  async listWorkflows(): Promise<WorkflowSummaryInfo[]> {
    return [
      { name: 'order-fulfillment', class_name: 'OrderWorkflow', script_name: 'order-workflow', instance_count: 18 },
      { name: 'nightly-reindex', class_name: 'ReindexWorkflow', script_name: 'rag-search-worker', instance_count: 4 },
    ];
  },
  async listSecretsStore(): Promise<SecretsStoreSecretInfo[]> {
    return structuredClone(demoSecretsStore);
  },
  async invokeNativeBinding(bindingKey: string, op: string, payload: Record<string, unknown>) {
    return {
      ok: true,
      duration_ms: 14,
      result:
        bindingKey === 'ai'
          ? {
              model: payload.model || '@cf/meta/llama-3.1-8b-instruct',
              response: 'Inference completed via workerd-operator local Workers AI provider.',
              usage: { prompt_tokens: 18, completion_tokens: 12, total_tokens: 30 },
            }
          : { binding: bindingKey, op, echo: payload, served_by: demoLeaderPop },
    };
  },

  async getClusters(): Promise<ClustersResponse> {
    return buildDemoClusters();
  },
  async getClusterDetail(popId: string): Promise<ClusterDetailResponse> {
    const all = buildDemoClusters();
    const cluster = all.clusters.find((c) => c.pop_id === popId) ?? all.clusters[0];
    return {
      cluster,
      anycast: all.anycast,
      lag_from_pop: all.lag_matrix.filter((l) => l.from_pop === cluster.pop_id),
      lag_to_pop: all.lag_matrix.filter((l) => l.to_pop === cluster.pop_id),
      versions: await mockApi.getPopVersions(),
    };
  },
  async getPopStatus(): Promise<PopStatusResponse> {
    return {
      pop_id: 'pop-us-east',
      region: 'us-east-1',
      priority: 100,
      public_url: 'https://east.edge.workerd.local',
      federation_enabled: true,
      local_leader: 'workerd_rpc@east-0',
      is_local_leader: true,
      local_term: 2,
      global_leader_pop: demoLeaderPop,
      is_global_leader: demoLeaderPop === 'pop-us-east',
      global_term: demoGlobalTerm,
      lease_expires_at_ms: Date.now() + 14_000,
      peers: [{ id: 'pop-us-west', region: 'us-west-2', endpoint: 'https://west.edge.workerd.local', priority: 90, status: 'healthy', latency_ms: 66, kv_lag_ms: 18, replicated_versions: 14 }],
      kv_stats: { entries: 5, tombstones: 0, sync_count: 142 },
      version_count: 14,
    };
  },
  async getPopVersions(): Promise<ReplicatedWorkerVersion[]> {
    return Array.from(demoWorkers.values()).map((w) => ({
      script_name: w.name,
      namespace: w.namespace,
      version_id: w.active_version_id,
      format: w.format,
      origin_pop: w.origin_pop || 'pop-us-east',
      hlc: { wall_ms: Date.now() - 60_000, logical: 1, pop_id: w.origin_pop || 'pop-us-east' },
      replicas: w.replicas,
    }));
  },
  async triggerPopSync() {
    return { ok: true, entries_applied: 5 };
  },
  async triggerPopFailover() {
    demoLeaderPop = demoLeaderPop === 'pop-us-east' ? 'pop-us-west' : 'pop-us-east';
    demoGlobalTerm += 1;
    return mockApi.getPopStatus();
  },

  async getBranding(): Promise<BrandingConfig> {
    return { ...demoBranding };
  },
  async updateBranding(cfg: BrandingConfig): Promise<BrandingConfig> {
    demoBranding = { ...cfg };
    return { ...demoBranding };
  },
  async getAuthProviders(): Promise<AuthProvidersResponse> {
    return {
      auth_enabled: true,
      auth_mode: 'optional',
      local: true,
      oidc: { enabled: true, name: 'Okta OIDC', login_url: '/auth/oidc/login' },
      saml: { enabled: true, name: 'Okta SAML 2.0', login_url: '/auth/saml/login', metadata_url: '/auth/saml/metadata' },
    };
  },
  async getAuthMe(): Promise<AuthMeResponse> {
    return { authenticated: true, auth_enabled: true, auth_mode: 'optional', user: demoUsers[0] };
  },
  async login(username: string, _password?: string): Promise<AuthUser> {
    return demoUsers.find((u) => u.username === username) ?? demoUsers[0];
  },
  async logout(): Promise<void> {},
  async listUsers(): Promise<AuthUser[]> {
    return structuredClone(demoUsers);
  },
  async createUser(req: { username: string; email: string; display_name: string; password: string; role: UserRole }): Promise<AuthUser> {
    const u: AuthUser = { id: `usr-${Date.now()}`, username: req.username, email: req.email, display_name: req.display_name, role: req.role, provider: 'local', created_at: nowIso() };
    demoUsers = [...demoUsers, u];
    return u;
  },
  async deleteUser(id: string): Promise<void> {
    demoUsers = demoUsers.filter((u) => u.id !== id);
  },
  async listTokens(): Promise<PersonalAccessToken[]> {
    return structuredClone(demoTokens);
  },
  async createToken(name: string, expiresInDays = 90): Promise<CreateTokenResponse> {
    const secret = `wkd_pat_${Math.random().toString(36).slice(2, 18)}`;
    const token: PersonalAccessToken = {
      id: `tok-${Date.now()}`,
      name,
      prefix: secret.slice(0, 12),
      role: 'admin',
      created_at: nowIso(),
      expires_at: new Date(Date.now() + expiresInDays * 86_400_000).toISOString(),
    };
    demoTokens = [token, ...demoTokens];
    return { token, secret };
  },
  async deleteToken(id: string): Promise<void> {
    demoTokens = demoTokens.filter((t) => t.id !== id);
  },
  async getOAuthConsent(requestId: string): Promise<OAuthConsentRequestInfo> {
    return {
      request_id: requestId,
      client_id: 'wrangler-cli',
      client_name: 'Cloudflare Wrangler CLI',
      scopes: ['workers:write', 'kv:write', 'r2:write', 'd1:write', 'account:read'],
      redirect_uri: 'http://localhost:8976/oauth/callback',
      user: demoUsers[0],
    };
  },
  async submitOAuthConsent(_requestId: string, action: 'approve' | 'deny') {
    return { redirect_url: action === 'approve' ? '#workers' : '#workers' };
  },
};
