package config

import (
	"errors"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"time"

	"github.com/ginhoor/gemini-worker-mcp/gateway/internal/security"
)

const (
	DefaultHost              = "127.0.0.1"
	DefaultPort              = 18489
	DefaultMaxJSONBodyBytes  = 1 * 1024 * 1024
	DefaultMaxMediaBodyBytes = 24 * 1024 * 1024
	DefaultReadHeaderTimeout = 15 * time.Second
	DefaultBodyReadTimeout   = 30 * time.Second
	DefaultWaitTimeout       = 300 * time.Second
	MaxWaitTimeout           = 900 * time.Second
	DefaultKeepaliveInterval = 12 * time.Second
	DefaultMaxShortRequests  = 16
	DefaultMaxLongConns      = 48
	DefaultMaxAuditLogBytes     = 5 * 1024 * 1024
	DefaultShutdownTimeout      = 15 * time.Second
	DefaultCallbackPollInterval = 1 * time.Second
)

// DefaultCallbackRetryBackoffs defines the bounded backoff schedule for failed Orca callbacks (3 retries: 2s, 10s, 30s).
var DefaultCallbackRetryBackoffs = []time.Duration{
	2 * time.Second,
	10 * time.Second,
	30 * time.Second,
}

// DefaultVersion is the gateway build version. Release builds inject the exact
// release version via:
//
//	-ldflags "-X github.com/ginhoor/gemini-worker-mcp/gateway/internal/config.DefaultVersion=<ver>"
var DefaultVersion = "4.1.0"

// Options defines the validated runtime configuration for the HTTP API Gateway.
type Options struct {
	Host                 string
	Port                 int
	DataDir              string
	ConfigPath           string
	FlowHomeDir           string // Google Flow Worker runtime home (default $GOOGLE_FLOW_WORKER_HOME or ~/Library/Application Support/Google Flow Worker)
	FlowSocketPath        string // Google Flow UDS socket path (default $GOOGLE_FLOW_WORKER_SOCK or <FlowHomeDir>/worker.sock)
	FlowBinPath           string // Optional explicit path to google-flow-mcp binary (empty = auto-discover)
	OrcaBinPath           string // Optional explicit path to orca CLI binary for async job callbacks (empty = auto-discover)
	DisableFlowDiscovery  bool   // Test-only guardrail to prevent probing host-installed google-flow-mcp
	TrustProxy            bool
	TailscaleMode         string // "", "off", "none", or "serve" ONLY; "funnel" is hard-rejected.
	AllowedOrigins        map[string]struct{}
	MaxJSONBodyBytes      int64
	MaxMediaBodyBytes     int64
	ReadHeaderTimeout     time.Duration
	BodyReadTimeout       time.Duration
	WaitTimeout           time.Duration
	KeepaliveInterval     time.Duration
	CallbackPollInterval  time.Duration
	CallbackRetryBackoffs []time.Duration
	MaxShortRequests      int
	MaxLongConns          int
	MaxAuditLogBytes      int64
	ShutdownTimeout       time.Duration
	Version               string
}

// DefaultOptions returns secure loopback-only defaults.
func DefaultOptions() Options {
	dataDir := ResolveDataDir("")
	flowHome := ResolveFlowHomeDir("")
	return Options{
		Host:              DefaultHost,
		Port:              DefaultPort,
		DataDir:           dataDir,
		ConfigPath:        ResolveConfigPath("", dataDir),
		FlowHomeDir:       flowHome,
		FlowSocketPath:    ResolveFlowSocketPath("", flowHome),
		FlowBinPath:       "",
		TrustProxy:        false,
		TailscaleMode:     "",
		AllowedOrigins:    map[string]struct{}{},
		MaxJSONBodyBytes:  DefaultMaxJSONBodyBytes,
		MaxMediaBodyBytes: DefaultMaxMediaBodyBytes,
		ReadHeaderTimeout: DefaultReadHeaderTimeout,
		BodyReadTimeout:   DefaultBodyReadTimeout,
		WaitTimeout:           DefaultWaitTimeout,
		KeepaliveInterval:     DefaultKeepaliveInterval,
		CallbackPollInterval:  DefaultCallbackPollInterval,
		CallbackRetryBackoffs: append([]time.Duration(nil), DefaultCallbackRetryBackoffs...),
		MaxShortRequests:      DefaultMaxShortRequests,
		MaxLongConns:      DefaultMaxLongConns,
		MaxAuditLogBytes:  DefaultMaxAuditLogBytes,
		ShutdownTimeout:   DefaultShutdownTimeout,
		Version:           DefaultVersion,
	}
}

