// Package app wires flags, environment variables, controller-runtime manager,
// Erlang TCP RPC client, and all workerd-operator reconcilers.
package app

import (
	"flag"
	"os"
	"strconv"
	"strings"
	"time"

	"k8s.io/apimachinery/pkg/runtime"
	utilruntime "k8s.io/apimachinery/pkg/util/runtime"
	clientgoscheme "k8s.io/client-go/kubernetes/scheme"
	ctrl "sigs.k8s.io/controller-runtime"
	"sigs.k8s.io/controller-runtime/pkg/cache"
	"sigs.k8s.io/controller-runtime/pkg/healthz"
	"sigs.k8s.io/controller-runtime/pkg/log/zap"
	metricsserver "sigs.k8s.io/controller-runtime/pkg/metrics/server"

	"github.com/ifharry/workerd-operator/operator/api/v1alpha1"
	"github.com/ifharry/workerd-operator/operator/internal/controller"
	"github.com/ifharry/workerd-operator/operator/pkg/rpcclient"
)

var (
	scheme   = runtime.NewScheme()
	setupLog = ctrl.Log.WithName("setup")
)

func init() {
	utilruntime.Must(clientgoscheme.AddToScheme(scheme))
	utilruntime.Must(v1alpha1.AddToScheme(scheme))
}

func envOrDefault(key, def string) string {
	if v := strings.TrimSpace(os.Getenv(key)); v != "" {
		return v
	}
	return def
}

func envUint32OrDefault(key string, def uint32) uint32 {
	if v := strings.TrimSpace(os.Getenv(key)); v != "" {
		if parsed, err := strconv.ParseUint(v, 10, 32); err == nil {
			return uint32(parsed)
		}
	}
	return def
}

