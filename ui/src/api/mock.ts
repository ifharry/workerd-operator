import type {
  BindingTestRequest,
  BindingTestResponse,
  CreateBindingRequest,
  CreateWorkerRequest,
  CustomBinding,
  HealthResponse,
  InvokeWorkerRequest,
  InvokeWorkerResponse,
  RpcStatusResponse,
  TraceItem,
  WorkerDetail,
  WorkerSummary,
} from './types';

const START_TIME = Date.now() - 4 * 3600 * 1000 - 27 * 60 * 1000;

interface MockState {
  workers: Map<string, WorkerDetail>;
  secrets: Map<string, Map<string, string>>;
  bindings: Map<string, CustomBinding>;
  logs: Map<string, TraceItem[]>;
  kvStore: Map<string, unknown>;
  pubsubTopics: Map<string, Array<{ seq: number; timestamp_ms: number; worker: string; payload: unknown }>>;
  hitCounter: number;
}

const HELLO_WORKER_CODE = `export default {
  async fetch(request, env, ctx) {
    const url = new URL(request.url);
    console.log(\`[hello-custom-binding] \${request.method} \${url.pathname}\`);

    if (url.pathname === "/health") {
      return Response.json({ ok: true, worker: "hello-custom-binding" });
    }

    // Invoke Erlang-backed custom bindings via workerd wrapped Proxy bindings
    const hits = await env.STATE.incr("hits", 1);
    const echo = await env.ECHO.echo("hello", { path: url.pathname, hits });
    const sum = await env.ECHO.add(hits, 41);

    return Response.json({
      greeting: env.GREETING,
      hasSecret: Boolean(env.API_SECRET),
      hits,
      sum,
      echo,
    });
  },
};`;

const AUTH_WORKER_CODE = `export default {
  async fetch(request, env) {
    const token = request.headers.get("authorization") || "";
    const url = new URL(request.url);
    console.info("[edge-auth-gateway] validating request", url.pathname);

    const session = await env.REDIS_CACHE.get(\`session:\${token.slice(7, 19) || "anon"}\`);
    return Response.json({
      authenticated: Boolean(token.startsWith("Bearer ")),
      region: env.EDGE_REGION,
      session: session ?? { role: "guest", ttl: 300 },
      path: url.pathname,
    });
  },
};`;

const WEBHOOK_WORKER_CODE = `export default {
  async fetch(request, env) {
    if (request.method !== "POST") {
      return Response.json({ service: "webhook-fanout", hint: "Send POST with JSON event" });
    }
    const payload = await request.json().catch(() => ({ raw: true }));
    const pub = await env.EVENTS.publish("webhooks.inbound", payload);
    console.log("[webhook-fanout] published event seq=" + pub.seq);
    return Response.json({ accepted: true, ...pub }, { status: 202 });
  },
};`;