// ResolveFlowHomeDir resolves the Google Flow Worker runtime home, honoring GOOGLE_FLOW_WORKER_HOME.
func ResolveFlowHomeDir(explicit string) string {
	if trimmed := strings.TrimSpace(explicit); trimmed != "" {
		return expandHome(trimmed)
	}
	if env := strings.TrimSpace(os.Getenv("GOOGLE_FLOW_WORKER_HOME")); env != "" {
		return expandHome(env)
	}
	home, err := os.UserHomeDir()
	if err != nil || home == "" {
		return "."
	}
	return filepath.Join(home, "Library", "Application Support", "Google Flow Worker")
}

// ResolveFlowSocketPath resolves worker.sock path, honoring explicit override and GOOGLE_FLOW_WORKER_SOCK.
func ResolveFlowSocketPath(explicit, flowHome string) string {
	if trimmed := strings.TrimSpace(explicit); trimmed != "" {
		return expandHome(trimmed)
	}
	if env := strings.TrimSpace(os.Getenv("GOOGLE_FLOW_WORKER_SOCK")); env != "" {
		return expandHome(env)
	}
	return filepath.Join(flowHome, "worker.sock")
}

// ResolveDataDir resolves the Gemini Worker runtime data directory, honoring GEMINI_WORKER_DATA_DIR.
func ResolveDataDir(explicit string) string {
	if trimmed := strings.TrimSpace(explicit); trimmed != "" {
		return expandHome(trimmed)
	}
	if env := strings.TrimSpace(os.Getenv("GEMINI_WORKER_DATA_DIR")); env != "" {
		return expandHome(env)
	}
	home, err := os.UserHomeDir()
	if err != nil || home == "" {
		return "."
	}
	return filepath.Join(home, "Library", "Application Support", "Gemini Worker")
}

// ResolveConfigPath resolves settings.json path, honoring GEMINI_WORKER_CONFIG.
func ResolveConfigPath(explicit, dataDir string) string {
	if trimmed := strings.TrimSpace(explicit); trimmed != "" {
		return expandHome(trimmed)
	}
	if env := strings.TrimSpace(os.Getenv("GEMINI_WORKER_CONFIG")); env != "" {
		return expandHome(env)
	}
	return filepath.Join(dataDir, "settings.json")
}

// ResolveOrcaBinPath resolves the local Orca CLI executable for callback delivery.
// Order: explicit --orca-bin -> ORCA_CLI_COMMAND -> standard macOS install locations -> PATH lookup.
func ResolveOrcaBinPath(explicit string) string {
	if trimmed := strings.TrimSpace(explicit); trimmed != "" {
		return normalizeAbsPath(expandHome(trimmed))
	}
	if env := strings.TrimSpace(os.Getenv("ORCA_CLI_COMMAND")); env != "" {
		return normalizeAbsPath(expandHome(env))
	}
	var candidates []string
	if home, err := os.UserHomeDir(); err == nil && home != "" {
		candidates = append(candidates, filepath.Join(home, "Library", "Application Support", "orca", "cli", "bin", "orca"))
	}
	candidates = append(candidates, "/opt/homebrew/bin/orca", "/usr/local/bin/orca")
	for _, cand := range candidates {
		if info, err := os.Stat(cand); err == nil && !info.IsDir() && info.Mode()&0o111 != 0 {
			return cand
		}
	}
	if found, err := exec.LookPath("orca"); err == nil && found != "" {
		return found
	}
	return ""
}

