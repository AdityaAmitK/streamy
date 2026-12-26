package main

import (
	"context"
	"errors"
	"log"
	"net/http"
	"os/signal"
	"sync"
	"syscall"
	"time"

	"streamy/backend/internal/config"
	"streamy/backend/internal/push"
	"streamy/backend/internal/server"
	"streamy/backend/internal/store"
)

func main() {
	if err := run(); err != nil {
		log.Fatal(err)
	}
}

func run() error {
	cfg := config.Load()
	db, err := store.Open(cfg.DBPath)
	if err != nil {
		return err
	}
	defer db.DB.Close()

	sender, err := push.New(cfg, db)
	if err != nil {
		return err
	}
	app := server.New(cfg, db)
	httpServer := &http.Server{
		Addr: cfg.Addr, Handler: app.Handler(), ReadHeaderTimeout: 5 * time.Second, ReadTimeout: 15 * time.Second,
		WriteTimeout: 30 * time.Second, IdleTimeout: 60 * time.Second,
	}

	ctx, stop := signal.NotifyContext(context.Background(), syscall.SIGINT, syscall.SIGTERM)
	defer stop()
	var workers sync.WaitGroup
	if sender.Enabled() {
		wake := make(chan struct{}, 1)
		db.Push = func() {
			select {
			case wake <- struct{}{}:
			default:
			}
		}
		workers.Add(2)
		go func() { defer workers.Done(); sender.Run(ctx, wake) }()
		go func() { defer workers.Done(); sender.RunRemote(ctx) }()
	}
	workers.Add(1)
	go func() { defer workers.Done(); clean(ctx, db) }()

	httpServer.RegisterOnShutdown(app.CloseRealtime)
	listen := make(chan error, 1)
	go func() {
		log.Printf("Streamy API listening on %s", cfg.Addr)
		listen <- httpServer.ListenAndServe()
	}()

	select {
	case err = <-listen:
		stop()
	case <-ctx.Done():
		stop()
		shutdownCtx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
		err = httpServer.Shutdown(shutdownCtx)
		cancel()
		if err != nil {
			_ = httpServer.Close()
		}
	}
	app.CloseRealtime()
	workers.Wait()
	if errors.Is(err, http.ErrServerClosed) {
		return nil
	}
	return err
}

func clean(ctx context.Context, db *store.Store) {
	relay := time.NewTicker(time.Hour)
	play := time.NewTicker(10 * time.Minute)
	parties := time.NewTicker(30 * time.Second)
	defer relay.Stop()
	defer play.Stop()
	defer parties.Stop()
	prune := func(name string, fn func(context.Context) error) {
		if err := fn(ctx); err != nil && ctx.Err() == nil {
			log.Printf("%s cleanup: %v", name, err)
		}
	}
	for {
		select {
		case <-relay.C:
			prune("relay", db.PruneRelay)
		case <-play.C:
			prune("play", db.PrunePlay)
		case <-parties.C:
			prune("watch party", db.PruneParties)
		case <-ctx.Done():
			return
		}
	}
}
