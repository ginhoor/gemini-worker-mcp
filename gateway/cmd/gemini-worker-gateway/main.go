package main

import (
	"context"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"os"
	"os/signal"
	"path/filepath"
	"strings"
	"syscall"
	"time"

	"github.com/ginhoor/gemini-worker-mcp/gateway/internal/config"
	"github.com/ginhoor/gemini-worker-mcp/gateway/internal/keystore"
	"github.com/ginhoor/gemini-worker-mcp/gateway/internal/server"
)

type multiStringFlag []string

func (m *multiStringFlag) String() string { return strings.Join(*m, ",") }
func (m *multiStringFlag) Set(v string) error {
	*m = append(*m, v)
	return nil
}

func main() {
	// Ensure restrictive default umask for runtime files (0600/0700).
	syscall.Umask(0o077)
	os.Exit(run(os.Args[1:]))
}

func run(args []string) int {
	if len(args) == 0 || args[0] == "-h" || args[0] == "--help" || args[0] == "help" {
		printUsage()
		return 0
	}

	switch args[0] {
	case "version", "--version", "-v":
		fmt.Println(config.DefaultVersion)
		return 0
	case "serve":
		return runServe(args[1:])
	case "key", "api-key":
		return runKeyCLI(args[1:])
	case "job", "jobs":
		return runJobCLI(args[1:])
	case "check", "--check":
		return runSelfCheck()
	default:
		fmt.Fprintf(os.Stderr, "Unknown command %q.\n\n", args[0])
		printUsage()
		return 2
	}
}

func printUsage() {
	fmt.Printf(`gemini-worker-gateway %s — Pure Go Loopback/Tailnet-Only P2 HTTP API Gateway

Usage:
  gemini-worker-gateway serve [flags]
    --host 127.0.0.1|::1       Loopback bind address (default 127.0.0.1; non-loopback is hard-rejected)
    --port N                   TCP port (default 18489; 0 for ephemeral port)
    --data-dir DIR             Gemini Worker data directory (default $GEMINI_WORKER_DATA_DIR or ~/Library/Application Support/Gemini Worker)
    --config PATH              Optional settings.json path
    --flow-home DIR            Optional Google Flow Worker home (default $GOOGLE_FLOW_WORKER_HOME or ~/Library/Application Support/Google Flow Worker)
    --flow-sock PATH           Optional Google Flow UDS socket path (default $GOOGLE_FLOW_WORKER_SOCK or <flow-home>/worker.sock)
    --flow-bin PATH            Optional explicit path to google-flow-mcp binary
    --orca-bin PATH            Optional explicit path to orca CLI binary for async job callbacks (default $ORCA_CLI_COMMAND or auto-detect)
    --trust-proxy              Trust rightmost valid X-Forwarded-For IP ONLY when peer is loopback (for Tailscale Serve)
    --tailscale off|serve      Tailscale exposure mode (only 'off' or tailnet-only 'serve'; 'funnel' is hard-rejected)
    --allow-origin ORIGIN      Allowed CORS origin (repeatable; empty blocks cross-origin requests)
    --wait-timeout DURATION    Sync wait timeout (default 300s, max 900s)
    --keepalive-interval DUR   SSE keepalive comment interval (default 12s)
    --shutdown-timeout DUR     Graceful SIGTERM drain timeout (default 15s)
    --fail2ban-window DUR      Fail2Ban sliding failure window (default 5m)
    --fail2ban-max-failures N  Fail2Ban failure threshold per window (default 5)
    --fail2ban-ban-duration D  Fail2Ban IP ban duration (default 15m)
    --fail2ban-max-entries N   Fail2Ban bounded entry cap (default 4096)
    --fail2ban-trusted-cidr C  Additional trusted CIDR exempted from Fail2Ban (repeatable/comma-separated; loopback 127.0.0.0/8,::1/128 always exempted)
    --fail2ban-auth-missing-max-failures N
                               Optional Fail2Ban threshold for missing Authorization headers on non-exempt paths (default 0 = off)

  gemini-worker-gateway key <create|list|revoke|rotate> [flags]
    create [--data-dir DIR] [--key-id ID] [--label NAME] [--scopes s1,s2] [--cidr c1,c2]
           [--rpm N] [--max-concurrent N] [--daily-quota N] [--daily-media-quota N] [--require-callback] [--ttl 30d]
    list   [--data-dir DIR]
    revoke [--data-dir DIR] <key_id>
    rotate [--data-dir DIR] [--re-enable] <key_id>

  gemini-worker-gateway job <submit|status|list|followup|cancel|answer|recover> [flags]
    submit   [--mode task|chat] [--project DIR] [--prompt TEXT|--prompt-file PATH] [--model M] [--thinking L]
             [--request-id ID] [--timeout N] [--dry-run] [--no-callback] [--callback-bot NAME|--callback-to TARGET]
             [--callback-chat ID|new|--callback-item N] [--callback-type T] [--callback-subject S]
    status   <job_id> [--wait N]
    list     [--state S] [--limit N] [--all]
    followup <job_id> [--prompt TEXT|--prompt-file PATH] [--request-id ID] [--timeout N] [--dry-run] [--no-callback] [callback flags]
    cancel   <job_id> [--force]
    answer   <job_id> [--choice N|--text TEXT|--dismiss] [--expected-question-sha256 HASH] [--wait N]
    recover  <job_id> [--current-only] [--wait N]
    Common flags: [--base-url http://127.0.0.1:18489] [--key-file ~/.config/gemini-worker/local-gateway.key] [--pretty]

  gemini-worker-gateway check
  gemini-worker-gateway version
`, config.DefaultVersion)
}

