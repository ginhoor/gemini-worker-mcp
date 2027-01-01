package server

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"path/filepath"
	"strconv"
	"strings"
	"sync"
	"time"

	"github.com/ginhoor/gemini-worker-mcp/gateway/internal/callback"
	"github.com/ginhoor/gemini-worker-mcp/gateway/internal/config"
	"github.com/ginhoor/gemini-worker-mcp/gateway/internal/flow"
	"github.com/ginhoor/gemini-worker-mcp/gateway/internal/keystore"
	"github.com/ginhoor/gemini-worker-mcp/gateway/internal/media"
	"github.com/ginhoor/gemini-worker-mcp/gateway/internal/queue"
	"github.com/ginhoor/gemini-worker-mcp/gateway/internal/security"
)

var forbiddenQueryCredentialParams = map[string]struct{}{
	"api_key":      {},
	"apikey":       {},
	"key":          {},
	"token":        {},
	"access_token": {},
}

type apiError struct {
	Status      int
	Type        string
	Code        string
	Param       string
	Message     string
	JobID       string
	RetryAfter  int
	ExtraFields map[string]any
	AllowHeader string
}

func errBadRequest(code, param, msg string) *apiError {
	return &apiError{Status: http.StatusBadRequest, Type: "invalid_request_error", Code: code, Param: param, Message: msg}
}

func errUnauthorized(code, msg string) *apiError {
	return &apiError{Status: http.StatusUnauthorized, Type: "authentication_error", Code: code, Message: msg}
}

func errForbidden(code, msg string) *apiError {
	return &apiError{Status: http.StatusForbidden, Type: "permission_error", Code: code, Message: msg}
}

func errNotFound(code, msg string) *apiError {
	return &apiError{Status: http.StatusNotFound, Type: "not_found_error", Code: code, Message: msg}
}

func errMethodNotAllowed(allowed string) *apiError {
	return &apiError{
		Status:      http.StatusMethodNotAllowed,
		Type:        "invalid_request_error",
		Code:        "method_not_allowed",
		Message:     "HTTP method not allowed on this endpoint. Allowed: " + allowed + ".",
		AllowHeader: allowed,
	}
}

func errConflict(code, param, msg string) *apiError {
	return &apiError{Status: http.StatusConflict, Type: "conflict_error", Code: code, Param: param, Message: msg}
}

func errConflictExtra(code, param, msg string, extra map[string]any) *apiError {
	return &apiError{Status: http.StatusConflict, Type: "conflict_error", Code: code, Param: param, Message: msg, ExtraFields: extra}
}

func errUnprocessable(code, param, msg string, extra map[string]any) *apiError {
	return &apiError{Status: http.StatusUnprocessableEntity, Type: "invalid_request_error", Code: code, Param: param, Message: msg, ExtraFields: extra}
}

func errPayloadTooLarge(maxBytes int64) *apiError {
	return &apiError{
		Status:  http.StatusRequestEntityTooLarge,
		Type:    "invalid_request_error",
		Code:    "payload_too_large",
		Message: fmt.Sprintf("JSON request payload exceeds the %d-byte limit.", maxBytes),
	}
}

func errRateLimited(code, msg string, retryAfter int, extra map[string]any) *apiError {
	return &apiError{
		Status:      http.StatusTooManyRequests,
		Type:        "rate_limit_error",
		Code:        code,
		Message:     msg,
		RetryAfter:  retryAfter,
		ExtraFields: extra,
	}
}

func errServiceUnavailable(code, msg string) *apiError {
	return &apiError{Status: http.StatusServiceUnavailable, Type: "service_unavailable_error", Code: code, Message: msg}
}

func errServiceUnavailableExtra(code, msg string, extra map[string]any) *apiError {
	return &apiError{Status: http.StatusServiceUnavailable, Type: "service_unavailable_error", Code: code, Message: msg, ExtraFields: extra}
}

func errGatewayTimeout(jobID, msg string) *apiError {
	return &apiError{Status: http.StatusGatewayTimeout, Type: "timeout_error", Code: "gateway_timeout", Message: msg, JobID: jobID}
}

func errRequestTimeout(msg string) *apiError {
	return &apiError{Status: http.StatusRequestTimeout, Type: "timeout_error", Code: "request_timeout", Message: msg}
}

func errBadGateway(code, jobID, msg string) *apiError {
	return &apiError{Status: http.StatusBadGateway, Type: "upstream_error", Code: code, Message: msg, JobID: jobID}
}

func errInternal(msg string) *apiError {
	return &apiError{Status: http.StatusInternalServerError, Type: "server_error", Code: "internal_error", Message: msg}
}

