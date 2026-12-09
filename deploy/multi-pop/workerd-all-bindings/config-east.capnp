using Workerd = import "/workerd/workerd.capnp";

const config :Workerd.Config = (
  services = [
    ( name = "operator-ingress", worker = .ingressWorker ),
    ( name = "main", worker = .userWorker ),
    ( name = "svc-helper", worker = .serviceHelperWorker ),
    ( name = "operator-health", worker = .healthWorker ),
    ( name = "operator-tail", worker = .tailWorker ),
    (
      name = "erlang-rpc",
      external = (
        address = "rpc-east:8081",
        http = (
          injectRequestHeaders = [
            ( name = "X-Workerd-Operator-Token", value = "dev-rpc-token" ),
          ],
        ),
      ),
    ),
    (
      name = "kv-0",
      external = (
        address = "rpc-east:8081",
        http = (
          injectRequestHeaders = [
            ( name = "X-KV-Namespace", value = "edge-showcase-kv" ),
            ( name = "X-Workerd-Binding-Namespace", value = "edge-showcase-kv" ),
            ( name = "X-Workerd-Operator-Token", value = "dev-rpc-token" ),
          ],
        ),
      ),
    ),
    (
      name = "queue-0",
      external = (
        address = "rpc-east:8081",
        http = (
          injectRequestHeaders = [
            ( name = "X-Queue-Name", value = "jobs-queue" ),
            ( name = "X-Workerd-Operator-Token", value = "dev-rpc-token" ),
          ],
        ),
      ),
    ),
    ( name = "assets-0", disk = ( path = "/etc/workerd/assets", writable = false ) ),
  ],

  sockets = [
    (
      name = "http",
      address = "*:8080",
      http = (
        forwardedProtoHeader = "X-Forwarded-Proto",
      ),
      service = "operator-ingress",
    ),
    (
      name = "health",
      address = "*:8081",
      http = (),
      service = "operator-health",
    ),
  ],

  extensions = [
    (
      modules = [
        (
          name = "workerd-operator:analytics-binding",
          internal = true,
          esModule = embed "extensions/analytics-binding.js",
        ),
        (
          name = "workerd-operator:d1-binding",
          internal = true,
          esModule = embed "extensions/d1-binding.js",
        ),
        (
          name = "workerd-operator:hyperdrive-binding",
          internal = true,
          esModule = embed "extensions/hyperdrive-binding.js",
        ),
        (
          name = "workerd-operator:r2-binding",
          internal = true,
          esModule = embed "extensions/r2-binding.js",
        ),
        (
          name = "workerd-operator:ratelimit-binding",
          internal = true,
          esModule = embed "extensions/ratelimit-binding.js",
        ),
        (
          name = "workerd-operator:rpc-binding",
          internal = true,
          esModule = embed "extensions/rpc-binding.js",
        ),
      ],
    ),
  ],

  logging = (
    structuredLogging = true,
  ),

  shutdownDelayMs = 1000,
);

const ingressWorker :Workerd.Worker = (
  modules = [
    ( name = "ingress.js", esModule = embed "extensions/ingress-worker.js" ),
  ],
  compatibilityDate = "2026-10-01",
  bindings = [
    ( name = "TARGET", service = "main" ),
  ],
);

