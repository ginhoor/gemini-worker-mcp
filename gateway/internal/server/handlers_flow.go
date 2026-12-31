package server

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"net/http"
	"os"
	"sort"
	"strconv"
	"strings"
	"time"

	"github.com/ginhoor/gemini-worker-mcp/gateway/internal/flow"
	"github.com/ginhoor/gemini-worker-mcp/gateway/internal/keystore"
	"github.com/ginhoor/gemini-worker-mcp/gateway/internal/media"
	"github.com/ginhoor/gemini-worker-mcp/gateway/internal/queue"
)

type flowVideoOptions struct {
	FlowModel          string
	Resolution         string
	DownloadQuality    string
	Count              int
	MaxCredits         int
	ExplicitMaxCredits bool
	HasFlowSpecific    bool
}

type flowImageOptions struct {
	FlowModel          string
	Resolution         string
	Thinking           string
	DownloadQuality    string
	Count              int
	MaxCredits         int
	ExplicitMaxCredits bool
	HasFlowSpecific    bool
}

func (s *Server) parseFlowVideoOptions(body map[string]any, provider, format string, settings flow.Settings) (flowVideoOptions, *apiError) {
	opts := flowVideoOptions{
		FlowModel:       flow.DefaultVideoModel,
		Resolution:      settings.VideoResolution,
		DownloadQuality: flow.DefaultDownloadQuality,
		Count:           1,
		MaxCredits:      settings.MaxCredits,
	}
	if opts.Resolution != "360p" && opts.Resolution != "720p" {
		opts.Resolution = flow.DefaultVideoResolution
	}
	if format == "gif" {
		opts.Resolution = "360p"
		opts.DownloadQuality = "gif"
	}

	if rawModel, ok := body["flow_model"]; ok && rawModel != nil {
		ms, ok := rawModel.(string)
		if !ok {
			return opts, errUnprocessable("invalid_parameter", "flow_model", "Parameter 'flow_model' must be a string ('omni', 'veo-lite', or 'veo-lite-lp').", nil)
		}
		canon, valid := flow.VideoModelAliases[strings.ToLower(strings.TrimSpace(ms))]
		if !valid {
			return opts, errUnprocessable("invalid_parameter", "flow_model", fmt.Sprintf("Unsupported flow_model '%s'. Use 'omni', 'veo-lite', or 'veo-lite-lp'.", s.sanitize(ms)), nil)
		}
		opts.FlowModel = canon
		opts.HasFlowSpecific = true
	}

	if rawRes, ok := body["resolution"]; ok && rawRes != nil {
		rs, ok := rawRes.(string)
		if !ok {
			return opts, errUnprocessable("invalid_parameter", "resolution", "Parameter 'resolution' must be '360p' or '720p'.", nil)
		}
		norm := strings.ToLower(strings.TrimSpace(rs))
		if _, valid := flow.VideoResolutions[norm]; !valid {
			return opts, errUnprocessable("invalid_parameter", "resolution", fmt.Sprintf("Unsupported video resolution '%s'. Use '360p' or '720p'.", s.sanitize(rs)), nil)
		}
		opts.Resolution = norm
		opts.HasFlowSpecific = true
	}

	if rawDQ, ok := body["download_quality"]; ok && rawDQ != nil {
		ds, ok := rawDQ.(string)
		if !ok {
			return opts, errUnprocessable("invalid_parameter", "download_quality", "Parameter 'download_quality' must be a string.", nil)
		}
		norm := strings.ToLower(strings.TrimSpace(ds))
		if _, valid := flow.VideoDownloadQualities[norm]; !valid {
			return opts, errUnprocessable("invalid_parameter", "download_quality", fmt.Sprintf("Unsupported video download_quality '%s'. Use 'original', 'gif', '360p', '720p', '1080p', or '4k'.", s.sanitize(ds)), nil)
		}
		opts.DownloadQuality = norm
		opts.HasFlowSpecific = true
	}

	if rawN, ok := body["n"]; ok && rawN != nil {
		n, ok := asStrictInt(rawN)
		if !ok || n < 1 || n > 4 {
			return opts, errUnprocessable("invalid_parameter", "n", "Parameter 'n' must be an integer between 1 and 4.", nil)
		}
		if n > 1 && provider == "gemini" {
			return opts, errUnprocessable("unsupported_parameter", "n", "Parameter 'n > 1' is only supported with Google Flow.", nil)
		}
		opts.Count = n
		if n > 1 {
			opts.HasFlowSpecific = true
		}
	}

	if rawMC, ok := body["max_credits"]; ok && rawMC != nil {
		mc, ok := asStrictInt(rawMC)
		if !ok || mc < 0 || mc > 10000 {
			return opts, errUnprocessable("invalid_parameter", "max_credits", "Parameter 'max_credits' must be an integer between 0 and 10000.", nil)
		}
		opts.MaxCredits = mc
		opts.ExplicitMaxCredits = true
		opts.HasFlowSpecific = true
	}

	return opts, nil
}

func (s *Server) parseFlowImageOptions(body map[string]any, provider string, settings flow.Settings) (flowImageOptions, *apiError) {
	opts := flowImageOptions{
		FlowModel:       flow.DefaultImageModel,
		Resolution:      flow.DefaultImageResolution,
		Thinking:        flow.DefaultImageThinking,
		DownloadQuality: flow.DefaultDownloadQuality,
		Count:           1,
		MaxCredits:      settings.MaxCredits,
	}

	if rawModel, ok := body["flow_model"]; ok && rawModel != nil {
		ms, ok := rawModel.(string)
		if !ok {
			return opts, errUnprocessable("invalid_parameter", "flow_model", "Parameter 'flow_model' must be a string ('nano-banana-3', 'nano-banana-2.1', or 'nano-banana-2-lite').", nil)
		}
		canon, valid := flow.ImageModelAliases[strings.ToLower(strings.TrimSpace(ms))]
		if !valid {
			return opts, errUnprocessable("invalid_parameter", "flow_model", fmt.Sprintf("Unsupported image flow_model '%s'. Use 'nano-banana-3', 'nano-banana-2.1', or 'nano-banana-2-lite'.", s.sanitize(ms)), nil)
		}
		opts.FlowModel = canon
		opts.HasFlowSpecific = true
	}

	if rawRes, ok := body["resolution"]; ok && rawRes != nil {
		rs, ok := rawRes.(string)
		if !ok {
			return opts, errUnprocessable("invalid_parameter", "resolution", "Parameter 'resolution' must be '1K' or '2K'.", nil)
		}
		canon, valid := flow.ImageResolutions[strings.ToLower(strings.TrimSpace(rs))]
		if !valid {
			return opts, errUnprocessable("invalid_parameter", "resolution", fmt.Sprintf("Unsupported image resolution '%s'. Use '1K' or '2K'.", s.sanitize(rs)), nil)
		}
		opts.Resolution = canon
		opts.HasFlowSpecific = true
	}

	if rawThink, ok := body["thinking"]; ok && rawThink != nil {
		ts, ok := rawThink.(string)
		if !ok {
			return opts, errUnprocessable("invalid_parameter", "thinking", "Parameter 'thinking' must be 'low', 'medium', or 'high'.", nil)
		}
		canon, valid := flow.ImageThinkingLevels[strings.ToLower(strings.TrimSpace(ts))]
		if !valid {
			return opts, errUnprocessable("invalid_parameter", "thinking", fmt.Sprintf("Unsupported thinking level '%s'. Use 'low', 'medium', or 'high'.", s.sanitize(ts)), nil)
		}
		opts.Thinking = canon
		opts.HasFlowSpecific = true
	}

	if rawDQ, ok := body["download_quality"]; ok && rawDQ != nil {
		ds, ok := rawDQ.(string)
		if !ok {
			return opts, errUnprocessable("invalid_parameter", "download_quality", "Parameter 'download_quality' must be a string.", nil)
		}
		norm := strings.ToLower(strings.TrimSpace(ds))
		if _, valid := flow.ImageDownloadQualities[norm]; !valid {
			return opts, errUnprocessable("invalid_parameter", "download_quality", fmt.Sprintf("Unsupported image download_quality '%s'. Use 'original', '1k', '2k', '4k', or '8k'.", s.sanitize(ds)), nil)
		}
		opts.DownloadQuality = norm
		opts.HasFlowSpecific = true
	}

	if rawN, ok := body["n"]; ok && rawN != nil {
		n, ok := asStrictInt(rawN)
		if !ok || n < 1 || n > 4 {
			return opts, errUnprocessable("invalid_parameter", "n", "Parameter 'n' must be an integer between 1 and 4.", nil)
		}
		if n > 1 && provider == "gemini" {
			return opts, errUnprocessable("unsupported_parameter", "n", "Parameter 'n > 1' is only supported with Google Flow.", nil)
		}
		opts.Count = n
		if n > 1 {
			opts.HasFlowSpecific = true
		}
	}

	if rawMC, ok := body["max_credits"]; ok && rawMC != nil {
		mc, ok := asStrictInt(rawMC)
		if !ok || mc < 0 || mc > 10000 {
			return opts, errUnprocessable("invalid_parameter", "max_credits", "Parameter 'max_credits' must be an integer between 0 and 10000.", nil)
		}
		opts.MaxCredits = mc
		opts.ExplicitMaxCredits = true
		opts.HasFlowSpecific = true
	}

	return opts, nil
}

func (s *Server) shouldRouteFlowViaUDS(provider string) (useFlow bool, explicitFlow bool, settings flow.Settings) {
	settings = flow.Settings{
		Enabled:         true,
		VideoResolution: flow.DefaultVideoResolution,
		MaxCredits:      flow.DefaultMaxCredits,
	}
	if s.flowClient != nil {
		settings = s.flowClient.LoadSettings()
	}

	norm := strings.ToLower(strings.TrimSpace(provider))
	if norm == "" {
		norm = "auto"
	}
	if norm == "gemini" {
		return false, false, settings
	}
	if norm == "flow" {
		return true, true, settings
	}

	// provider == "auto"
	if !settings.Enabled {
		return false, false, settings
	}
	if snap := s.queueStore.RunnerSnapshot(); snap != nil {
		if open, _ := snap["flow_circuit_open"].(bool); open {
			return false, false, settings
		}
	}
	if s.flowClient != nil && s.flowClient.HasConfiguredOrLiveEndpoint() {
		return true, false, settings
	}
	return false, false, settings
}