// Server is the pure Go P2 HTTP/SSE/Media API Gateway over Gemini Worker's SQLite WAL queue
// and Google Flow's resident UDS HTTP IPC v1 worker.
type Server struct {
	opts                config.Options
	keyStore            *keystore.Store
	queueStore          *queue.Store
	cbStore             *callback.Store
	cbDispatcher        *callback.Dispatcher
	flowClient          *flow.Client
	fail2ban            *security.IPFail2Ban
	authMissingFail2Ban *security.IPFail2Ban
	rateLimiter         *security.RateLimiter
	audit               *security.AuditLogger
	mediaVerifier       *media.Verifier
	shortGate           chan struct{}
	longGate            chan struct{}
	extraPaths          []string

	httpServer *http.Server
	listener   net.Listener
	boundAddr  string
	boundPort  int

	bgCtx         context.Context
	bgCancel      context.CancelFunc
	bgWG          sync.WaitGroup
	syncMu        sync.Mutex
	activeSyncers map[string]struct{}

	mu       sync.RWMutex
	nowFn    func() time.Time
	pollStep time.Duration
	gcCancel context.CancelFunc
	gcDone   chan struct{}
}

// New creates a validated Server instance without starting network listeners yet.
func New(opts config.Options) (*Server, error) {
	if err := opts.ValidateAndNormalize(); err != nil {
		return nil, err
	}
	qStore, err := queue.Open(opts.DataDir)
	if err != nil {
		return nil, fmt.Errorf("open queue store: %w", err)
	}
	cbStore, err := callback.Open(opts.DataDir)
	if err != nil {
		_ = qStore.Close()
		return nil, fmt.Errorf("open callback store: %w", err)
	}

	extraPaths := []string{opts.DataDir, opts.ConfigPath, opts.FlowHomeDir, opts.FlowSocketPath}
	if resolved, err := filepath.EvalSymlinks(opts.DataDir); err == nil && resolved != "" && resolved != opts.DataDir {
		extraPaths = append(extraPaths, resolved)
	}
	if resolved, err := filepath.EvalSymlinks(opts.FlowHomeDir); err == nil && resolved != "" && resolved != opts.FlowHomeDir {
		extraPaths = append(extraPaths, resolved)
	}

	bgCtx, bgCancel := context.WithCancel(context.Background())
	auditLogger := security.NewAuditLogger(opts.DataDir, opts.MaxAuditLogBytes, extraPaths...)

	s := &Server{
		opts:       opts,
		keyStore:   keystore.NewStore(opts.DataDir),
		queueStore: qStore,
		cbStore:    cbStore,
		cbDispatcher: callback.NewDispatcher(callback.DispatcherConfig{
			DataDir:       opts.DataDir,
			OrcaBinPath:   opts.OrcaBinPath,
			PollInterval:  opts.CallbackPollInterval,
			RetryBackoffs: opts.CallbackRetryBackoffs,
			QueueStore:    qStore,
			CallbackStore: cbStore,
			AuditLogger:   auditLogger,
			ExtraPaths:    extraPaths,
		}),
		flowClient: flow.NewClient(flow.ClientConfig{
			HomeDir:              opts.FlowHomeDir,
			SocketPath:           opts.FlowSocketPath,
			BinPath:              opts.FlowBinPath,
			ConfigPath:           opts.ConfigPath,
			DisableAutoDiscovery: opts.DisableFlowDiscovery,
		}),
		fail2ban:      security.NewIPFail2Ban(opts.Fail2BanWindow, opts.Fail2BanMaxFailures, opts.Fail2BanBanDuration, opts.Fail2BanMaxEntries, opts.Fail2BanTrustedCIDRs...),
		rateLimiter:   security.NewRateLimiter(60 * time.Second),
		audit:         auditLogger,
		mediaVerifier: media.NewVerifier(),
		shortGate:     make(chan struct{}, opts.MaxShortRequests),
		longGate:      make(chan struct{}, opts.MaxLongConns),
		extraPaths:    extraPaths,
		bgCtx:         bgCtx,
		bgCancel:      bgCancel,
		activeSyncers: make(map[string]struct{}),
		nowFn:         time.Now,
		pollStep:      150 * time.Millisecond,
	}
	if opts.Fail2BanAuthMissingMaxFailures > 0 {
		s.authMissingFail2Ban = security.NewIPFail2Ban(
			opts.Fail2BanWindow,
			opts.Fail2BanAuthMissingMaxFailures,
			opts.Fail2BanBanDuration,
			opts.Fail2BanMaxEntries,
			opts.Fail2BanTrustedCIDRs...,
		)
	}
	s.httpServer = &http.Server{
		Handler:           s,
		ReadHeaderTimeout: opts.ReadHeaderTimeout,
		IdleTimeout:       120 * time.Second,
		MaxHeaderBytes:    16 * 1024,
	}
	return s, nil
}