func parseServeOptions(args []string) (config.Options, int) {
	if err := config.ValidateRawCLIArgs(args); err != nil {
		fmt.Fprintf(os.Stderr, "Error: %v\n", err)
		return config.Options{}, 1
	}

	opts := config.DefaultOptions()
	fs := flag.NewFlagSet("serve", flag.ContinueOnError)
	fs.SetOutput(os.Stderr)

	var (
		origins           multiStringFlag
		waitTimeoutStr    string
		keepaliveStr      string
		keepaliveSec      float64
		shutdownStr       string
		f2bWindowStr      string
		f2bMaxFailures    int
		f2bBanDurationStr string
		f2bMaxEntries     int
		f2bTrustedCIDRs   multiStringFlag
		f2bAuthMissingMax int
	)

	fs.StringVar(&opts.Host, "host", opts.Host, "Loopback bind host (127.0.0.1 or ::1)")
	fs.IntVar(&opts.Port, "port", opts.Port, "TCP listen port")
	fs.StringVar(&opts.DataDir, "data-dir", opts.DataDir, "Gemini Worker data directory")
	fs.StringVar(&opts.ConfigPath, "config", "", "Optional settings.json path")
	fs.StringVar(&opts.FlowHomeDir, "flow-home", opts.FlowHomeDir, "Google Flow Worker runtime home")
	fs.StringVar(&opts.FlowSocketPath, "flow-sock", opts.FlowSocketPath, "Google Flow Worker UDS socket path")
	fs.StringVar(&opts.FlowBinPath, "flow-bin", "", "Optional path to google-flow-mcp executable")
	fs.StringVar(&opts.OrcaBinPath, "orca-bin", "", "Optional path to orca CLI executable for callbacks")
	fs.BoolVar(&opts.TrustProxy, "trust-proxy", false, "Trust rightmost X-Forwarded-For from loopback peer")
	fs.StringVar(&opts.TailscaleMode, "tailscale", "", "Tailscale mode (off or serve only; funnel is rejected)")
	fs.Var(&origins, "allow-origin", "Allowed CORS origin (repeatable)")
	fs.StringVar(&waitTimeoutStr, "wait-timeout", opts.WaitTimeout.String(), "Sync wait timeout")
	fs.StringVar(&keepaliveStr, "keepalive-interval", opts.KeepaliveInterval.String(), "SSE keepalive interval")
	fs.Float64Var(&keepaliveSec, "keepalive-seconds", 0, "Alias for keepalive-interval in seconds")
	fs.StringVar(&shutdownStr, "shutdown-timeout", opts.ShutdownTimeout.String(), "Graceful shutdown timeout")
	fs.StringVar(&f2bWindowStr, "fail2ban-window", opts.Fail2BanWindow.String(), "Fail2Ban failure window")
	fs.IntVar(&f2bMaxFailures, "fail2ban-max-failures", opts.Fail2BanMaxFailures, "Fail2Ban max failures per window")
	fs.StringVar(&f2bBanDurationStr, "fail2ban-ban-duration", opts.Fail2BanBanDuration.String(), "Fail2Ban ban duration")
	fs.IntVar(&f2bMaxEntries, "fail2ban-max-entries", opts.Fail2BanMaxEntries, "Fail2Ban max tracked entries")
	fs.Var(&f2bTrustedCIDRs, "fail2ban-trusted-cidr", "Additional trusted CIDR exempted from Fail2Ban (repeatable or comma-separated)")
	fs.Var(&f2bTrustedCIDRs, "fail2ban-trusted-cidrs", "Alias for --fail2ban-trusted-cidr")
	fs.IntVar(&f2bAuthMissingMax, "fail2ban-auth-missing-max-failures", opts.Fail2BanAuthMissingMaxFailures, "Optional Fail2Ban threshold for missing Authorization headers (0 = off)")

	if err := fs.Parse(args); err != nil {
		return config.Options{}, 2
	}
	if fs.NArg() > 0 {
		fmt.Fprintf(os.Stderr, "Unexpected positional arguments: %v\n", fs.Args())
		return config.Options{}, 2
	}

	visited := make(map[string]bool)
	fs.Visit(func(f *flag.Flag) {
		visited[f.Name] = true
	})

	resolvedDataDir := config.ResolveDataDir(opts.DataDir)
	resolvedConfigPath := config.ResolveConfigPath(opts.ConfigPath, resolvedDataDir)
	if err := opts.ApplyConfigFile(resolvedConfigPath); err != nil {
		fmt.Fprintf(os.Stderr, "Error: %v\n", err)
		return config.Options{}, 1
	}

	if waitTimeoutStr != "" {
		d, err := parseFlexibleDuration(waitTimeoutStr)
		if err != nil || d <= 0 {
			fmt.Fprintf(os.Stderr, "Invalid --wait-timeout %q\n", waitTimeoutStr)
			return config.Options{}, 2
		}
		opts.WaitTimeout = d
	}
	if keepaliveSec > 0 {
		opts.KeepaliveInterval = time.Duration(keepaliveSec * float64(time.Second))
	} else if keepaliveStr != "" {
		d, err := parseFlexibleDuration(keepaliveStr)
		if err != nil || d <= 0 {
			fmt.Fprintf(os.Stderr, "Invalid --keepalive-interval %q\n", keepaliveStr)
			return config.Options{}, 2
		}
		opts.KeepaliveInterval = d
	}
	if shutdownStr != "" {
		d, err := parseFlexibleDuration(shutdownStr)
		if err != nil || d <= 0 {
			fmt.Fprintf(os.Stderr, "Invalid --shutdown-timeout %q\n", shutdownStr)
			return config.Options{}, 2
		}
		opts.ShutdownTimeout = d
	}
	if visited["fail2ban-window"] {
		d, err := parseFlexibleDuration(f2bWindowStr)
		if err != nil || d <= 0 {
			fmt.Fprintf(os.Stderr, "Invalid --fail2ban-window %q\n", f2bWindowStr)
			return config.Options{}, 2
		}
		opts.Fail2BanWindow = d
	}
	if visited["fail2ban-max-failures"] {
		if f2bMaxFailures <= 0 {
			fmt.Fprintf(os.Stderr, "Invalid --fail2ban-max-failures %d (must be > 0)\n", f2bMaxFailures)
			return config.Options{}, 2
		}
		opts.Fail2BanMaxFailures = f2bMaxFailures
	}
	if visited["fail2ban-ban-duration"] {
		d, err := parseFlexibleDuration(f2bBanDurationStr)
		if err != nil || d <= 0 {
			fmt.Fprintf(os.Stderr, "Invalid --fail2ban-ban-duration %q\n", f2bBanDurationStr)
			return config.Options{}, 2
		}
		opts.Fail2BanBanDuration = d
	}
	if visited["fail2ban-max-entries"] {
		if f2bMaxEntries <= 0 {
			fmt.Fprintf(os.Stderr, "Invalid --fail2ban-max-entries %d (must be > 0)\n", f2bMaxEntries)
			return config.Options{}, 2
		}
		opts.Fail2BanMaxEntries = f2bMaxEntries
	}
	if visited["fail2ban-trusted-cidr"] || visited["fail2ban-trusted-cidrs"] {
		opts.Fail2BanTrustedCIDRs = append([]string(nil), f2bTrustedCIDRs...)
	}
	if visited["fail2ban-auth-missing-max-failures"] {
		if f2bAuthMissingMax < 0 {
			fmt.Fprintf(os.Stderr, "Invalid --fail2ban-auth-missing-max-failures %d (must be >= 0)\n", f2bAuthMissingMax)
			return config.Options{}, 2
		}
		opts.Fail2BanAuthMissingMaxFailures = f2bAuthMissingMax
	}
	for _, o := range origins {
		if trimmed := strings.TrimSpace(o); trimmed != "" {
			opts.AllowedOrigins[trimmed] = struct{}{}
		}
	}

	if err := opts.ValidateAndNormalize(); err != nil {
		fmt.Fprintf(os.Stderr, "Error: %v\n", err)
		return config.Options{}, 1
	}
	return opts, 0
}