func (s *Server) mapFlowIPCError(err error) *apiError {
	if err == nil {
		return nil
	}
	if errors.Is(err, flow.ErrFlowUDSUnsupported) {
		return errServiceUnavailable("flow_uds_unavailable", "Local google-flow-mcp does not support UDS IPC v1; upgrade google-flow-mcp or use provider='auto'/'gemini'.")
	}
	if errors.Is(err, flow.ErrFlowUnavailable) {
		return errServiceUnavailable("flow_unavailable", "Google Flow UDS worker is unavailable.")
	}

	var ipcErr *flow.IPCError
	if !errors.As(err, &ipcErr) {
		return errServiceUnavailable("flow_unavailable", "Google Flow upstream request failed: "+s.sanitize(err.Error()))
	}

	safeMsg := s.sanitize(ipcErr.Message)
	if safeMsg == "" {
		safeMsg = ipcErr.Code
	}

	switch ipcErr.Code {
	case "credits_exhausted":
		extra := map[string]any{"x_limit_kind": "upstream_flow", "retryable": ipcErr.Retryable}
		if rt, ok := ipcErr.Details["credits_reset_text"].(string); ok && strings.TrimSpace(rt) != "" {
			extra["credits_reset_text"] = s.sanitize(rt)
		}
		if reqC, ok := asStrictInt(ipcErr.Details["required_credits"]); ok {
			extra["required_credits"] = reqC
		}
		if availC, ok := asStrictInt(ipcErr.Details["available_credits"]); ok {
			extra["available_credits"] = availC
		}
		return errRateLimited("credits_exhausted", safeMsg, 0, extra)

	case "flow_blocked":
		extra := map[string]any{"retryable": ipcErr.Retryable}
		if br, ok := ipcErr.Details["blocked_reason"].(string); ok && strings.TrimSpace(br) != "" {
			extra["blocked_reason"] = s.sanitize(br)
		}
		if auth, ok := ipcErr.Details["auth_state"].(string); ok && strings.TrimSpace(auth) != "" {
			extra["auth_state"] = s.sanitize(auth)
		}
		return errServiceUnavailableExtra("flow_blocked", safeMsg, extra)

	case "credit_cap_exceeded":
		extra := map[string]any{"retryable": ipcErr.Retryable}
		if est, ok := asStrictInt(ipcErr.Details["estimated_credits"]); ok {
			extra["estimated_credits"] = est
		}
		if mc, ok := asStrictInt(ipcErr.Details["max_credits"]); ok {
			extra["max_credits"] = mc
		}
		return errUnprocessable("credit_cap_exceeded", "max_credits", safeMsg, extra)

	case "unsupported_export":
		extra := map[string]any{"retryable": ipcErr.Retryable}
		if allowed, ok := ipcErr.Details["allowed_qualities"]; ok {
			extra["allowed_qualities"] = allowed
		}
		if sk, ok := ipcErr.Details["source_kind"].(string); ok && sk != "" {
			extra["source_kind"] = s.sanitize(sk)
		}
		if ci, ok := asStrictInt(ipcErr.Details["clip_index"]); ok {
			extra["clip_index"] = ci
		}
		if ac, ok := asStrictInt(ipcErr.Details["available_clips"]); ok {
			extra["available_clips"] = ac
		}
		return errUnprocessable("unsupported_export", "", safeMsg, extra)

	case "invalid_request", "invalid_json":
		return errUnprocessable(ipcErr.Code, "", safeMsg, map[string]any{"retryable": ipcErr.Retryable})

	case "idempotency_conflict":
		return errConflictExtra("idempotency_conflict", "request_id", safeMsg, map[string]any{"retryable": false})

	case "busy":
		extra := map[string]any{"retryable": true}
		if ws, ok := ipcErr.Details["worker_state"].(string); ok && strings.TrimSpace(ws) != "" {
			extra["worker_state"] = s.sanitize(ws)
		}
		if ac, ok := asStrictInt(ipcErr.Details["active_count"]); ok {
			extra["active_count"] = ac
		}
		if qc, ok := asStrictInt(ipcErr.Details["queued_count"]); ok {
			extra["queued_count"] = qc
		}
		return errConflictExtra("busy", "", safeMsg, extra)

	case "job_not_found":
		return errNotFound("job_not_found", "Upstream Google Flow job not found.")

	case "payload_too_large":
		return errPayloadTooLarge(256 * 1024)

	case "request_timeout":
		return errRequestTimeout(safeMsg)

	default:
		extra := map[string]any{"retryable": ipcErr.Retryable}
		if ipcErr.StatusCode == http.StatusTooManyRequests {
			extra["x_limit_kind"] = "upstream_flow"
			return errRateLimited("credits_exhausted", safeMsg, 0, extra)
		}
		if ipcErr.StatusCode == http.StatusUnprocessableEntity {
			return errUnprocessable(ipcErr.Code, "", safeMsg, extra)
		}
		if ipcErr.StatusCode == http.StatusConflict {
			return errConflictExtra(ipcErr.Code, "", safeMsg, extra)
		}
		if ipcErr.StatusCode == http.StatusServiceUnavailable {
			return errServiceUnavailableExtra(ipcErr.Code, safeMsg, extra)
		}
		return errBadGateway("flow_upstream_error", "", safeMsg)
	}
}

// isFlowErrorAutoFallbackEligible returns true ONLY when it is guaranteed that Google Flow
// did NOT accept or bill the job (dial-only unavailability or explicit pre-enqueue rejection).
// Never returns true for context.Canceled, context.DeadlineExceeded, EOF, or other ambiguous post-dial errors.
func isFlowErrorAutoFallbackEligible(err error, explicitMaxCredits bool) bool {
	if err == nil {
		return false
	}
	if errors.Is(err, context.Canceled) || errors.Is(err, context.DeadlineExceeded) {
		return false
	}
	if errors.Is(err, flow.ErrFlowUnavailable) || errors.Is(err, flow.ErrFlowUDSUnsupported) {
		return true
	}
	var ipcErr *flow.IPCError
	if !errors.As(err, &ipcErr) {
		return false
	}
	switch ipcErr.Code {
	case "credits_exhausted", "flow_blocked", "busy", "internal_error", "request_timeout":
		return true
	case "credit_cap_exceeded":
		return !explicitMaxCredits
	default:
		return ipcErr.StatusCode >= 500
	}
}

type flowMediaSubmitSpec struct {
	Kind               string // "video" | "animate" | "image"
	Prompt             string
	AspectRatio        string
	VideoFormat        string
	Duration           *int
	TimeoutSec         int
	ExplicitFlow       bool
	ExplicitMaxCredits bool

	VideoOpts flowVideoOptions
	ImageOpts flowImageOptions

	StartFrame   *media.DecodedImage
	EndFrame     *media.DecodedImage
	ExtraRefs    []media.DecodedImage
	ScopedDedup  string
	PayloadHash  string
	BaseQueueReq map[string]any
}

