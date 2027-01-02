package server

import (
	"context"
	"encoding/json"
	"fmt"
	"net/http"
	"strings"
	"time"

	"github.com/ginhoor/gemini-worker-mcp/gateway/internal/callback"
	"github.com/ginhoor/gemini-worker-mcp/gateway/internal/keystore"
	"github.com/ginhoor/gemini-worker-mcp/gateway/internal/queue"
)

type dryRunInput struct {
	Mode              string
	Kind              string
	InternalModel     string
	OpenAIModel       string
	Thinking          string
	Project           string
	ParentJobID       string
	Conversation      string
	ScopedDedup       string
	PayloadHash       string
	HasCallback       bool
	CallbackInherited bool
	AllowAdmin        bool
	ExposeLocal       bool
}

func parseOptionalNoCallback(body map[string]any) (bool, *apiError) {
	rawNoCB, exists := body["no_callback"]
	if !exists || rawNoCB == nil {
		return false, nil
	}
	b, ok := rawNoCB.(bool)
	if !ok {
		return false, errBadRequest("invalid_parameter", "no_callback", "Parameter 'no_callback' must be a boolean.")
	}
	return b, nil
}

func enforceCallbackPolicy(key keystore.Record, cbSpec *callback.Spec, noCallback bool) *apiError {
	if !key.RequireCallback || cbSpec != nil || noCallback {
		return nil
	}
	return errBadRequest(
		"callback_required",
		"callback",
		fmt.Sprintf(
			"API key '%s' requires a callback on /v1/jobs and followup: provide callback (CLI: --callback-bot <name> with --callback-chat <uuid|new> or --callback-item <n>, or --callback-to <target>), or explicitly opt out with no_callback=true (CLI: --no-callback).",
			key.KeyID,
		),
	)
}