// Start binds the loopback TCP listener and starts the background staging garbage collector.
func (s *Server) Start() error {
	ln, err := net.Listen("tcp", s.opts.ListenAddr())
	if err != nil {
		return fmt.Errorf("listen %s: %w", s.opts.ListenAddr(), err)
	}
	s.listener = ln
	s.boundAddr = ln.Addr().String()
	if tcpAddr, ok := ln.Addr().(*net.TCPAddr); ok {
		s.boundPort = tcpAddr.Port
	}

	gcCtx, cancel := context.WithCancel(context.Background())
	s.gcCancel = cancel
	s.gcDone = make(chan struct{})
	go s.runStagingGC(gcCtx)

	// Recover any interrupted gateway-owned Flow UDS jobs/exports from prior crash or restart.
	s.RecoverInflightFlowJobs(s.bgCtx)

	// Start persistent Orca callback scheduler (recovers interrupted/pending callbacks on startup).
	if s.cbDispatcher != nil {
		s.bgWG.Add(1)
		go func() {
			defer s.bgWG.Done()
			s.cbDispatcher.RunLoop(s.bgCtx)
		}()
	}

	go func() {
		_ = s.httpServer.Serve(ln)
	}()
	return nil
}

// Shutdown gracefully drains active HTTP/SSE requests, stops background Flow syncers & GC, and closes SQLite pools.
func (s *Server) Shutdown(ctx context.Context) error {
	var firstErr error
	if s.httpServer != nil {
		if err := s.httpServer.Shutdown(ctx); err != nil && !errors.Is(err, http.ErrServerClosed) {
			firstErr = err
		}
	}
	if s.bgCancel != nil {
		s.bgCancel()
	}
	s.bgWG.Wait()
	if s.flowClient != nil {
		s.flowClient.Close()
	}
	if s.gcCancel != nil {
		s.gcCancel()
		if s.gcDone != nil {
			<-s.gcDone
		}
	}
	if s.cbStore != nil {
		if err := s.cbStore.Close(); err != nil && firstErr == nil {
			firstErr = err
		}
	}
	if s.queueStore != nil {
		if err := s.queueStore.Close(); err != nil && firstErr == nil {
			firstErr = err
		}
	}
	return firstErr
}

// Close releases HTTP server/listener, background Flow syncers, staging GC, and SQLite resources immediately.
func (s *Server) Close() error {
	var firstErr error
	if s.httpServer != nil {
		if err := s.httpServer.Close(); err != nil && !errors.Is(err, http.ErrServerClosed) {
			firstErr = err
		}
	}
	if s.listener != nil {
		if err := s.listener.Close(); err != nil && !errors.Is(err, net.ErrClosed) && firstErr == nil {
			firstErr = err
		}
		s.listener = nil
	}
	if s.bgCancel != nil {
		s.bgCancel()
	}
	s.bgWG.Wait()
	if s.flowClient != nil {
		s.flowClient.Close()
	}
	if s.gcCancel != nil {
		s.gcCancel()
		if s.gcDone != nil {
			<-s.gcDone
		}
	}
	if s.cbStore != nil {
		if err := s.cbStore.Close(); err != nil && firstErr == nil {
			firstErr = err
		}
	}
	if s.queueStore != nil {
		if err := s.queueStore.Close(); err != nil && firstErr == nil {
			firstErr = err
		}
	}
	return firstErr
}

func (s *Server) BoundAddr() string                        { return s.boundAddr }
func (s *Server) BoundPort() int                           { return s.boundPort }
func (s *Server) Host() string                             { return s.opts.Host }
func (s *Server) KeyStore() *keystore.Store                { return s.keyStore }
func (s *Server) QueueStore() *queue.Store                 { return s.queueStore }
func (s *Server) CallbackStore() *callback.Store           { return s.cbStore }
func (s *Server) CallbackDispatcher() *callback.Dispatcher { return s.cbDispatcher }
func (s *Server) FlowClient() *flow.Client                 { return s.flowClient }
func (s *Server) Fail2Ban() *security.IPFail2Ban           { return s.fail2ban }

// SetClock overrides time across Server, QueueStore, CallbackDispatcher, Fail2Ban, and RateLimiter for deterministic tests.
func (s *Server) SetClock(fn func() time.Time) {
	s.mu.Lock()
	if fn == nil {
		s.nowFn = time.Now
	} else {
		s.nowFn = fn
	}
	s.mu.Unlock()
	s.queueStore.SetClock(fn)
	if s.cbDispatcher != nil {
		s.cbDispatcher.SetClock(fn)
	}
	s.fail2ban.SetClock(fn)
	if s.authMissingFail2Ban != nil {
		s.authMissingFail2Ban.SetClock(fn)
	}
	s.rateLimiter.SetClock(fn)
}