func (s *Server) submitFlowMediaJob(
	ctx context.Context,
	key keystore.Record,
	spec flowMediaSubmitSpec,
) (queue.EnqueueResult, *apiError) {
	// Paused state ALWAYS blocks all submissions including provider=flow.
	if s.queueStore.IsPaused() {
		return queue.EnqueueResult{}, errServiceUnavailable("worker_paused", "Gemini Worker dispatch is currently paused.")
	}
	if snap := s.queueStore.RunnerSnapshot(); snap != nil {
		if ws, _ := snap["state"].(string); ws == "paused" {
			return queue.EnqueueResult{}, errServiceUnavailable("worker_paused", "Gemini Worker dispatch is currently paused.")
		}
	}

	// Fast read-only idempotency lookup before staging or touching UDS.
	if spec.ScopedDedup != "" {
		existing, lookupErr := s.queueStore.LookupIdempotent(ctx, spec.ScopedDedup, key.KeyID, spec.PayloadHash)
		if lookupErr != nil {
			return queue.EnqueueResult{}, s.mapEnqueueError(lookupErr, key, "", queue.ComputeUTCDayBounds(s.now()))
		}
		if existing != nil {
			return queue.EnqueueResult{Row: *existing, Replayed: true, UTCDay: queue.ComputeUTCDayBounds(s.now())}, nil
		}
	}

	// Validate aspect ratio for Flow images when explicitly targeting Flow.
	if spec.Kind == "image" && spec.ExplicitFlow {
		if _, ok := flow.ImageAspectRatios[spec.AspectRatio]; !ok {
			return queue.EnqueueResult{}, errUnprocessable("invalid_parameter", "aspect_ratio", fmt.Sprintf("Unsupported Google Flow image aspect_ratio '%s'.", s.sanitize(spec.AspectRatio)), nil)
		}
	}

	jobID, err := queue.NewJobID()
	if err != nil {
		return queue.EnqueueResult{}, errInternal("Failed to allocate job ID.")
	}

	// Stage inline images strictly inside 0700/0600 sandbox preserving start_frame / end_frame / refs slots.
	var allImages []media.DecodedImage
	startIdx := -1
	endIdx := -1
	if spec.StartFrame != nil {
		startIdx = len(allImages)
		allImages = append(allImages, *spec.StartFrame)
	}
	if spec.EndFrame != nil {
		endIdx = len(allImages)
		allImages = append(allImages, *spec.EndFrame)
	}
	refsStartIdx := len(allImages)
	allImages = append(allImages, spec.ExtraRefs...)

	staged := false
	cleanupStaging := func() {}
	var stagedPaths []string
	if len(allImages) > 0 {
		paths, cl, stageErr := media.StageReferenceImages(s.opts.DataDir, jobID, allImages)
		if stageErr != nil {
			return queue.EnqueueResult{}, errInternal("Failed to stage inline reference images.")
		}
		staged = true
		cleanupStaging = cl
		stagedPaths = paths
	}

	var startFramePath, endFramePath string
	var refPaths []string
	if startIdx >= 0 && startIdx < len(stagedPaths) {
		startFramePath = stagedPaths[startIdx]
	}
	if endIdx >= 0 && endIdx < len(stagedPaths) {
		endFramePath = stagedPaths[endIdx]
	}
	if refsStartIdx < len(stagedPaths) {
		refPaths = stagedPaths[refsStartIdx:]
	}

	reqPayload := make(map[string]any, len(spec.BaseQueueReq)+10)
	for k, v := range spec.BaseQueueReq {
		reqPayload[k] = v
	}
	if len(stagedPaths) > 0 {
		reqPayload["attachments"] = stagedPaths
	}
	if startFramePath != "" {
		reqPayload["flowStartFrame"] = startFramePath
	}
	if endFramePath != "" {
		reqPayload["flowEndFrame"] = endFramePath
	}
	if spec.Kind == "image" {
		reqPayload["flowModel"] = spec.ImageOpts.FlowModel
		reqPayload["flowResolution"] = spec.ImageOpts.Resolution
		reqPayload["flowThinking"] = spec.ImageOpts.Thinking
		reqPayload["flowDownloadQuality"] = spec.ImageOpts.DownloadQuality
		reqPayload["flowCount"] = spec.ImageOpts.Count
		reqPayload["flowMaxCredits"] = spec.ImageOpts.MaxCredits
	} else {
		reqPayload["flowModel"] = spec.VideoOpts.FlowModel
		reqPayload["flowResolution"] = spec.VideoOpts.Resolution
		reqPayload["flowDownloadQuality"] = spec.VideoOpts.DownloadQuality
		reqPayload["flowCount"] = spec.VideoOpts.Count
		reqPayload["flowMaxCredits"] = spec.VideoOpts.MaxCredits
	}

	// Atomically reserve row & enforce idempotency + concurrency + daily quotas BEFORE calling Flow UDS.
	reserved, rErr := s.queueStore.ReserveFlowJob(ctx, queue.EnqueueParams{
		JobID:             jobID,
		OwnerKeyID:        key.KeyID,
		ScopedDedup:       spec.ScopedDedup,
		PayloadSHA256:     spec.PayloadHash,
		RequestPayload:    reqPayload,
		IsMedia:           true,
		MaxConcurrentJobs: key.MaxConcurrentJobs,
		DailyJobQuota:     key.DailyJobQuota,
		DailyMediaQuota:   key.DailyMediaQuota,
	})
	if rErr != nil {
		if errors.Is(rErr, context.Canceled) || errors.Is(rErr, context.DeadlineExceeded) {
			_ = s.queueStore.DeletePendingFlowJob(context.Background(), jobID, key.KeyID)
		}
		if staged {
			cleanupStaging()
		}
		return queue.EnqueueResult{}, s.mapEnqueueError(rErr, key, "", reserved.UTCDay)
	}
	if reserved.Replayed {
		if staged {
			cleanupStaging()
		}
		return reserved, nil
	}

	rollbackAndFail := func(apiErr *apiError) (queue.EnqueueResult, *apiError) {
		_ = s.queueStore.DeletePendingFlowJob(context.Background(), jobID, key.KeyID)
		if staged {
			cleanupStaging()
		}
		return queue.EnqueueResult{}, apiErr
	}

	fallbackToGeminiOrFail := func(reason string, origErr *apiError) (queue.EnqueueResult, *apiError) {
		if spec.ExplicitFlow {
			return rollbackAndFail(origErr)
		}
		// Check Gemini App readiness and quota before requeuing to Gemini App.
		if gemErr := s.verifyUpstreamReadyAndQuotaForSubmission(true, "gemini"); gemErr != nil {
			return rollbackAndFail(gemErr)
		}
		patch := map[string]any{}
		// Gemini Omni native video durations are 10 or 15; normalize Flow durations cleanly on fallback.
		if spec.Kind != "image" && spec.VideoFormat != "gif" {
			dur := 10
			if spec.Duration != nil && *spec.Duration > 10 {
				dur = 15
			}
			patch["videoDuration"] = dur
		}
		requeued, reqErr := s.queueStore.RequeueFlowFallbackToGemini(context.Background(), jobID, key.KeyID, s.sanitize(reason), patch)
		if reqErr != nil {
			return rollbackAndFail(errInternal("Failed to fall back to Gemini App queue."))
		}
		return queue.EnqueueResult{Row: requeued, Replayed: false, UTCDay: reserved.UTCDay}, nil
	}

	// Preflight UDS health check (runs ensure-worker once if needed; NEVER launches Chrome!).
	health, hErr := s.flowClient.Health(ctx, true)
	if hErr != nil {
		if errors.Is(hErr, context.Canceled) || errors.Is(ctx.Err(), context.Canceled) {
			return rollbackAndFail(errRequestTimeout("Client disconnected before Google Flow submission."))
		}
		mapped := s.mapFlowIPCError(hErr)
		if isFlowErrorAutoFallbackEligible(hErr, spec.ExplicitMaxCredits) {
			return fallbackToGeminiOrFail(hErr.Error(), mapped)
		}
		return rollbackAndFail(mapped)
	}
	if strings.EqualFold(health.State, "blocked") {
		reason := "Google Flow requires manual verification in the Flow window."
		if health.BlockedReason != nil && strings.TrimSpace(*health.BlockedReason) != "" {
			reason = s.sanitize(*health.BlockedReason)
		}
		blockedErr := errServiceUnavailableExtra("flow_blocked", reason, map[string]any{"blocked_reason": reason, "retryable": true})
		return fallbackToGeminiOrFail("flow_blocked:"+reason, blockedErr)
	}

	// Submit directly to Flow UDS HTTP IPC v1.
	acceptTerms := true
	flowReqID := "gw-" + jobID
	var (
		flowJob   *flow.JobResponse
		submitErr error
	)

	switch spec.Kind {
	case "image":
		timeoutS := spec.TimeoutSec
		if timeoutS < 30 {
			timeoutS = 30
		}
		if timeoutS > 300 {
			timeoutS = 300
		}
		mc := spec.ImageOpts.MaxCredits
		flowJob, submitErr = s.flowClient.SubmitImage(ctx, flow.ImageRequest{
			Prompt:            spec.Prompt,
			Model:             spec.ImageOpts.FlowModel,
			AspectRatio:       spec.AspectRatio,
			Resolution:        spec.ImageOpts.Resolution,
			Thinking:          spec.ImageOpts.Thinking,
			Count:             spec.ImageOpts.Count,
			Attachments:       refPaths,
			DownloadQuality:   spec.ImageOpts.DownloadQuality,
			MaxCredits:        &mc,
			RequestID:         flowReqID,
			TimeoutS:          timeoutS,
			AcceptUploadTerms: &acceptTerms,
		})

	case "animate":
		dur := 8
		if spec.VideoFormat == "gif" {
			dur = 3
		} else if spec.Duration != nil {
			dur = *spec.Duration
		}
		if dur < 3 {
			dur = 3
		}
		if dur > 15 {
			dur = 15
		}
		timeoutS := spec.TimeoutSec
		if timeoutS < 30 {
			timeoutS = 30
		}
		if timeoutS > 600 {
			timeoutS = 600
		}
		mc := spec.VideoOpts.MaxCredits
		flowJob, submitErr = s.flowClient.SubmitAnimate(ctx, flow.AnimateRequest{
			StartFrame:        startFramePath,
			EndFrame:          endFramePath,
			Prompt:            spec.Prompt,
			Model:             spec.VideoOpts.FlowModel,
			AspectRatio:       spec.AspectRatio,
			Resolution:        spec.VideoOpts.Resolution,
			Duration:          dur,
			Count:             spec.VideoOpts.Count,
			DownloadQuality:   spec.VideoOpts.DownloadQuality,
			MaxCredits:        &mc,
			RequestID:         flowReqID,
			TimeoutS:          timeoutS,
			AcceptUploadTerms: &acceptTerms,
		})

	default: // "video"
		dur := 8
		if spec.VideoFormat == "gif" {
			dur = 3
		} else if spec.Duration != nil {
			dur = *spec.Duration
		}
		if dur < 3 {
			dur = 3
		}
		if dur > 15 {
			dur = 15
		}
		timeoutS := spec.TimeoutSec
		if timeoutS < 30 {
			timeoutS = 30
		}
		if timeoutS > 600 {
			timeoutS = 600
		}
		mc := spec.VideoOpts.MaxCredits
		flowJob, submitErr = s.flowClient.SubmitVideo(ctx, flow.VideoRequest{
			Prompt:            spec.Prompt,
			Model:             spec.VideoOpts.FlowModel,
			AspectRatio:       spec.AspectRatio,
			Resolution:        spec.VideoOpts.Resolution,
			Duration:          dur,
			Count:             spec.VideoOpts.Count,
			Attachments:       refPaths,
			DownloadQuality:   spec.VideoOpts.DownloadQuality,
			MaxCredits:        &mc,
			RequestID:         flowReqID,
			TimeoutS:          timeoutS,
			AcceptUploadTerms: &acceptTerms,
		})
	}

	mediaKind := "video"
	if spec.Kind == "image" {
		mediaKind = "image"
	}

	if submitErr != nil {
		var ipcErr *flow.IPCError
		isExplicitIPC := errors.As(submitErr, &ipcErr)
		isPreDialUnavailable := errors.Is(submitErr, flow.ErrFlowUnavailable) || errors.Is(submitErr, flow.ErrFlowUDSUnsupported)

		if isExplicitIPC || isPreDialUnavailable {
			mapped := s.mapFlowIPCError(submitErr)
			if isFlowErrorAutoFallbackEligible(submitErr, spec.ExplicitMaxCredits) {
				return fallbackToGeminiOrFail(submitErr.Error(), mapped)
			}
			return rollbackAndFail(mapped)
		}

		// Ambiguous post-dial error (context.Canceled, context.DeadlineExceeded, EOF, connection reset):
		// NEVER fall back to Gemini App (prevents double execution & double credit burn).
		// Probe Flow UDS by deterministic request_id to reconcile whether Flow actually enqueued it.
		probeCtx, probeCancel := context.WithTimeout(context.Background(), 2*time.Second)
		foundJob, probeErr := s.flowClient.FindJobByRequestID(probeCtx, flowReqID)
		probeCancel()

		clientCanceled := errors.Is(submitErr, context.Canceled) || errors.Is(ctx.Err(), context.Canceled)
		if probeErr == nil && foundJob != nil {
			// Flow DID accept the job! Bind it so tracking is never lost.
			meta := s.buildFlowJobMetadata(foundJob)
			actualModel := s.resolveFlowActualModel(foundJob, spec.Kind)
			boundRow, bindErr := s.queueStore.BindFlowJob(context.Background(), jobID, foundJob.JobID, actualModel, meta)
			if bindErr != nil {
				errMsg := "flow_submit_bind_failed_check_flow"
				_ = s.queueStore.UpdateFlowJobState(context.Background(), jobID, "unconfirmed", nil, &errMsg, &actualModel, nil, nil, meta)
				if staged {
					cleanupStaging()
				}
				return queue.EnqueueResult{}, errBadGateway("unconfirmed_send", jobID, "Upstream Google Flow submission status could not be confirmed; do not auto-resend.")
			}
			if clientCanceled {
				cancelCtx, cancelCancel := context.WithTimeout(context.Background(), 2*time.Second)
				_, _ = s.cancelGatewayFlowJob(cancelCtx, &boundRow, key.KeyID)
				cancelCancel()
				return queue.EnqueueResult{}, errRequestTimeout("Client disconnected during Google Flow submission; cancellation requested.")
			}
			if flow.IsTerminalState(foundJob.State) {
				s.applyFlowJobSnapshot(context.Background(), jobID, key.KeyID, foundJob, mediaKind, spec.ExplicitFlow)
				if refreshed, qErr := s.queueStore.GetOwnedJob(context.Background(), jobID, key.KeyID); qErr == nil && refreshed != nil {
					boundRow = *refreshed
				}
			} else {
				s.ensureFlowJobSyncer(jobID, key.KeyID, foundJob.JobID, mediaKind, spec.ExplicitFlow)
			}
			return queue.EnqueueResult{Row: boundRow, Replayed: false, UTCDay: reserved.UTCDay}, nil
		}

		if probeErr == nil && foundJob == nil {
			// Confirmed Flow UDS never persisted this request_id -> safe to roll back reservation (never fall back on disconnect).
			if clientCanceled {
				return rollbackAndFail(errRequestTimeout("Client disconnected before Google Flow accepted the job."))
			}
			return rollbackAndFail(errGatewayTimeout(jobID, "Timed out submitting job to Google Flow UDS; no upstream job was created."))
		}

		// Probe failed (UDS unreachable after POST): fail closed as unconfirmed (never delete blindly, never fall back).
		errMsg := "flow_submit_unconfirmed: " + s.sanitize(submitErr.Error())
		_ = s.queueStore.UpdateFlowJobState(
			context.Background(), jobID, "unconfirmed", nil, &errMsg, nil, nil, nil,
			queue.FlowJobMetadata{FlowState: "unconfirmed"},
		)
		if staged {
			cleanupStaging()
		}
		return queue.EnqueueResult{}, errBadGateway("unconfirmed_send", jobID, "Google Flow submission outcome is unconfirmed; inspect Flow before retrying.")
	}

	meta := s.buildFlowJobMetadata(flowJob)
	actualModel := s.resolveFlowActualModel(flowJob, spec.Kind)
	boundRow, bindErr := s.queueStore.BindFlowJob(context.Background(), jobID, flowJob.JobID, actualModel, meta)
	if bindErr != nil {
		return queue.EnqueueResult{}, errInternal("Failed to bind upstream Flow job.")
	}

	if flow.IsTerminalState(flowJob.State) {
		s.applyFlowJobSnapshot(context.Background(), jobID, key.KeyID, flowJob, mediaKind, spec.ExplicitFlow)
		if refreshed, qErr := s.queueStore.GetOwnedJob(context.Background(), jobID, key.KeyID); qErr == nil && refreshed != nil {
			boundRow = *refreshed
		}
	} else {
		s.ensureFlowJobSyncer(jobID, key.KeyID, flowJob.JobID, mediaKind, spec.ExplicitFlow)
	}

	return queue.EnqueueResult{Row: boundRow, Replayed: false, UTCDay: reserved.UTCDay}, nil
}

