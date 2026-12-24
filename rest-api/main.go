package main

import (
	"errors"
	"fmt"
	"log"
	"net/http"
	"os"
	"os/signal"
	"strings"
	"syscall"
	"time"

	"backupgram/config"
	"backupgram/handlers"
	"backupgram/jobs"
	"backupgram/server"
	"backupgram/supervisor"
)

func resolveToken() (string, error) {
	if f := os.Getenv("REST_API_TOKEN_FILE"); f != "" {
		b, err := os.ReadFile(f)
		if err != nil {
			return "", fmt.Errorf("REST_API_TOKEN_FILE set but unreadable: %w", err)
		}
		return strings.TrimSpace(string(b)), nil
	}
	return os.Getenv("REST_API_TOKEN"), nil
}

func getenvOr(k, def string) string {
	if v := os.Getenv(k); v != "" {
		return v
	}
	return def
}

func gocronBin() string { return getenvOr("GOCRON_BIN", "/usr/local/bin/go-cron") }

func gocronArgs(schedule string, initialRun bool) []string {
	args := []string{"-s", schedule, "-p", getenvOr("HEALTHCHECK_PORT", "8080")}
	if initialRun && os.Getenv("BACKUP_ON_START") == "TRUE" {
		args = append(args, "-i")
	}
	return append(args, "--", "/backup.sh")
}

// modes says which route groups to serve, and the REST API's token.
type modes struct {
	rest, metrics bool
	token         string
}

// startup reads REST_API_ENABLE / METRICS_ENABLE. A token is required only for the REST API.
func startup() (modes, error) {
	m := modes{
		rest:    os.Getenv("REST_API_ENABLE") == "TRUE",
		metrics: os.Getenv("METRICS_ENABLE") == "TRUE",
	}
	if !m.rest && !m.metrics {
		return modes{}, errors.New("neither REST_API_ENABLE nor METRICS_ENABLE is TRUE; nothing to do")
	}
	if !m.rest {
		return m, nil
	}
	token, err := resolveToken()
	if err != nil {
		return modes{}, err
	}
	if token == "" {
		return modes{}, errors.New("REST_API_ENABLE=TRUE requires REST_API_TOKEN or REST_API_TOKEN_FILE")
	}
	m.token = token
	return m, nil
}

// newHTTPServer bounds how long a client may take to send a request, and an idle
// connection. There is no write timeout: a backup download may take hours.
func newHTTPServer(addr string, h http.Handler) *http.Server {
	return &http.Server{
		Addr:              addr,
		Handler:           h,
		ReadHeaderTimeout: 10 * time.Second,
		ReadTimeout:       30 * time.Second,
		IdleTimeout:       2 * time.Minute,
	}
}

// printOverrides is `backupgram-api overrides`: the scripts read the saved API settings
// through it. Names it ignored go to stderr, quoted: they come from a file others may write.
func printOverrides() int {
	ignored, err := config.WriteOverrides(os.Stdout)
	if err != nil {
		fmt.Fprintf(os.Stderr, "⚠️ could not read the saved API settings: %v\n", err)
		return 1
	}
	for _, key := range ignored {
		fmt.Fprintf(os.Stderr, "⚠️ saved API setting %q ignored: the API does not accept it. The container's own setting is used.\n", key)
	}
	return 0
}

// startSchedule is the schedule at startup. The saved overrides count only while the REST
// API is on, as in scripts/lib/overrides.sh.
func startSchedule(rest bool) string {
	schedule := os.Getenv("SCHEDULE")
	if rest {
		schedule = config.Get("SCHEDULE")
	}
	if schedule == "" {
		return "@daily"
	}
	return schedule
}

// checkOverrides cleans up the saved overrides at startup and logs those not in use.
func checkOverrides() {
	dropped, err := config.DropBlockedOverrides()
	if err != nil {
		log.Printf("⚠️ could not check the saved API overrides: %v", err)
	} else if len(dropped) > 0 {
		log.Printf("⚠️ dropped saved API overrides that can no longer be set over the API: %q (set them in the container's environment)", dropped)
	}

	if _, ignored, err := config.SavedOverrides(); err == nil && len(ignored) > 0 {
		log.Printf("⚠️ saved API overrides hold values the API does not accept, ignored: %q (PATCH or DELETE them)", ignored)
	}
}

func main() {
	if len(os.Args) == 2 && os.Args[1] == "overrides" {
		os.Exit(printOverrides())
	}

	m, err := startup()
	if err != nil {
		log.Fatal(err)
	}

	if m.rest {
		checkOverrides()
	}

	sup := supervisor.NewSupervisor(gocronBin(), gocronArgs(startSchedule(m.rest), true))
	if err := sup.Start(); err != nil {
		log.Fatalf("failed to start scheduler: %v", err)
	}

	h := &handlers.Handlers{
		BackupDir:       getenvOr("BACKUP_DIR", "/backups"),
		Jobs:            jobs.NewJobManager(jobs.DefaultRunner),
		RestartSchedule: func(newSchedule string) error { return sup.Restart(gocronArgs(newSchedule, false)) },
	}

	srv := newHTTPServer(":"+getenvOr("REST_API_PORT", "8081"), server.Router(server.Options{Token: m.token, REST: m.rest, Metrics: m.metrics}, h))

	go func() {
		log.Printf("backupgram-api listening on %s (rest=%t, metrics=%t)", srv.Addr, m.rest, m.metrics)
		if err := srv.ListenAndServe(); err != nil && err != http.ErrServerClosed {
			log.Fatalf("server error: %v", err)
		}
	}()

	sigs := make(chan os.Signal, 1)
	signal.Notify(sigs, syscall.SIGTERM, syscall.SIGINT)
	<-sigs
	log.Println("shutting down...")
	sup.Stop()
	_ = srv.Close()
}