func runServe(args []string) int {
	opts, errCode := parseServeOptions(args)
	if errCode != 0 {
		return errCode
	}

	srv, err := server.New(opts)
	if err != nil {
		fmt.Fprintf(os.Stderr, "Error: %v\n", err)
		return 1
	}
	if err := srv.Start(); err != nil {
		_ = srv.Close()
		fmt.Fprintf(os.Stderr, "Error: %v\n", err)
		return 1
	}

	startupJSON, _ := json.Marshal(map[string]any{
		"listening":         true,
		"host":              srv.Host(),
		"port":              srv.BoundPort(),
		"loopback_only":     true,
		"trust_proxy":       opts.TrustProxy,
		"tailscale_mode":    opts.TailscaleMode,
		"version":           opts.Version,
		"keepalive_seconds": opts.KeepaliveInterval.Seconds(),
		"wait_timeout_sec":  opts.WaitTimeout.Seconds(),
	})
	fmt.Fprintln(os.Stderr, string(startupJSON))

	sigCh := make(chan os.Signal, 2)
	signal.Notify(sigCh, syscall.SIGTERM, syscall.SIGINT)
	<-sigCh

	ctx, cancel := context.WithTimeout(context.Background(), opts.ShutdownTimeout)
	defer cancel()
	if err := srv.Shutdown(ctx); err != nil {
		fmt.Fprintf(os.Stderr, "Shutdown error: %v\n", err)
		return 1
	}
	return 0
}