func (s *Server) respondJobDryRun(
	w http.ResponseWriter,
	r *http.Request,
	key keystore.Record,
	clientIP string,
	in dryRunInput,
) {
	ctx := r.Context()

	var dedupExistingID any
	wouldReplay := false
	if in.ScopedDedup != "" {
		existing, lookupErr := s.queueStore.LookupIdempotent(ctx, in.ScopedDedup, key.KeyID, in.PayloadHash)
		if lookupErr != nil {
			s.writeAPIError(w, s.mapEnqueueError(lookupErr, key, in.ParentJobID, queue.ComputeUTCDayBounds(s.now())))
			return
		}
		if existing != nil {
			dedupExistingID = existing.ID
			wouldReplay = true
		}
	}

	inflight, queued, err := s.queueStore.ListActiveAndQueuedJobs(ctx)
	if err != nil {
		s.writeAPIError(w, errInternal("Failed to read queue state for dry_run."))
		return
	}
	myActive, err := s.queueStore.CountActiveOwnedJobs(ctx, key.KeyID)
	if err != nil {
		s.writeAPIError(w, errInternal("Failed to read caller active jobs for dry_run."))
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
	workerState = strings.TrimSpace(workerState)
	if snap != nil {
		if obs, ok := asStrictInt(snap["observed_task_limit"]); ok && obs > 0 && obs < maxRunning {
			maxRunning = obs
		}
	}

	var blockedReason string
	if paused || workerState == "paused" {
		blockedReason = "paused"
	} else if workerState != "" {
		_, isNormal := queue.NormalRunnerStates[workerState]
		if !isNormal {
			blockedReason = s.sanitize(workerState)
		}
	}

	quotaExhausted := false
	if snap != nil {
		if ex, _ := snap["quota_exhausted"].(bool); ex {
			quotaExhausted = true
		}
	}
	if !quotaExhausted {
		if usage := queue.LoadUsageSnapshot(s.opts.DataDir); usage != nil {
			if q := queue.EvaluateQuotaExhaustion(usage, s.now(), 1800*time.Second); q != nil {
				quotaExhausted = true
			}
		}
	}

	peers := make([]queue.JobRow, 0, len(inflight)+len(queued))
	peers = append(peers, inflight...)
	peers = append(peers, queued...)

	sameConvOverlap := false
	var sameConvBlocker *queue.JobRow
	if in.Conversation != "" {
		for i := range peers {
			other := &peers[i]
			otherConv := ""
			if other.Conversation != nil && strings.TrimSpace(*other.Conversation) != "" {
				otherConv = strings.TrimSpace(*other.Conversation)
			} else {
				om := queue.DecodeRequestMap(other.Request)
				if c, ok := om["conversation"].(string); ok {
					otherConv = strings.TrimSpace(c)
				}
			}
			if otherConv != "" && otherConv == in.Conversation {
				sameConvOverlap = true
				sameConvBlocker = other
				break
			}
		}
	}

	projectOverlap := false
	var projectBlocker *queue.JobRow
	var projectBlockerScope string
	if in.Project != "" {
		for i := range peers {
			other := &peers[i]
			om := queue.DecodeRequestMap(other.Request)
			otherScope := queue.WorkScope(om)
			if queue.ScopesOverlap(otherScope, in.Project) {
				projectOverlap = true
				projectBlocker = other
				projectBlockerScope = otherScope
				break
			}
		}
	}

	// Exclude Google Flow parallel jobs from Gemini App concurrency capacity (aligning with App/Queue.swift).
	geminiInflight := 0
	flowInflight := 0
	for i := range inflight {
		if inflight[i].Conversation != nil && strings.HasPrefix(*inflight[i].Conversation, "google-flow:") {
			flowInflight++
		} else {
			geminiInflight++
		}
	}

	externalRunning := 0
	cooldownS := 0
	if snap != nil {
		if v, ok := asStrictInt(snap["external_running"]); ok && v > 0 {
			externalRunning = v
		}
		if v, ok := asStrictInt(snap["task_limit_cooldown_s"]); ok && v > 0 {
			cooldownS = v
		}
	}

	wouldWaitReason := "dispatch_pending"
	wouldWaitHint := "Ready for dispatch on the next worker poll."
	var blockedByJobID any
	var blockedByProject any

	switch {
	case blockedReason != "":
		if _, isComp := queue.ComposerWaitStates[workerState]; isComp {
			wouldWaitReason = workerState
			wouldWaitHint = fmt.Sprintf("Gemini composer is currently occupied (%s); job will auto-resume once clear.", workerState)
		} else {
			wouldWaitReason = "worker_blocked"
			wouldWaitHint = fmt.Sprintf("Gemini Worker is currently blocked (%s).", blockedReason)
		}
	case sameConvOverlap:
		wouldWaitReason = "same_conversation"
		wouldWaitHint = "Another active or queued job already targets the same Gemini conversation."
		if sameConvBlocker != nil && (sameConvBlocker.OwnerKeyID == key.KeyID || in.AllowAdmin) {
			blockedByJobID = sameConvBlocker.ID
		}
	case projectOverlap:
		wouldWaitReason = "project_overlap"
		wouldWaitHint = "An active or queued job targets the same or an overlapping local project directory; pass disjoint subdirectories to run in parallel."
		if projectBlocker != nil && (projectBlocker.OwnerKeyID == key.KeyID || in.AllowAdmin) {
			blockedByJobID = projectBlocker.ID
			if in.ExposeLocal {
				blockedByProject = projectBlockerScope
			}
		}
	case cooldownS > 0:
		wouldWaitReason = "capacity_limit"
		wouldWaitHint = fmt.Sprintf("Gemini concurrent task limit cooldown active (~%ds remaining).", cooldownS)
	case geminiInflight+externalRunning >= maxRunning:
		wouldWaitReason = "capacity_limit"
		wouldWaitHint = fmt.Sprintf("Active Gemini tasks (%d) reached max_running (%d); job will wait for an open slot.", geminiInflight+externalRunning, maxRunning)
	case key.MaxConcurrentJobs > 0 && myActive >= key.MaxConcurrentJobs:
		wouldWaitReason = "per_key_concurrency_limit"
		wouldWaitHint = fmt.Sprintf("Caller API key active jobs (%d) reached max_concurrent_jobs (%d).", myActive, key.MaxConcurrentJobs)
	}

	var blockedReasonVal any
	if blockedReason != "" {
		blockedReasonVal = blockedReason
	}
	var projectVal any
	if in.Project != "" && in.ExposeLocal {
		projectVal = in.Project
	}
	var convVal any
	if in.Conversation != "" {
		convVal = in.Conversation
	}
	var parentVal any
	if in.ParentJobID != "" {
		parentVal = in.ParentJobID
	}

	resp := map[string]any{
		"dry_run":               true,
		"enqueued":              false,
		"valid":                 true,
		"mode":                  in.Mode,
		"kind":                  in.Kind,
		"model":                 in.InternalModel,
		"requested_model":       in.OpenAIModel,
		"project":               projectVal,
		"parent_job_id":         parentVal,
		"conversation":          convVal,
		"project_overlap":       projectOverlap,
		"would_wait_reason":     wouldWaitReason,
		"would_wait_hint":       wouldWaitHint,
		"blocked_reason":        blockedReasonVal,
		"runner_online":         runnerOnline,
		"paused":                paused || workerState == "paused",
		"worker_state":          workerState,
		"running":               len(inflight),
		"gemini_running":        geminiInflight,
		"flow_running":          flowInflight,
		"queued":                len(queued),
		"active_total":          len(inflight),
		"queued_total":          len(queued),
		"max_running":           maxRunning,
		"my_active_jobs":        myActive,
		"max_concurrent_jobs":   key.MaxConcurrentJobs,
		"quota_exhausted":       quotaExhausted,
		"callback_configured":   in.HasCallback,
		"callback_inherited":    in.CallbackInherited,
		"dedup_existing_job_id": dedupExistingID,
		"would_replay":          wouldReplay,
	}
	if in.Thinking != "" {
		resp["thinking"] = in.Thinking
	}
	if blockedByJobID != nil {
		resp["blocked_by_job_id"] = blockedByJobID
	}
	if blockedByProject != nil {
		resp["blocked_by_project"] = blockedByProject
	}

	s.audit.Log("job_dry_run ip=%s key=%s mode=%s overlap=%v wait=%s", clientIP, key.KeyID, in.Mode, projectOverlap, wouldWaitReason)
	s.writeJSON(w, http.StatusOK, resp)
}

func (s *Server) handleFollowupJob(w http.ResponseWriter, r *http.Request, parentJobID string, key keystore.Record, clientIP string) {
	body, apiErr := s.readJSONBody(w, r, s.opts.MaxJSONBodyBytes)
	if apiErr != nil {
		s.writeAPIError(w, apiErr)
		return
	}
	if apiErr := checkForbiddenTopLevelFields(body); apiErr != nil {
		s.writeAPIError(w, apiErr)
		return
	}

	hasCallback := body["callback"] != nil
	noCallback, apiErr := parseOptionalNoCallback(body)
	if apiErr != nil {
		s.writeAPIError(w, apiErr)
		return
	}
	if hasCallback {
		if apiErr := s.requireDirectLoopbackAndJobsScope(r, key, clientIP, "job callback"); apiErr != nil {
			s.writeAPIError(w, apiErr)
			return
		}
	}
	if !key.HasScope("chat") && !key.HasLocalJobsScope() {
		s.audit.Log("scope_denied ip=%s key=%s path=%s need=chat|jobs", clientIP, key.KeyID, r.URL.Path)
		s.writeAPIError(w, errForbidden("insufficient_scope", fmt.Sprintf("API key '%s' lacks required scope 'chat' or 'jobs' for followup.", key.KeyID)))
		return
	}
	if hasCallback && noCallback {
		s.writeAPIError(w, errBadRequest("invalid_parameter", "no_callback", "Parameters 'callback' and 'no_callback: true' are mutually exclusive."))
		return
	}

	var cbSpec *callback.Spec
	if hasCallback {
		cbMap, ok := body["callback"].(map[string]any)
		if !ok {
			s.writeAPIError(w, errBadRequest("invalid_parameter", "callback", "Parameter 'callback' must be a JSON object."))
			return
		}
		spec, badParam, err := callback.ParseAndValidateSpec(cbMap)
		if err != nil {
			s.writeAPIError(w, errBadRequest("invalid_parameter", badParam, err.Error()))
			return
		}
		cbSpec = spec
	}

	rawPrompt, ok := body["prompt"].(string)
	if !ok {
		s.writeAPIError(w, errBadRequest("invalid_parameter", "prompt", "Parameter 'prompt' is required and must be a string."))
		return
	}
	if apiErr := validatePromptSafety(rawPrompt, "prompt"); apiErr != nil {
		s.writeAPIError(w, apiErr)
		return
	}
	cleanedPrompt := strings.TrimSpace(strings.ReplaceAll(rawPrompt, "\r\n", "\n"))
	if cleanedPrompt == "" {
		s.writeAPIError(w, errBadRequest("invalid_prompt", "prompt", "Parameter 'prompt' must be non-empty."))
		return
	}
	if queue.UTF16Len(cleanedPrompt) > queue.MaxPromptChars {
		s.writeAPIError(w, errBadRequest("context_length_exceeded", "prompt", fmt.Sprintf("Prompt length (%d) exceeds the %d-character limit.", queue.UTF16Len(cleanedPrompt), queue.MaxPromptChars)))
		return
	}

	explicitTimeoutSec, hasExplicitTimeout, apiErr := parseOptionalTimeoutSeconds(body)
	if apiErr != nil {
		s.writeAPIError(w, apiErr)
		return
	}

	idemKey, apiErr := extractIdempotencyOrRequestID(r.Header, body)
	if apiErr != nil {
		s.writeAPIError(w, apiErr)
		return
	}

	dryRun := false
	if rawDry, exists := body["dry_run"]; exists && rawDry != nil {
		b, ok := rawDry.(bool)
		if !ok {
			s.writeAPIError(w, errBadRequest("invalid_parameter", "dry_run", "Parameter 'dry_run' must be a boolean."))
			return
		}
		dryRun = b
	}

	isAdmin := s.isLoopbackJobsAdmin(r, key, clientIP)
	var parent *queue.JobRow
	var err error
	if isAdmin {
		parent, err = s.queueStore.GetJobByID(r.Context(), parentJobID)
	} else {
		parent, err = s.queueStore.GetOwnedJob(r.Context(), parentJobID, key.KeyID)
	}
	if err != nil {
		s.writeAPIError(w, errInternal("Failed to query parent job."))
		return
	}
	if parent == nil {
		s.writeAPIError(w, errNotFound("job_not_found", fmt.Sprintf("Parent job '%s' not found.", parentJobID)))
		return
	}

	parentReq := queue.DecodeRequestMap(parent.Request)
	parentMode, _ := parentReq["mode"].(string)
	if parentMode != "task" {
		parentMode = "chat"
	}
	timeoutSec := defaultTimeoutForMode(parentMode)
	if hasExplicitTimeout {
		timeoutSec = explicitTimeoutSec
	}
	parentProject, _ := parentReq["project"].(string)
	parentModel, _ := parentReq["model"].(string)
	parentReqModel, _ := parentReq["gateway_requested_model"].(string)
	if parentReqModel == "" {
		parentReqModel = parentModel
	}

	// Task followups strictly require direct loopback + jobs scope!
	if parentMode == "task" {
		if apiErr := s.requireDirectLoopbackAndJobsScope(r, key, clientIP, "task followup"); apiErr != nil {
			s.writeAPIError(w, apiErr)
			return
		}
		if parentProject != "" {
			if _, fmtErr := formatProjectPrompt(cleanedPrompt, parentProject, s.opts.ConfigPath); fmtErr != nil {
				s.writeAPIError(w, errBadRequest("context_length_exceeded", "prompt", "Follow-up prompt with project context exceeds the 24000-character limit."))
				return
			}
		}
	}

	// Resolve parent callback inheritance when neither explicit callback nor no_callback=true was passed.
	cbInherited := false
	if cbSpec == nil && !noCallback && s.cbStore != nil {
		parentCB, cbErr := s.cbStore.Get(r.Context(), parentJobID)
		if cbErr != nil {
			s.writeAPIError(w, errInternal("Failed to query parent job callback configuration."))
			return
		}
		if parentCB != nil {
			// Enforce strict tenant isolation: non-admin keys may only inherit callbacks owned by the same key;
			// loopback jobs:admin may inherit only when the callback record belongs to the parent job's owner.
			ownerAllowed := false
			if isAdmin {
				ownerAllowed = parentCB.OwnerKeyID == parent.OwnerKeyID
			} else {
				ownerAllowed = parent.OwnerKeyID == key.KeyID && parentCB.OwnerKeyID == key.KeyID
			}
			if ownerAllowed {
				// Inheriting a callback registers a local Orca callback and therefore requires direct loopback + jobs scope.
				if apiErr := s.requireDirectLoopbackAndJobsScope(r, key, clientIP, "inherited job callback"); apiErr != nil {
					s.writeAPIError(w, apiErr)
					return
				}
				inherited := callback.Spec{
					To:      parentCB.Spec.To,
					Chat:    parentCB.Spec.Chat,
					Item:    parentCB.Spec.Item,
					Type:    parentCB.Spec.Type,
					Subject: parentCB.Spec.Subject,
					From:    callback.FixedFromHandle,
				}
				if _, valErr := callback.ValidateAndNormalizeSpec(&inherited); valErr != nil {
					s.writeAPIError(w, errInternal("Parent job has an invalid callback configuration."))
					return
				}
				cbSpec = &inherited
				cbInherited = true
			}
		}
	}

	canonicalObj := map[string]any{
		"endpoint":        "jobs.followup",
		"parent_job_id":   parentJobID,
		"prompt":          cleanedPrompt,
		"timeout_seconds": timeoutSec,
	}
	if cbSpec != nil {
		canonicalObj["callback"] = cbSpec
		if cbInherited {
			canonicalObj["callback_inherited"] = true
		}
	}
	if noCallback {
		canonicalObj["no_callback"] = true
	}
	payloadHash, err := canonicalSHA256(canonicalObj)
	if err != nil {
		s.writeAPIError(w, errInternal("Failed to hash canonical request."))
		return
	}
	dedup := scopedDedupKey(key.KeyID, "jobs.followup:"+parentJobID, idemKey)
	exposeLocal := s.isDirectLoopback(r, clientIP) && key.HasLocalJobsScope()

	// Perform read-only idempotency lookup BEFORE enforcing callback policy so that:
	// 1. Payload-mismatched retries on an existing request_id return 409 idempotency_key_conflict (not 400);
	// 2. Exact zero-side-effect replays of pre-policy followups continue to succeed after require_callback is enabled.
	var idempotentHit *queue.JobRow
	if dedup != "" {
		existing, lookupErr := s.queueStore.LookupIdempotent(r.Context(), dedup, key.KeyID, payloadHash)
		if lookupErr != nil {
			s.writeAPIError(w, s.mapEnqueueError(lookupErr, key, parentJobID, queue.ComputeUTCDayBounds(s.now())))
			return
		}
		idempotentHit = existing
	}
	if idempotentHit == nil {
		if apiErr := enforceCallbackPolicy(key, cbSpec, noCallback); apiErr != nil {
			s.writeAPIError(w, apiErr)
			return
		}
	}

	if dryRun {
		dryReplayMatch := idempotentHit != nil
		if !dryReplayMatch {
			if parent.State != "done" || parent.Conversation == nil || strings.TrimSpace(*parent.Conversation) == "" || strings.HasPrefix(*parent.Conversation, "google-flow:") {
				s.writeAPIError(w, errConflict("parent_job_not_ready", "parent_job_id", "Parent job must be in 'done' state with an active Gemini conversation."))
				return
			}
			if _, branched, bErr := s.queueStore.HasChildJob(r.Context(), parentJobID); bErr != nil {
				s.writeAPIError(w, errInternal("Failed to check follow-up branch state."))
				return
			} else if branched {
				s.writeAPIError(w, errConflict("conversation_already_branched", "parent_job_id", fmt.Sprintf("Parent job '%s' already has a follow-up turn; continue from the latest job ID.", parentJobID)))
				return
			}
		}
		dryConv := ""
		if parent.Conversation != nil {
			dryConv = strings.TrimSpace(*parent.Conversation)
		}
		s.respondJobDryRun(w, r, key, clientIP, dryRunInput{
			Mode:              parentMode,
			Kind:              "ask",
			InternalModel:     parentModel,
			OpenAIModel:       parentReqModel,
			Project:           parentProject,
			ParentJobID:       parentJobID,
			Conversation:      dryConv,
			ScopedDedup:       dedup,
			PayloadHash:       payloadHash,
			HasCallback:       cbSpec != nil,
			CallbackInherited: cbInherited,
			AllowAdmin:        isAdmin,
			ExposeLocal:       exposeLocal,
		})
		return
	}

	reqPayload := map[string]any{
		"op":                     "submit",
		"prompt":                 cleanedPrompt,
		"timeout":                timeoutSec,
		"gateway_payload_sha256": payloadHash,
		"gateway_kind":           "ask",
	}

	// Only permit task parent follow-ups here because direct-loopback + jobs scope was enforced above when parentMode == "task".
	var enqueued queue.EnqueueResult
	if idempotentHit != nil {
		enqueued = queue.EnqueueResult{
			Row:      *idempotentHit,
			Replayed: true,
			UTCDay:   queue.ComputeUTCDayBounds(s.now()),
		}
	} else {
		enqueued, apiErr = s.enqueueFollowupJob(r.Context(), key, dedup, payloadHash, parentJobID, reqPayload, isAdmin, parentMode == "task")
		if apiErr != nil {
			s.writeAPIError(w, apiErr)
			return
		}
	}

	if cbSpec != nil && !enqueued.Replayed && s.cbStore != nil {
		if cbErr := s.cbStore.Register(r.Context(), enqueued.Row.ID, key.KeyID, *cbSpec, s.now()); cbErr != nil {
			_, _, _ = s.queueStore.CancelJob(context.Background(), enqueued.Row.ID, key.KeyID, false, false)
			s.writeAPIError(w, errInternal("Failed to persist Orca callback registration."))
			return
		}
		if s.cbDispatcher != nil {
			s.cbDispatcher.TriggerScan()
		}
	}

	includeAnswer := !queue.IsBusyState(enqueued.Row.State)
	jobObj, err := s.serializeSanitizedJob(r.Context(), &enqueued.Row, key.KeyID, includeAnswer, exposeLocal)
	if err != nil {
		s.writeAPIError(w, errInternal("Failed to serialize follow-up job."))
		return
	}
	jobObj["replayed"] = enqueued.Replayed
	jobObj["callback_configured"] = cbSpec != nil
	jobObj["callback_inherited"] = cbInherited

	s.audit.Log("job_followup_created ip=%s key=%s parent=%s job=%s mode=%s cb=%v cb_inherited=%v replayed=%v", clientIP, key.KeyID, parentJobID, enqueued.Row.ID, parentMode, cbSpec != nil, cbInherited, enqueued.Replayed)
	w.Header().Set("X-Gemini-Job-Id", enqueued.Row.ID)
	if enqueued.Replayed {
		w.Header().Set("X-Idempotent-Replayed", "true")
	}
	status := http.StatusAccepted
	if !queue.IsBusyState(enqueued.Row.State) {
		status = http.StatusOK
	}
	s.writeJSON(w, status, jobObj)
}

func (s *Server) enqueueFollowupJob(
	ctx context.Context,
	key keystore.Record,
	scopedDedup string,
	payloadHash string,
	parentJobID string,
	reqPayload map[string]any,
	allowCrossOwnerParent bool,
	allowTaskParent bool,
) (queue.EnqueueResult, *apiError) {
	if scopedDedup != "" {
		existing, lookupErr := s.queueStore.LookupIdempotent(ctx, scopedDedup, key.KeyID, payloadHash)
		if lookupErr != nil {
			return queue.EnqueueResult{}, s.mapEnqueueError(lookupErr, key, parentJobID, queue.ComputeUTCDayBounds(s.now()))
		}
		if existing != nil {
			return queue.EnqueueResult{Row: *existing, Replayed: true, UTCDay: queue.ComputeUTCDayBounds(s.now())}, nil
		}
	}

	if apiErr := s.verifyUpstreamReadyAndQuotaForSubmission(false, ""); apiErr != nil {
		return queue.EnqueueResult{}, apiErr
	}

	enqueued, err := s.queueStore.EnqueueJob(ctx, queue.EnqueueParams{
		OwnerKeyID:            key.KeyID,
		AllowCrossOwnerParent: allowCrossOwnerParent,
		AllowTaskParent:       allowTaskParent,
		ScopedDedup:           scopedDedup,
		PayloadSHA256:         payloadHash,
		ParentJobID:           parentJobID,
		FollowupPromptFormatter: func(prompt, project string) (string, error) {
			return formatProjectPrompt(prompt, project, s.opts.ConfigPath)
		},
		RequestPayload:    reqPayload,
		IsMedia:           false,
		MaxConcurrentJobs: key.MaxConcurrentJobs,
		DailyJobQuota:     key.DailyJobQuota,
		DailyMediaQuota:   key.DailyMediaQuota,
	})
	if err != nil {
		return queue.EnqueueResult{}, s.mapEnqueueError(err, key, parentJobID, enqueued.UTCDay)
	}
	return enqueued, nil
}

func (s *Server) handleAnswerJob(w http.ResponseWriter, r *http.Request, jobID string, key keystore.Record, clientIP string) {
	// Strictly direct loopback + jobs scope BEFORE any DB lookup or payload processing.
	if apiErr := s.requireDirectLoopbackAndJobsScope(r, key, clientIP, "answer interactive question"); apiErr != nil {
		s.writeAPIError(w, apiErr)
		return
	}

	body, apiErr := s.readJSONBody(w, r, s.opts.MaxJSONBodyBytes)
	if apiErr != nil {
		s.writeAPIError(w, apiErr)
		return
	}

	var (
		hasChoice  bool
		choiceVal  int
		hasText    bool
		textVal    string
		dismissVal bool
		anchorHash string
		waitSec    = 18
	)

	if rawChoice, ok := body["choice"]; ok && rawChoice != nil {
		v, ok := asStrictInt(rawChoice)
		if !ok || v < 1 || v > 20 {
			s.writeAPIError(w, errBadRequest("invalid_parameter", "choice", "Parameter 'choice' must be an integer between 1 and 20."))
			return
		}
		hasChoice = true
		choiceVal = v
	}
	if rawText, ok := body["text"]; ok && rawText != nil {
		ts, ok := rawText.(string)
		if !ok {
			s.writeAPIError(w, errBadRequest("invalid_parameter", "text", "Parameter 'text' must be a string."))
			return
		}
		if apiErr := validatePromptSafety(ts, "text"); apiErr != nil {
			s.writeAPIError(w, apiErr)
			return
		}
		trimmed := strings.TrimSpace(strings.ReplaceAll(ts, "\r\n", "\n"))
		if trimmed != "" {
			if queue.UTF16Len(trimmed) > 4000 {
				s.writeAPIError(w, errBadRequest("invalid_parameter", "text", "Parameter 'text' must be at most 4000 characters."))
				return
			}
			hasText = true
			textVal = trimmed
		}
	}
	if rawDismiss, ok := body["dismiss"]; ok && rawDismiss != nil {
		b, ok := rawDismiss.(bool)
		if !ok {
			s.writeAPIError(w, errBadRequest("invalid_parameter", "dismiss", "Parameter 'dismiss' must be a boolean."))
			return
		}
		dismissVal = b
	}

	actionCount := 0
	if hasChoice {
		actionCount++
	}
	if hasText {
		actionCount++
	}
	if dismissVal {
		actionCount++
	}
	if actionCount != 1 {
		s.writeAPIError(w, errBadRequest("invalid_parameter", "choice", "Provide exactly one of 'choice' (1..20), non-empty 'text', or 'dismiss': true."))
		return
	}

	if rawAnchor, ok := body["expected_question_sha256"]; ok && rawAnchor != nil {
		as, ok := rawAnchor.(string)
		if !ok {
			s.writeAPIError(w, errBadRequest("invalid_parameter", "expected_question_sha256", "Parameter 'expected_question_sha256' must be a string."))
			return
		}
		trimmed := strings.TrimSpace(as)
		if trimmed != "" {
			if !anchorHashRx.MatchString(trimmed) {
				s.writeAPIError(w, errBadRequest("invalid_parameter", "expected_question_sha256", "Parameter 'expected_question_sha256' has invalid format."))
				return
			}
			anchorHash = trimmed
		}
	}

	if rawWait, ok := body["wait_seconds"]; ok && rawWait != nil {
		v, ok := asStrictInt(rawWait)
		if !ok || v < 1 || v > 45 {
			s.writeAPIError(w, errBadRequest("invalid_parameter", "wait_seconds", "Parameter 'wait_seconds' must be an integer between 1 and 45."))
			return
		}
		waitSec = v
	}

	isAdmin := s.isLoopbackJobsAdmin(r, key, clientIP)
	var job *queue.JobRow
	var err error
	if isAdmin {
		job, err = s.queueStore.GetJobByID(r.Context(), jobID)
	} else {
		job, err = s.queueStore.GetOwnedJob(r.Context(), jobID, key.KeyID)
	}
	if err != nil {
		s.writeAPIError(w, errInternal("Failed to query job."))
		return
	}
	if job == nil {
		s.writeAPIError(w, errNotFound("job_not_found", "Job not found."))
		return
	}
	if job.State != "running" || job.Conversation == nil || strings.TrimSpace(*job.Conversation) == "" || strings.HasPrefix(*job.Conversation, "google-flow:") {
		s.writeAPIError(w, errConflict("job_not_running", "job_id", "Only a running Gemini job with an active conversation can answer an interactive question card."))
		return
	}

	payload := map[string]any{"job_id": jobID}
	if hasChoice {
		payload["choice"] = choiceVal
	}
	if hasText {
		payload["text"] = textVal
	}
	if dismissVal {
		payload["dismiss"] = true
	}
	if anchorHash != "" {
		payload["expected_question_sha256"] = anchorHash
	}

	reqID, err := s.queueStore.EnqueueMaintenance(r.Context(), "answer_question", payload)
	if err != nil {
		s.writeAPIError(w, errInternal("Failed to enqueue answer_question maintenance operation."))
		return
	}

	deadline := time.NewTimer(time.Duration(waitSec) * time.Second)
	defer deadline.Stop()
	ticker := time.NewTicker(s.pollInterval())
	defer ticker.Stop()

	for {
		done, resultJSON, errText, pollErr := s.queueStore.GetMaintenanceResult(r.Context(), reqID)
		if pollErr != nil {
			if r.Context().Err() != nil {
				return
			}
		} else if done {
			if strings.TrimSpace(errText) != "" {
				safeErr := s.sanitize(strings.TrimSpace(errText))
				lower := strings.ToLower(safeErr)
				s.audit.Log("job_answer_err ip=%s key=%s job=%s err=%s", clientIP, key.KeyID, jobID, safeErr)
				if strings.Contains(lower, "mismatch") || strings.Contains(lower, "stale") || strings.Contains(lower, "not_running") || strings.Contains(lower, "no_question") || strings.Contains(lower, "no_pending_question_card") {
					s.writeAPIError(w, errConflict("answer_question_rejected", "", safeErr))
					return
				}
				if strings.Contains(lower, "not_found") {
					s.writeAPIError(w, errNotFound("job_not_found", safeErr))
					return
				}
				s.writeAPIError(w, errBadGateway("answer_question_failed", jobID, safeErr))
				return
			}

			out := map[string]any{
				"ok":             true,
				"job_id":         jobID,
				"maintenance_id": reqID,
			}
			if strings.TrimSpace(resultJSON) != "" {
				var parsed map[string]any
				if json.Unmarshal([]byte(resultJSON), &parsed) == nil {
					for k, v := range parsed {
						out[k] = v
					}
				}
			}
			s.audit.Log("job_answer_ok ip=%s key=%s job=%s", clientIP, key.KeyID, jobID)
			w.Header().Set("X-Gemini-Job-Id", jobID)
			s.writeJSON(w, http.StatusOK, out)
			return
		}

		select {
		case <-r.Context().Done():
			return
		case <-deadline.C:
			s.audit.Log("job_answer_timeout ip=%s key=%s job=%s req=%s", clientIP, key.KeyID, jobID, reqID)
			s.writeAPIError(w, &apiError{
				Status:      http.StatusGatewayTimeout,
				Type:        "timeout_error",
				Code:        "answer_question_timeout",
				Message:     "Timed out waiting for Gemini Worker to apply answer_question.",
				JobID:       jobID,
				ExtraFields: map[string]any{"maintenance_id": reqID},
			})
			return
		case <-ticker.C:
		}
	}
}

func (s *Server) handleRecoverJob(w http.ResponseWriter, r *http.Request, jobID string, key keystore.Record, clientIP string) {
	// Strictly direct loopback + jobs scope BEFORE any DB lookup.
	if apiErr := s.requireDirectLoopbackAndJobsScope(r, key, clientIP, "read-only job recovery"); apiErr != nil {
		s.writeAPIError(w, apiErr)
		return
	}

	body, apiErr := s.readJSONBodyAllowEmpty(w, r, s.opts.MaxJSONBodyBytes)
	if apiErr != nil {
		s.writeAPIError(w, apiErr)
		return
	}

	allowSwitch := true
	if rawSwitch, ok := body["allow_switch"]; ok && rawSwitch != nil {
		b, ok := rawSwitch.(bool)
		if !ok {
			s.writeAPIError(w, errBadRequest("invalid_parameter", "allow_switch", "Parameter 'allow_switch' must be a boolean."))
			return
		}
		allowSwitch = b
	}
	waitSec := 25
	if rawWait, ok := body["wait_seconds"]; ok && rawWait != nil {
		v, ok := asStrictInt(rawWait)
		if !ok || v < 0 || v > 45 {
			s.writeAPIError(w, errBadRequest("invalid_parameter", "wait_seconds", "Parameter 'wait_seconds' must be an integer between 0 and 45."))
			return
		}
		waitSec = v
	}

	isAdmin := s.isLoopbackJobsAdmin(r, key, clientIP)
	var job *queue.JobRow
	var err error
	if isAdmin {
		job, err = s.queueStore.GetJobByID(r.Context(), jobID)
	} else {
		job, err = s.queueStore.GetOwnedJob(r.Context(), jobID, key.KeyID)
	}
	if err != nil {
		s.writeAPIError(w, errInternal("Failed to query job."))
		return
	}
	if job == nil {
		s.writeAPIError(w, errNotFound("job_not_found", "Job not found."))
		return
	}

	// Read-only recovery ONLY on known unconfirmed or completed Gemini conversations; NEVER resends prompts!
	if (job.State != "unconfirmed" && job.State != "done") ||
		job.Conversation == nil || strings.TrimSpace(*job.Conversation) == "" ||
		strings.HasPrefix(*job.Conversation, "google-flow:") {
		s.writeAPIError(w, errConflict("job_not_recoverable", "job_id", "Only an unconfirmed or completed Gemini job with a known conversation can be recovered read-only."))
		return
	}

	if err := s.queueStore.RequestRecovery(r.Context(), jobID, allowSwitch); err != nil {
		s.writeAPIError(w, errInternal("Failed to schedule read-only job recovery."))
		return
	}

	fetchLatest := func() (*queue.JobRow, error) {
		if isAdmin {
			return s.queueStore.GetJobByID(r.Context(), jobID)
		}
		return s.queueStore.GetOwnedJob(r.Context(), jobID, key.KeyID)
	}

	if waitSec > 0 {
		deadline := time.NewTimer(time.Duration(waitSec) * time.Second)
		defer deadline.Stop()
		ticker := time.NewTicker(s.pollInterval())
		defer ticker.Stop()

		for {
			exists, errText, pollErr := s.queueStore.GetRecoveryState(r.Context(), jobID)
			if pollErr != nil {
				if r.Context().Err() != nil {
					return
				}
			} else if !exists {
				latest, lErr := fetchLatest()
				if lErr != nil || latest == nil {
					s.writeAPIError(w, errInternal("Failed to reload recovered job."))
					return
				}
				if s.cbDispatcher != nil {
					s.cbDispatcher.TriggerScan()
				}
				payload, sErr := s.serializeSanitizedJob(r.Context(), latest, key.KeyID, true, true)
				if sErr != nil {
					s.writeAPIError(w, errInternal("Failed to serialize recovered job."))
					return
				}
				payload["recovered"] = true
				s.audit.Log("job_recover_ok ip=%s key=%s job=%s state=%s", clientIP, key.KeyID, jobID, latest.State)
				w.Header().Set("X-Gemini-Job-Id", jobID)
				s.writeJSON(w, http.StatusOK, payload)
				return
			} else if strings.TrimSpace(errText) != "" {
				safeErr := s.sanitize(strings.TrimSpace(errText))
				s.audit.Log("job_recover_err ip=%s key=%s job=%s err=%s", clientIP, key.KeyID, jobID, safeErr)
				s.writeAPIError(w, errBadGateway("recovery_failed", jobID, safeErr))
				return
			}

			select {
			case <-r.Context().Done():
				return
			case <-deadline.C:
				goto pendingResp
			case <-ticker.C:
			}
		}
	}

pendingResp:
	latest, _ := fetchLatest()
	if latest == nil {
		latest = job
	}
	payload, err := s.serializeSanitizedJob(r.Context(), latest, key.KeyID, true, true)
	if err != nil {
		s.writeAPIError(w, errInternal("Failed to serialize recovery status."))
		return
	}
	payload["recovered"] = false
	payload["recovery_pending"] = true
	s.audit.Log("job_recover_pending ip=%s key=%s job=%s", clientIP, key.KeyID, jobID)
	w.Header().Set("X-Gemini-Job-Id", jobID)
	s.writeJSON(w, http.StatusAccepted, payload)
}

func resolveDefaultTaskModel(configPath string) string {
	if cfg := queue.ReadJSONFileMap(configPath); cfg != nil {
		if taskCfg, ok := cfg["task"].(map[string]any); ok {
			if m, ok := taskCfg["model"].(string); ok && strings.TrimSpace(m) != "" {
				return strings.TrimSpace(m)
			}
		}
	}
	return "carbon"
}