func (s *Server) resolveFlowActualModel(fj *flow.JobResponse, fallbackKind string) string {
	if fj != nil {
		if fj.ProviderMeta.Model != nil && strings.TrimSpace(*fj.ProviderMeta.Model) != "" {
			return "google-flow:" + s.sanitize(strings.TrimSpace(*fj.ProviderMeta.Model))
		}
		if fj.ProviderMeta.ModelInput != nil && strings.TrimSpace(*fj.ProviderMeta.ModelInput) != "" {
			return "google-flow:" + s.sanitize(strings.TrimSpace(*fj.ProviderMeta.ModelInput))
		}
	}
	if fallbackKind == "image" {
		return "google-flow:nano-banana-3"
	}
	return "google-flow:omni"
}

func (s *Server) buildFlowJobMetadata(fj *flow.JobResponse) queue.FlowJobMetadata {
	if fj == nil {
		return queue.FlowJobMetadata{}
	}
	meta := queue.FlowJobMetadata{
		FlowJobID:        fj.JobID,
		FlowKind:         fj.Kind,
		FlowState:        fj.State,
		EstimatedCredits: fj.EstimatedCredits,
		CreditsAfter:     fj.CreditsAfter,
		CreditsRemaining: fj.CreditsRemaining,
		CancelRequested:  fj.CancelRequested,
		ClientAction:     fj.ClientAction,
		DownloadQuality:  fj.ProviderMeta.DownloadQuality,
		ClipCount:        len(fj.ProviderMeta.ClipURLs),
	}
	if fj.Progress != nil && strings.TrimSpace(*fj.Progress) != "" {
		v := s.sanitize(*fj.Progress)
		meta.Progress = &v
	}
	if fj.CreditsResetText != nil && strings.TrimSpace(*fj.CreditsResetText) != "" {
		v := s.sanitize(*fj.CreditsResetText)
		meta.CreditsResetText = &v
	}
	if fj.BlockedReason != nil && strings.TrimSpace(*fj.BlockedReason) != "" {
		v := s.sanitize(*fj.BlockedReason)
		meta.BlockedReason = &v
	}
	if fj.ErrorCode != nil && strings.TrimSpace(*fj.ErrorCode) != "" {
		v := s.sanitize(*fj.ErrorCode)
		meta.ErrorCode = &v
	}
	if fj.ProviderMeta.Model != nil && strings.TrimSpace(*fj.ProviderMeta.Model) != "" {
		meta.FlowModel = s.sanitize(*fj.ProviderMeta.Model)
	} else if fj.ProviderMeta.ModelInput != nil {
		meta.FlowModel = s.sanitize(*fj.ProviderMeta.ModelInput)
	}
	if fj.ProviderMeta.Resolution != nil {
		meta.Resolution = s.sanitize(*fj.ProviderMeta.Resolution)
	}
	return meta
}

func (s *Server) ensureFlowJobSyncer(jobID, ownerKeyID, flowJobID, mediaKind string, explicitFlow bool) {
	if s.flowClient == nil || flowJobID == "" || flowJobID == "submitting" {
		return
	}
	syncKey := "job:" + jobID
	s.syncMu.Lock()
	if _, exists := s.activeSyncers[syncKey]; exists {
		s.syncMu.Unlock()
		return
	}
	if s.bgCtx.Err() != nil {
		s.syncMu.Unlock()
		return
	}
	s.activeSyncers[syncKey] = struct{}{}
	s.bgWG.Add(1)
	s.syncMu.Unlock()

	go func() {
		defer func() {
			s.syncMu.Lock()
			delete(s.activeSyncers, syncKey)
			s.syncMu.Unlock()
			s.bgWG.Done()
		}()

		consecutiveErrs := 0
		for {
			if s.bgCtx.Err() != nil {
				return
			}
			// Check if local row already transitioned to terminal (e.g. canceled via API).
			if state, exists, err := s.queueStore.GetJobState(s.bgCtx, jobID); err == nil {
				if !exists || !queue.IsBusyState(state) {
					return
				}
			}

			fj, err := s.flowClient.GetJob(s.bgCtx, flowJobID, 25)
			if err != nil {
				if s.bgCtx.Err() != nil {
					return
				}
				consecutiveErrs++
				var ipcErr *flow.IPCError
				if errors.As(err, &ipcErr) && ipcErr.Code == "job_not_found" {
					errMsg := "upstream_flow_job_not_found"
					_ = s.queueStore.UpdateFlowJobState(
						context.Background(), jobID, "error", nil, &errMsg, nil, nil, nil,
						queue.FlowJobMetadata{FlowJobID: flowJobID, FlowState: "error"},
					)
					media.CleanupJobStaging(s.opts.DataDir, jobID)
					return
				}
				if consecutiveErrs >= 10 {
					errMsg := s.sanitize("flow_sync_lost: " + err.Error())
					_ = s.queueStore.UpdateFlowJobState(
						context.Background(), jobID, "unconfirmed", nil, &errMsg, nil, nil, nil,
						queue.FlowJobMetadata{FlowJobID: flowJobID, FlowState: "unconfirmed"},
					)
					media.CleanupJobStaging(s.opts.DataDir, jobID)
					return
				}
				select {
				case <-s.bgCtx.Done():
					return
				case <-time.After(time.Duration(consecutiveErrs) * 400 * time.Millisecond):
				}
				continue
			}
			consecutiveErrs = 0

			done := s.applyFlowJobSnapshot(s.bgCtx, jobID, ownerKeyID, fj, mediaKind, explicitFlow)
			if done {
				return
			}

			select {
			case <-s.bgCtx.Done():
				return
			case <-time.After(50 * time.Millisecond):
			}
		}
	}()
}

// applyFlowJobSnapshot persists Flow job progress or terminal outputs/errors.
// Returns true if the job reached a terminal state or fell back to Gemini App.
func (s *Server) applyFlowJobSnapshot(
	ctx context.Context,
	jobID string,
	ownerKeyID string,
	fj *flow.JobResponse,
	mediaKind string,
	explicitFlow bool,
) bool {
	meta := s.buildFlowJobMetadata(fj)
	actualModel := s.resolveFlowActualModel(fj, mediaKind)

	if !flow.IsTerminalState(fj.State) {
		_ = s.queueStore.UpdateFlowJobState(ctx, jobID, "running", nil, nil, &actualModel, nil, nil, meta)
		return false
	}

	switch fj.State {
	case "done":
		var imgManJSON, vidManJSON *string
		if mediaKind == "image" || fj.Kind == "image" {
			man, err := s.ingestFlowImages(jobID, fj)
			if err != nil {
				errMsg := "flow_ingest_failed: " + s.sanitize(err.Error())
				_ = s.queueStore.UpdateFlowJobState(context.Background(), jobID, "error", nil, &errMsg, &actualModel, nil, nil, meta)
				media.CleanupJobStaging(s.opts.DataDir, jobID)
				return true
			}
			b, _ := json.Marshal(man)
			str := string(b)
			imgManJSON = &str
		} else {
			man, err := s.ingestFlowVideos(jobID, fj)
			if err != nil {
				errMsg := "flow_ingest_failed: " + s.sanitize(err.Error())
				_ = s.queueStore.UpdateFlowJobState(context.Background(), jobID, "error", nil, &errMsg, &actualModel, nil, nil, meta)
				media.CleanupJobStaging(s.opts.DataDir, jobID)
				return true
			}
			b, _ := json.Marshal(man)
			str := string(b)
			vidManJSON = &str
		}

		summary := fmt.Sprintf("Generated via Google Flow (%s)", meta.FlowModel)
		_ = s.queueStore.UpdateFlowJobState(context.Background(), jobID, "done", &summary, nil, &actualModel, imgManJSON, vidManJSON, meta)
		media.CleanupJobStaging(s.opts.DataDir, jobID)
		s.audit.Log("flow_job_done job=%s flow_job=%s kind=%s", jobID, fj.JobID, fj.Kind)
		return true

	case "canceled":
		var errPtr *string
		if fj.Error != nil && strings.TrimSpace(*fj.Error) != "" {
			v := s.sanitize(*fj.Error)
			errPtr = &v
		}
		_ = s.queueStore.UpdateFlowJobState(context.Background(), jobID, "canceled", nil, errPtr, &actualModel, nil, nil, meta)
		media.CleanupJobStaging(s.opts.DataDir, jobID)
		return true

	case "unconfirmed":
		// NEVER auto-resend or fall back on unconfirmed (prevents double credit burn).
		errMsg := "google_flow_unconfirmed_check_flow"
		if fj.Error != nil && strings.TrimSpace(*fj.Error) != "" {
			errMsg = s.sanitize(*fj.Error)
		}
		_ = s.queueStore.UpdateFlowJobState(context.Background(), jobID, "unconfirmed", nil, &errMsg, &actualModel, nil, nil, meta)
		media.CleanupJobStaging(s.opts.DataDir, jobID)
		return true

	default: // "error"
		errMsg := "flow_error"
		if fj.Error != nil && strings.TrimSpace(*fj.Error) != "" {
			errMsg = s.sanitize(*fj.Error)
		}
		errCode := ""
		if fj.ErrorCode != nil {
			errCode = strings.ToLower(strings.TrimSpace(*fj.ErrorCode))
		}
		if !explicitFlow && errCode != "credit_cap_exceeded" && errCode != "canceled_by_user" && !strings.HasPrefix(errMsg, "credit_cap_exceeded") {
			if s.verifyUpstreamReadyAndQuotaForSubmission(true, "gemini") == nil {
				patch := map[string]any{}
				if mediaKind == "video" {
					if row, qErr := s.queueStore.GetOwnedJob(context.Background(), jobID, ownerKeyID); qErr == nil && row != nil {
						rm := queue.DecodeRequestMap(row.Request)
						if fmtStr, _ := rm["videoFormat"].(string); fmtStr != "gif" {
							dur := 10
							if dVal, ok := asStrictInt(rm["videoDuration"]); ok && dVal > 10 {
								dur = 15
							}
							patch["videoDuration"] = dur
						}
					}
				}
				if _, fErr := s.queueStore.RequeueFlowFallbackToGemini(context.Background(), jobID, ownerKeyID, errMsg, patch); fErr == nil {
					s.audit.Log("flow_job_fallback_gemini job=%s flow_job=%s reason=%s", jobID, fj.JobID, errMsg)
					return true
				}
			}
		}
		_ = s.queueStore.UpdateFlowJobState(context.Background(), jobID, "error", nil, &errMsg, &actualModel, nil, nil, meta)
		media.CleanupJobStaging(s.opts.DataDir, jobID)
		return true
	}
}

