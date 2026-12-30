package flow

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/url"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"
	"sync"
	"syscall"
	"time"
)

const (
	defaultEnsureTimeout = 8 * time.Second
	defaultProbeTimeout  = 1500 * time.Millisecond
	defaultSubmitTimeout = 15 * time.Second
	maxIPCResponseBytes  = 4 * 1024 * 1024
)

// ClientConfig configures the Google Flow UDS HTTP/1.1 IPC v1 client.
type ClientConfig struct {
	HomeDir              string
	SocketPath           string
	BinPath              string
	ConfigPath           string // Gemini Worker settings.json path (for google_flow_* defaults)
	DisableAutoDiscovery bool
	ExtraEnv             []string
	NowFn                func() time.Time
}

// Settings holds resolved Google Flow settings from Gemini Worker's settings.json.
type Settings struct {
	Enabled         bool
	Command         string
	VideoResolution string
	MaxCredits      int
}

// Client communicates with the resident `google-flow-mcp` daemon over local 0600 UDS.
type Client struct {
	cfg        ClientConfig
	transport  *http.Transport
	httpClient *http.Client
	ensureMu   sync.Mutex
	nowFn      func() time.Time
}

// NewClient constructs a UDS-only HTTP/1.1 client targeting cfg.SocketPath.
func NewClient(cfg ClientConfig) *Client {
	dialer := &net.Dialer{
		Timeout:   2 * time.Second,
		KeepAlive: 30 * time.Second,
	}
	sockPath := cfg.SocketPath
	tr := &http.Transport{
		DialContext: func(ctx context.Context, _, _ string) (net.Conn, error) {
			if strings.TrimSpace(sockPath) == "" {
				return nil, fmt.Errorf("%w: empty flow socket path", ErrFlowUnavailable)
			}
			return dialer.DialContext(ctx, "unix", sockPath)
		},
		MaxIdleConns:          8,
		MaxIdleConnsPerHost:   8,
		IdleConnTimeout:       30 * time.Second,
		ResponseHeaderTimeout: 0, // Disabled so ?wait_seconds=30 long-polls work; callers enforce per-request ctx deadlines.
		ExpectContinueTimeout: 0,
	}
	nowFn := cfg.NowFn
	if nowFn == nil {
		nowFn = time.Now
	}
	return &Client{
		cfg:       cfg,
		transport: tr,
		httpClient: &http.Client{
			Transport: tr,
		},
		nowFn: nowFn,
	}
}

// Close closes idle UDS connections held by the transport.
func (c *Client) Close() {
	if c == nil || c.transport == nil {
		return
	}
	c.transport.CloseIdleConnections()
}

func (c *Client) SocketPath() string { return c.cfg.SocketPath }
func (c *Client) HomeDir() string    { return c.cfg.HomeDir }

// LoadSettings reads google_flow_* defaults from Gemini Worker settings.json safely.
func (c *Client) LoadSettings() Settings {
	out := Settings{
		Enabled:         true,
		VideoResolution: DefaultVideoResolution,
		MaxCredits:      DefaultMaxCredits,
	}
	if strings.TrimSpace(c.cfg.ConfigPath) == "" {
		return out
	}
	raw, err := os.ReadFile(c.cfg.ConfigPath)
	if err != nil {
		return out
	}
	var m map[string]any
	if err := json.Unmarshal(raw, &m); err != nil {
		return out
	}
	if b, ok := m["google_flow_enabled"].(bool); ok {
		out.Enabled = b
	}
	if s, ok := m["google_flow_command"].(string); ok {
		out.Command = strings.TrimSpace(s)
	}
	if s, ok := m["google_flow_video_resolution"].(string); ok {
		low := strings.ToLower(strings.TrimSpace(s))
		if low == "360p" || low == "720p" {
			out.VideoResolution = low
		}
	}
	if f, ok := m["google_flow_max_credits"].(float64); ok {
		v := int(f)
		if v >= 0 && v <= 10000 {
			out.MaxCredits = v
		}
	}
	return out
}

