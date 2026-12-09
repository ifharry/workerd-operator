package main

import (
	"context"
	"log"
	"net/http"
	"os/signal"
	"strings"
	"syscall"
	"time"

	"github.com/ifharry/workerd-operator/api/internal/anycast"
)

func main() {
	cfg, err := anycast.LoadConfigFromEnv()
	if err != nil {
		log.Fatalf("invalid anycast-router configuration: %v", err)
	}

	router, err := anycast.NewRouter(cfg)
	if err != nil {
		log.Fatalf("failed to initialize anycast-router: %v", err)
	}

	ctx, stop := signal.NotifyContext(context.Background(), syscall.SIGINT, syscall.SIGTERM)
	defer stop()

	router.Start(ctx)

	httpSrv := &http.Server{
		Addr:              cfg.ListenAddr,
		Handler:           router,
		ReadHeaderTimeout: 15 * time.Second,
	}

	go func() {
		popNames := make([]string, 0, len(cfg.POPs))
		for _, p := range cfg.POPs {
			popNames = append(popNames, p.POPID+"("+p.Region+"/"+p.Role+")")
		}
		log.Printf("anycast-router listening on %s (domain=%s, vips=%s, pops=[%s])",
			cfg.ListenAddr, cfg.Domain, strings.Join(cfg.VIPs, ","), strings.Join(popNames, ", "))
		if err := httpSrv.ListenAndServe(); err != nil && err != http.ErrServerClosed {
			log.Fatalf("anycast-router server error: %v", err)
		}
	}()

	<-ctx.Done()
	log.Printf("shutting down anycast-router...")
	shutdownCtx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()
	if err := httpSrv.Shutdown(shutdownCtx); err != nil {
		log.Printf("anycast-router shutdown error: %v", err)
	}
}