func (s *Server) ingestFlowImages(jobID string, fj *flow.JobResponse) (queue.ImageManifest, error) {
	items := fj.Images
	if len(items) == 0 {
		items = fj.Outputs
	}
	if len(items) == 0 {
		return queue.ImageManifest{}, errors.New("flow_no_downloaded_images")
	}
	var man queue.ImageManifest
	for idx, out := range items {
		if idx >= 4 {
			break
		}
		if strings.TrimSpace(out.Path) == "" {
			continue
		}
		w, h := 0, 0
		if out.Width != nil {
			w = *out.Width
		}
		if out.Height != nil {
			h = *out.Height
		}
		clipIdx := out.Index
		entry, _, err := media.IngestImageFile(s.opts.DataDir, jobID, out.Path, media.IngestImageMeta{
			Width:       w,
			Height:      h,
			Quality:     out.Quality,
			ClipIndex:   &clipIdx,
			AllowedRoot: s.opts.FlowHomeDir,
		})
		if err != nil {
			return queue.ImageManifest{}, err
		}
		man.Entries = append(man.Entries, entry)
	}
	if len(man.Entries) == 0 {
		return queue.ImageManifest{}, errors.New("flow_no_valid_images")
	}
	return man, nil
}

func (s *Server) ingestFlowVideos(jobID string, fj *flow.JobResponse) (queue.VideoManifest, error) {
	items := fj.Videos
	if len(items) == 0 {
		items = fj.Outputs
	}
	if len(items) == 0 {
		return queue.VideoManifest{}, errors.New("flow_no_downloaded_videos")
	}
	var man queue.VideoManifest
	for idx, out := range items {
		if idx >= 4 {
			break
		}
		if strings.TrimSpace(out.Path) == "" {
			continue
		}
		w, h := 0, 0
		if out.Width != nil {
			w = *out.Width
		}
		if out.Height != nil {
			h = *out.Height
		}
		dur := 0.0
		if out.DurationS != nil {
			dur = *out.DurationS
		}
		prevPath := ""
		if out.PreviewPath != nil {
			prevPath = *out.PreviewPath
		} else if idx < len(fj.Previews) {
			prevPath = fj.Previews[idx].Path
		}
		clipIdx := out.Index
		entry, _, err := media.IngestVideoFile(s.opts.DataDir, jobID, out.Path, media.IngestVideoMeta{
			Width:           w,
			Height:          h,
			DurationSeconds: dur,
			HasAudio:        out.MimeType != "image/gif",
			Quality:         out.Quality,
			ClipIndex:       &clipIdx,
			PreviewPath:     prevPath,
			AllowedRoot:     s.opts.FlowHomeDir,
		})
		if err != nil {
			return queue.VideoManifest{}, err
		}
		man.Entries = append(man.Entries, entry)
	}
	if len(man.Entries) == 0 {
		return queue.VideoManifest{}, errors.New("flow_no_valid_videos")
	}
	return man, nil
}

// extractUpstreamFlowJobID resolves the upstream Flow job_id from a gateway job row.
func extractUpstreamFlowJobID(row *queue.JobRow) string {
	if row == nil {
		return ""
	}
	if meta := queue.ExtractFlowJobMetadata(row.Request); meta != nil && strings.TrimSpace(meta.FlowJobID) != "" {
		return strings.TrimSpace(meta.FlowJobID)
	}
	if row.Conversation != nil {
		conv := strings.TrimSpace(*row.Conversation)
		if strings.HasPrefix(conv, queue.FlowGatewayConversationPrefix) {
			id := strings.TrimPrefix(conv, queue.FlowGatewayConversationPrefix)
			if id != "" && id != "submitting" {
				return id
			}
		}
	}
	return ""
}

func isFlowJobRow(row *queue.JobRow) bool {
	if row == nil {
		return false
	}
	if queue.ExtractFlowJobMetadata(row.Request) != nil {
		return true
	}
	if row.Conversation != nil && strings.HasPrefix(*row.Conversation, "google-flow:") {
		return true
	}
	if row.ActualModel != nil && strings.HasPrefix(strings.ToLower(*row.ActualModel), "google-flow:") {
		return true
	}
	return false
}

func hasPendingFlowExports(row *queue.JobRow) bool {
	if row == nil {
		return false
	}
	meta := queue.ExtractFlowJobMetadata(row.Request)
	if meta == nil {
		return false
	}
	for _, exp := range meta.Exports {
		if !flow.IsTerminalState(exp.State) {
			return true
		}
	}
	return false
}

// RecoverInflightFlowJobs scans queue.sqlite at gateway startup to:
//  1. Reconcile or mark 'unconfirmed' any interrupted 'google-flow:gw:submitting' rows and clean up staging.
//  2. Immediately attach syncers to any bound running 'google-flow:gw:<flowJobID>' jobs so concurrency slots drain.
//  3. Mark interrupted 'submitting' export placeholders 'unconfirmed' and resume syncers for pending Flow exports.
//
// Never invokes ensure-worker or launches Chrome.
func (s *Server) RecoverInflightFlowJobs(ctx context.Context) {
	if s.queueStore == nil {
		return
	}
	sockPresent := s.flowClient != nil && strings.TrimSpace(s.flowClient.SocketPath()) != ""
	if sockPresent {
		if _, err := os.Stat(s.flowClient.SocketPath()); err != nil {
			sockPresent = false
		}
	}

	if subRows, err := s.queueStore.ListSubmittingGatewayFlowJobs(ctx); err == nil {
		for i := range subRows {
			row := subRows[i]
			reconciled := false
			if sockPresent {
				probeCtx, cancel := context.WithTimeout(ctx, 1500*time.Millisecond)
				found, fErr := s.flowClient.FindJobByRequestID(probeCtx, "gw-"+row.ID)
				cancel()
				if fErr == nil && found != nil {
					reqMap := queue.DecodeRequestMap(row.Request)
					mediaKind := "video"
					if v, _ := reqMap["expectImage"].(bool); v {
						mediaKind = "image"
					}
					explicitFlow := strings.EqualFold(fmt.Sprint(reqMap["mediaProvider"]), "flow")
					meta := s.buildFlowJobMetadata(found)
					actualModel := s.resolveFlowActualModel(found, mediaKind)
					if _, bErr := s.queueStore.BindFlowJob(ctx, row.ID, found.JobID, actualModel, meta); bErr == nil {
						reconciled = true
						if flow.IsTerminalState(found.State) {
							s.applyFlowJobSnapshot(ctx, row.ID, row.OwnerKeyID, found, mediaKind, explicitFlow)
						} else {
							s.ensureFlowJobSyncer(row.ID, row.OwnerKeyID, found.JobID, mediaKind, explicitFlow)
						}
					}
				}
			}
			if !reconciled {
				errMsg := "gateway_interrupted_during_flow_submit"
				_ = s.queueStore.UpdateFlowJobState(
					ctx, row.ID, "unconfirmed", nil, &errMsg, nil, nil, nil,
					queue.FlowJobMetadata{FlowState: "unconfirmed"},
				)
				media.CleanupJobStaging(s.opts.DataDir, row.ID)
				s.audit.Log("flow_recovery_submitting_unconfirmed job=%s key=%s", row.ID, row.OwnerKeyID)
			}
		}
	}

	if runRows, err := s.queueStore.ListRunningGatewayFlowJobs(ctx); err == nil {
		for i := range runRows {
			row := runRows[i]
			s.maybeResumeFlowSyncers(&row, row.OwnerKeyID)
			s.audit.Log("flow_recovery_resumed_syncer job=%s key=%s", row.ID, row.OwnerKeyID)
		}
	}

	if expRows, err := s.queueStore.ListJobsWithPendingFlowExports(ctx); err == nil {
		for i := range expRows {
			row := expRows[i]
			_ = s.queueStore.MarkSubmittingFlowExportsUnconfirmed(ctx, row.ID, row.OwnerKeyID, "gateway_interrupted_during_export_submit")
			if refreshed, qErr := s.queueStore.GetOwnedJob(ctx, row.ID, row.OwnerKeyID); qErr == nil && refreshed != nil {
				s.maybeResumeFlowSyncers(refreshed, refreshed.OwnerKeyID)
			}
		}
	}
}

func (s *Server) isExportAssetAvailableLocally(row *queue.JobRow, exp queue.FlowExportRecord) bool {
	if row == nil || exp.State != "done" || exp.Filename == "" || exp.DownloadURL == "" || exp.SHA256 == "" {
		return false
	}
	asset, err := media.OpenWhitelistedAsset(s.opts.DataDir, row.ID, exp.Filename, row.ImageManifest, row.VideoManifest, s.mediaVerifier)
	if err != nil {
		return false
	}
	_ = asset.Close()
	return true
}

func (s *Server) findExistingDoneExport(row *queue.JobRow, flowExportJobID string) (*queue.FlowExportRecord, bool) {
	if row == nil || flowExportJobID == "" {
		return nil, false
	}
	meta := queue.ExtractFlowJobMetadata(row.Request)
	if meta == nil {
		return nil, false
	}
	for i := range meta.Exports {
		ex := meta.Exports[i]
		if (ex.ExportJobID == flowExportJobID || ex.FlowExportJobID == flowExportJobID) && s.isExportAssetAvailableLocally(row, ex) {
			cp := ex
			return &cp, true
		}
	}
	return nil, false
}

func (s *Server) writeExportResponse(w http.ResponseWriter, jobID string, rec queue.FlowExportRecord, replayed bool) {
	w.Header().Set("X-Gemini-Job-Id", jobID)
	if replayed {
		w.Header().Set("X-Idempotent-Replayed", "true")
	}

	resp := map[string]any{
		"job_id":            jobID,
		"export_job_id":     rec.ExportJobID,
		"object":            "job.export",
		"state":             rec.State,
		"clip_index":        rec.ClipIndex,
		"quality":           rec.Quality,
		"idempotent_replay": replayed,
		"poll_url":          "/v1/jobs/" + jobID,
		"links": map[string]any{
			"job": "/v1/jobs/" + jobID,
		},
	}
	if rec.RequestID != "" {
		resp["request_id"] = rec.RequestID
	}
	if rec.SelectedOption != nil {
		resp["selected_option"] = *rec.SelectedOption
	}
	if rec.DownloadURL != "" {
		resp["filename"] = rec.Filename
		resp["download_url"] = rec.DownloadURL
		resp["mime_type"] = rec.MimeType
		resp["width"] = rec.Width
		resp["height"] = rec.Height
		resp["bytes"] = rec.Bytes
		resp["sha256"] = rec.SHA256
		if rec.DurationSeconds > 0 {
			resp["duration_seconds"] = rec.DurationSeconds
		}
		if rec.PreviewURL != "" {
			resp["preview_image_url"] = rec.PreviewURL
		}
	}
	if rec.Error != nil {
		resp["error"] = *rec.Error
	}
	if rec.ErrorCode != nil {
		resp["error_code"] = *rec.ErrorCode
	}

	status := http.StatusAccepted
	if rec.State == "done" {
		status = http.StatusOK
	} else if !flow.IsTerminalState(rec.State) {
		resp["poll_after_seconds"] = 4
	} else if rec.State == "error" || rec.State == "canceled" || rec.State == "unconfirmed" {
		status = http.StatusOK
	}
	s.writeJSON(w, status, resp)
}