// DiscoverBin locates the `google-flow-mcp` executable matching Swift GoogleFlowDiscovery priority:
//  1. Explicit cfg.BinPath
//  2. settings.json google_flow_command
//  3. GEMINI_WORKER_GOOGLE_FLOW_BIN
//  4. ~/.local/bin/google-flow-mcp (unless DisableAutoDiscovery)
//  5. /opt/homebrew/bin, /usr/local/bin, $PATH (unless DisableAutoDiscovery)
//  6. Local MCP client configs (unless DisableAutoDiscovery)
func (c *Client) DiscoverBin() string {
	home, _ := os.UserHomeDir()
	expand := func(p string) string {
		trimmed := strings.TrimSpace(p)
		if trimmed == "~" && home != "" {
			return home
		}
		if strings.HasPrefix(trimmed, "~/") && home != "" {
			return filepath.Join(home, trimmed[2:])
		}
		return trimmed
	}
	isExec := func(p string) string {
		ep := expand(p)
		if ep == "" {
			return ""
		}
		st, err := os.Stat(ep)
		if err != nil || st.IsDir() || st.Mode()&0o111 == 0 {
			return ""
		}
		return ep
	}

	if p := isExec(c.cfg.BinPath); p != "" {
		return p
	}
	if s := c.LoadSettings(); s.Command != "" {
		return isExec(s.Command)
	}
	if envBin := strings.TrimSpace(os.Getenv("GEMINI_WORKER_GOOGLE_FLOW_BIN")); envBin != "" {
		if p := isExec(envBin); p != "" {
			return p
		}
	}
	if c.cfg.DisableAutoDiscovery {
		return ""
	}
	if home != "" {
		if p := isExec(filepath.Join(home, ".local", "bin", "google-flow-mcp")); p != "" {
			return p
		}
	}
	searchDirs := []string{"/opt/homebrew/bin", "/usr/local/bin"}
	for _, dir := range filepath.SplitList(os.Getenv("PATH")) {
		if dir != "" {
			searchDirs = append(searchDirs, dir)
		}
	}
	for _, dir := range searchDirs {
		if p := isExec(filepath.Join(dir, "google-flow-mcp")); p != "" {
			return p
		}
	}
	if home != "" {
		mcpConfigs := []string{
			filepath.Join(home, ".gemini", "config", "mcp_config.json"),
			filepath.Join(home, ".claude.json"),
			filepath.Join(home, ".cursor", "mcp.json"),
			filepath.Join(home, ".config", "opencode", "opencode.json"),
		}
		for _, cfgFile := range mcpConfigs {
			raw, err := os.ReadFile(cfgFile)
			if err != nil {
				continue
			}
			var root map[string]any
			if err := json.Unmarshal(raw, &root); err != nil {
				continue
			}
			servers, _ := root["mcpServers"].(map[string]any)
			for _, name := range []string{"google_flow", "google-flow", "google_flow_mcp", "google-flow-mcp"} {
				entry, ok := servers[name].(map[string]any)
				if !ok {
					continue
				}
				if disabled, _ := entry["disabled"].(bool); disabled {
					continue
				}
				cmdStr, _ := entry["command"].(string)
				if p := isExec(cmdStr); p != "" {
					return p
				}
			}
		}
	}
	return ""
}

// HasConfiguredOrLiveEndpoint reports whether either the UDS socket file exists or a flow binary is discoverable.
func (c *Client) HasConfiguredOrLiveEndpoint() bool {
	if c == nil {
		return false
	}
	if strings.TrimSpace(c.cfg.SocketPath) != "" {
		if _, err := os.Stat(c.cfg.SocketPath); err == nil {
			return true
		}
	}
	return c.DiscoverBin() != ""
}