func (s *Server) SetPollStep(d time.Duration) {
	s.mu.Lock()
	if d > 0 {
		s.pollStep = d
	}
	s.mu.Unlock()
}

func (s *Server) now() time.Time {
	s.mu.RLock()
	fn := s.nowFn
	s.mu.RUnlock()
	return fn()
}

func (s *Server) pollInterval() time.Duration {
	s.mu.RLock()
	d := s.pollStep
	s.mu.RUnlock()
	return d
}

func (s *Server) runStagingGC(ctx context.Context) {
	defer close(s.gcDone)
	sweep := func() {
		media.SweepStaleStaging(ctx, s.opts.DataDir, func(c context.Context, jobID string) (media.StagingJobStatus, error) {
			state, exists, err := s.queueStore.GetJobState(c, jobID)
			if err != nil {
				return media.StagingJobBusy, err // Fail safe on DB error: do not prematurely delete staging.
			}
			if !exists {
				return media.StagingJobMissing, nil
			}
			if queue.IsBusyState(state) {
				return media.StagingJobBusy, nil
			}
			return media.StagingJobTerminal, nil
		}, 24*time.Hour, media.DefaultOrphanStagingGrace)
	}
	sweep()
	ticker := time.NewTicker(2 * time.Minute)
	defer ticker.Stop()
	for {
		select {
		case <-ctx.Done():
			return
		case <-ticker.C:
			sweep()
		}
	}
}

func (s *Server) sanitize(text string) string {
	return security.SanitizeText(text, s.extraPaths...)
}

func (s *Server) writeJSON(w http.ResponseWriter, status int, obj any) {
	data, err := json.Marshal(obj)
	if err != nil {
		data = []byte(`{"error":{"message":"internal serialization error","type":"server_error","param":null,"code":"internal_error"}}`)
		status = http.StatusInternalServerError
	}
	w.Header().Set("Content-Type", "application/json; charset=utf-8")
	w.Header().Set("Cache-Control", "no-store")
	w.Header().Set("X-Content-Type-Options", "nosniff")
	w.WriteHeader(status)
	_, _ = w.Write(data)
}

func (s *Server) writeAPIError(w http.ResponseWriter, apiErr *apiError) {
	if apiErr.RetryAfter > 0 {
		w.Header().Set("Retry-After", strconv.Itoa(apiErr.RetryAfter))
	}
	if apiErr.Status == http.StatusUnauthorized {
		w.Header().Set("WWW-Authenticate", `Bearer realm="gemini-worker-api"`)
	}
	if apiErr.JobID != "" {
		w.Header().Set("X-Gemini-Job-Id", apiErr.JobID)
	}
	if apiErr.AllowHeader != "" {
		w.Header().Set("Allow", apiErr.AllowHeader)
	}
	s.writeJSON(w, apiErr.Status, s.errorEnvelope(apiErr))
}

func (s *Server) errorEnvelope(apiErr *apiError) map[string]any {
	var paramVal any
	if apiErr.Param != "" {
		paramVal = apiErr.Param
	}
	errObj := map[string]any{
		"message": s.sanitize(apiErr.Message),
		"type":    apiErr.Type,
		"param":   paramVal,
		"code":    apiErr.Code,
	}
	if apiErr.JobID != "" {
		errObj["x_job_id"] = apiErr.JobID
	}
	for k, v := range apiErr.ExtraFields {
		errObj[k] = v
	}
	return map[string]any{"error": errObj}
}

func (s *Server) readJSONBody(w http.ResponseWriter, r *http.Request, maxBytes int64) (map[string]any, *apiError) {
	return s.readJSONBodyWithOpts(w, r, maxBytes, false)
}

func (s *Server) readJSONBodyAllowEmpty(w http.ResponseWriter, r *http.Request, maxBytes int64) (map[string]any, *apiError) {
	return s.readJSONBodyWithOpts(w, r, maxBytes, true)
}