func runKeyCLI(args []string) int {
	if len(args) == 0 {
		fmt.Fprintln(os.Stderr, "Usage: gemini-worker-gateway key <create|list|revoke|rotate> [flags]")
		return 2
	}
	sub := args[0]
	subArgs := args[1:]

	switch sub {
	case "create":
		fs := flag.NewFlagSet("key create", flag.ContinueOnError)
		fs.SetOutput(os.Stderr)
		var (
			dataDir    string
			keyID      string
			label      string
			scopes     multiStringFlag
			cidrs      multiStringFlag
			rpm        int
			maxConc    int
			dailyJob        int
			dailyMedia      int
			requireCallback bool
			ttlStr          string
		)
		fs.StringVar(&dataDir, "data-dir", "", "Gemini Worker data directory")
		fs.StringVar(&keyID, "key-id", "", "Key identifier (2-24 lowercase alnum/hyphen)")
		fs.StringVar(&keyID, "id", "", "Alias for --key-id")
		fs.StringVar(&label, "label", "", "Human label for key")
		fs.StringVar(&label, "name", "", "Alias for --label")
		fs.Var(&scopes, "scopes", "Comma-separated scopes (chat,images,videos,media,jobs,local_jobs,jobs:admin,jobs:read,usage:read,read)")
		fs.Var(&scopes, "scope", "Alias for --scopes")
		fs.Var(&cidrs, "cidr", "Allowed CIDRs (comma-separated or repeatable)")
		fs.Var(&cidrs, "allowed-cidrs", "Alias for --cidr")
		fs.IntVar(&rpm, "rpm", keystore.DefaultRPMLimit, "Requests per minute limit")
		fs.IntVar(&maxConc, "max-concurrent", keystore.DefaultMaxConcurrentJob, "Max concurrent active jobs")
		fs.IntVar(&dailyJob, "daily-quota", keystore.DefaultDailyJobQuota, "Daily total job quota (UTC)")
		fs.IntVar(&dailyMedia, "daily-media-quota", keystore.DefaultDailyMediaQuota, "Daily media generation quota (UTC)")
		fs.BoolVar(&requireCallback, "require-callback", false, "Require explicit/inherited callback or no_callback=true on /v1/jobs and followup")
		fs.StringVar(&ttlStr, "ttl", "", "Optional key TTL (e.g. 24h, 30d)")
		if err := fs.Parse(subArgs); err != nil {
			return 2
		}

		var expiresAt *float64
		if strings.TrimSpace(ttlStr) != "" {
			d, err := keystore.ParseTTL(ttlStr)
			if err != nil {
				fmt.Fprintf(os.Stderr, "Error: %v\n", err)
				return 1
			}
			ts := float64(time.Now().Add(d).UnixNano()) / 1e9
			expiresAt = &ts
		}

		st := keystore.NewStore(config.ResolveDataDir(dataDir))
		dm := dailyMedia
		minted, err := st.CreateKey(keystore.CreateOptions{
			KeyID:             keyID,
			Label:             label,
			Scopes:            scopes,
			AllowedCIDRs:      cidrs,
			RPMLimit:          rpm,
			MaxConcurrentJobs: maxConc,
			DailyJobQuota:     dailyJob,
			DailyMediaQuota:   &dm,
			RequireCallback:   requireCallback,
			ExpiresAt:         expiresAt,
		})
		if err != nil {
			fmt.Fprintf(os.Stderr, "Error: %v\n", err)
			return 1
		}
		printJSONStdout(map[string]any{
			"api_key":        minted.APIKey,
			"key":            minted.Record.PublicSummary(),
			"notice":         "Store this api_key securely now; only its salted HMAC-SHA256 digest is persisted on disk.",
			"revoke_command": "gemini-worker-gateway key revoke " + minted.Record.KeyID,
		})
		return 0

	case "list":
		fs := flag.NewFlagSet("key list", flag.ContinueOnError)
		fs.SetOutput(os.Stderr)
		var dataDir string
		fs.StringVar(&dataDir, "data-dir", "", "Gemini Worker data directory")
		if err := fs.Parse(subArgs); err != nil {
			return 2
		}
		st := keystore.NewStore(config.ResolveDataDir(dataDir))
		keys, err := st.ListKeys()
		if err != nil {
			fmt.Fprintf(os.Stderr, "Error: %v\n", err)
			return 1
		}
		summaries := make([]map[string]any, 0, len(keys))
		for _, k := range keys {
			summaries = append(summaries, k.PublicSummary())
		}
		printJSONStdout(map[string]any{"keys": summaries, "count": len(summaries)})
		return 0

	case "revoke":
		fs := flag.NewFlagSet("key revoke", flag.ContinueOnError)
		fs.SetOutput(os.Stderr)
		var dataDir, keyID string
		fs.StringVar(&dataDir, "data-dir", "", "Gemini Worker data directory")
		fs.StringVar(&keyID, "key-id", "", "Key ID to revoke")
		if err := fs.Parse(subArgs); err != nil {
			return 2
		}
		if keyID == "" && fs.NArg() == 1 {
			keyID = fs.Arg(0)
		}
		if keyID == "" {
			fmt.Fprintln(os.Stderr, "Usage: gemini-worker-gateway key revoke [--data-dir DIR] <key_id>")
			return 2
		}
		st := keystore.NewStore(config.ResolveDataDir(dataDir))
		updated, err := st.RevokeKey(keyID, time.Now())
		if err != nil {
			fmt.Fprintf(os.Stderr, "Error: %v\n", err)
			return 1
		}
		printJSONStdout(map[string]any{
			"revoked": updated.KeyID,
			"key":     updated.PublicSummary(),
		})
		return 0

	case "rotate":
		fs := flag.NewFlagSet("key rotate", flag.ContinueOnError)
		fs.SetOutput(os.Stderr)
		var (
			dataDir  string
			keyID    string
			reEnable bool
		)
		fs.StringVar(&dataDir, "data-dir", "", "Gemini Worker data directory")
		fs.StringVar(&keyID, "key-id", "", "Key ID to rotate")
		fs.BoolVar(&reEnable, "re-enable", false, "Re-enable a revoked key during rotation")
		if err := fs.Parse(subArgs); err != nil {
			return 2
		}
		if keyID == "" && fs.NArg() == 1 {
			keyID = fs.Arg(0)
		}
		if keyID == "" {
			fmt.Fprintln(os.Stderr, "Usage: gemini-worker-gateway key rotate [--data-dir DIR] [--re-enable] <key_id>")
			return 2
		}
		st := keystore.NewStore(config.ResolveDataDir(dataDir))
		minted, err := st.RotateKey(keyID, reEnable)
		if err != nil {
			fmt.Fprintf(os.Stderr, "Error: %v\n", err)
			return 1
		}
		printJSONStdout(map[string]any{
			"rotated": minted.Record.KeyID,
			"api_key": minted.APIKey,
			"key":     minted.Record.PublicSummary(),
			"notice":  "Previous secret is immediately invalidated; store the new api_key securely now.",
		})
		return 0

	default:
		fmt.Fprintf(os.Stderr, "Unknown key subcommand %q. Use create, list, revoke, or rotate.\n", sub)
		return 2
	}
}