func augmentedPath() string {
	home, _ := os.UserHomeDir()
	preferred := []string{
		"/opt/homebrew/bin",
		"/opt/homebrew/sbin",
		"/usr/local/bin",
	}
	if home != "" {
		preferred = append(preferred,
			filepath.Join(home, ".local", "bin"),
			filepath.Join(home, ".volta", "bin"),
			filepath.Join(home, ".fnm", "current", "bin"),
			filepath.Join(home, ".asdf", "shims"),
		)
	}
	preferred = append(preferred, "/usr/bin", "/bin", "/usr/sbin", "/sbin")
	seen := make(map[string]struct{}, len(preferred)+8)
	parts := make([]string, 0, len(preferred)+8)
	for _, p := range preferred {
		if _, dup := seen[p]; !dup {
			seen[p] = struct{}{}
			parts = append(parts, p)
		}
	}
	for _, p := range filepath.SplitList(os.Getenv("PATH")) {
		if p == "" {
			continue
		}
		if _, dup := seen[p]; !dup {
			seen[p] = struct{}{}
			parts = append(parts, p)
		}
	}
	return strings.Join(parts, string(os.PathListSeparator))
}

func isDialUnavailable(err error) bool {
	if err == nil {
		return false
	}
	if errors.Is(err, syscall.ENOENT) || errors.Is(err, syscall.ECONNREFUSED) || errors.Is(err, os.ErrNotExist) {
		return true
	}
	var opErr *net.OpError
	if errors.As(err, &opErr) && opErr.Op == "dial" {
		return true
	}
	return false
}

// EnsureWorker guarantees the resident Flow UDS worker is accepting IPC v1 requests.
// Never launches Chrome. Safe under concurrent callers (serialized via ensureMu).
func (c *Client) EnsureWorker(ctx context.Context) error {
	if c == nil {
		return ErrFlowUnavailable
	}

	// Fast path without mutex when socket already answers /v1/health.
	probeCtx, probeCancel := context.WithTimeout(ctx, defaultProbeTimeout)
	h, err := c.healthDirect(probeCtx)
	probeCancel()
	if err == nil && h != nil && h.OK && h.IPCVersion == ExpectedIPCVersion {
		return nil
	}

	c.ensureMu.Lock()
	defer c.ensureMu.Unlock()

	// Re-probe inside lock in case another goroutine just woke the worker.
	probeCtx2, probeCancel2 := context.WithTimeout(ctx, defaultProbeTimeout)
	h2, err2 := c.healthDirect(probeCtx2)
	probeCancel2()
	if err2 == nil && h2 != nil && h2.OK && h2.IPCVersion == ExpectedIPCVersion {
		return nil
	}

	bin := c.DiscoverBin()
	if bin == "" {
		return fmt.Errorf("%w: google-flow-mcp binary not found and worker socket not listening", ErrFlowUnavailable)
	}

	ensureCtx, cancel := context.WithTimeout(ctx, defaultEnsureTimeout)
	defer cancel()

	cmd := exec.CommandContext(ensureCtx, bin, "ensure-worker")
	env := append([]string{}, os.Environ()...)
	env = setEnvVar(env, "PATH", augmentedPath())
	if c.cfg.HomeDir != "" {
		env = setEnvVar(env, "GOOGLE_FLOW_WORKER_HOME", c.cfg.HomeDir)
	}
	if c.cfg.SocketPath != "" {
		env = setEnvVar(env, "GOOGLE_FLOW_WORKER_SOCK", c.cfg.SocketPath)
	}
	for _, kv := range c.cfg.ExtraEnv {
		if idx := strings.IndexByte(kv, '='); idx > 0 {
			env = setEnvVar(env, kv[:idx], kv[idx+1:])
		}
	}
	cmd.Env = env

	var stdout, stderr bytes.Buffer
	cmd.Stdout = &stdout
	cmd.Stderr = &stderr

	runErr := cmd.Run()
	rawOut := strings.TrimSpace(stdout.String())
	if rawOut != "" {
		var resp EnsureWorkerResponse
		if jErr := json.Unmarshal([]byte(rawOut), &resp); jErr == nil {
			if resp.OK && resp.Ready && resp.IPCVersion == ExpectedIPCVersion {
				return nil
			}
			if resp.IPCVersion != "" && resp.IPCVersion != ExpectedIPCVersion {
				return fmt.Errorf("%w: incompatible ipc_version %q", ErrFlowUDSUnsupported, resp.IPCVersion)
			}
			if resp.Error != "" {
				return fmt.Errorf("%w: ensure-worker failed (%s)", ErrFlowUnavailable, resp.Error)
			}
		} else if runErr != nil {
			// Legacy pre-Stage-1 google-flow-mcp does not implement `ensure-worker` and prints usage/error text.
			return fmt.Errorf("%w: local google-flow-mcp does not support UDS IPC v1 ensure-worker", ErrFlowUDSUnsupported)
		}
	}
	if runErr != nil {
		errTxt := strings.TrimSpace(stderr.String())
		low := strings.ToLower(errTxt + " " + rawOut)
		if strings.Contains(low, "unknown") || strings.Contains(low, "usage") || strings.Contains(low, "invalid command") {
			return fmt.Errorf("%w: local google-flow-mcp does not support UDS IPC v1 ensure-worker", ErrFlowUDSUnsupported)
		}
		return fmt.Errorf("%w: ensure-worker failed: %v", ErrFlowUnavailable, runErr)
	}

	// Verify socket responds cleanly after exit 0.
	verifyCtx, verifyCancel := context.WithTimeout(ctx, defaultProbeTimeout)
	defer verifyCancel()
	h3, err3 := c.healthDirect(verifyCtx)
	if err3 != nil || h3 == nil || !h3.OK || h3.IPCVersion != ExpectedIPCVersion {
		return fmt.Errorf("%w: worker socket did not respond with IPC v1 health after ensure-worker", ErrFlowUnavailable)
	}
	return nil
}

