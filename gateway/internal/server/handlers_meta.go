package server

import (
	"fmt"
	"net/http"
	"strings"
	"time"

	"github.com/ginhoor/gemini-worker-mcp/gateway/internal/keystore"
	"github.com/ginhoor/gemini-worker-mcp/gateway/internal/queue"
	"github.com/ginhoor/gemini-worker-mcp/gateway/internal/security"
)

func (s *Server) handleFail2BanStatus(w http.ResponseWriter, _ *http.Request, key keystore.Record, clientIP string) {
	snap := s.fail2ban.Snapshot()
	s.audit.Log("fail2ban_status_ok ip=%s key=%s active_bans=%d tracked=%d", clientIP, key.KeyID, snap.ActiveBansCount, snap.TrackedEntries)
	s.writeJSON(w, http.StatusOK, map[string]any{
		"window_seconds":            snap.WindowSeconds,
		"max_failures":              snap.MaxFailures,
		"ban_duration_seconds":      snap.BanDurationSeconds,
		"max_entries":               snap.MaxEntries,
		"trusted_cidrs":             snap.TrustedCIDRs,
		"auth_missing_max_failures": s.opts.Fail2BanAuthMissingMaxFailures,
		"tracked_entries":           snap.TrackedEntries,
		"active_bans_count":         snap.ActiveBansCount,
		"active_bans":               snap.ActiveBans,
	})
}

func (s *Server) handleFail2BanUnban(w http.ResponseWriter, r *http.Request, key keystore.Record, clientIP string) {
	body, apiErr := s.readJSONBody(w, r, s.opts.MaxJSONBodyBytes)
	if apiErr != nil {
		s.writeAPIError(w, apiErr)
		return
	}
	rawIP, ok := body["ip"].(string)
	if !ok || strings.TrimSpace(rawIP) == "" {
		s.writeAPIError(w, errBadRequest("invalid_parameter", "ip", "Parameter 'ip' is required and must be a valid IPv4 or IPv6 address."))
		return
	}
	trimmed := strings.TrimSpace(rawIP)
	var targetIP string
	if trimmed == security.InvalidProxyClientIP {
		targetIP = security.InvalidProxyClientIP
	} else if addr, valid := security.ParseIP(trimmed); valid {
		targetIP = addr.String()
	} else {
		s.writeAPIError(w, errBadRequest("invalid_parameter", "ip", fmt.Sprintf("Invalid IP address %q.", trimmed)))
		return
	}

	unbanned := s.fail2ban.Unban(targetIP)
	if s.authMissingFail2Ban != nil {
		_ = s.authMissingFail2Ban.Unban(targetIP)
	}
	snap := s.fail2ban.Snapshot()
	s.audit.Log("fail2ban_unban ip=%s key=%s target_ip=%s unbanned=%v", clientIP, key.KeyID, targetIP, unbanned)
	s.writeJSON(w, http.StatusOK, map[string]any{
		"ok":                true,
		"ip":                targetIP,
		"unbanned":          unbanned,
		"tracked_entries":   snap.TrackedEntries,
		"active_bans_count": snap.ActiveBansCount,
	})
}

func (s *Server) handleModels(w http.ResponseWriter, _ *http.Request, key keystore.Record, clientIP string) {
	models := queue.ListModels(s.opts.DataDir, s.opts.ConfigPath)
	s.audit.Log("models_ok ip=%s key=%s", clientIP, key.KeyID)
	s.writeJSON(w, http.StatusOK, map[string]any{
		"object": "list",
		"data":   models,
	})
}