const PRICING_WORKER_CODE = `export default {
  async fetch(request, env) {
    const url = new URL(request.url);
    const sku = url.searchParams.get("sku") || "edge-pro";
    const quote = await env.BILLING_API.getQuote(sku, { currency: "USD" });
    return Response.json({ sku, quote, tier: env.DEFAULT_TIER });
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
        bindings: [
          { name: 'GREETING', type: 'plain_text', text: 'Hello from workerd-operator on Kubernetes!' },
          { name: 'API_SECRET', type: 'secret_text' },
          { name: 'ECHO', type: 'custom_echo', config: { label: 'k8s-demo' } },
          { name: 'STATE', type: 'custom_kv', config: { prefix: 'hello-demo:' } },
        ],
        secret_names: ['API_SECRET', 'SIGNING_KEY'],
        updated_at: new Date(now - 6 * 60 * 1000).toISOString(),
        message: 'Deployment ready (2/2 replicas)',
        modules: [{ name: 'index.js', type: 'esm', content: HELLO_WORKER_CODE }],
        versions: [
          { id: 'a7c0659e-b091-48be-9f92-e6431e4ba565', number: 4, created_on: new Date(now - 6 * 60 * 1000).toISOString() },
          { id: '4f18d21a-7c4e-41e0-98a4-12904ac8b001', number: 3, created_on: new Date(now - 84 * 60 * 1000).toISOString() },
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
        bindings: [
          { name: 'EDGE_REGION', type: 'plain_text', text: 'us-east-k8s-1' },
          { name: 'JWT_SECRET', type: 'secret_text' },
          { name: 'REDIS_CACHE', type: 'custom_redis', config: { keyPrefix: 'auth:' } },
        ],
        secret_names: ['JWT_SECRET'],
        updated_at: new Date(now - 38 * 60 * 1000).toISOString(),
        message: 'Deployment ready (3/3 replicas)',
        modules: [{ name: 'worker.mjs', type: 'esm', content: AUTH_WORKER_CODE }],
        versions: [
          { id: 'e31b890f-9a21-4d33-bc19-0018a912cd41', number: 9, created_on: new Date(now - 38 * 60 * 1000).toISOString() },
        ],
        deployments: [
          {
            id: 'dep-8812-e31b',
            created_on: new Date(now - 38 * 60 * 1000).toISOString(),
            source: 'wrangler',
            versions: [{ version_id: 'e31b890f-9a21-4d33-bc19-0018a912cd41', percentage: 100 }],
          },
        ],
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
        bindings: [
          { name: 'EVENTS', type: 'custom_pubsub', config: { namespace: 'webhooks' } },
          { name: 'WEBHOOK_HMAC', type: 'secret_text' },
        ],
        secret_names: ['WEBHOOK_HMAC'],
        updated_at: new Date(now - 2 * 3600 * 1000).toISOString(),
        message: 'Deployment ready (1/1 replicas)',
        modules: [{ name: 'index.js', type: 'esm', content: WEBHOOK_WORKER_CODE }],
      },
    ],
    [
      'pricing-api',
      {
        name: 'pricing-api',
        namespace: 'default',
        format: 'esm',
        main_module: 'index.js',
        compatibility_date: '2026-10-01',
        phase: 'Deploying',
        replicas: 2,
        ready_replicas: 1,
        active_version_id: '22f71c80-39da-4e81-a1c8-64be11904f2a',
        service_url: 'http://worker-pricing-api.default.svc.cluster.local:8080',
        public_url: `${origin}/w/pricing-api`,
        bindings: [
          { name: 'DEFAULT_TIER', type: 'plain_text', text: 'enterprise' },
          { name: 'BILLING_API', type: 'custom_billing_http', config: { mode: 'rpc' } },
        ],
        secret_names: [],
        updated_at: new Date(now - 42 * 1000).toISOString(),
        message: 'Rolling update: 1/2 pods ready',
        modules: [{ name: 'index.js', type: 'esm', content: PRICING_WORKER_CODE }],
      },
    ],
  ]);

  const secrets = new Map<string, Map<string, string>>([
    ['hello-custom-binding', new Map([['API_SECRET', 'sk_live_demo_123'], ['SIGNING_KEY', 'hmac_k8s_992']])],
    ['edge-auth-gateway', new Map([['JWT_SECRET', 'jwt_super_secret']])],
    ['webhook-fanout', new Map([['WEBHOOK_HMAC', 'whsec_demo_441']])],
    ['pricing-api', new Map()],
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
        message: 'Built-in Erlang provider active',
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
        message: 'ETS table online',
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
        message: 'Erlang pg group online',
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
        message: 'Synced to Erlang RPC',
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
        message: 'Synced to Erlang RPC',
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
          event: {
            request: { method: 'GET', url: `${origin}/w/hello-custom-binding/` },
            response: { status: 200 },
          },
          logs: [
            { level: 'log', message: ['[hello-custom-binding] GET /'], timestamp: now - 53990 },
            { level: 'info', message: ['RPC env.STATE.incr("hits", 1) -> 41 (0.8ms)'], timestamp: now - 53985 },
          ],
          exceptions: [],
        },
        {
          scriptName: 'hello-custom-binding',
          outcome: 'ok',
          eventTimestamp: now - 21000,
          event: {
            request: { method: 'GET', url: `${origin}/w/hello-custom-binding/health` },
            response: { status: 200 },
          },
          logs: [
            { level: 'log', message: ['[hello-custom-binding] GET /health'], timestamp: now - 20994 },
          ],
          exceptions: [],
        },
        {
          scriptName: 'hello-custom-binding',
          outcome: 'ok',
          eventTimestamp: now - 7000,
          event: {
            request: { method: 'POST', url: `${origin}/w/hello-custom-binding/echo` },
            response: { status: 200 },
          },
          logs: [
            { level: 'log', message: ['[hello-custom-binding] POST /echo'], timestamp: now - 6992 },
            { level: 'warn', message: ['Slow client header x-debug=true enabled'], timestamp: now - 6988 },
          ],
          exceptions: [],
        },
      ],
    ],
    [
      'edge-auth-gateway',
      [
        {
          scriptName: 'edge-auth-gateway',
          outcome: 'ok',
          eventTimestamp: now - 14000,
          event: {
            request: { method: 'GET', url: `${origin}/w/edge-auth-gateway/v1/me` },
            response: { status: 200 },
          },
          logs: [
            { level: 'info', message: ['[edge-auth-gateway] validating request', '/v1/me'], timestamp: now - 13995 },
          ],
          exceptions: [],
        },
      ],
    ],
  ]);

  const kvStore = new Map<string, unknown>([
    ['demo:hits', 42],
    ['demo:greeting', 'hello from Erlang ETS'],
    ['hello-demo:hits', 42],
  ]);

  const pubsubTopics = new Map([
    [
      'webhooks.inbound',
      [
        { seq: 1, timestamp_ms: now - 120000, worker: 'webhook-fanout', payload: { event: 'deploy.succeeded', worker: 'hello-custom-binding' } },
      ],
    ],
    [
      'orders.created',
      [
        { seq: 1, timestamp_ms: now - 45000, worker: 'checkout-worker', payload: { orderId: 'ord_9018', total: 129.0 } },
      ],
    ],
  ]);

  return { workers, secrets, bindings, logs, kvStore, pubsubTopics, hitCounter: 42 };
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
        processes: 112 + s.workers.size * 3,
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
      },
    };
    const rpcStatus: RpcStatusResponse = {
      connected: true,
      status: {
        node: 'workerd_rpc@workerd-rpc-0.workerd-system.svc.cluster.local',
        otp_release: '29',
        uptime_ms: Date.now() - START_TIME,
        processes: 112 + s.workers.size * 3,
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
    return { health, rpcStatus, workers, bindings };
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
    await delay(180);
    const s = getState();
    const origin = typeof window !== 'undefined' ? window.location.origin : 'http://localhost:8787';
    const existing = s.workers.get(req.name);
    const versionId = crypto.randomUUID ? crypto.randomUUID() : `ver-${Date.now().toString(16)}`;
    const mainModule = req.main_module || existing?.main_module || 'index.js';
    const modules = req.modules && req.modules.length > 0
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
      bindings: req.bindings ?? existing?.bindings ?? [],
      secret_names: Array.from(secMap.keys()),
      updated_at: new Date().toISOString(),
      message: 'Deployment ready',
      modules,
      versions: [
        { id: versionId, number: (existing?.versions?.length ?? 0) + 1, created_on: new Date().toISOString() },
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
    return updated;
  },

  async deleteWorker(name: string): Promise<void> {
    await delay(120);
    const s = getState();
    s.workers.delete(name);
    s.secrets.delete(name);
    s.logs.delete(name);
  },

  async invokeWorker(name: string, req: InvokeWorkerRequest): Promise<InvokeWorkerResponse> {
    const start = performance.now();
    await delay(45 + Math.floor(Math.random() * 55));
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
    let status = 200;
    let payload: unknown;

    if (path === '/health') {
      payload = { ok: true, worker: name, version: w.active_version_id.slice(0, 8) };
    } else if (name === 'hello-custom-binding') {
      payload = {
        greeting: 'Hello from workerd-operator on Kubernetes!',
        hasSecret: (s.secrets.get(name)?.size ?? 0) > 0,
        hits: s.hitCounter,
        sum: s.hitCounter + 41,
        echo: {
          args: ['hello', { path, hits: s.hitCounter }],
          worker: name,
          binding: 'ECHO',
          config: { label: 'k8s-demo' },
        },
      };
    } else if (name === 'webhook-fanout' && req.method.toUpperCase() === 'POST') {
      status = 202;
      payload = { accepted: true, published: true, topic: 'webhooks.inbound', seq: s.hitCounter };
    } else {
      payload = {
        worker: name,
        method: req.method.toUpperCase(),
        path,
        receivedHeaders: req.headers,
        receivedBody: req.body ? (() => { try { return JSON.parse(req.body); } catch { return req.body; } })() : null,
        runtime: 'cloudflare/workerd:1.20261207.1',
        rpcNode: 'workerd_rpc@workerd-rpc-0',
      };
    }

    const duration_ms = Math.max(2, Math.round(performance.now() - start));
    const trace: TraceItem = {
      scriptName: name,
      outcome: 'ok',
      eventTimestamp: Date.now(),
      event: {
        request: { method: req.method.toUpperCase(), url: `${w.public_url}${path}`, headers: req.headers },
        response: { status },
      },
      logs: [
        { level: 'log', message: [`[${name}] ${req.method.toUpperCase()} ${path}`], timestamp: Date.now() },
        { level: 'info', message: [`Completed in ${duration_ms}ms with HTTP ${status}`], timestamp: Date.now() + 1 },
      ],
      exceptions: [],
    };
    const list = s.logs.get(name) ?? [];
    list.push(trace);
    s.logs.set(name, list.slice(-100));

    return {
      status,
      headers: {
        'content-type': 'application/json; charset=utf-8',
        'x-workerd-worker': name,
        'x-workerd-version': w.active_version_id.slice(0, 8),
        'x-rpc-latency-ms': String(Math.max(1, Math.floor(duration_ms / 4))),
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
    await delay(90);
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
    await delay(90);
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
    const paths = ['/', '/health', '/api/v1/status', '/echo?trace=1'];
    const levels: Array<'log' | 'info' | 'warn'> = ['log', 'info', 'log', 'warn'];
    const timer = window.setInterval(() => {
      const s = getState();
      const w = s.workers.get(name);
      const p = paths[Math.floor(Math.random() * paths.length)];
      const lvl = levels[Math.floor(Math.random() * levels.length)];
      const item: TraceItem = {
        scriptName: name,
        outcome: 'ok',
        eventTimestamp: Date.now(),
        event: {
          request: { method: 'GET', url: `${w?.public_url || `http://localhost:8787/w/${name}`}${p}` },
          response: { status: 200 },
        },
        logs: [
          {
            level: lvl,
            message: [
              lvl === 'warn'
                ? `[${name}] cache miss for ${p}, falling back to Erlang RPC`
                : `[${name}] handled GET ${p} via workerd-rpc (1.2ms)`,
            ],
            timestamp: Date.now(),
          },
        ],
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
    await delay(140);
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
      message: 'Synced to Erlang RPC',
    };
    s.bindings.set(created.name, created);
    return created;
  },

  async deleteBinding(name: string): Promise<void> {
    await delay(100);
    getState().bindings.delete(name);
  },

  async testBinding(bindingTypeOrName: string, req: BindingTestRequest): Promise<BindingTestResponse> {
    const start = performance.now();
    await delay(18 + Math.floor(Math.random() * 24));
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
      if (method === 'ping') {
        result = { pong: true, node: 'workerd_rpc@workerd-rpc-0', timestamp_ms: Date.now() };
      } else if (method === 'add') {
        result = Number(args[0] ?? 0) + Number(args[1] ?? 0);
      } else if (method === 'info') {
        result = {
          worker: req.worker || 'ui-tester',
          binding_name: req.binding_name || binding.binding_type.toUpperCase(),
          binding_type: binding.binding_type,
          config: { ...(binding.default_config || {}), ...(req.config || {}) },
          otp_release: '29',
        };
      } else {
        result = {
          args,
          worker: req.worker || 'ui-tester',
          binding: req.binding_name || binding.binding_type.toUpperCase(),
          config: { ...(binding.default_config || {}), ...(req.config || {}) },
        };
      }
    } else if (binding.provider_kind === 'kv' || binding.provider_kind === 'redis') {
      const key = String(args[0] ?? 'demo:key');
      if (method === 'get') {
        result = s.kvStore.has(key) ? s.kvStore.get(key) : null;
      } else if (method === 'put' || method === 'set') {
        s.kvStore.set(key, args[1] ?? '');
        result = true;
      } else if (method === 'delete' || method === 'del') {
        s.kvStore.delete(key);
        result = true;
      } else if (method === 'incr') {
        const delta = Number(args[1] ?? 1);
        const cur = Number(s.kvStore.get(key) ?? 0);
        const next = cur + delta;
        s.kvStore.set(key, next);
        result = next;
      } else if (method === 'list') {
        const prefix = String(args[0] ?? '');
        result = Array.from(s.kvStore.keys()).filter((k) => k.startsWith(prefix));
      } else {
        result = { ok: true, command: method, args };
      }
    } else if (binding.provider_kind === 'pubsub') {
      if (method === 'topics') {
        result = Array.from(s.pubsubTopics.keys());
      } else if (method === 'publish') {
        const topic = String(args[0] ?? 'events');
        const list = s.pubsubTopics.get(topic) ?? [];
        const seq = list.length + 1;
        list.push({ seq, timestamp_ms: Date.now(), worker: req.worker || 'ui-tester', payload: args[1] ?? {} });
        s.pubsubTopics.set(topic, list);
        result = { published: true, topic, seq };
      } else if (method === 'history') {
        const topic = String(args[0] ?? 'orders.created');
        result = s.pubsubTopics.get(topic) ?? [];
      } else {
        result = { ok: true, method, args };
      }
    } else {
      result = {
        dispatched: true,
        provider: binding.provider_kind,
        endpoint: binding.endpoint || 'erlang-internal',
        method,
        args,
        config: { ...(binding.default_config || {}), ...(req.config || {}) },
        timestamp_ms: Date.now(),
      };
    }

    return {
      ok: true,
      result,
      duration_ms: Math.max(1, Math.round(performance.now() - start)),
    };
  },
};