func setEnvVar(env []string, key, val string) []string {
	prefix := key + "="
	for i, kv := range env {
		if strings.HasPrefix(kv, prefix) {
			env[i] = prefix + val
			return env
		}
	}
	return append(env, prefix+val)
}

func (c *Client) doJSON(ctx context.Context, method, reqPath string, reqBody any, dst any, ensureOnDialErr bool) error {
	var bodyBytes []byte
	if reqBody != nil {
		var err error
		bodyBytes, err = json.Marshal(reqBody)
		if err != nil {
			return fmt.Errorf("marshal flow ipc request: %w", err)
		}
	}

	attempt := func() (bool, error) {
		var rdr io.Reader
		if bodyBytes != nil {
			rdr = bytes.NewReader(bodyBytes)
		}
		req, err := http.NewRequestWithContext(ctx, method, "http://localhost"+reqPath, rdr)
		if err != nil {
			return false, err
		}
		req.Host = "localhost"
		req.Header.Set("Accept", "application/json")
		if bodyBytes != nil {
			req.Header.Set("Content-Type", "application/json")
		}

		resp, err := c.httpClient.Do(req)
		if err != nil {
			return isDialUnavailable(err), err
		}
		defer resp.Body.Close()

		raw, readErr := io.ReadAll(io.LimitReader(resp.Body, maxIPCResponseBytes+1))
		if readErr != nil {
			return false, readErr
		}
		if len(raw) > maxIPCResponseBytes {
			return false, fmt.Errorf("flow ipc response exceeded %d bytes", maxIPCResponseBytes)
		}

		if resp.StatusCode < 200 || resp.StatusCode >= 300 {
			var env ipcErrorEnvelope
			if json.Unmarshal(raw, &env) == nil && env.Error.Code != "" {
				return false, &IPCError{
					StatusCode: resp.StatusCode,
					Code:       env.Error.Code,
					Message:    env.Error.Message,
					Retryable:  env.Error.Retryable,
					Details:    env.Error.Details,
				}
			}
			return false, &IPCError{
				StatusCode: resp.StatusCode,
				Code:       "upstream_error",
				Message:    strings.TrimSpace(string(raw)),
				Retryable:  resp.StatusCode >= 500,
			}
		}

		if dst != nil && len(raw) > 0 {
			if err := json.Unmarshal(raw, dst); err != nil {
				return false, fmt.Errorf("decode flow ipc response: %w", err)
			}
		}
		return false, nil
	}

	dialErr, err := attempt()
	if err == nil {
		return nil
	}
	if dialErr && ensureOnDialErr {
		if ensErr := c.EnsureWorker(ctx); ensErr != nil {
			return ensErr
		}
		_, err2 := attempt()
		return err2
	}
	if dialErr {
		return fmt.Errorf("%w: %v", ErrFlowUnavailable, err)
	}
	return err
}