// Run parses CLI flags/env vars and starts the workerd-operator controller manager.
func Run() {
	var (
		metricsAddr        string
		probeAddr          string
		enableLeaderElect  bool
		operatorNamespace  string
		workersNamespace   string
		workerdImage       string
		rpcTCPAddr         string
		rpcHTTPAddr        string
		rpcAuthToken       string
		publicBaseURL      string
		publicDomain           string
		clusterDomain          string
		shutdownDelayMs        uint
		popID                  string
		popRegion              string
		federationSyncSec      uint
		autoscalerPollSec      uint
	)

	flag.StringVar(&metricsAddr, "metrics-bind-address", envOrDefault("METRICS_BIND_ADDRESS", "0"),
		"The address the metrics endpoint binds to (set '0' to disable).")
	flag.StringVar(&probeAddr, "health-probe-bind-address", envOrDefault("HEALTH_PROBE_BIND_ADDRESS", ":8082"),
		"The address the /healthz and /readyz probe endpoint binds to.")
	flag.BoolVar(&enableLeaderElect, "leader-elect", false,
		"Enable leader election for controller manager.")
	flag.StringVar(&operatorNamespace, "operator-namespace", envOrDefault("OPERATOR_NAMESPACE", controller.DefaultOperatorNamespace),
		"Namespace where operator control-plane resources and shared CustomBindings live.")
	flag.StringVar(&workersNamespace, "workers-namespace", envOrDefault("WORKERS_NAMESPACE", ""),
		"Optional namespace to restrict Worker watching (empty watches all namespaces).")
	flag.StringVar(&workerdImage, "workerd-image", envOrDefault("WORKERD_IMAGE", controller.DefaultWorkerdImage),
		"Default cloudflare/workerd container image for Worker pods.")
	flag.StringVar(&rpcTCPAddr, "rpc-addr", envOrDefault("RPC_TCP_ADDR", controller.DefaultRPCTCPAddress),
		"Erlang workerd_rpc TCP {packet, 4} JSON-RPC address (host:port).")
	flag.StringVar(&rpcHTTPAddr, "rpc-http-addr", envOrDefault("RPC_HTTP_ADDR", controller.DefaultRPCHTTPAddress),
		"Erlang workerd_rpc HTTP/1.1 bridge address (host:port) used by workerd ExternalServer bindings.")
	flag.StringVar(&rpcAuthToken, "rpc-auth-token", envOrDefault("RPC_AUTH_TOKEN", ""),
		"Optional shared token for authenticating with Erlang workerd_rpc.")
	flag.StringVar(&publicBaseURL, "public-base-url", envOrDefault("PUBLIC_BASE_URL", controller.DefaultPublicBaseURL),
		"Public base URL of workerd-api edge gateway (used for /w/<worker> publicURL).")
	flag.StringVar(&publicDomain, "public-domain", envOrDefault("PUBLIC_DOMAIN", ""),
		"Optional wildcard domain for host-based Worker routing (e.g. workers.example.com).")
	flag.StringVar(&clusterDomain, "cluster-domain", envOrDefault("CLUSTER_DOMAIN", controller.DefaultClusterDomain),
		"Kubernetes cluster DNS suffix.")
	flag.UintVar(&shutdownDelayMs, "shutdown-delay-ms", uint(envUint32OrDefault("WORKERD_SHUTDOWN_DELAY_MS", controller.DefaultShutdownDelayMs)),
		"Graceful shutdown delay (ms) passed to workerd pods via config.capnp and WORKERD_SHUTDOWN_DELAY_MS.")
	flag.StringVar(&popID, "pop-id", envOrDefault("POP_ID", ""),
		"Optional Point of Presence (POP) identifier for multi-POP federation and POP-scoped leader election.")
	flag.StringVar(&popRegion, "pop-region", envOrDefault("POP_REGION", ""),
		"Optional POP region label (e.g. us-east).")
	flag.UintVar(&federationSyncSec, "federation-sync-interval", uint(envUint32OrDefault("FEDERATION_SYNC_INTERVAL_SEC", 5)),
		"Interval (seconds) for polling Erlang RPC for replicated multi-POP Worker versions.")
	flag.UintVar(&autoscalerPollSec, "autoscaler-poll-interval", uint(envUint32OrDefault("AUTOSCALER_POLL_INTERVAL_SEC", 5)),
		"Interval (seconds) for polling Erlang RPC isolate concurrency scaling status.")

	opts := zap.Options{Development: false}
	opts.BindFlags(flag.CommandLine)
	flag.Parse()

	ctrl.SetLogger(zap.New(zap.UseFlagOptions(&opts)))

	opCfg := controller.OperatorConfig{
		OperatorNamespace:      operatorNamespace,
		WorkersNamespace:       workersNamespace,
		WorkerdImage:           workerdImage,
		RPCTCPAddress:          rpcTCPAddr,
		RPCHTTPAddress:         rpcHTTPAddr,
		RPCAuthToken:           rpcAuthToken,
		PublicBaseURL:          publicBaseURL,
		PublicDomain:           publicDomain,
		ShutdownDelayMs:        uint32(shutdownDelayMs),
		ClusterDomain:          clusterDomain,
		POPID:                  popID,
		POPRegion:              popRegion,
		FederationSyncInterval: time.Duration(federationSyncSec) * time.Second,
		AutoscalerPollInterval: time.Duration(autoscalerPollSec) * time.Second,
	}.WithDefaults()

	leaderElectionID := "workerd-operator-leader"
	if opCfg.POPID != "" {
		leaderElectionID = "workerd-operator-" + strings.ToLower(opCfg.POPID) + "-leader"
	}

	mgrOpts := ctrl.Options{
		Scheme: scheme,
		Metrics: metricsserver.Options{
			BindAddress: metricsAddr,
		},
		HealthProbeBindAddress:  probeAddr,
		LeaderElection:          enableLeaderElect,
		LeaderElectionID:        leaderElectionID,
		LeaderElectionNamespace: opCfg.OperatorNamespace,
	}

	if opCfg.WorkersNamespace != "" {
		nsMap := map[string]cache.Config{
			opCfg.WorkersNamespace:  {},
			opCfg.OperatorNamespace: {},
		}
		mgrOpts.Cache = cache.Options{DefaultNamespaces: nsMap}
	}

	mgr, err := ctrl.NewManager(ctrl.GetConfigOrDie(), mgrOpts)
	if err != nil {
		setupLog.Error(err, "unable to create controller manager")
		os.Exit(1)
	}

	var rpcClient rpcclient.Client
	if opCfg.RPCTCPAddress != "" {
		tcpClient := rpcclient.NewTCPClient(rpcclient.Options{
			Address:   opCfg.RPCTCPAddress,
			AuthToken: opCfg.RPCAuthToken,
		})
		defer tcpClient.Close()
		rpcClient = tcpClient
	}

	if err := (&controller.WorkerReconciler{
		Client:    mgr.GetClient(),
		Scheme:    mgr.GetScheme(),
		Config:    opCfg,
		RPCClient: rpcClient,
	}).SetupWithManager(mgr); err != nil {
		setupLog.Error(err, "unable to create Worker controller")
		os.Exit(1)
	}

	if err := (&controller.CustomBindingReconciler{
		Client:    mgr.GetClient(),
		Scheme:    mgr.GetScheme(),
		Config:    opCfg,
		RPCClient: rpcClient,
	}).SetupWithManager(mgr); err != nil {
		setupLog.Error(err, "unable to create CustomBinding controller")
		os.Exit(1)
	}

	if err := (&controller.WorkerdClusterReconciler{
		Client:    mgr.GetClient(),
		Scheme:    mgr.GetScheme(),
		Config:    opCfg,
		RPCClient: rpcClient,
	}).SetupWithManager(mgr); err != nil {
		setupLog.Error(err, "unable to create WorkerdCluster controller")
		os.Exit(1)
	}

	if rpcClient != nil {
		if err := mgr.Add(&controller.FederationSync{
			Client:    mgr.GetClient(),
			Config:    opCfg,
			RPCClient: rpcClient,
		}); err != nil {
			setupLog.Error(err, "unable to register FederationSync runnable")
			os.Exit(1)
		}
		if err := mgr.Add(&controller.IsolateAutoscaler{
			Client:       mgr.GetClient(),
			Config:       opCfg,
			RPCClient:    rpcClient,
			PollInterval: opCfg.AutoscalerPollInterval,
		}); err != nil {
			setupLog.Error(err, "unable to register IsolateAutoscaler runnable")
			os.Exit(1)
		}
	}

	if err := mgr.AddHealthzCheck("healthz", healthz.Ping); err != nil {
		setupLog.Error(err, "unable to set up healthz check")
		os.Exit(1)
	}
	if err := mgr.AddReadyzCheck("readyz", healthz.Ping); err != nil {
		setupLog.Error(err, "unable to set up readyz check")
		os.Exit(1)
	}

	setupLog.Info("starting workerd-operator manager",
		"operatorNamespace", opCfg.OperatorNamespace,
		"workersNamespace", opCfg.WorkersNamespace,
		"workerdImage", opCfg.WorkerdImage,
		"rpcTcpAddr", opCfg.RPCTCPAddress,
		"rpcHttpAddr", opCfg.RPCHTTPAddress,
	)

	if err := mgr.Start(ctrl.SetupSignalHandler()); err != nil {
		setupLog.Error(err, "problem running controller manager")
		os.Exit(1)
	}
}