func (s *Server) maybeResumeFlowSyncers(row *queue.JobRow, ownerKeyID string) {
	if row == nil || s.flowClient == nil {
		return
	}
	if row.Conversation != nil && strings.HasPrefix(*row.Conversation, queue.FlowGatewayConversationPrefix) {
		flowJobID := strings.TrimPrefix(*row.Conversation, queue.FlowGatewayConversationPrefix)
		if queue.IsBusyState(row.State) && flowJobID != "" && flowJobID != "submitting" {
			reqMap := queue.DecodeRequestMap(row.Request)
			mediaKind := "video"
			if v, _ := reqMap["expectImage"].(bool); v {
				mediaKind = "image"
			}
			explicitFlow := strings.EqualFold(fmt.Sprint(reqMap["mediaProvider"]), "flow")
			s.ensureFlowJobSyncer(row.ID, ownerKeyID, flowJobID, mediaKind, explicitFlow)
		}
	}
	if meta := queue.ExtractFlowJobMetadata(row.Request); meta != nil {
		reqMap := queue.DecodeRequestMap(row.Request)
		sourceKind := "video"
		if v, _ := reqMap["expectImage"].(bool); v {
			sourceKind = "image"
		}
		for _, exp := range meta.Exports {
			if !flow.IsTerminalState(exp.State) && exp.FlowExportJobID != "" {
				s.ensureFlowExportSyncer(row.ID, ownerKeyID, exp.FlowExportJobID, sourceKind, exp.ClipIndex, exp.Quality, exp.RequestID)
			}
		}
	}
}

func (s *Server) handleExportJob(w http.ResponseWriter, r *http.Request, jobID string, key keystore.Record, clientIP string) {
	// Require at least one media scope before doing any DB lookup (prevents chat-only probing).
	if !key.HasScope("images") && !key.HasScope("videos") {
		s.audit.Log("scope_denied ip=%s key=%s path=%s need=images|videos", clientIP, key.KeyID, r.URL.Path)
		s.writeAPIError(w, errForbidden("insufficient_scope", fmt.Sprintf("API key '%s' lacks media scope ('images' or 'videos') for export.", key.KeyID)))
		return
	}

	body, apiErr := s.readJSONBodyAllowEmpty(w, r, s.opts.MaxJSONBodyBytes)
	if apiErr != nil {
		s.writeAPIError(w, apiErr)
		return
	}
	if apiErr := checkForbiddenTopLevelFields(body); apiErr != nil {
		s.writeAPIError(w, apiErr)
		return
	}

	// Strict tenant isolation first: foreign or missing job ALWAYS returns identical 404.
	row, err := s.queueStore.GetOwnedJob(r.Context(), jobID, key.KeyID)
	if err != nil {
		s.writeAPIError(w, errInternal("Failed to query job."))
		return
	}
	if row == nil {
		s.writeAPIError(w, errNotFound("job_not_found", "Job not found."))
		return
	}

	reqMap := queue.DecodeRequestMap(row.Request)
	isImage, _ := reqMap["expectImage"].(bool)
	isVideo, _ := reqMap["expectVideo"].(bool)
	if !isImage && !isVideo {
		s.writeAPIError(w, errUnprocessable("unsupported_export", "", "Secondary export is only supported for completed Google Flow image or video jobs.", nil))
		return
	}

	sourceKind := "video"
	requiredScope := "videos"
	if isImage {
		sourceKind = "image"
		requiredScope = "images"
	}
	if apiErr := s.requireScope(key, requiredScope); apiErr != nil {
		s.audit.Log("scope_denied ip=%s key=%s path=%s need=%s", clientIP, key.KeyID, r.URL.Path, requiredScope)
		s.writeAPIError(w, apiErr)
		return
	}

	// Validate clip_index.
	clipIndex := 0
	if rawCI, ok := body["clip_index"]; ok && rawCI != nil {
		ci, ok := asStrictInt(rawCI)
		if !ok || ci < 0 || ci > 16 {
			s.writeAPIError(w, errUnprocessable("invalid_parameter", "clip_index", "Parameter 'clip_index' must be an integer between 0 and 16.", nil))
			return
		}
		clipIndex = ci
	}

	// Validate quality syntax and compatibility with source job kind.
	quality := "original"
	if rawQ, ok := body["quality"]; ok && rawQ != nil {
		qs, ok := rawQ.(string)
		if !ok {
			s.writeAPIError(w, errUnprocessable("invalid_parameter", "quality", "Parameter 'quality' must be a string.", nil))
			return
		}
		norm := strings.ToLower(strings.TrimSpace(qs))
		if norm != "" {
			if _, ok := flow.AllExportQualities[norm]; !ok {
				s.writeAPIError(w, errUnprocessable("invalid_parameter", "quality", fmt.Sprintf("Invalid export quality '%s'.", s.sanitize(qs)), nil))
				return
			}
			quality = norm
		}
	}

	if sourceKind == "image" {
		if _, ok := flow.ImageDownloadQualities[quality]; !ok {
			allowed := sortedKeys(flow.ImageDownloadQualities)
			s.writeAPIError(w, errUnprocessable(
				"unsupported_export", "quality",
				fmt.Sprintf("Export quality '%s' is not supported for image jobs.", quality),
				map[string]any{"source_kind": "image", "allowed_qualities": allowed},
			))
			return
		}
	} else {
		if _, ok := flow.VideoDownloadQualities[quality]; !ok {
			allowed := sortedKeys(flow.VideoDownloadQualities)
			s.writeAPIError(w, errUnprocessable(
				"unsupported_export", "quality",
				fmt.Sprintf("Export quality '%s' is not supported for video jobs.", quality),
				map[string]any{"source_kind": "video", "allowed_qualities": allowed},
			))
			return
		}
	}

	// Validate request_id / Idempotency-Key.
	var callerReqID string
	if rawRID, ok := body["request_id"]; ok && rawRID != nil {
		rs, ok := rawRID.(string)
		if !ok {
			s.writeAPIError(w, errBadRequest("invalid_parameter", "request_id", "Parameter 'request_id' must be a string."))
			return
		}
		v, apiErr := validateIdempotencyKey(rs)
		if apiErr != nil {
			s.writeAPIError(w, errBadRequest("invalid_parameter", "request_id", "Parameter 'request_id' must match [A-Za-z0-9._:-]{1,120}."))
			return
		}
		if len(v) > 120 {
			s.writeAPIError(w, errBadRequest("invalid_parameter", "request_id", "Parameter 'request_id' exceeds 120 characters."))
			return
		}
		callerReqID = v
	}
	idemHeader, apiErr := validateIdempotencyKey(r.Header.Get("Idempotency-Key"))
	if apiErr != nil {
		s.writeAPIError(w, apiErr)
		return
	}
	if callerReqID != "" && idemHeader != "" && callerReqID != idemHeader {
		s.writeAPIError(w, errBadRequest("invalid_idempotency_key", "request_id", "Idempotency-Key header and body request_id must match when both are provided."))
		return
	}
	if callerReqID == "" {
		callerReqID = idemHeader
	}

	// Optional wait_seconds (0..30) via query or body.
	waitSeconds := 0
	if rawW := strings.TrimSpace(r.URL.Query().Get("wait_seconds")); rawW != "" {
		v, err := strconv.Atoi(rawW)
		if err != nil || v < 0 || v > 30 {
			s.writeAPIError(w, errBadRequest("invalid_parameter", "wait_seconds", "Query parameter 'wait_seconds' must be an integer between 0 and 30."))
			return
		}
		waitSeconds = v
	} else if rawW := strings.TrimSpace(r.URL.Query().Get("wait")); rawW != "" {
		v, err := strconv.Atoi(rawW)
		if err != nil || v < 0 || v > 30 {
			s.writeAPIError(w, errBadRequest("invalid_parameter", "wait", "Query parameter 'wait' must be an integer between 0 and 30."))
			return
		}
		waitSeconds = v
	} else if rawBW, ok := body["wait_seconds"]; ok && rawBW != nil {
		v, ok := asStrictInt(rawBW)
		if !ok || v < 0 || v > 30 {
			s.writeAPIError(w, errBadRequest("invalid_parameter", "wait_seconds", "Parameter 'wait_seconds' must be an integer between 0 and 30."))
			return
		}
		waitSeconds = v
	}

	if s.queueStore.IsPaused() {
		s.writeAPIError(w, errServiceUnavailable("worker_paused", "Gemini Worker dispatch is currently paused."))
		return
	}

	if row.State != "done" {
		s.writeAPIError(w, errUnprocessable(
			"unsupported_export", "",
			fmt.Sprintf("Source job must be in 'done' state before export (current state: %s).", row.State),
			map[string]any{"state": row.State},
		))
		return
	}

	flowJobID := extractUpstreamFlowJobID(row)
	if flowJobID == "" {
		s.writeAPIError(w, errUnprocessable("unsupported_export", "", "Secondary export is only supported for Google Flow media jobs.", nil))
		return
	}

	// Atomically check idempotent replay/conflict, per-job export cap, concurrency, daily job & media quotas.
	reservedExp, resErr := s.queueStore.ReserveFlowExport(r.Context(), queue.ReserveFlowExportParams{
		SourceJobID:       jobID,
		OwnerKeyID:        key.KeyID,
		ClipIndex:         clipIndex,
		Quality:           quality,
		CallerRequestID:   callerReqID,
		MaxConcurrentJobs: key.MaxConcurrentJobs,
		DailyJobQuota:     key.DailyJobQuota,
		DailyMediaQuota:   key.DailyMediaQuota,
		MaxExportsPerJob:  queue.MaxExportsPerJob,
	})
	if resErr != nil {
		if errors.Is(resErr, queue.ErrIdempotencyConflict) {
			s.writeAPIError(w, errConflictExtra("idempotency_conflict", "request_id", "request_id was already used with different export parameters.", map[string]any{"retryable": false}))
			return
		}
		s.writeAPIError(w, s.mapEnqueueError(resErr, key, "", reservedExp.UTCDay))
		return
	}

	// Idempotent replay hit in local SQLite: never re-consume quotas and never clobber an already-ingested local export!
	if reservedExp.Replayed && reservedExp.Existing != nil {
		ex := *reservedExp.Existing
		if s.isExportAssetAvailableLocally(row, ex) {
			s.audit.Log("job_export_replay_cached ip=%s key=%s job=%s export=%s", clientIP, key.KeyID, jobID, ex.ExportJobID)
			s.writeExportResponse(w, jobID, ex, true)
			return
		}
		if ex.State == "submitting" && ex.FlowExportJobID == "" {
			if waitSeconds > 0 {
				ex = s.waitForFlowExportRecord(r.Context(), jobID, key.KeyID, ex.ExportJobID, callerReqID, time.Duration(waitSeconds)*time.Second, ex)
			}
			s.audit.Log("job_export_replay_submitting ip=%s key=%s job=%s export=%s state=%s", clientIP, key.KeyID, jobID, ex.ExportJobID, ex.State)
			s.writeExportResponse(w, jobID, ex, true)
			return
		}
		if !flow.IsTerminalState(ex.State) && ex.FlowExportJobID != "" {
			s.ensureFlowExportSyncer(jobID, key.KeyID, ex.FlowExportJobID, sourceKind, clipIndex, quality, callerReqID)
			if waitSeconds > 0 {
				ex = s.waitForFlowExportRecord(r.Context(), jobID, key.KeyID, ex.FlowExportJobID, callerReqID, time.Duration(waitSeconds)*time.Second, ex)
			}
			s.audit.Log("job_export_replay_inflight ip=%s key=%s job=%s export=%s state=%s", clientIP, key.KeyID, jobID, ex.ExportJobID, ex.State)
			s.writeExportResponse(w, jobID, ex, true)
			return
		}
		if ex.State == "error" || ex.State == "canceled" || ex.State == "unconfirmed" {
			s.audit.Log("job_export_replay_terminal ip=%s key=%s job=%s export=%s state=%s", clientIP, key.KeyID, jobID, ex.ExportJobID, ex.State)
			s.writeExportResponse(w, jobID, ex, true)
			return
		}
	}

	// Scope caller's request_id to (tenant, sourceJobID) so tenants can never collide in Flow UDS SQLite.
	udsRequestID := ""
	if callerReqID != "" {
		prefixSum := sha256.Sum256([]byte(key.KeyID + ":" + jobID))
		prefix := "gwexp-" + hex.EncodeToString(prefixSum[:8]) + "-"
		candidate := prefix + callerReqID
		if len(candidate) > 120 {
			fullSum := sha256.Sum256([]byte(key.KeyID + ":" + jobID + ":" + callerReqID))
			candidate = prefix + hex.EncodeToString(fullSum[:16])
		}
		udsRequestID = candidate
	}

	flowExp, err := s.flowClient.SubmitExport(r.Context(), flowJobID, flow.ExportRequest{
		ClipIndex: clipIndex,
		Quality:   quality,
		RequestID: udsRequestID,
	})
	if err != nil {
		var ipcErr *flow.IPCError
		isExplicitOrDial := errors.As(err, &ipcErr) || errors.Is(err, flow.ErrFlowUnavailable) || errors.Is(err, flow.ErrFlowUDSUnsupported)
		if isExplicitOrDial {
			_ = s.queueStore.DeletePendingFlowExport(context.Background(), jobID, key.KeyID, reservedExp.ReservationID)
			s.writeAPIError(w, s.mapFlowIPCError(err))
			return
		}
		// Ambiguous post-dial error on export submit: probe if deterministic udsRequestID was used.
		if udsRequestID != "" {
			probeCtx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
			found, pErr := s.flowClient.FindJobByRequestID(probeCtx, udsRequestID)
			cancel()
			if pErr == nil && found == nil {
				_ = s.queueStore.DeletePendingFlowExport(context.Background(), jobID, key.KeyID, reservedExp.ReservationID)
				s.writeAPIError(w, errRequestTimeout("Export submission interrupted before Google Flow accepted it."))
				return
			}
			if pErr == nil && found != nil {
				flowExp = found
			}
		}
		if flowExp == nil {
			_ = s.queueStore.MarkSubmittingFlowExportsUnconfirmed(context.Background(), jobID, key.KeyID, "export_submit_unconfirmed")
			s.writeAPIError(w, errBadGateway("unconfirmed_send", jobID, "Export submission outcome is unconfirmed; inspect job status before retrying."))
			return
		}
	}

	// If local SQLite already has a verified completed export for flowExp.JobID, preserve it directly without re-reading Flow downloads!
	if latestRow, qErr := s.queueStore.GetOwnedJob(context.Background(), jobID, key.KeyID); qErr == nil && latestRow != nil {
		if cachedDone, ok := s.findExistingDoneExport(latestRow, flowExp.JobID); ok {
			_ = s.queueStore.DeletePendingFlowExport(context.Background(), jobID, key.KeyID, reservedExp.ReservationID)
			s.audit.Log("job_export_preserved_done ip=%s key=%s job=%s export=%s", clientIP, key.KeyID, jobID, cachedDone.ExportJobID)
			s.writeExportResponse(w, jobID, *cachedDone, true)
			return
		}
	}

	nowSec := s.now().Unix()
	rec := queue.FlowExportRecord{
		ExportJobID:     flowExp.JobID,
		FlowExportJobID: flowExp.JobID,
		RequestID:       callerReqID,
		ClipIndex:       clipIndex,
		Quality:         quality,
		State:           flowExp.State,
		CreatedAt:       nowSec,
	}

	if flow.IsTerminalState(flowExp.State) {
		rec = s.applyFlowExportSnapshot(context.Background(), jobID, key.KeyID, flowExp, sourceKind, clipIndex, quality, callerReqID, reservedExp.ReservationID)
	} else {
		_, storedRec, upErr := s.queueStore.UpsertFlowExport(context.Background(), jobID, key.KeyID, rec, reservedExp.ReservationID, nil, nil)
		if upErr != nil {
			_ = s.queueStore.DeletePendingFlowExport(context.Background(), jobID, key.KeyID, reservedExp.ReservationID)
			s.writeAPIError(w, errInternal("Failed to record export job."))
			return
		}
		rec = storedRec
		if !flow.IsTerminalState(rec.State) {
			s.ensureFlowExportSyncer(jobID, key.KeyID, flowExp.JobID, sourceKind, clipIndex, quality, callerReqID)
			if waitSeconds > 0 {
				rec = s.waitForFlowExportRecord(r.Context(), jobID, key.KeyID, flowExp.JobID, callerReqID, time.Duration(waitSeconds)*time.Second, rec)
			}
		}
	}

	s.audit.Log("job_export ip=%s key=%s job=%s export=%s clip=%d quality=%s state=%s replay=%v",
		clientIP, key.KeyID, jobID, rec.ExportJobID, clipIndex, quality, rec.State, flowExp.IdempotentReplay)
	s.writeExportResponse(w, jobID, rec, flowExp.IdempotentReplay)
}

