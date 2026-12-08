package main

import (
	"context"
	"fmt"
	"log"
	"net/http"
	"os/signal"
	"syscall"
	"time"

	"github.com/ifharry/workerd-operator/api/internal/config"
	"github.com/ifharry/workerd-operator/api/internal/rpcclient"
	"github.com/ifharry/workerd-operator/api/internal/server"
	"github.com/ifharry/workerd-operator/api/internal/store"
)

func main() {
	cfg := config.LoadFromEnv()

	rpc := rpcclient.New(cfg.RPCTCPAddr, cfg.RPCHTTPURL, cfg.RPCAuthToken)
	defer func() { _ = rpc.Close() }()

	var (
		st  store.Store
		err error
	)
	switch cfg.BackendMode {
	case "k8s":
		st, err = store.NewK8sStore(cfg, rpc)
		if err != nil {
			log.Fatalf("failed to initialize k8s store: %v", err)
		}
	case "memory":
		st = store.NewMemoryStore(cfg, rpc)
	default:
		log.Fatalf("unsupported BACKEND_MODE %q (expected 'k8s' or 'memory')", cfg.BackendMode)
	}

	srv := server.New(cfg, st, rpc)
	httpSrv := &http.Server{
		Addr:              fmt.Sprintf(":%d", cfg.Port),
		Handler:           srv,
		ReadHeaderTimeout: 15 * time.Second,
	}

	ctx, stop := signal.NotifyContext(context.Background(), syscall.SIGINT, syscall.SIGTERM)
	defer stop()

	go func() {
		log.Printf("workerd-api listening on %s (backend=%s, account=%s, rpc_tcp=%q, rpc_http=%q, public_base=%s)",
			httpSrv.Addr, st.BackendMode(), cfg.AccountID, cfg.RPCTCPAddr, cfg.RPCHTTPURL, cfg.PublicBaseURL)
		if err := httpSrv.ListenAndServe(); err != nil && err != http.ErrServerClosed {
			log.Fatalf("http server error: %v", err)
		}
	}()

	<-ctx.Done()
	log.Printf("shutting down workerd-api...")
	shutdownCtx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()
	if err := httpSrv.Shutdown(shutdownCtx); err != nil {
		log.Printf("shutdown error: %v", err)
	}
}