func runSelfCheck() int {
	tmpDir, err := os.MkdirTemp("", "gemini-worker-gateway-check-*")
	if err != nil {
		fmt.Fprintf(os.Stderr, "Self-check failed: %v\n", err)
		return 1
	}
	defer os.RemoveAll(tmpDir)

	// 1. Verify non-loopback & funnel rejection.
	badOpts := config.DefaultOptions()
	badOpts.DataDir = tmpDir
	badOpts.Host = "0.0.0.0"
	if err := badOpts.ValidateAndNormalize(); err == nil {
		fmt.Fprintln(os.Stderr, "Self-check failed: expected 0.0.0.0 rejection")
		return 1
	}
	if err := config.ValidateRawCLIArgs([]string{"--tailscale", "funnel"}); err == nil {
		fmt.Fprintln(os.Stderr, "Self-check failed: expected funnel rejection")
		return 1
	}

	// 2. Verify key mint + constant-time auth.
	ks := keystore.NewStore(tmpDir)
	minted, err := ks.CreateKey(keystore.CreateOptions{KeyID: "smoke01", Label: "smoke"})
	if err != nil {
		fmt.Fprintf(os.Stderr, "Self-check failed: %v\n", err)
		return 1
	}
	reg, err := ks.LoadCached()
	if err != nil {
		fmt.Fprintf(os.Stderr, "Self-check failed: %v\n", err)
		return 1
	}
	if _, err := keystore.Authenticate(minted.APIKey, reg, "127.0.0.1", time.Now()); err != nil {
		fmt.Fprintf(os.Stderr, "Self-check failed: auth: %v\n", err)
		return 1
	}

	// 3. Verify server initializes SQLite WAL v2 cleanly.
	opts := config.DefaultOptions()
	opts.DataDir = tmpDir
	opts.FlowHomeDir = filepath.Join(tmpDir, "flow-home")
	opts.FlowSocketPath = filepath.Join(tmpDir, "flow-home", "worker.sock")
	opts.DisableFlowDiscovery = true
	opts.Port = 0
	srv, err := server.New(opts)
	if err != nil {
		fmt.Fprintf(os.Stderr, "Self-check failed: server init: %v\n", err)
		return 1
	}
	defer srv.Close()

	fmt.Printf("gemini-worker-gateway %s self-check passed.\n", config.DefaultVersion)
	return 0
}

func parseFlexibleDuration(raw string) (time.Duration, error) {
	trimmed := strings.TrimSpace(raw)
	if trimmed == "" {
		return 0, errors.New("empty duration")
	}
	if d, err := time.ParseDuration(trimmed); err == nil {
		return d, nil
	}
	var secs float64
	if _, err := fmt.Sscanf(trimmed, "%f", &secs); err == nil && secs > 0 {
		return time.Duration(secs * float64(time.Second)), nil
	}
	return 0, fmt.Errorf("invalid duration %q", raw)
}

func printJSONStdout(obj any) {
	enc := json.NewEncoder(os.Stdout)
	enc.SetIndent("", "  ")
	enc.SetEscapeHTML(false)
	_ = enc.Encode(obj)
}