func (s *Server) readJSONBodyWithOpts(w http.ResponseWriter, r *http.Request, maxBytes int64, allowEmpty bool) (map[string]any, *apiError) {
	if r.ContentLength > maxBytes {
		return nil, errPayloadTooLarge(maxBytes)
	}
	// Enforce a per-request body read deadline to prevent slow-POST goroutines from holding
	// shortGate/longGate slots indefinitely, while clearing it immediately afterward so
	// long-lived SSE / polling / streaming responses are unaffected.
	if s.opts.BodyReadTimeout > 0 {
		rc := http.NewResponseController(w)
		_ = rc.SetReadDeadline(time.Now().Add(s.opts.BodyReadTimeout))
		defer func() {
			_ = rc.SetReadDeadline(time.Time{})
		}()
	}
	limited := http.MaxBytesReader(w, r.Body, maxBytes)
	raw, err := io.ReadAll(limited)
	if err != nil {
		var maxErr *http.MaxBytesError
		if errors.As(err, &maxErr) {
			return nil, errPayloadTooLarge(maxBytes)
		}
		var netErr net.Error
		if errors.As(err, &netErr) && netErr.Timeout() {
			return nil, errRequestTimeout("Timed out reading HTTP request body.")
		}
		return nil, errBadRequest("invalid_json", "", "Failed to read request body.")
	}
	if len(strings.TrimSpace(string(raw))) == 0 {
		if allowEmpty {
			return map[string]any{}, nil
		}
		return nil, errBadRequest("invalid_json", "", "Request body must be a non-empty JSON object.")
	}
	var obj map[string]any
	if err := json.Unmarshal(raw, &obj); err != nil || obj == nil {
		return nil, errBadRequest("invalid_json", "", "Request body must be a valid JSON object.")
	}
	return obj, nil
}

// ServeHTTP implements custom deterministic routing with strict security guardrails and zero ServeMux redirects.
func (s *Server) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	clientIP := security.ResolveClientIP(r.RemoteAddr, r.Header.Values("X-Forwarded-For"), s.opts.TrustProxy)

	// 1. Validate Host header.
	if host := r.Host; host != "" {
		for _, ch := range host {
			if ch <= 0x20 || ch == 0x7F {
				s.writeAPIError(w, errBadRequest("invalid_host", "", "Invalid Host header."))
				return
			}
		}
	}

	// 2. Strict Origin / CORS enforcement.
	if origin := r.Header.Get("Origin"); origin != "" {
		if _, ok := s.opts.AllowedOrigins[origin]; !ok {
			s.audit.Log("blocked_origin ip=%s path=%s", clientIP, r.URL.Path)
			s.writeAPIError(w, errForbidden("origin_not_allowed", "Cross-origin browser requests are not allowed."))
			return
		}
		w.Header().Set("Access-Control-Allow-Origin", origin)
		w.Header().Set("Vary", "Origin")
		if r.Method == http.MethodOptions {
			w.Header().Set("Access-Control-Allow-Methods", "GET, HEAD, POST, DELETE, OPTIONS")
			w.Header().Set("Access-Control-Allow-Headers", "Authorization, Content-Type, Idempotency-Key, X-Gemini-Parent-Job-Id, X-Cancel-On-Disconnect, Range")
			w.WriteHeader(http.StatusNoContent)
			return
		}
	}

	// 3. Fail2Ban pre-check.
	if s.fail2ban.IsBanned(clientIP) {
		s.audit.Log("blocked_ban ip=%s method=%s path=%s", clientIP, r.Method, r.URL.Path)
		s.writeAPIError(w, errForbidden("ip_temporarily_banned", "Too many failed authentication attempts; IP is temporarily banned."))
		return
	}

	// 4. Hard-reject URL query credentials on ALL endpoints.
	for rawKey := range r.URL.Query() {
		if _, forbidden := forbiddenQueryCredentialParams[strings.ToLower(strings.TrimSpace(rawKey))]; forbidden {
			banned := s.fail2ban.RecordFailure(clientIP)
			s.audit.Log("auth_rejected_query_param ip=%s path=%s banned=%v", clientIP, r.URL.Path, banned)
			s.writeAPIError(w, errUnauthorized("invalid_api_key", "Passing API keys via URL query parameters is forbidden. Use 'Authorization: Bearer <api_key>'."))
			return
		}
	}

	// 5. Unauthenticated lightweight liveness probe /healthz.
	if r.URL.Path == "/healthz" {
		if r.Method != http.MethodGet {
			s.writeAPIError(w, errMethodNotAllowed("GET"))
			return
		}
		s.writeJSON(w, http.StatusOK, map[string]any{"ok": true})
		return
	}

	// 6. Bearer API Key authentication (zero plaintext logging, constant-time HMAC, fail-closed on corruption).
	rawAuth := strings.TrimSpace(r.Header.Get("Authorization"))
	bearer := extractBearerToken(rawAuth)
	if bearer == "" {
		banned := false
		if rawAuth == "" || strings.EqualFold(rawAuth, "bearer") {
			if s.authMissingFail2Ban != nil && !isFail2BanExemptUnauthPath(r.URL.Path) {
				if s.authMissingFail2Ban.RecordFailure(clientIP) {
					banned = s.fail2ban.Ban(clientIP)
				}
			}
			s.audit.Log("auth_missing ip=%s path=%s banned=%v", clientIP, r.URL.Path, banned)
		} else {
			banned = s.fail2ban.RecordFailure(clientIP)
			s.audit.Log("auth_failed ip=%s path=%s banned=%v", clientIP, r.URL.Path, banned)
		}
		s.writeAPIError(w, errUnauthorized("invalid_api_key", "Missing or malformed Authorization: Bearer <api_key> header."))
		return
	}

	reg, err := s.keyStore.LoadCached()
	if err != nil {
		s.audit.Log("registry_load_failed ip=%s err=%v", clientIP, err)
		s.writeAPIError(w, errServiceUnavailable("registry_corrupt", "API key registry is unreadable or corrupted; refusing requests fail-closed."))
		return
	}

	keyRec, err := keystore.Authenticate(bearer, reg, clientIP, s.now())
	if err != nil {
		banned := s.fail2ban.RecordFailure(clientIP)
		if errors.Is(err, keystore.ErrIPNotAllowed) {
			s.audit.Log("auth_cidr_denied ip=%s path=%s banned=%v", clientIP, r.URL.Path, banned)
			s.writeAPIError(w, errForbidden("ip_not_allowed", fmt.Sprintf("Client IP '%s' is not permitted by this API key's CIDR allowlist.", clientIP)))
			return
		}
		s.audit.Log("auth_failed ip=%s path=%s banned=%v", clientIP, r.URL.Path, banned)
		s.writeAPIError(w, errUnauthorized("invalid_api_key", "Invalid, expired, or revoked API key."))
		return
	}

	// 7. Per-key sliding-window RPM rate limit.
	allowed, retryAfter, _ := s.rateLimiter.CheckAndConsume(keyRec.KeyID, keyRec.RPMLimit)
	if !allowed {
		s.audit.Log("rate_limited_rpm ip=%s key=%s path=%s", clientIP, keyRec.KeyID, r.URL.Path)
		s.writeAPIError(w, errRateLimited(
			"rate_limit_exceeded",
			fmt.Sprintf("Per-key request rate limit (%d RPM) exceeded. Retry after %ds.", keyRec.RPMLimit, retryAfter),
			retryAfter,
			map[string]any{"x_limit_kind": "rpm"},
		))
		return
	}

	// 8. Separated short-request vs long-connection concurrency pools.
	isLong := isLongRunningRoute(r)
	gate := s.shortGate
	if isLong {
		gate = s.longGate
	}
	select {
	case gate <- struct{}{}:
		defer func() { <-gate }()
	case <-time.After(1500 * time.Millisecond):
		s.writeAPIError(w, errServiceUnavailable("server_busy", "Gateway concurrent connection pool is full; please retry shortly."))
		return
	case <-r.Context().Done():
		return
	}

	// 9. Route dispatch.
	s.routeAuthenticated(w, r, keyRec, clientIP)
}

