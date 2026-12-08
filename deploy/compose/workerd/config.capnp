using Workerd = import "/workerd/workerd.capnp";

const config :Workerd.Config = (
  services = [
    ( name = "main", worker = .demoWorker ),
    ( name = "operator-health", worker = .healthWorker ),
    ( name = "operator-tail", worker = .tailWorker ),
    (
      name = "erlang-rpc",
      external = (
        address = "rpc:8081",
        http = (
          injectRequestHeaders = [
            ( name = "X-Workerd-Operator-Token", value = "dev-rpc-token" ),
          ],
        ),
      ),
    ),
  ],

  sockets = [
    (
      name = "http",
      address = "*:8080",
      http = (
        forwardedProtoHeader = "X-Forwarded-Proto",
      ),
      service = "main",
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
          name = "workerd-operator:rpc-binding",
          internal = true,
          esModule = embed "/etc/workerd/rpc-binding.js",
        ),
      ],
    ),
  ],

  logging = (
    structuredLogging = true,
  ),

  shutdownDelayMs = 1000,
);

const demoWorker :Workerd.Worker = (
  modules = [
    ( name = "index.js", esModule = embed "/etc/workerd/index.js" ),
  ],
  compatibilityDate = "2026-10-01",
  compatibilityFlags = ["nodejs_compat"],
  bindings = [
    ( name = "GREETING", text = "Hello from workerd + Erlang RPC (docker-compose)!" ),
    (
      name = "ECHO",
      wrapped = (
        moduleName = "workerd-operator:rpc-binding",
        innerBindings = [
          ( name = "rpc", service = "erlang-rpc" ),
          (
            name = "meta",
            json = "{\"worker\":\"hello-custom-binding\",\"namespace\":\"default\",\"bindingType\":\"custom_echo\",\"bindingName\":\"ECHO\",\"config\":{\"label\":\"compose-demo\"}}",
          ),
        ],
      ),
    ),
    (
      name = "STATE",
      wrapped = (
        moduleName = "workerd-operator:rpc-binding",
        innerBindings = [
          ( name = "rpc", service = "erlang-rpc" ),
          (
            name = "meta",
            json = "{\"worker\":\"hello-custom-binding\",\"namespace\":\"default\",\"bindingType\":\"custom_kv\",\"bindingName\":\"STATE\",\"config\":{\"prefix\":\"compose:\"}}",
          ),
        ],
      ),
    ),
  ],
  tails = ["operator-tail"],
);

const healthWorker :Workerd.Worker = (
  modules = [
    ( name = "health.js", esModule = embed "/etc/workerd/health-worker.js" ),
  ],
  compatibilityDate = "2026-10-01",
);

const tailWorker :Workerd.Worker = (
  modules = [
    ( name = "tail.js", esModule = embed "/etc/workerd/tail-worker.js" ),
  ],
  compatibilityDate = "2026-10-01",
  bindings = [
    ( name = "ERLANG_RPC", service = "erlang-rpc" ),
    ( name = "WORKER_NAME", text = "hello-custom-binding" ),
  ],
);