func (c *Client) healthDirect(ctx context.Context) (*HealthResponse, error) {
	var out HealthResponse
	if err := c.doJSON(ctx, http.MethodGet, "/v1/health", nil, &out, false); err != nil {
		return nil, err
	}
	return &out, nil
}

// Health calls GET /v1/health over UDS (never launches Chrome).
// If ensureIfDown is true, invokes `ensure-worker` once on ENOENT/ECONNREFUSED.
func (c *Client) Health(ctx context.Context, ensureIfDown bool) (*HealthResponse, error) {
	var out HealthResponse
	if err := c.doJSON(ctx, http.MethodGet, "/v1/health", nil, &out, ensureIfDown); err != nil {
		return nil, err
	}
	if out.IPCVersion != "" && out.IPCVersion != ExpectedIPCVersion {
		return nil, fmt.Errorf("%w: incompatible ipc_version %q", ErrFlowUDSUnsupported, out.IPCVersion)
	}
	return &out, nil
}

// SubmitVideo enqueues POST /v1/jobs/video over UDS (auto-ensuring worker on dial failure).
func (c *Client) SubmitVideo(ctx context.Context, req VideoRequest) (*JobResponse, error) {
	callCtx, cancel := context.WithTimeout(ctx, defaultSubmitTimeout)
	defer cancel()
	var out JobResponse
	if err := c.doJSON(callCtx, http.MethodPost, "/v1/jobs/video", req, &out, true); err != nil {
		return nil, err
	}
	return &out, nil
}

// SubmitImage enqueues POST /v1/jobs/image over UDS (auto-ensuring worker on dial failure).
func (c *Client) SubmitImage(ctx context.Context, req ImageRequest) (*JobResponse, error) {
	callCtx, cancel := context.WithTimeout(ctx, defaultSubmitTimeout)
	defer cancel()
	var out JobResponse
	if err := c.doJSON(callCtx, http.MethodPost, "/v1/jobs/image", req, &out, true); err != nil {
		return nil, err
	}
	return &out, nil
}

// SubmitAnimate enqueues POST /v1/jobs/animate over UDS (auto-ensuring worker on dial failure).
func (c *Client) SubmitAnimate(ctx context.Context, req AnimateRequest) (*JobResponse, error) {
	callCtx, cancel := context.WithTimeout(ctx, defaultSubmitTimeout)
	defer cancel()
	var out JobResponse
	if err := c.doJSON(callCtx, http.MethodPost, "/v1/jobs/animate", req, &out, true); err != nil {
		return nil, err
	}
	return &out, nil
}

// SubmitExport enqueues POST /v1/jobs/:flowJobID/export over UDS (auto-ensuring worker on dial failure).
func (c *Client) SubmitExport(ctx context.Context, flowJobID string, req ExportRequest) (*JobResponse, error) {
	callCtx, cancel := context.WithTimeout(ctx, defaultSubmitTimeout)
	defer cancel()
	var out JobResponse
	p := "/v1/jobs/" + url.PathEscape(flowJobID) + "/export"
	if err := c.doJSON(callCtx, http.MethodPost, p, req, &out, true); err != nil {
		return nil, err
	}
	return &out, nil
}

// GetJob calls GET /v1/jobs/:flowJobID with optional wait_seconds (0..30).
func (c *Client) GetJob(ctx context.Context, flowJobID string, waitSeconds int) (*JobResponse, error) {
	if waitSeconds < 0 {
		waitSeconds = 0
	}
	if waitSeconds > 30 {
		waitSeconds = 30
	}
	p := "/v1/jobs/" + url.PathEscape(flowJobID)
	if waitSeconds > 0 {
		p += "?wait_seconds=" + strconv.Itoa(waitSeconds)
	}
	timeout := time.Duration(waitSeconds)*time.Second + 10*time.Second
	callCtx, cancel := context.WithTimeout(ctx, timeout)
	defer cancel()
	var out JobResponse
	if err := c.doJSON(callCtx, http.MethodGet, p, nil, &out, true); err != nil {
		return nil, err
	}
	return &out, nil
}