func isFail2BanExemptUnauthPath(path string) bool {
	switch path {
	case "/", "/docs", "/docs/", "/openapi.json", "/v1/health", "/healthz":
		return true
	default:
		return false
	}
}

func extractBearerToken(authHeader string) string {
	trimmed := strings.TrimSpace(authHeader)
	if len(trimmed) < 7 || !strings.EqualFold(trimmed[:7], "bearer ") {
		return ""
	}
	return strings.TrimSpace(trimmed[7:])
}

func isLongRunningRoute(r *http.Request) bool {
	if r.Method == http.MethodPost && (r.URL.Path == "/v1/chat/completions" || r.URL.Path == "/v1/images/generations") {
		return true
	}
	if r.Method == http.MethodPost && strings.HasPrefix(r.URL.Path, "/v1/jobs/") &&
		(strings.HasSuffix(r.URL.Path, "/export") || strings.HasSuffix(r.URL.Path, "/answer") || strings.HasSuffix(r.URL.Path, "/recover")) {
		return true
	}
	if (r.Method == http.MethodGet || r.Method == http.MethodHead) && strings.HasPrefix(r.URL.Path, "/v1/jobs/") {
		if strings.Contains(r.URL.Path, "/media/") {
			return true
		}
		q := r.URL.Query()
		if v, err := strconv.Atoi(q.Get("wait_seconds")); err == nil && v > 0 {
			return true
		}
		if v, err := strconv.Atoi(q.Get("wait")); err == nil && v > 0 {
			return true
		}
	}
	return false
}

func (s *Server) requireScope(key keystore.Record, scope string) *apiError {
	if !key.HasScope(scope) {
		return errForbidden("insufficient_scope", fmt.Sprintf("API key '%s' lacks required scope '%s'.", key.KeyID, scope))
	}
	return nil
}

func (s *Server) isDirectLoopback(r *http.Request, clientIP string) bool {
	return security.IsDirectLoopback(r.RemoteAddr, r.Header, clientIP)
}