func expandHome(p string) string {
	if p == "~" {
		if home, err := os.UserHomeDir(); err == nil && home != "" {
			return home
		}
		return p
	}
	if strings.HasPrefix(p, "~/") {
		if home, err := os.UserHomeDir(); err == nil && home != "" {
			return filepath.Join(home, p[2:])
		}
	}
	return p
}

func normalizeAbsPath(p string) string {
	trimmed := strings.TrimSpace(p)
	if trimmed == "" {
		return ""
	}
	if abs, err := filepath.Abs(trimmed); err == nil && abs != "" {
		return abs
	}
	return filepath.Clean(trimmed)
}

// ValidateRawCLIArgs rejects prohibited remote-bind or public-exposure flags before flag parsing.
// Handles both double-dash (--flag) and Go single-dash (-flag) syntax.
func ValidateRawCLIArgs(args []string) error {
	for i := 0; i < len(args); i++ {
		raw := strings.TrimSpace(args[i])
		lower := strings.ToLower(raw)
		if lower == "--allow-remote-bind" || strings.HasPrefix(lower, "--allow-remote-bind=") ||
			lower == "-allow-remote-bind" || strings.HasPrefix(lower, "-allow-remote-bind=") {
			return errors.New("refusing '--allow-remote-bind': gateway strictly enforces loopback-only binding (127.0.0.1 or ::1)")
		}
		if lower == "--funnel" || strings.HasPrefix(lower, "--funnel=") ||
			lower == "-funnel" || strings.HasPrefix(lower, "-funnel=") {
			return errors.New("refusing '--funnel': public internet exposure via Tailscale Funnel is strictly forbidden; use tailnet-only 'tailscale serve'")
		}
		if strings.HasPrefix(lower, "--tailscale=") {
			val := strings.TrimSpace(strings.TrimPrefix(lower, "--tailscale="))
			if err := ValidateTailscaleMode(val); err != nil {
				return err
			}
		} else if strings.HasPrefix(lower, "-tailscale=") {
			val := strings.TrimSpace(strings.TrimPrefix(lower, "-tailscale="))
			if err := ValidateTailscaleMode(val); err != nil {
				return err
			}
		} else if lower == "--tailscale" || lower == "-tailscale" {
			if i+1 >= len(args) {
				return errors.New("missing value for '--tailscale' (allowed: off, serve; 'funnel' is strictly forbidden)")
			}
			if err := ValidateTailscaleMode(args[i+1]); err != nil {
				return err
			}
			i++
		}
	}
	return nil
}

// ValidateTailscaleMode permits only off/none/empty or tailnet-only "serve".
// Any attempt to enable "funnel" or unknown exposure modes fails closed.
func ValidateTailscaleMode(raw string) error {
	mode := strings.ToLower(strings.TrimSpace(raw))
	switch mode {
	case "", "off", "none", "serve":
		return nil
	case "funnel":
		return errors.New("refusing '--tailscale funnel': public Tailscale Funnel exposure is strictly forbidden; only tailnet-only 'serve' is allowed")
	default:
		return fmt.Errorf("invalid '--tailscale' mode %q: only 'off' or tailnet-only 'serve' is allowed", raw)
	}
}