// CancelJob calls POST /v1/jobs/:flowJobID/cancel over UDS.
func (c *Client) CancelJob(ctx context.Context, flowJobID string, force bool) (*JobResponse, error) {
	callCtx, cancel := context.WithTimeout(ctx, 10*time.Second)
	defer cancel()
	var out JobResponse
	p := "/v1/jobs/" + url.PathEscape(flowJobID) + "/cancel"
	if err := c.doJSON(callCtx, http.MethodPost, p, CancelRequest{Force: force}, &out, false); err != nil {
		return nil, err
	}
	return &out, nil
}

// FindJobByRequestID probes recent jobs via GET /v1/jobs?limit=50 (without invoking ensure-worker)
// to reconcile an ambiguous submit timeout/disconnect using the deterministic gateway request_id.
func (c *Client) FindJobByRequestID(ctx context.Context, requestID string) (*JobResponse, error) {
	if strings.TrimSpace(requestID) == "" {
		return nil, nil
	}
	callCtx, cancel := context.WithTimeout(ctx, 2*time.Second)
	defer cancel()
	var out struct {
		OK   bool          `json:"ok"`
		Jobs []JobResponse `json:"jobs"`
	}
	if err := c.doJSON(callCtx, http.MethodGet, "/v1/jobs?limit=50", nil, &out, false); err != nil {
		return nil, err
	}
	for i := range out.Jobs {
		if out.Jobs[i].RequestID != nil && *out.Jobs[i].RequestID == requestID {
			match := out.Jobs[i]
			return &match, nil
		}
	}
	return nil, nil
}

// ReadOnlySnapshot reads Flow status & credits strictly read-only without EVER invoking ensure-worker
// or launching Chrome:
//  1. If worker.sock exists and responds to GET /v1/health (<800ms), uses live UDS health.
//  2. Otherwise reads local `<HomeDir>/credits.json` and `<HomeDir>/ready.json`.
func (c *Client) ReadOnlySnapshot(ctx context.Context) UpstreamFlowSummary {
	if c == nil {
		return UpstreamFlowSummary{
			Available: false,
			Source:    "unavailable",
			State:     "unavailable",
		}
	}

	// 1. Live UDS GET /v1/health if socket file already exists (never calls ensure-worker!).
	if strings.TrimSpace(c.cfg.SocketPath) != "" {
		if _, statErr := os.Stat(c.cfg.SocketPath); statErr == nil {
			probeCtx, cancel := context.WithTimeout(ctx, 800*time.Millisecond)
			h, err := c.healthDirect(probeCtx)
			cancel()
			if err == nil && h != nil && h.OK && h.IPCVersion == ExpectedIPCVersion {
				state := h.State
				if state == "" {
					state = "idle"
				}
				return UpstreamFlowSummary{
					Available:              true,
					Source:                 "uds",
					State:                  state,
					Credits:                h.Credits,
					CreditsResetText:       h.CreditsResetText,
					PlanTier:               h.PlanTier,
					CreditsExhausted:       h.CreditsExhausted,
					CreditsExhaustedReason: h.CreditsExhaustedReason,
					BlockedReason:          h.BlockedReason,
					ActiveCount:            h.ActiveCount,
					QueuedCount:            h.QueuedCount,
					MaxRunning:             h.MaxRunning,
					FetchedAtISO:           h.CreditsFetchedAtISO,
				}
			}
		}
	}

	// 2. Pure disk read-only fallback: credits.json + ready.json (zero process spawn, zero writes).
	creditsSnap := c.readCreditsDisk()
	readySnap := c.readReadyDisk()

	if creditsSnap == nil && readySnap == nil {
		state := "unavailable"
		if c.DiscoverBin() != "" {
			state = "offline"
		}
		return UpstreamFlowSummary{
			Available: false,
			Source:    "unavailable",
			State:     state,
		}
	}

	summary := UpstreamFlowSummary{
		Available: true,
		Source:    "snapshot",
		State:     "offline",
	}

	if readySnap != nil {
		if readySnap.PID > 0 && isPIDAlive(readySnap.PID) && readySnap.State != "" {
			summary.State = readySnap.State
			summary.ActiveCount = readySnap.ActiveCount
			summary.QueuedCount = readySnap.QueuedCount
			summary.MaxRunning = readySnap.MaxRunning
			summary.BlockedReason = readySnap.BlockedReason
		} else {
			summary.State = "offline"
			summary.MaxRunning = readySnap.MaxRunning
		}
		summary.Credits = readySnap.Credits
		summary.CreditsResetText = readySnap.CreditsResetText
		summary.PlanTier = readySnap.PlanTier
		summary.CreditsExhausted = readySnap.CreditsExhausted
		summary.CreditsExhaustedReason = readySnap.CreditsExhaustedReason
		if readySnap.CreditsFetchedAt != nil && *readySnap.CreditsFetchedAt > 0 {
			iso := time.UnixMilli(*readySnap.CreditsFetchedAt).UTC().Format(time.RFC3339Nano)
			summary.FetchedAtISO = &iso
		}
	}

	if creditsSnap != nil {
		if creditsSnap.Credits != nil {
			summary.Credits = creditsSnap.Credits
		}
		if creditsSnap.ResetText != nil {
			summary.CreditsResetText = creditsSnap.ResetText
		}
		if creditsSnap.PlanTier != nil {
			summary.PlanTier = creditsSnap.PlanTier
		}
		if creditsSnap.FetchedAtISO != nil && *creditsSnap.FetchedAtISO != "" {
			summary.FetchedAtISO = creditsSnap.FetchedAtISO
		} else if creditsSnap.FetchedAt != nil && *creditsSnap.FetchedAt > 0 {
			iso := time.UnixMilli(*creditsSnap.FetchedAt).UTC().Format(time.RFC3339Nano)
			summary.FetchedAtISO = &iso
		}
		exhausted, reason := evaluateDiskCreditsExhausted(creditsSnap, c.nowFn())
		summary.CreditsExhausted = exhausted
		summary.CreditsExhaustedReason = reason
	}

	return summary
}