func (s *Server) isLoopbackJobsAdmin(r *http.Request, key keystore.Record, clientIP string) bool {
	return s.isDirectLoopback(r, clientIP) && key.HasJobsAdminScope()
}

func (s *Server) requireDirectLoopbackAndJobsScope(r *http.Request, key keystore.Record, clientIP, action string) *apiError {
	if !s.isDirectLoopback(r, clientIP) {
		s.audit.Log("loopback_denied ip=%s key=%s path=%s action=%s", clientIP, key.KeyID, r.URL.Path, action)
		return errForbidden("loopback_only", fmt.Sprintf("Action '%s' is strictly restricted to direct loopback connections (127.0.0.1 or ::1) without proxy forwarding headers.", action))
	}
	if !key.HasLocalJobsScope() {
		s.audit.Log("scope_denied ip=%s key=%s path=%s need=jobs action=%s", clientIP, key.KeyID, r.URL.Path, action)
		return errForbidden("insufficient_scope", fmt.Sprintf("API key '%s' lacks required scope 'jobs' (or 'local_jobs') for %s.", key.KeyID, action))
	}
	return nil
}

func (s *Server) routeAuthenticated(w http.ResponseWriter, r *http.Request, key keystore.Record, clientIP string) {
	// Reject raw encoded traversal or NUL bytes in RequestURI and EscapedPath before parsing segments.
	rawTargetPath := r.URL.EscapedPath()
	if r.RequestURI != "" {
		rawPart := r.RequestURI
		if qIdx := strings.IndexByte(rawPart, '?'); qIdx >= 0 {
			rawPart = rawPart[:qIdx]
		}
		if rawPart != "" {
			rawTargetPath = rawPart
		}
	}
	lowerRaw := strings.ToLower(rawTargetPath)
	lowerEscaped := strings.ToLower(r.URL.EscapedPath())
	hasTraversal := func(s string) bool {
		return strings.Contains(s, "%2e") ||
			strings.Contains(s, "%2f") ||
			strings.Contains(s, "%5c") ||
			strings.Contains(s, "%00") ||
			strings.Contains(s, "%25") ||
			strings.Contains(s, "..") ||
			strings.ContainsRune(s, '\\') ||
			strings.ContainsRune(s, '\x00')
	}
	if hasTraversal(lowerRaw) || hasTraversal(lowerEscaped) || strings.Contains(r.URL.Path, "..") || strings.ContainsRune(r.URL.Path, '\\') || strings.ContainsRune(r.URL.Path, '\x00') {
		s.audit.Log("blocked_traversal ip=%s key=%s path=%s", clientIP, key.KeyID, rawTargetPath)
		if strings.HasPrefix(lowerRaw, "/v1/jobs/") || strings.HasPrefix(lowerEscaped, "/v1/jobs/") {
			s.writeAPIError(w, errNotFound("media_not_found", "Requested resource not found."))
			return
		}
		s.writeAPIError(w, errNotFound("endpoint_not_found", "Unknown endpoint."))
		return
	}

	path := r.URL.Path
	switch path {
	case "/v1/models":
		if r.Method != http.MethodGet {
			s.writeAPIError(w, errMethodNotAllowed("GET"))
			return
		}
		s.handleModels(w, r, key, clientIP)
		return
	case "/v1/health":
		if r.Method != http.MethodGet {
			s.writeAPIError(w, errMethodNotAllowed("GET"))
			return
		}
		s.handleHealth(w, r, key, clientIP)
		return
	case "/v1/usage":
		if r.Method != http.MethodGet {
			s.writeAPIError(w, errMethodNotAllowed("GET"))
			return
		}
		if apiErr := s.requireScope(key, "usage:read"); apiErr != nil {
			s.writeAPIError(w, apiErr)
			return
		}
		s.handleUsage(w, r, key, clientIP)
		return
	case "/v1/admin/fail2ban":
		if r.Method != http.MethodGet {
			s.writeAPIError(w, errMethodNotAllowed("GET"))
			return
		}
		if apiErr := s.requireDirectLoopbackAndJobsScope(r, key, clientIP, "inspect fail2ban status"); apiErr != nil {
			s.writeAPIError(w, apiErr)
			return
		}
		s.handleFail2BanStatus(w, r, key, clientIP)
		return
	case "/v1/admin/fail2ban/unban":
		if r.Method != http.MethodPost {
			s.writeAPIError(w, errMethodNotAllowed("POST"))
			return
		}
		if apiErr := s.requireDirectLoopbackAndJobsScope(r, key, clientIP, "unban fail2ban IP"); apiErr != nil {
			s.writeAPIError(w, apiErr)
			return
		}
		s.handleFail2BanUnban(w, r, key, clientIP)
		return
	case "/v1/chat/completions":
		if r.Method != http.MethodPost {
			s.writeAPIError(w, errMethodNotAllowed("POST"))
			return
		}
		if apiErr := s.requireScope(key, "chat"); apiErr != nil {
			s.writeAPIError(w, apiErr)
			return
		}
		s.handleChatCompletions(w, r, key, clientIP)
		return
	case "/v1/jobs":
		switch r.Method {
		case http.MethodPost:
			s.handleCreateJob(w, r, key, clientIP)
		case http.MethodGet:
			if apiErr := s.requireScope(key, "jobs:read"); apiErr != nil {
				s.writeAPIError(w, apiErr)
				return
			}
			s.handleListJobs(w, r, key, clientIP)
		default:
			s.writeAPIError(w, errMethodNotAllowed("GET, POST"))
		}
		return
	case "/v1/images/generations":
		if r.Method != http.MethodPost {
			s.writeAPIError(w, errMethodNotAllowed("POST"))
			return
		}
		if apiErr := s.requireScope(key, "images"); apiErr != nil {
			s.audit.Log("scope_denied ip=%s key=%s path=%s need=images", clientIP, key.KeyID, path)
			s.writeAPIError(w, apiErr)
			return
		}
		s.handleImagesGenerations(w, r, key, clientIP)
		return
	case "/v1/videos/generations":
		if r.Method != http.MethodPost {
			s.writeAPIError(w, errMethodNotAllowed("POST"))
			return
		}
		if apiErr := s.requireScope(key, "videos"); apiErr != nil {
			s.audit.Log("scope_denied ip=%s key=%s path=%s need=videos", clientIP, key.KeyID, path)
			s.writeAPIError(w, apiErr)
			return
		}
		s.handleVideosGenerations(w, r, key, clientIP)
		return
	}

	if strings.HasPrefix(path, "/v1/jobs/") {
		suffix := strings.TrimPrefix(path, "/v1/jobs/")
		segs := strings.Split(suffix, "/")
		switch len(segs) {
		case 1:
			jobID := segs[0]
			if !safeJobIDRx.MatchString(jobID) {
				s.writeAPIError(w, errNotFound("job_not_found", "Job not found."))
				return
			}
			switch r.Method {
			case http.MethodGet:
				if apiErr := s.requireScope(key, "jobs:read"); apiErr != nil {
					s.writeAPIError(w, apiErr)
					return
				}
				s.handleGetJob(w, r, jobID, key, clientIP)
			case http.MethodDelete:
				s.handleCancelJob(w, r, jobID, key, clientIP)
			default:
				s.writeAPIError(w, errMethodNotAllowed("GET, DELETE"))
			}
			return

		case 2:
			jobID := segs[0]
			if !safeJobIDRx.MatchString(jobID) {
				s.writeAPIError(w, errNotFound("job_not_found", "Job not found."))
				return
			}
			switch segs[1] {
			case "cancel":
				if r.Method != http.MethodPost {
					s.writeAPIError(w, errMethodNotAllowed("POST"))
					return
				}
				s.handleCancelJob(w, r, jobID, key, clientIP)
				return
			case "export":
				if r.Method != http.MethodPost {
					s.writeAPIError(w, errMethodNotAllowed("POST"))
					return
				}
				s.handleExportJob(w, r, jobID, key, clientIP)
				return
			case "followup":
				if r.Method != http.MethodPost {
					s.writeAPIError(w, errMethodNotAllowed("POST"))
					return
				}
				s.handleFollowupJob(w, r, jobID, key, clientIP)
				return
			case "answer":
				if r.Method != http.MethodPost {
					s.writeAPIError(w, errMethodNotAllowed("POST"))
					return
				}
				s.handleAnswerJob(w, r, jobID, key, clientIP)
				return
			case "recover":
				if r.Method != http.MethodPost {
					s.writeAPIError(w, errMethodNotAllowed("POST"))
					return
				}
				s.handleRecoverJob(w, r, jobID, key, clientIP)
				return
			}

		case 3:
			if segs[1] == "media" {
				jobID := segs[0]
				filename := segs[2]
				if r.Method != http.MethodGet && r.Method != http.MethodHead {
					s.writeAPIError(w, errMethodNotAllowed("GET, HEAD"))
					return
				}
				if !key.CanDownloadMedia() {
					s.writeAPIError(w, errForbidden("insufficient_scope", fmt.Sprintf("API key '%s' lacks scope to download job media.", key.KeyID)))
					return
				}
				s.handleGetJobMedia(w, r, jobID, filename, key, clientIP)
				return
			}
		}
	}

	s.writeAPIError(w, errNotFound("endpoint_not_found", fmt.Sprintf("Unknown endpoint '%s %s'.", r.Method, path)))
}