func (s *Server) handleHealth(w http.ResponseWriter, r *http.Request, key keystore.Record, clientIP string) {
	activeTotal, queuedTotal, myActive, err := s.queueStore.HealthCounts(r.Context(), key.KeyID)
	if err != nil {
		s.audit.Log("health_db_err ip=%s key=%s err=%v", clientIP, key.KeyID, err)
		s.writeAPIError(w, errInternal("Failed to read queue status."))
		return
	}

	maxRunning := queue.DefaultMaxRunning
	if cfg := queue.ReadJSONFileMap(s.opts.ConfigPath); cfg != nil {
		if rawMax, ok := asStrictInt(cfg["max_running"]); ok {
			if rawMax < queue.MaxRunningLowerBound {
				rawMax = queue.MaxRunningLowerBound
			}
			if rawMax > queue.MaxRunningUpperBound {
				rawMax = queue.MaxRunningUpperBound
			}
			maxRunning = rawMax
		}
	}

	runnerOnline := s.queueStore.IsRunnerOnline()
	paused := s.queueStore.IsPaused()
	snap := s.queueStore.RunnerSnapshot()
	workerState, _ := snap["state"].(string)

	var blockerCode any
	if paused || workerState == "paused" {
		blockerCode = "paused"
	} else if !runnerOnline {
		blockerCode = "runner_offline"
	} else if workerState != "" {
		_, isNormal := queue.NormalRunnerStates[workerState]
		_, isWait := queue.ComposerWaitStates[workerState]
		if !isNormal && !isWait {
			blockerCode = s.sanitize(workerState)
		}
	}

	geminiReady := runnerOnline && !paused && blockerCode == nil
	status := "offline"
	if geminiReady {
		status = "healthy"
	} else if runnerOnline {
		status = "degraded"
	}

	flowCircuitOpen, _ := snap["flow_circuit_open"].(bool)
	upstreamFlow := s.sanitizedUpstreamFlowMap(r.Context())

	s.audit.Log("health_ok ip=%s key=%s status=%s", clientIP, key.KeyID, status)
	s.writeJSON(w, http.StatusOK, map[string]any{
		"status":           status,
		"version":          s.opts.Version,
		"runner_online":    runnerOnline,
		"paused":           paused || workerState == "paused",
		"gemini_app_ready": geminiReady,
		"flow_upstream": map[string]any{
			"circuit_open":  flowCircuitOpen,
			"uds_available": upstreamFlow["source"] == "uds",
		},
		"upstream_flow": upstreamFlow,
		"blocker_code":  blockerCode,
		"queue": map[string]any{
			"active_total":   activeTotal,
			"queued_total":   queuedTotal,
			"max_running":    maxRunning,
			"my_active_jobs": myActive,
		},
	})
}

func (s *Server) handleUsage(w http.ResponseWriter, r *http.Request, key keystore.Record, clientIP string) {
	ctx := r.Context()
	utc := queue.ComputeUTCDayBounds(s.now())

	activeJobs, err := s.queueStore.CountActiveOwnedJobs(ctx, key.KeyID)
	if err != nil {
		s.writeAPIError(w, errInternal("Failed to read active job count."))
		return
	}
	jobsToday, err := s.queueStore.CountDailyOwnedJobs(ctx, key.KeyID, utc.StartTS, false)
	if err != nil {
		s.writeAPIError(w, errInternal("Failed to read daily job usage."))
		return
	}
	mediaToday, err := s.queueStore.CountDailyOwnedJobs(ctx, key.KeyID, utc.StartTS, true)
	if err != nil {
		s.writeAPIError(w, errInternal("Failed to read daily media usage."))
		return
	}

	keyUsage := map[string]any{
		"key_id":                key.KeyID,
		"date_utc":              utc.DateString,
		"rpm_limit":             key.RPMLimit,
		"active_jobs":           activeJobs,
		"max_concurrent_jobs":   key.MaxConcurrentJobs,
		"jobs_used_today":       jobsToday,
		"daily_job_quota":       key.DailyJobQuota,
		"media_jobs_used_today": mediaToday,
		"daily_media_quota":     key.DailyMediaQuota,
	}

	var upstream map[string]any
	if snap := queue.LoadUsageSnapshot(s.opts.DataDir); snap != nil {
		quota := queue.EvaluateQuotaExhaustion(snap, s.now(), 1800*time.Second)
		windows := make([]map[string]any, 0, len(snap.Items))
		for _, item := range snap.Items {
			var resetVal any
			if item.ResetText != nil {
				resetVal = s.sanitize(*item.ResetText)
			}
			windows = append(windows, map[string]any{
				"label":             s.sanitize(item.Label),
				"window":            item.Window,
				"percent_used":      item.PercentUsed,
				"percent_remaining": item.PercentRemaining,
				"reset_text":        resetVal,
			})
		}
		var exWin, exReset, credits any
		if quota != nil {
			exWin = quota.Window
			if quota.ResetText != nil {
				exReset = s.sanitize(*quota.ResetText)
			}
		}
		if snap.CreditsRemaining != nil {
			credits = *snap.CreditsRemaining
		}
		upstream = map[string]any{
			"available":         true,
			"fetched_at_iso":    snap.FetchedAtISO,
			"quota_exhausted":   quota != nil,
			"exhausted_window":  exWin,
			"reset_text":        exReset,
			"credits_remaining": credits,
			"windows":           windows,
		}
	} else {
		upstream = map[string]any{
			"available":         false,
			"fetched_at_iso":    nil,
			"quota_exhausted":   false,
			"exhausted_window":  nil,
			"reset_text":        nil,
			"credits_remaining": nil,
			"windows":           []any{},
		}
	}

	upstreamFlow := s.sanitizedUpstreamFlowMap(ctx)

	s.audit.Log("usage_ok ip=%s key=%s", clientIP, key.KeyID)
	s.writeJSON(w, http.StatusOK, map[string]any{
		"key_usage":       keyUsage,
		"upstream_gemini": upstream,
		"upstream_flow":   upstreamFlow,
	})
}

