package config

import (
	"encoding/json"
	"errors"
	"fmt"
	"math"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"time"

	"github.com/ginhoor/gemini-worker-mcp/gateway/internal/security"
)

const (
	DefaultHost                 = "127.0.0.1"
	DefaultPort                 = 18489
	DefaultMaxJSONBodyBytes     = 1 * 1024 * 1024
	DefaultMaxMediaBodyBytes    = 24 * 1024 * 1024
	DefaultReadHeaderTimeout    = 15 * time.Second
	DefaultBodyReadTimeout      = 30 * time.Second
	DefaultWaitTimeout          = 300 * time.Second
	MaxWaitTimeout              = 900 * time.Second
	DefaultKeepaliveInterval    = 12 * time.Second
	DefaultMaxShortRequests     = 16
	DefaultMaxLongConns         = 48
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
	Host                           string
	Port                           int
	DataDir                        string
	ConfigPath                     string
	FlowHomeDir                    string // Google Flow Worker runtime home (default $GOOGLE_FLOW_WORKER_HOME or ~/Library/Application Support/Google Flow Worker)
	FlowSocketPath                 string // Google Flow UDS socket path (default $GOOGLE_FLOW_WORKER_SOCK or <FlowHomeDir>/worker.sock)
	FlowBinPath                    string // Optional explicit path to google-flow-mcp binary (empty = auto-discover)
	OrcaBinPath                    string // Optional explicit path to orca CLI binary for async job callbacks (empty = auto-discover)
	DisableFlowDiscovery           bool   // Test-only guardrail to prevent probing host-installed google-flow-mcp
	TrustProxy                     bool
	TailscaleMode                  string // "", "off", "none", or "serve" ONLY; "funnel" is hard-rejected.
	AllowedOrigins                 map[string]struct{}
	MaxJSONBodyBytes               int64
	MaxMediaBodyBytes              int64
	ReadHeaderTimeout              time.Duration
	BodyReadTimeout                time.Duration
	WaitTimeout                    time.Duration
	KeepaliveInterval              time.Duration
	CallbackPollInterval           time.Duration
	CallbackRetryBackoffs          []time.Duration
	MaxShortRequests               int
	MaxLongConns                   int
	MaxAuditLogBytes               int64
	ShutdownTimeout                time.Duration
	Fail2BanWindow                 time.Duration
	Fail2BanMaxFailures            int
	Fail2BanBanDuration            time.Duration
	Fail2BanMaxEntries             int
	Fail2BanTrustedCIDRs           []string
	Fail2BanAuthMissingMaxFailures int // 0 (default) disables counting auth_missing; >0 enables independent threshold on non-exempt paths
	Version                        string

	defaultDataDir    string
	defaultConfigPath string
	configFileApplied bool
}

