export interface RpcHealthInfo {
  connected: boolean;
  node?: string;
  otp_release?: string;
  uptime_ms?: number;
  processes?: number;
  registered_bindings?: number;
  active_routes?: number;
  tail_subscribers?: number;
}

export interface WranglerConfigInfo {
  api_base_url: string;
  account_id: string;
  subdomain: string;
  public_base_url?: string;
  public_domain?: string;
}

export interface HealthResponse {
  status: string;
  backend: 'k8s' | 'memory' | string;
  rpc: RpcHealthInfo;
  wrangler: WranglerConfigInfo;
}

export interface RpcRoute {
  worker: string;
  namespace: string;
  account_id?: string;
  service_url: string;
  public_url: string;
  version_id: string;
  ready: boolean;
}

export interface RpcStatusDetails {
  node: string;
  otp_release: string;
  uptime_ms: number;
  processes: number;
  registered_bindings: number;
  active_routes: number;
  tail_subscribers: number;
  connected_nodes?: string[];
}

export interface RpcStatusResponse {
  connected: boolean;
  status?: RpcStatusDetails;
  routes: RpcRoute[];
}

export interface WorkerBinding {
  name: string;
  type: string;
  text?: string;
  json?: string;
  namespaceId?: string;
  namespace_id?: string;
  service?: string;
  entrypoint?: string;
  queue_name?: string;
  config?: Record<string, unknown>;
}

export interface WorkerModule {
  name: string;
  type: 'esm' | 'cjs' | 'text' | 'data' | 'wasm' | 'json' | string;
  content: string;
}

export interface WorkerVersion {
  id: string;
  number?: number;
  created_on?: string;
  metadata?: Record<string, unknown>;
}

export interface WorkerDeployment {
  id: string;
  created_on?: string;
  source?: string;
  versions?: Array<{ version_id: string; percentage: number }>;
}

export interface WorkerSummary {
  name: string;
  namespace: string;
  format: 'esm' | 'sw' | string;
  main_module: string;
  compatibility_date: string;
  compatibility_flags?: string[];
  phase: 'Ready' | 'Deploying' | 'Pending' | 'Failed' | string;
  replicas: number;
  ready_replicas: number;
  active_version_id: string;
  service_url: string;
  public_url: string;
  bindings: WorkerBinding[];
  secret_names: string[];
  updated_at: string;
  message?: string;
}

export interface WorkerDetail extends WorkerSummary {
  modules: WorkerModule[];
  versions?: WorkerVersion[];
  deployments?: WorkerDeployment[];
}

export interface CreateWorkerRequest {
  name: string;
  code: string;
  main_module?: string;
  format?: 'esm' | 'sw';
  compatibility_date?: string;
  compatibility_flags?: string[];
  bindings?: WorkerBinding[];
  replicas?: number;
  modules?: WorkerModule[];
}

export interface InvokeWorkerRequest {
  method: string;
  path: string;
  headers: Record<string, string>;
  body: string;
}

export interface InvokeWorkerResponse {
  status: number;
  headers: Record<string, string>;
  body: string;
  duration_ms: number;
}

export interface TraceLogEntry {
  level: 'log' | 'info' | 'warn' | 'error' | 'debug' | string;
  message: unknown[];
  timestamp: number;
}

export interface TraceException {
  name: string;
  message: string;
  timestamp: number;
}

export interface TraceItem {
  scriptName?: string;
  outcome?: 'ok' | 'exception' | 'exceededCpu' | 'canceled' | string;
  eventTimestamp?: number;
  event?: {
    request?: {
      method?: string;
      url?: string;
      headers?: Record<string, string>;
    };
    response?: {
      status?: number;
    };
  };
  logs?: TraceLogEntry[];
  exceptions?: TraceException[];
}

export type ProviderKind = 'echo' | 'kv' | 'pubsub' | 'redis' | 'http_service' | string;

export interface CustomBinding {
  name: string;
  namespace: string;
  binding_type: string;
  description: string;
  provider_kind: ProviderKind;
  endpoint?: string;
  headers?: Record<string, string>;
  timeout_ms?: number;
  default_config?: Record<string, unknown>;
  methods: string[];
  client_shim?: string;
  registered: boolean;
  builtin: boolean;
  phase?: string;
  message?: string;
}

export interface CreateBindingRequest {
  name: string;
  binding_type: string;
  description: string;
  provider_kind: ProviderKind;
  endpoint?: string;
  headers?: Record<string, string>;
  timeout_ms?: number;
  default_config?: Record<string, unknown>;
  methods?: string[];
  client_shim?: string;
}

export interface BindingTestRequest {
  method: string;
  args: unknown[];
  config?: Record<string, unknown>;
  worker?: string;
  binding_name?: string;
}

export interface BindingTestResponse {
  ok: boolean;
  result?: unknown;
  error?: {
    code?: string;
    message?: string;
  } | string;
  duration_ms: number;
}

export interface ToastMessage {
  id: string;
  type: 'success' | 'error' | 'info';
  title: string;
  detail?: string;
}