func (c *Client) readCreditsDisk() *CreditsDiskSnapshot {
	if strings.TrimSpace(c.cfg.HomeDir) == "" {
		return nil
	}
	raw, err := os.ReadFile(filepath.Join(c.cfg.HomeDir, "credits.json"))
	if err != nil {
		return nil
	}
	var snap CreditsDiskSnapshot
	if err := json.Unmarshal(raw, &snap); err != nil {
		return nil
	}
	return &snap
}

func (c *Client) readReadyDisk() *ReadyDiskSnapshot {
	if strings.TrimSpace(c.cfg.HomeDir) == "" {
		return nil
	}
	raw, err := os.ReadFile(filepath.Join(c.cfg.HomeDir, "ready.json"))
	if err != nil {
		return nil
	}
	var snap ReadyDiskSnapshot
	if err := json.Unmarshal(raw, &snap); err != nil {
		return nil
	}
	return &snap
}

func evaluateDiskCreditsExhausted(snap *CreditsDiskSnapshot, now time.Time) (bool, *string) {
	if snap == nil || snap.Credits == nil {
		return false, nil
	}
	if snap.FetchedAt != nil && *snap.FetchedAt > 0 {
		ageMs := now.UnixMilli() - *snap.FetchedAt
		if ageMs > int64(DefaultCreditsMaxAgeSec)*1000 {
			return false, nil
		}
	}
	if *snap.Credits <= 0 {
		reason := "credits_exhausted: 0 Flow credits remaining"
		if snap.ResetText != nil && strings.TrimSpace(*snap.ResetText) != "" {
			reason += " (resets " + strings.TrimSpace(*snap.ResetText) + ")"
		}
		return true, &reason
	}
	return false, nil
}

func isPIDAlive(pid int) bool {
	if pid <= 0 {
		return false
	}
	err := syscall.Kill(pid, 0)
	return err == nil || errors.Is(err, syscall.EPERM)
}