func (s *Server) verifyUpstreamReadyAndQuotaForSubmission(isMedia bool, provider string) *apiError {
	if s.queueStore.IsPaused() {
		return errServiceUnavailable("worker_paused", "Gemini Worker dispatch is currently paused.")
	}
	snap := s.queueStore.RunnerSnapshot()
	if snap != nil {
		if ws, _ := snap["state"].(string); ws == "paused" {
			return errServiceUnavailable("worker_paused", "Gemini Worker dispatch is currently paused.")
		}
	}

	flowCircuitOpen := false
	if snap != nil {
		flowCircuitOpen, _ = snap["flow_circuit_open"].(bool)
	}
	normProvider := strings.ToLower(strings.TrimSpace(provider))
	if isMedia && normProvider == "" {
		normProvider = "auto"
	}

	// Align with Swift DesktopQueue (App/Queue.swift:543-550):
	// Google Flow executes media jobs independently of Gemini.app UI readiness and Gemini.app quota
	// whenever provider == "flow" or (provider == "auto" && !flowCircuitOpen).
	if isMedia && (normProvider == "flow" || (normProvider == "auto" && !flowCircuitOpen)) {
		return nil
	}

	if snap != nil {
		if ws, _ := snap["state"].(string); ws != "" {
			_, isNormal := queue.NormalRunnerStates[ws]
			_, isWait := queue.ComposerWaitStates[ws]
			if !isNormal && !isWait {
				return errServiceUnavailable("gemini_ui_blocked", fmt.Sprintf("Gemini desktop UI is currently blocked (%s).", s.sanitize(ws)))
			}
		}
		if exhausted, _ := snap["quota_exhausted"].(bool); exhausted {
			return errRateLimited("upstream_quota_exhausted", "Upstream Gemini quota is currently exhausted.", 0, map[string]any{"x_limit_kind": "upstream"})
		}
	}
	if usage := queue.LoadUsageSnapshot(s.opts.DataDir); usage != nil {
		if quota := queue.EvaluateQuotaExhaustion(usage, s.now(), 1800*time.Second); quota != nil {
			extra := map[string]any{
				"x_limit_kind": "upstream",
				"x_window":     quota.Window,
			}
			resetSuffix := ""
			if quota.ResetText != nil && strings.TrimSpace(*quota.ResetText) != "" {
				safeReset := s.sanitize(*quota.ResetText)
				extra["x_reset_text"] = safeReset
				resetSuffix = " (" + safeReset + ")"
			}
			return errRateLimited(
				"upstream_quota_exhausted",
				fmt.Sprintf("Upstream Gemini quota exhausted: %s%s.", quota.Summary, resetSuffix),
				0,
				extra,
			)
		}
	}
	return nil
}

func (s *Server) mapEnqueueError(err error, key keystore.Record, parentJobID string, utc queue.UTCDayBounds) *apiError {
	switch err {
	case nil:
		return nil
	case queue.ErrIdempotencyConflict:
		return errConflict("idempotency_key_conflict", "Idempotency-Key", "Idempotency-Key was already used with a different request payload.")
	case queue.ErrJobNotFound:
		return errNotFound("job_not_found", fmt.Sprintf("Parent job '%s' not found.", parentJobID))
	case queue.ErrParentNotReady:
		return errConflict("parent_job_not_ready", "parent_job_id", "Parent job must be in 'done' state with an active Gemini chat conversation.")
	case queue.ErrTaskParentForbidden:
		return errForbidden("task_parent_forbidden", "Follow-ups on mode='task' jobs are strictly restricted to POST /v1/jobs/{id}/followup over direct loopback with 'jobs' scope.")
	case queue.ErrConversationBranched:
		return errConflict("conversation_already_branched", "parent_job_id", fmt.Sprintf("Parent job '%s' already has a follow-up turn; continue from the latest job ID.", parentJobID))
	case queue.ErrContextLengthExceeded:
		return errBadRequest("context_length_exceeded", "prompt", "Repeated consecutive prompt exceeds the 24000-character limit.")
	case queue.ErrConcurrencyLimit:
		return errRateLimited(
			"rate_limit_exceeded",
			fmt.Sprintf("Per-key concurrent job limit (%d) reached. Wait for active jobs to complete or cancel queued jobs.", key.MaxConcurrentJobs),
			4,
			map[string]any{"x_limit_kind": "max_concurrent_jobs"},
		)
	case queue.ErrDailyJobQuota:
		return errRateLimited(
			"key_quota_exceeded",
			fmt.Sprintf("Per-key daily job quota (%d) exhausted for %s UTC.", key.DailyJobQuota, utc.DateString),
			utc.SecondsUntilNextDay,
			map[string]any{"x_limit_kind": "daily_job_quota", "x_date_utc": utc.DateString},
		)
	case queue.ErrDailyMediaQuota:
		return errRateLimited(
			"key_quota_exceeded",
			fmt.Sprintf("Per-key daily media quota (%d) exhausted for %s UTC.", key.DailyMediaQuota, utc.DateString),
			utc.SecondsUntilNextDay,
			map[string]any{"x_limit_kind": "daily_media_quota", "x_date_utc": utc.DateString},
		)
	case queue.ErrMaxExportsPerJob:
		return errRateLimited(
			"key_quota_exceeded",
			fmt.Sprintf("Per-job secondary export limit (%d) reached for this job.", queue.MaxExportsPerJob),
			0,
			map[string]any{"x_limit_kind": "max_exports_per_job"},
		)
	default:
		return errInternal("Failed to enqueue job: " + s.sanitize(err.Error()))
	}
}