// DefaultOptions returns secure loopback-only defaults.
func DefaultOptions() Options {
	dataDir := ResolveDataDir("")
	cfgPath := ResolveConfigPath("", dataDir)
	flowHome := ResolveFlowHomeDir("")
	return Options{
		Host:                           DefaultHost,
		Port:                           DefaultPort,
		DataDir:                        dataDir,
		ConfigPath:                     cfgPath,
		FlowHomeDir:                    flowHome,
		FlowSocketPath:                 ResolveFlowSocketPath("", flowHome),
		FlowBinPath:                    "",
		TrustProxy:                     false,
		TailscaleMode:                  "",
		AllowedOrigins:                 map[string]struct{}{},
		MaxJSONBodyBytes:               DefaultMaxJSONBodyBytes,
		MaxMediaBodyBytes:              DefaultMaxMediaBodyBytes,
		ReadHeaderTimeout:              DefaultReadHeaderTimeout,
		BodyReadTimeout:                DefaultBodyReadTimeout,
		WaitTimeout:                    DefaultWaitTimeout,
		KeepaliveInterval:              DefaultKeepaliveInterval,
		CallbackPollInterval:           DefaultCallbackPollInterval,
		CallbackRetryBackoffs:          append([]time.Duration(nil), DefaultCallbackRetryBackoffs...),
		MaxShortRequests:               DefaultMaxShortRequests,
		MaxLongConns:                   DefaultMaxLongConns,
		MaxAuditLogBytes:               DefaultMaxAuditLogBytes,
		ShutdownTimeout:                DefaultShutdownTimeout,
		Fail2BanWindow:                 security.DefaultFail2BanWindow,
		Fail2BanMaxFailures:            security.DefaultFail2BanMaxFailures,
		Fail2BanBanDuration:            security.DefaultFail2BanBanDuration,
		Fail2BanMaxEntries:             security.DefaultFail2BanMaxEntries,
		Fail2BanTrustedCIDRs:           append([]string(nil), security.DefaultFail2BanTrustedCIDRs...),
		Fail2BanAuthMissingMaxFailures: 0,
		Version:                        DefaultVersion,
		defaultDataDir:                 dataDir,
		defaultConfigPath:              cfgPath,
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

// ParseFlexibleDuration parses Go duration strings (e.g., "5m", "15m", "300s") or positive numeric seconds ("300").
func ParseFlexibleDuration(raw string) (time.Duration, error) {
	trimmed := strings.TrimSpace(raw)
	if trimmed == "" {
		return 0, errors.New("empty duration")
	}
	if d, err := time.ParseDuration(trimmed); err == nil {
		if d <= 0 {
			return 0, fmt.Errorf("duration %q must be positive", raw)
		}
		return d, nil
	}
	var secs float64
	var rest string
	if n, err := fmt.Sscanf(trimmed, "%f%s", &secs, &rest); err == nil && n == 1 && !math.IsNaN(secs) && !math.IsInf(secs, 0) && secs > 0 {
		return time.Duration(secs * float64(time.Second)), nil
	}
	return 0, fmt.Errorf("invalid duration %q", raw)
}

type fail2BanFileSection struct {
	Window                 *time.Duration
	MaxFailures            *int
	BanDuration            *time.Duration
	MaxEntries             *int
	TrustedCIDRs           []string
	HasTrustedCIDRs        bool
	AuthMissingMaxFailures *int
}

func parseJSONStrictInt(raw any, field string) (int, error) {
	f, ok := raw.(float64)
	if !ok || math.IsNaN(f) || math.IsInf(f, 0) || math.Trunc(f) != f {
		return 0, fmt.Errorf("invalid fail2ban.%s: must be an integer", field)
	}
	return int(f), nil
}

func parseJSONDuration(raw any, field string) (time.Duration, error) {
	switch v := raw.(type) {
	case string:
		d, err := ParseFlexibleDuration(v)
		if err != nil {
			return 0, fmt.Errorf("invalid fail2ban.%s %q: %w", field, v, err)
		}
		return d, nil
	case float64:
		if math.IsNaN(v) || math.IsInf(v, 0) || v <= 0 {
			return 0, fmt.Errorf("invalid fail2ban.%s: must be positive seconds", field)
		}
		return time.Duration(v * float64(time.Second)), nil
	default:
		return 0, fmt.Errorf("invalid fail2ban.%s: must be a duration string or positive number of seconds", field)
	}
}

func loadFail2BanConfigFile(path string) (*fail2BanFileSection, error) {
	if strings.TrimSpace(path) == "" {
		return nil, nil
	}
	data, err := os.ReadFile(path)
	if err != nil {
		if errors.Is(err, os.ErrNotExist) {
			return nil, nil
		}
		return nil, nil
	}
	var root map[string]any
	if err := json.Unmarshal(data, &root); err != nil || root == nil {
		return nil, nil
	}
	rawSection, exists := root["fail2ban"]
	if !exists || rawSection == nil {
		return nil, nil
	}
	sec, ok := rawSection.(map[string]any)
	if !ok {
		return nil, errors.New("invalid settings.json 'fail2ban': must be a JSON object")
	}

	out := &fail2BanFileSection{}
	if rawWin, ok := sec["window"]; ok && rawWin != nil {
		d, err := parseJSONDuration(rawWin, "window")
		if err != nil {
			return nil, err
		}
		out.Window = &d
	} else if rawWinSec, ok := sec["window_seconds"]; ok && rawWinSec != nil {
		d, err := parseJSONDuration(rawWinSec, "window_seconds")
		if err != nil {
			return nil, err
		}
		out.Window = &d
	}

	if rawMax, ok := sec["max_failures"]; ok && rawMax != nil {
		v, err := parseJSONStrictInt(rawMax, "max_failures")
		if err != nil || v <= 0 {
			return nil, errors.New("invalid fail2ban.max_failures: must be a positive integer")
		}
		out.MaxFailures = &v
	}

	if rawBan, ok := sec["ban_duration"]; ok && rawBan != nil {
		d, err := parseJSONDuration(rawBan, "ban_duration")
		if err != nil {
			return nil, err
		}
		out.BanDuration = &d
	} else if rawBanSec, ok := sec["ban_duration_seconds"]; ok && rawBanSec != nil {
		d, err := parseJSONDuration(rawBanSec, "ban_duration_seconds")
		if err != nil {
			return nil, err
		}
		out.BanDuration = &d
	} else if rawBanSec2, ok := sec["ban_seconds"]; ok && rawBanSec2 != nil {
		d, err := parseJSONDuration(rawBanSec2, "ban_seconds")
		if err != nil {
			return nil, err
		}
		out.BanDuration = &d
	}

	if rawCap, ok := sec["max_entries"]; ok && rawCap != nil {
		v, err := parseJSONStrictInt(rawCap, "max_entries")
		if err != nil || v <= 0 {
			return nil, errors.New("invalid fail2ban.max_entries: must be a positive integer")
		}
		out.MaxEntries = &v
	}

	if rawCIDRs, ok := sec["trusted_cidrs"]; ok && rawCIDRs != nil {
		var list []string
		switch v := rawCIDRs.(type) {
		case string:
			list = append(list, v)
		case []any:
			for _, item := range v {
				s, ok := item.(string)
				if !ok {
					return nil, errors.New("invalid fail2ban.trusted_cidrs: entries must be CIDR strings")
				}
				list = append(list, s)
			}
		default:
			return nil, errors.New("invalid fail2ban.trusted_cidrs: must be an array of CIDR strings")
		}
		merged, err := security.MergeFail2BanTrustedCIDRs(list)
		if err != nil {
			return nil, fmt.Errorf("invalid fail2ban.trusted_cidrs: %w", err)
		}
		out.TrustedCIDRs = merged
		out.HasTrustedCIDRs = true
	}

	if rawMissing, ok := sec["auth_missing_max_failures"]; ok && rawMissing != nil {
		v, err := parseJSONStrictInt(rawMissing, "auth_missing_max_failures")
		if err != nil || v < 0 {
			return nil, errors.New("invalid fail2ban.auth_missing_max_failures: must be a non-negative integer")
		}
		out.AuthMissingMaxFailures = &v
	}

	return out, nil
}

// ApplyConfigFile loads optional fail2ban settings from settings.json (at path) onto o.
// CLI callers invoke ApplyConfigFile before applying explicit command-line flag overrides so that
// precedence is strictly: defaults < settings.json < explicit CLI flags.
func (o *Options) ApplyConfigFile(path string) error {
	sec, err := loadFail2BanConfigFile(path)
	if err != nil {
		return err
	}
	o.configFileApplied = true
	if sec == nil {
		return nil
	}
	if sec.Window != nil {
		o.Fail2BanWindow = *sec.Window
	}
	if sec.MaxFailures != nil {
		o.Fail2BanMaxFailures = *sec.MaxFailures
	}
	if sec.BanDuration != nil {
		o.Fail2BanBanDuration = *sec.BanDuration
	}
	if sec.MaxEntries != nil {
		o.Fail2BanMaxEntries = *sec.MaxEntries
	}
	if sec.HasTrustedCIDRs {
		o.Fail2BanTrustedCIDRs = append([]string(nil), sec.TrustedCIDRs...)
	}
	if sec.AuthMissingMaxFailures != nil {
		o.Fail2BanAuthMissingMaxFailures = *sec.AuthMissingMaxFailures
	}
	return nil
}

func stringSlicesEqual(a, b []string) bool {
	if len(a) != len(b) {
		return false
	}
	for i := range a {
		if a[i] != b[i] {
			return false
		}
	}
	return true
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

	resolvedDataDir := normalizeAbsPath(ResolveDataDir(o.DataDir))
	if o.defaultDataDir != "" && o.ConfigPath == o.defaultConfigPath &&
		resolvedDataDir != normalizeAbsPath(o.defaultDataDir) &&
		strings.TrimSpace(os.Getenv("GEMINI_WORKER_CONFIG")) == "" {
		o.ConfigPath = ""
	}
	o.DataDir = resolvedDataDir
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

	if !o.configFileApplied {
		sec, err := loadFail2BanConfigFile(o.ConfigPath)
		if err != nil {
			return err
		}
		if sec != nil {
			if sec.Window != nil && (o.Fail2BanWindow == 0 || o.Fail2BanWindow == security.DefaultFail2BanWindow) {
				o.Fail2BanWindow = *sec.Window
			}
			if sec.MaxFailures != nil && (o.Fail2BanMaxFailures == 0 || o.Fail2BanMaxFailures == security.DefaultFail2BanMaxFailures) {
				o.Fail2BanMaxFailures = *sec.MaxFailures
			}
			if sec.BanDuration != nil && (o.Fail2BanBanDuration == 0 || o.Fail2BanBanDuration == security.DefaultFail2BanBanDuration) {
				o.Fail2BanBanDuration = *sec.BanDuration
			}
			if sec.MaxEntries != nil && (o.Fail2BanMaxEntries == 0 || o.Fail2BanMaxEntries == security.DefaultFail2BanMaxEntries) {
				o.Fail2BanMaxEntries = *sec.MaxEntries
			}
			if sec.HasTrustedCIDRs && (len(o.Fail2BanTrustedCIDRs) == 0 || stringSlicesEqual(o.Fail2BanTrustedCIDRs, security.DefaultFail2BanTrustedCIDRs)) {
				o.Fail2BanTrustedCIDRs = append([]string(nil), sec.TrustedCIDRs...)
			}
			if sec.AuthMissingMaxFailures != nil && o.Fail2BanAuthMissingMaxFailures == 0 {
				o.Fail2BanAuthMissingMaxFailures = *sec.AuthMissingMaxFailures
			}
		}
		o.configFileApplied = true
	}

	if o.Fail2BanWindow < 0 {
		return fmt.Errorf("invalid fail2ban window %s: must be positive", o.Fail2BanWindow)
	}
	if o.Fail2BanWindow == 0 {
		o.Fail2BanWindow = security.DefaultFail2BanWindow
	}
	if o.Fail2BanMaxFailures < 0 {
		return fmt.Errorf("invalid fail2ban max_failures %d: must be positive", o.Fail2BanMaxFailures)
	}
	if o.Fail2BanMaxFailures == 0 {
		o.Fail2BanMaxFailures = security.DefaultFail2BanMaxFailures
	}
	if o.Fail2BanBanDuration < 0 {
		return fmt.Errorf("invalid fail2ban ban_duration %s: must be positive", o.Fail2BanBanDuration)
	}
	if o.Fail2BanBanDuration == 0 {
		o.Fail2BanBanDuration = security.DefaultFail2BanBanDuration
	}
	if o.Fail2BanMaxEntries < 0 {
		return fmt.Errorf("invalid fail2ban max_entries %d: must be positive", o.Fail2BanMaxEntries)
	}
	if o.Fail2BanMaxEntries == 0 {
		o.Fail2BanMaxEntries = security.DefaultFail2BanMaxEntries
	}
	if o.Fail2BanAuthMissingMaxFailures < 0 {
		return fmt.Errorf("invalid fail2ban auth_missing_max_failures %d: must be >= 0", o.Fail2BanAuthMissingMaxFailures)
	}
	mergedTrusted, err := security.MergeFail2BanTrustedCIDRs(o.Fail2BanTrustedCIDRs)
	if err != nil {
		return err
	}
	o.Fail2BanTrustedCIDRs = mergedTrusted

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