// ValidateAndNormalize enforces all P1/P2 fail-closed startup guardrails.
func (o *Options) ValidateAndNormalize() error {
	rawHost := strings.TrimSpace(o.Host)
	if rawHost == "" {
		rawHost = DefaultHost
	}
	candidate := rawHost
	if strings.EqualFold(candidate, "localhost") {
		candidate = "127.0.0.1"
	}
	normalizedHost := security.NormalizeIP(candidate)
	if !security.IsLoopbackIP(normalizedHost) {
		return fmt.Errorf("refusing non-loopback bind %q: HTTP API gateway strictly enforces loopback-only binding (127.0.0.1 or ::1)", o.Host)
	}
	o.Host = normalizedHost

	if o.Port < 0 || o.Port > 65535 {
		return fmt.Errorf("invalid port %d: must be between 0 and 65535", o.Port)
	}

	if err := ValidateTailscaleMode(o.TailscaleMode); err != nil {
		return err
	}
	o.TailscaleMode = strings.ToLower(strings.TrimSpace(o.TailscaleMode))

	o.DataDir = normalizeAbsPath(ResolveDataDir(o.DataDir))
	o.ConfigPath = normalizeAbsPath(ResolveConfigPath(o.ConfigPath, o.DataDir))
	o.FlowHomeDir = normalizeAbsPath(ResolveFlowHomeDir(o.FlowHomeDir))
	o.FlowSocketPath = normalizeAbsPath(ResolveFlowSocketPath(o.FlowSocketPath, o.FlowHomeDir))
	if bin := strings.TrimSpace(expandHome(o.FlowBinPath)); bin != "" {
		o.FlowBinPath = normalizeAbsPath(bin)
	} else {
		o.FlowBinPath = ""
	}
	if bin := strings.TrimSpace(expandHome(o.OrcaBinPath)); bin != "" {
		o.OrcaBinPath = normalizeAbsPath(bin)
	} else {
		o.OrcaBinPath = ""
	}

	if o.AllowedOrigins == nil {
		o.AllowedOrigins = map[string]struct{}{}
	}
	if o.MaxJSONBodyBytes <= 0 {
		o.MaxJSONBodyBytes = DefaultMaxJSONBodyBytes
	}
	if o.MaxMediaBodyBytes <= 0 {
		o.MaxMediaBodyBytes = DefaultMaxMediaBodyBytes
	}
	if o.ReadHeaderTimeout <= 0 {
		o.ReadHeaderTimeout = DefaultReadHeaderTimeout
	}
	if o.BodyReadTimeout <= 0 {
		o.BodyReadTimeout = DefaultBodyReadTimeout
	}
	if o.WaitTimeout <= 0 {
		o.WaitTimeout = DefaultWaitTimeout
	}
	if o.WaitTimeout > MaxWaitTimeout {
		o.WaitTimeout = MaxWaitTimeout
	}
	if o.KeepaliveInterval <= 0 {
		o.KeepaliveInterval = DefaultKeepaliveInterval
	}
	if o.KeepaliveInterval < 50*time.Millisecond {
		o.KeepaliveInterval = 50 * time.Millisecond
	}
	if o.KeepaliveInterval > 60*time.Second {
		o.KeepaliveInterval = 60 * time.Second
	}
	if o.CallbackPollInterval <= 0 {
		o.CallbackPollInterval = DefaultCallbackPollInterval
	}
	if o.CallbackPollInterval < 10*time.Millisecond {
		o.CallbackPollInterval = 10 * time.Millisecond
	}
	if o.CallbackPollInterval > 30*time.Second {
		o.CallbackPollInterval = 30 * time.Second
	}
	if len(o.CallbackRetryBackoffs) == 0 {
		o.CallbackRetryBackoffs = append([]time.Duration(nil), DefaultCallbackRetryBackoffs...)
	}
	if o.MaxShortRequests <= 0 {
		o.MaxShortRequests = DefaultMaxShortRequests
	}
	if o.MaxLongConns <= 0 {
		o.MaxLongConns = DefaultMaxLongConns
	}
	if o.MaxAuditLogBytes <= 0 {
		o.MaxAuditLogBytes = DefaultMaxAuditLogBytes
	}
	if o.ShutdownTimeout <= 0 {
		o.ShutdownTimeout = DefaultShutdownTimeout
	}
	if strings.TrimSpace(o.Version) == "" {
		o.Version = DefaultVersion
	}
	return nil
}

// ListenAddr returns the formatted host:port suitable for net.Listen.
func (o Options) ListenAddr() string {
	if strings.Contains(o.Host, ":") {
		return fmt.Sprintf("[%s]:%d", o.Host, o.Port)
	}
	return fmt.Sprintf("%s:%d", o.Host, o.Port)
}