func (s *Server) waitForFlowExportRecord(
	ctx context.Context,
	jobID, ownerKeyID, exportJobID, callerReqID string,
	timeout time.Duration,
	fallback queue.FlowExportRecord,
) queue.FlowExportRecord {
	timer := time.NewTimer(timeout)
	defer timer.Stop()
	ticker := time.NewTicker(s.pollInterval())
	defer ticker.Stop()

	current := fallback
	for !flow.IsTerminalState(current.State) {
		select {
		case <-ctx.Done():
			return current
		case <-timer.C:
			return current
		case <-ticker.C:
			row, err := s.queueStore.GetOwnedJob(ctx, jobID, ownerKeyID)
			if err != nil || row == nil {
				continue
			}
			if meta := queue.ExtractFlowJobMetadata(row.Request); meta != nil {
				found := false
				for _, exp := range meta.Exports {
					if exp.ExportJobID == exportJobID ||
						(exp.FlowExportJobID != "" && exp.FlowExportJobID == exportJobID) ||
						(callerReqID != "" && exp.RequestID == callerReqID) {
						current = exp
						found = true
						break
					}
				}
				// If a pending placeholder was deleted on pre-enqueue rejection, stop waiting.
				if !found && strings.HasPrefix(exportJobID, "pending-") {
					return current
				}
			}
		}
	}
	return current
}

func (s *Server) ensureFlowExportSyncer(sourceJobID, ownerKeyID, flowExportJobID, sourceKind string, clipIndex int, quality, callerReqID string) {
	if s.flowClient == nil || flowExportJobID == "" {
		return
	}
	syncKey := "export:" + sourceJobID + ":" + flowExportJobID
	s.syncMu.Lock()
	if _, exists := s.activeSyncers[syncKey]; exists {
		s.syncMu.Unlock()
		return
	}
	if s.bgCtx.Err() != nil {
		s.syncMu.Unlock()
		return
	}
	s.activeSyncers[syncKey] = struct{}{}
	s.bgWG.Add(1)
	s.syncMu.Unlock()

	go func() {
		defer func() {
			s.syncMu.Lock()
			delete(s.activeSyncers, syncKey)
			s.syncMu.Unlock()
			s.bgWG.Done()
		}()

		consecutiveErrs := 0
		for {
			if s.bgCtx.Err() != nil {
				return
			}
			fj, err := s.flowClient.GetJob(s.bgCtx, flowExportJobID, 25)
			if err != nil {
				if s.bgCtx.Err() != nil {
					return
				}
				consecutiveErrs++
				if consecutiveErrs >= 10 {
					errMsg := s.sanitize("flow_export_sync_lost: " + err.Error())
					errCode := "export_failed"
					_, _, _ = s.queueStore.UpsertFlowExport(context.Background(), sourceJobID, ownerKeyID, queue.FlowExportRecord{
						ExportJobID:     flowExportJobID,
						FlowExportJobID: flowExportJobID,
						RequestID:       callerReqID,
						ClipIndex:       clipIndex,
						Quality:         quality,
						State:           "error",
						Error:           &errMsg,
						ErrorCode:       &errCode,
					}, "", nil, nil)
					return
				}
				select {
				case <-s.bgCtx.Done():
					return
				case <-time.After(time.Duration(consecutiveErrs) * 400 * time.Millisecond):
				}
				continue
			}
			consecutiveErrs = 0

			rec := s.applyFlowExportSnapshot(s.bgCtx, sourceJobID, ownerKeyID, fj, sourceKind, clipIndex, quality, callerReqID, "")
			if flow.IsTerminalState(rec.State) {
				return
			}
			select {
			case <-s.bgCtx.Done():
				return
			case <-time.After(50 * time.Millisecond):
			}
		}
	}()
}