func (s *Server) mapFailedJobError(row *queue.JobRow) *apiError {
	rawErr := row.State
	if row.Error != nil && strings.TrimSpace(*row.Error) != "" {
		rawErr = *row.Error
	}
	lowerErr := strings.ToLower(rawErr)
	flowMeta := queue.ExtractFlowJobMetadata(row.Request)

	if strings.Contains(lowerErr, "credits_exhausted") {
		extra := map[string]any{"x_limit_kind": "upstream_flow"}
		if flowMeta != nil && flowMeta.CreditsResetText != nil && *flowMeta.CreditsResetText != "" {
			extra["credits_reset_text"] = s.sanitize(*flowMeta.CreditsResetText)
		}
		return &apiError{
			Status:      http.StatusTooManyRequests,
			Type:        "rate_limit_error",
			Code:        "credits_exhausted",
			Message:     s.sanitize(rawErr),
			JobID:       row.ID,
			ExtraFields: extra,
		}
	}
	if strings.Contains(lowerErr, "flow_blocked") || (flowMeta != nil && flowMeta.ErrorCode != nil && *flowMeta.ErrorCode == "flow_blocked") {
		extra := map[string]any{}
		if flowMeta != nil && flowMeta.BlockedReason != nil && *flowMeta.BlockedReason != "" {
			extra["blocked_reason"] = s.sanitize(*flowMeta.BlockedReason)
		}
		return &apiError{
			Status:      http.StatusServiceUnavailable,
			Type:        "service_unavailable_error",
			Code:        "flow_blocked",
			Message:     s.sanitize(rawErr),
			JobID:       row.ID,
			ExtraFields: extra,
		}
	}
	if strings.Contains(lowerErr, "credit_cap_exceeded") {
		return &apiError{
			Status:  http.StatusUnprocessableEntity,
			Type:    "invalid_request_error",
			Code:    "credit_cap_exceeded",
			Message: s.sanitize(rawErr),
			JobID:   row.ID,
		}
	}
	if strings.Contains(lowerErr, "unsupported_export") {
		return &apiError{
			Status:  http.StatusUnprocessableEntity,
			Type:    "invalid_request_error",
			Code:    "unsupported_export",
			Message: s.sanitize(rawErr),
			JobID:   row.ID,
		}
	}
	if rawErr == "quota_exhausted" || strings.HasPrefix(rawErr, "quota_exhausted:") {
		return &apiError{
			Status:  http.StatusTooManyRequests,
			Type:    "rate_limit_error",
			Code:    "upstream_quota_exhausted",
			Message: "Upstream Gemini quota exhausted: " + s.sanitize(rawErr),
			JobID:   row.ID,
		}
	}
	if row.State == "canceled" {
		return &apiError{
			Status:  http.StatusConflict,
			Type:    "conflict_error",
			Code:    "job_canceled",
			Message: fmt.Sprintf("Job '%s' was canceled.", row.ID),
			JobID:   row.ID,
		}
	}
	if rawErr == "stalled_timeout" || rawErr == "queue_expired" {
		return &apiError{
			Status:  http.StatusGatewayTimeout,
			Type:    "timeout_error",
			Code:    rawErr,
			Message: fmt.Sprintf("Upstream job timed out (%s).", rawErr),
			JobID:   row.ID,
		}
	}
	code := "upstream_generation_failed"
	if row.State == "unconfirmed" {
		code = "unconfirmed_send"
	}
	return errBadGateway(code, row.ID, fmt.Sprintf("Upstream Gemini execution did not complete (%s).", s.sanitize(rawErr)))
}