const userWorker :Workerd.Worker = (
  modules = [
    ( name = "index.js", esModule = embed "modules/index.js" ),
    ( name = "add.wasm", wasm = embed "modules/add.wasm" ),
  ],
  compatibilityDate = "2026-10-01",
  compatibilityFlags = ["nodejs_compat"],
  durableObjectNamespaces = [
    ( className = "EdgeCounter", uniqueKey = "default/all-bindings-showcase/EdgeCounter" ),
  ],
  durableObjectStorage = ( inMemory = void ),
  bindings = [
    ( name = "POP_ID", text = "pop-us-east" ),
    ( name = "POP_REGION", text = "us-east-1" ),
    ( name = "POP_COAST", text = "east" ),
    ( name = "POP_ROLE", text = "primary_ingress" ),
    ( name = "GREETING", text = "Hello from US East Coast Primary Ingress (pop-us-east)!" ),
    ( name = "APP_KV", kvNamespace = "kv-0" ),
    ( name = "COUNTER", durableObjectNamespace = ( className = "EdgeCounter" ) ),
    (
      name = "ASSETS_BUCKET",
      wrapped = (
        moduleName = "workerd-operator:r2-binding",
        innerBindings = [
          ( name = "rpc", service = "erlang-rpc" ),
          ( name = "meta", json = "{\"worker\":\"all-bindings-showcase\",\"namespace\":\"default\",\"bindingName\":\"ASSETS_BUCKET\",\"bucketName\":\"assets-bucket\"}" ),
        ],
      ),
    ),
    (
      name = "APP_DB",
      wrapped = (
        moduleName = "workerd-operator:d1-binding",
        innerBindings = [
          ( name = "rpc", service = "erlang-rpc" ),
          ( name = "meta", json = "{\"worker\":\"all-bindings-showcase\",\"namespace\":\"default\",\"bindingName\":\"APP_DB\",\"databaseId\":\"edge-showcase-db\",\"databaseName\":\"edge-showcase-db\"}" ),
        ],
      ),
    ),
    ( name = "JOBS_QUEUE", queue = "queue-0" ),
    (
      name = "METRICS",
      wrapped = (
        moduleName = "workerd-operator:analytics-binding",
        innerBindings = [
          ( name = "rpc", service = "erlang-rpc" ),
          ( name = "meta", json = "{\"worker\":\"all-bindings-showcase\",\"namespace\":\"default\",\"bindingName\":\"METRICS\",\"dataset\":\"edge_metrics\"}" ),
        ],
      ),
    ),
    (
      name = "RATE_LIMITER",
      wrapped = (
        moduleName = "workerd-operator:ratelimit-binding",
        innerBindings = [
          ( name = "rpc", service = "erlang-rpc" ),
          ( name = "meta", json = "{\"worker\":\"all-bindings-showcase\",\"namespace\":\"default\",\"bindingName\":\"RATE_LIMITER\",\"namespaceId\":\"edge-showcase-rl\",\"limit\":1000,\"period\":60}" ),
        ],
      ),
    ),
    (
      name = "PRIMARY_DB",
      wrapped = (
        moduleName = "workerd-operator:hyperdrive-binding",
        innerBindings = [
          ( name = "meta", json = "{\"id\":\"hd-us-east\",\"bindingName\":\"PRIMARY_DB\",\"config\":{\"connectionString\":\"postgres://edge:secret@pg-east.internal:5432/workerd\"}}" ),
        ],
      ),
    ),
    (
      name = "HMAC_KEY",
      cryptoKey = (
        hex = "0102030405060708090a0b0c0d0e0f10",
        algorithm = ( json = "{\"name\":\"HMAC\",\"hash\":\"SHA-256\"}" ),
        extractable = false,
        usages = [sign, verify],
      ),
    ),
    ( name = "STATIC_ASSETS", service = "assets-0" ),
    ( name = "ECHO_SVC", service = "svc-helper" ),
    (
      name = "CUSTOM_ECHO",
      wrapped = (
        moduleName = "workerd-operator:rpc-binding",
        innerBindings = [
          ( name = "rpc", service = "erlang-rpc" ),
          ( name = "meta", json = "{\"worker\":\"all-bindings-showcase\",\"namespace\":\"default\",\"bindingType\":\"custom_echo\",\"bindingName\":\"CUSTOM_ECHO\",\"config\":{\"pop\":\"pop-us-east\"}}" ),
        ],
      ),
    ),
    (
      name = "CUSTOM_KV",
      wrapped = (
        moduleName = "workerd-operator:rpc-binding",
        innerBindings = [
          ( name = "rpc", service = "erlang-rpc" ),
          ( name = "meta", json = "{\"worker\":\"all-bindings-showcase\",\"namespace\":\"default\",\"bindingType\":\"custom_kv\",\"bindingName\":\"CUSTOM_KV\",\"config\":{\"prefix\":\"showcase\"}}" ),
        ],
      ),
    ),
  ],
  tails = ["operator-tail"],
);

const serviceHelperWorker :Workerd.Worker = (
  modules = [
    ( name = "service-helper.js", esModule = embed "modules/service-helper.js" ),
  ],
  compatibilityDate = "2026-10-01",
  bindings = [
    ( name = "POP_ID", text = "pop-us-east" ),
    ( name = "POP_REGION", text = "us-east-1" ),
  ],
);

const healthWorker :Workerd.Worker = (
  modules = [
    ( name = "health.js", esModule = embed "extensions/health-worker.js" ),
  ],
  compatibilityDate = "2026-10-01",
  bindings = [
    ( name = "WORKER_NAME", text = "all-bindings-showcase" ),
    ( name = "WORKER_NAMESPACE", text = "default" ),
    ( name = "WORKER_VERSION", text = "v1-east" ),
    ( name = "POP_ID", text = "pop-us-east" ),
    ( name = "POP_REGION", text = "us-east-1" ),
  ],
);

const tailWorker :Workerd.Worker = (
  modules = [
    ( name = "tail.js", esModule = embed "extensions/tail-worker.js" ),
  ],
  compatibilityDate = "2026-10-01",
  bindings = [
    ( name = "ERLANG_RPC", service = "erlang-rpc" ),
    ( name = "WORKER_NAME", text = "all-bindings-showcase" ),
    ( name = "WORKER_NAMESPACE", text = "default" ),
  ],
);