func (s *Server) applyFlowExportSnapshot(
	ctx context.Context,
	sourceJobID string,
	ownerKeyID string,
	fj *flow.JobResponse,
	sourceKind string,
	clipIndex int,
	quality string,
	callerReqID string,
	replacePendingID string,
) queue.FlowExportRecord {
	rec := queue.FlowExportRecord{
		ExportJobID:     fj.JobID,
		FlowExportJobID: fj.JobID,
		RequestID:       callerReqID,
		ClipIndex:       clipIndex,
		Quality:         quality,
		State:           fj.State,
		CreatedAt:       s.now().Unix(),
	}

	if !flow.IsTerminalState(fj.State) {
		_, stored, _ := s.queueStore.UpsertFlowExport(ctx, sourceJobID, ownerKeyID, rec, replacePendingID, nil, nil)
		return stored
	}

	nowSec := s.now().Unix()
	rec.CompletedAt = &nowSec

	if fj.State != "done" {
		if fj.Error != nil && strings.TrimSpace(*fj.Error) != "" {
			v := s.sanitize(*fj.Error)
			rec.Error = &v
		}
		if fj.ErrorCode != nil && strings.TrimSpace(*fj.ErrorCode) != "" {
			v := s.sanitize(*fj.ErrorCode)
			rec.ErrorCode = &v
		}
		_, stored, _ := s.queueStore.UpsertFlowExport(context.Background(), sourceJobID, ownerKeyID, rec, replacePendingID, nil, nil)
		return stored
	}

	// If this export is already stored as done with a verified local whitelisted asset, preserve it directly!
	if row, qErr := s.queueStore.GetOwnedJob(context.Background(), sourceJobID, ownerKeyID); qErr == nil && row != nil {
		if cachedDone, ok := s.findExistingDoneExport(row, fj.JobID); ok {
			if replacePendingID != "" {
				_ = s.queueStore.DeletePendingFlowExport(context.Background(), sourceJobID, ownerKeyID, replacePendingID)
			}
			return *cachedDone
		}
	}

	// State == "done": ingest exported media into the source job's content-addressed whitelisted directory.
	var targetOut *flow.OutputItem
	if len(fj.Outputs) > 0 {
		targetOut = &fj.Outputs[0]
	} else if sourceKind == "image" && len(fj.Images) > 0 {
		targetOut = &fj.Images[0]
	} else if len(fj.Videos) > 0 {
		targetOut = &fj.Videos[0]
	}
	if targetOut == nil || strings.TrimSpace(targetOut.Path) == "" {
		errMsg := "export_output_missing"
		errCode := "export_failed"
		rec.State = "error"
		rec.Error = &errMsg
		rec.ErrorCode = &errCode
		_, stored, _ := s.queueStore.UpsertFlowExport(context.Background(), sourceJobID, ownerKeyID, rec, replacePendingID, nil, nil)
		return stored
	}

	if targetOut.SelectedOption != nil && strings.TrimSpace(*targetOut.SelectedOption) != "" {
		v := s.sanitize(*targetOut.SelectedOption)
		rec.SelectedOption = &v
	}

	ci := clipIndex
	var (
		appendImg *queue.ImageManifestEntry
		appendVid *queue.VideoManifestEntry
	)

	if sourceKind == "image" || targetOut.Kind == "image" {
		w, h := 0, 0
		if targetOut.Width != nil {
			w = *targetOut.Width
		}
		if targetOut.Height != nil {
			h = *targetOut.Height
		}
		entry, fname, err := media.IngestImageFile(s.opts.DataDir, sourceJobID, targetOut.Path, media.IngestImageMeta{
			Width:       w,
			Height:      h,
			Quality:     quality,
			ClipIndex:   &ci,
			ExportJobID: fj.JobID,
			AllowedRoot: s.opts.FlowHomeDir,
		})
		if err != nil {
			errMsg := "export_ingest_failed: " + s.sanitize(err.Error())
			errCode := "export_failed"
			rec.State = "error"
			rec.Error = &errMsg
			rec.ErrorCode = &errCode
			_, stored, _ := s.queueStore.UpsertFlowExport(context.Background(), sourceJobID, ownerKeyID, rec, replacePendingID, nil, nil)
			return stored
		}
		appendImg = &entry
		rec.Filename = fname
		rec.DownloadURL = fmt.Sprintf("/v1/jobs/%s/media/%s", sourceJobID, fname)
		rec.MimeType = entry.ResolvedMimeType()
		rec.Width = entry.Width
		rec.Height = entry.Height
		rec.Bytes = int64(entry.Size)
		rec.SHA256 = entry.Digest
	} else {
		w, h := 0, 0
		if targetOut.Width != nil {
			w = *targetOut.Width
		}
		if targetOut.Height != nil {
			h = *targetOut.Height
		}
		dur := 0.0
		if targetOut.DurationS != nil {
			dur = *targetOut.DurationS
		}
		prevPath := ""
		if targetOut.PreviewPath != nil {
			prevPath = *targetOut.PreviewPath
		} else if len(fj.Previews) > 0 {
			prevPath = fj.Previews[0].Path
		}
		entry, fname, err := media.IngestVideoFile(s.opts.DataDir, sourceJobID, targetOut.Path, media.IngestVideoMeta{
			Width:           w,
			Height:          h,
			DurationSeconds: dur,
			HasAudio:        targetOut.MimeType != "image/gif",
			Quality:         quality,
			ClipIndex:       &ci,
			ExportJobID:     fj.JobID,
			PreviewPath:     prevPath,
			AllowedRoot:     s.opts.FlowHomeDir,
		})
		if err != nil {
			errMsg := "export_ingest_failed: " + s.sanitize(err.Error())
			errCode := "export_failed"
			rec.State = "error"
			rec.Error = &errMsg
			rec.ErrorCode = &errCode
			_, stored, _ := s.queueStore.UpsertFlowExport(context.Background(), sourceJobID, ownerKeyID, rec, replacePendingID, nil, nil)
			return stored
		}
		appendVid = &entry
		rec.Filename = fname
		rec.DownloadURL = fmt.Sprintf("/v1/jobs/%s/media/%s", sourceJobID, fname)
		rec.MimeType = entry.MimeType
		rec.Width = entry.Width
		rec.Height = entry.Height
		rec.DurationSeconds = entry.DurationSeconds
		rec.Bytes = int64(entry.Size)
		rec.SHA256 = entry.Digest
		if entry.PreviewDigest != nil && *entry.PreviewDigest != "" {
			rec.PreviewURL = fmt.Sprintf("/v1/jobs/%s/media/%s.preview.png", sourceJobID, strings.ToLower(*entry.PreviewDigest))
		}
	}

	_, stored, _ := s.queueStore.UpsertFlowExport(context.Background(), sourceJobID, ownerKeyID, rec, replacePendingID, appendImg, appendVid)
	s.audit.Log("flow_export_done job=%s export=%s quality=%s file=%s", sourceJobID, fj.JobID, quality, stored.Filename)
	return stored
}

func (s *Server) sanitizedUpstreamFlowMap(ctx context.Context) map[string]any {
	snap := s.flowClient.ReadOnlySnapshot(ctx)

	var creditsVal any
	if snap.Credits != nil {
		creditsVal = *snap.Credits
	}
	var resetVal any
	if snap.CreditsResetText != nil && strings.TrimSpace(*snap.CreditsResetText) != "" {
		resetVal = s.sanitize(*snap.CreditsResetText)
	}
	var planVal any
	if snap.PlanTier != nil && strings.TrimSpace(*snap.PlanTier) != "" {
		planVal = s.sanitize(*snap.PlanTier)
	}
	var exhaustReasonVal any
	if snap.CreditsExhaustedReason != nil && strings.TrimSpace(*snap.CreditsExhaustedReason) != "" {
		exhaustReasonVal = s.sanitize(*snap.CreditsExhaustedReason)
	}
	var blockedVal any
	if snap.BlockedReason != nil && strings.TrimSpace(*snap.BlockedReason) != "" {
		blockedVal = s.sanitize(*snap.BlockedReason)
	}
	var fetchedISOVal any
	if snap.FetchedAtISO != nil && strings.TrimSpace(*snap.FetchedAtISO) != "" {
		fetchedISOVal = s.sanitize(*snap.FetchedAtISO)
	}

	return map[string]any{
		"available":                snap.Available,
		"source":                   snap.Source,
		"state":                    s.sanitize(snap.State),
		"credits":                  creditsVal,
		"credits_reset_text":       resetVal,
		"plan_tier":                planVal,
		"credits_exhausted":        snap.CreditsExhausted,
		"credits_exhausted_reason": exhaustReasonVal,
		"blocked_reason":           blockedVal,
		"active_count":             snap.ActiveCount,
		"queued_count":             snap.QueuedCount,
		"max_running":              snap.MaxRunning,
		"fetched_at_iso":           fetchedISOVal,
	}
}

func (s *Server) cancelGatewayFlowJob(ctx context.Context, row *queue.JobRow, ownerKeyID string) (*queue.JobRow, *apiError) {
	if row == nil || row.Conversation == nil || !strings.HasPrefix(*row.Conversation, queue.FlowGatewayConversationPrefix) {
		return nil, errInternal("Not a gateway Flow job.")
	}
	flowJobID := strings.TrimPrefix(*row.Conversation, queue.FlowGatewayConversationPrefix)

	// Subcase 1: Stuck/interrupted 'google-flow:gw:submitting' row -> best-effort upstream cancel if bound + immediate local cancel!
	if flowJobID == "" || flowJobID == "submitting" {
		if s.flowClient != nil && strings.TrimSpace(s.flowClient.SocketPath()) != "" {
			if _, statErr := os.Stat(s.flowClient.SocketPath()); statErr == nil {
				probeCtx, cancel := context.WithTimeout(ctx, 1500*time.Millisecond)
				if found, fErr := s.flowClient.FindJobByRequestID(probeCtx, "gw-"+row.ID); fErr == nil && found != nil {
					_, _ = s.flowClient.CancelJob(probeCtx, found.JobID, false)
				}
				cancel()
			}
		}
		updated, err := s.queueStore.CancelGatewayFlowJobLocally(ctx, row.ID, ownerKeyID, "canceled_before_bind")
		if err != nil {
			if errors.Is(err, queue.ErrJobNotCancellable) && updated != nil {
				return nil, errConflict("job_not_cancellable", "", fmt.Sprintf("Job '%s' is already in terminal state '%s' and cannot be canceled.", row.ID, updated.State))
			}
			return nil, errInternal("Failed to cancel submitting Flow job.")
		}
		media.CleanupJobStaging(s.opts.DataDir, row.ID)
		return updated, nil
	}

	if s.flowClient == nil {
		return nil, errServiceUnavailable("flow_unavailable", "Google Flow UDS worker is unavailable for cancellation.")
	}

	fj, err := s.flowClient.CancelJob(ctx, flowJobID, false)
	if err != nil {
		var ipcErr *flow.IPCError
		if errors.As(err, &ipcErr) && ipcErr.Code == "job_not_found" {
			updated, cErr := s.queueStore.CancelGatewayFlowJobLocally(ctx, row.ID, ownerKeyID, "upstream_flow_job_not_found")
			if cErr != nil {
				return nil, errInternal("Failed to cancel orphaned Flow job.")
			}
			media.CleanupJobStaging(s.opts.DataDir, row.ID)
			return updated, nil
		}
		// Never silently fall back to Swift .cancel file when Flow UDS is unreachable.
		return nil, s.mapFlowIPCError(err)
	}

	meta := s.buildFlowJobMetadata(fj)
	if fj.State == "canceled" {
		var errPtr *string
		if fj.Error != nil && strings.TrimSpace(*fj.Error) != "" {
			v := s.sanitize(*fj.Error)
			errPtr = &v
		}
		_ = s.queueStore.UpdateFlowJobState(ctx, row.ID, "canceled", nil, errPtr, nil, nil, nil, meta)
		media.CleanupJobStaging(s.opts.DataDir, row.ID)
	} else {
		meta.CancelRequested = true
		_ = s.queueStore.UpdateFlowJobState(ctx, row.ID, row.State, nil, nil, nil, nil, nil, meta)
		s.maybeResumeFlowSyncers(row, ownerKeyID)
	}

	updated, qErr := s.queueStore.GetOwnedJob(ctx, row.ID, ownerKeyID)
	if qErr != nil || updated == nil {
		return nil, errInternal("Failed to reload canceled Flow job.")
	}
	return updated, nil
}

func sortedKeys(m map[string]struct{}) []string {
	out := make([]string, 0, len(m))
	for k := range m {
		out = append(out, k)
	}
	sort.Strings(out)
	return out
}
