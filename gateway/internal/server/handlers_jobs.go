package server

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"errors"
	"fmt"
	"net/http"
	"strconv"
	"strings"
	"time"

	"github.com/ginhoor/gemini-worker-mcp/gateway/internal/callback"
	"github.com/ginhoor/gemini-worker-mcp/gateway/internal/flow"
	"github.com/ginhoor/gemini-worker-mcp/gateway/internal/keystore"
	"github.com/ginhoor/gemini-worker-mcp/gateway/internal/media"
	"github.com/ginhoor/gemini-worker-mcp/gateway/internal/queue"
)

func (s *Server) serializeSanitizedJob(ctx context.Context, row *queue.JobRow, ownerKeyID string, includeAnswer bool, exposeLocalDetails bool) (map[string]any, error) {
	reqMap := queue.DecodeRequestMap(row.Request)
	mode, _ := reqMap["mode"].(string)
	if mode != "task" {
		mode = "chat"
	}
	internalModel, _ := reqMap["model"].(string)
	requestedModel, _ := reqMap["gateway_requested_model"].(string)
	if requestedModel == "" {
		if spec, ok := queue.ResolveModel(internalModel, s.opts.DataDir, s.opts.ConfigPath); ok {
			requestedModel = spec.OpenAIID
		} else if internalModel != "" {
			requestedModel = internalModel
		} else {
			requestedModel = "gemini-thinking"
		}
	}
	reportedModel := internalModel
	if reportedModel == "" {
		reportedModel = requestedModel
	}
	actualModel, downgraded := queue.ClassifyActualModel(requestedModel, internalModel, row.ActualModel)

	kind := "ask"
	if v, _ := reqMap["expectImage"].(bool); v {
		kind = "generate_image"
	} else if v, _ := reqMap["expectVideo"].(bool); v {
		kind = "generate_video"
	}

	var actualVal any
	if row.State == "done" || (row.ActualModel != nil && *row.ActualModel != "") {
		actualVal = actualModel
	}
	var parentVal any
	if row.Parent != nil && *row.Parent != "" {
		parentVal = *row.Parent
	}
	var convVal any
	if row.Conversation != nil && strings.TrimSpace(*row.Conversation) != "" {
		if exposeLocalDetails {
			convVal = strings.TrimSpace(*row.Conversation)
		} else {
			convVal = s.sanitize(strings.TrimSpace(*row.Conversation))
		}
	}
	var projectVal any
	if mode == "task" && exposeLocalDetails {
		if p, ok := reqMap["project"].(string); ok && strings.TrimSpace(p) != "" {
			projectVal = strings.TrimSpace(p)
		}
	}

	updatedTS := int64(row.Changed)
	if updatedTS <= 0 {
		updatedTS = int64(row.Created)
	}
	nowTS := float64(s.now().UnixNano()) / 1e9
	endTS := nowTS
	if !queue.IsBusyState(row.State) {
		if row.Changed > 0 {
			endTS = row.Changed
		} else {
			endTS = row.Created
		}
	}
	elapsedS := int(endTS - row.Created)
	if elapsedS < 0 {
		elapsedS = 0
	}

	isNonFlowConv := row.Conversation != nil && strings.TrimSpace(*row.Conversation) != "" && !strings.HasPrefix(*row.Conversation, "google-flow:")
	links := map[string]any{
		"self":   "/v1/jobs/" + row.ID,
		"cancel": "/v1/jobs/" + row.ID + "/cancel",
	}
	if row.State == "done" && isNonFlowConv {
		links["followup"] = "/v1/jobs/" + row.ID + "/followup"
	}
	if row.State == "running" && isNonFlowConv {
		links["answer"] = "/v1/jobs/" + row.ID + "/answer"
	}
	if (row.State == "unconfirmed" || row.State == "done") && isNonFlowConv {
		links["recover"] = "/v1/jobs/" + row.ID + "/recover"
	}
	if row.State == "done" && (kind == "generate_image" || kind == "generate_video") && extractUpstreamFlowJobID(row) != "" {
		links["export"] = "/v1/jobs/" + row.ID + "/export"
	}

	snap := s.queueStore.RunnerSnapshot()
	paused := s.queueStore.IsPaused()
	tel := queue.ExtractRuntimeTelemetry(row, snap, paused)

	var blockedReasonVal any
	if tel.BlockedReason != "" {
		blockedReasonVal = s.sanitize(tel.BlockedReason)
	}

	var (
		cbStatusVal   any
		resultPathVal any
		cbRec         *callback.Record
	)
	if s.cbStore != nil {
		if rec, err := s.cbStore.Get(ctx, row.ID); err == nil && rec != nil {
			cbRec = rec
			cbStatusVal = rec.Status
		}
	}
	if exposeLocalDetails {
		if cbRec != nil && cbRec.ResultPath != "" {
			resultPathVal = cbRec.ResultPath
		} else if existing := callback.ExistingResultFilePath(s.opts.DataDir, row.ID); existing != "" {
			resultPathVal = existing
		} else if includeAnswer && queue.IsTerminalState(row.State) && row.Answer != nil && *row.Answer != "" {
			if persisted, pErr := callback.PersistResultFile(s.opts.DataDir, row.ID, *row.Answer); pErr == nil && persisted != "" {
				resultPathVal = persisted
			}
		}
	}

	out := map[string]any{
		"job_id":            row.ID,
		"object":            "job",
		"kind":              kind,
		"mode":              mode,
		"model":             reportedModel,
		"state":             row.State,
		"requested_model":   requestedModel,
		"actual_model":      actualVal,
		"model_downgraded":  downgraded,
		"elapsed_s":         elapsedS,
		"project":           projectVal,
		"conversation":      convVal,
		"blocked_reason":    blockedReasonVal,
		"awaiting_approval": tel.AwaitingApproval,
		"awaiting_question": tel.AwaitingQuestion,
		"result_path":       resultPathVal,
		"callback_status":   cbStatusVal,
		"incomplete":        row.Incomplete,
		"created_at":        int64(row.Created),
		"updated_at":        updatedTS,
		"parent_job_id":     parentVal,
		"links":             links,
	}
	if thinking, ok := reqMap["thinking"].(string); ok && strings.TrimSpace(thinking) != "" {
		out["thinking"] = strings.TrimSpace(thinking)
	}
	if tel.AwaitingApproval {
		if tel.AwaitingInputKind != "" {
			out["awaiting_input_kind"] = s.sanitize(tel.AwaitingInputKind)
		}
		if tel.ApprovalPrompt != "" {
			if exposeLocalDetails {
				out["approval_prompt"] = tel.ApprovalPrompt
			} else {
				out["approval_prompt"] = s.sanitize(tel.ApprovalPrompt)
			}
		}
	}
	if tel.AwaitingQuestion {
		if tel.Question != "" {
			if exposeLocalDetails {
				out["question"] = tel.Question
			} else {
				out["question"] = s.sanitize(tel.Question)
			}
		}
		if tel.QuestionSHA256 != "" {
			out["question_sha256"] = tel.QuestionSHA256
		}
		if len(tel.QuestionOptions) > 0 {
			out["question_options"] = tel.QuestionOptions
		}
		if tel.QuestionAllowsCustom != nil {
			out["question_allows_custom_answer"] = *tel.QuestionAllowsCustom
		}
	}
	if cbRec != nil {
		out["callback_attempts"] = cbRec.Attempts
		if cbRec.NotifiedEvent != "" {
			out["callback_notified_event"] = cbRec.NotifiedEvent
		}
		if cbRec.LastError != "" {
			out["callback_last_error"] = s.sanitize(cbRec.LastError)
		}
	}

	if isFlowJobRow(row) {
		out["provider"] = "google_flow"
		flowMeta := queue.ExtractFlowJobMetadata(row.Request)
		var (
			progressVal      any
			estCreditsVal    any
			creditsAfterVal  any
			resetTextVal     any
			blockedReasonVal any
		)
		exportsOut := make([]map[string]any, 0)
		if flowMeta != nil {
			if flowMeta.FlowState != "" {
				out["flow_state"] = s.sanitize(flowMeta.FlowState)
			}
			if flowMeta.Progress != nil && strings.TrimSpace(*flowMeta.Progress) != "" {
				progressVal = s.sanitize(*flowMeta.Progress)
			}
			if flowMeta.EstimatedCredits != nil {
				estCreditsVal = *flowMeta.EstimatedCredits
			}
			if flowMeta.CreditsAfter != nil {
				creditsAfterVal = *flowMeta.CreditsAfter
			}
			if flowMeta.CreditsResetText != nil && strings.TrimSpace(*flowMeta.CreditsResetText) != "" {
				resetTextVal = s.sanitize(*flowMeta.CreditsResetText)
			}
			if flowMeta.BlockedReason != nil && strings.TrimSpace(*flowMeta.BlockedReason) != "" {
				blockedReasonVal = s.sanitize(*flowMeta.BlockedReason)
			}
			for _, exp := range flowMeta.Exports {
				item := map[string]any{
					"export_job_id": exp.ExportJobID,
					"clip_index":    exp.ClipIndex,
					"quality":       exp.Quality,
					"state":         exp.State,
					"created_at":    exp.CreatedAt,
				}
				if exp.RequestID != "" {
					item["request_id"] = exp.RequestID
				}
				if exp.SelectedOption != nil {
					item["selected_option"] = s.sanitize(*exp.SelectedOption)
				}
				if exp.Filename != "" {
					item["filename"] = exp.Filename
				}
				if exp.DownloadURL != "" {
					item["download_url"] = exp.DownloadURL
				}
				if exp.PreviewURL != "" {
					item["preview_image_url"] = exp.PreviewURL
				}
				if exp.MimeType != "" {
					item["mime_type"] = exp.MimeType
				}
				if exp.Width > 0 {
					item["width"] = exp.Width
				}
				if exp.Height > 0 {
					item["height"] = exp.Height
				}
				if exp.DurationSeconds > 0 {
					item["duration_seconds"] = exp.DurationSeconds
				}
				if exp.Bytes > 0 {
					item["bytes"] = exp.Bytes
				}
				if exp.SHA256 != "" {
					item["sha256"] = exp.SHA256
				}
				if exp.Error != nil {
					item["error"] = s.sanitize(*exp.Error)
				}
				if exp.ErrorCode != nil {
					item["error_code"] = s.sanitize(*exp.ErrorCode)
				}
				if exp.CompletedAt != nil {
					item["completed_at"] = *exp.CompletedAt
				}
				exportsOut = append(exportsOut, item)
			}
		}
		out["progress"] = progressVal
		out["estimated_credits"] = estCreditsVal
		out["credits_after"] = creditsAfterVal
		if resetTextVal != nil {
			out["credits_reset_text"] = resetTextVal
		}
		out["blocked_reason"] = blockedReasonVal
		out["exports"] = exportsOut
	}

	if row.State == "queued" {
		forKey, globalDepth, err := s.queueStore.QueuePositionForOwnedJob(ctx, row.ID, ownerKeyID)
		if err != nil {
			return nil, err
		}
		out["queue_position_for_key"] = forKey
		out["global_queue_depth"] = globalDepth
		if kind == "generate_video" {
			out["poll_after_seconds"] = 8
		} else {
			out["poll_after_seconds"] = 4
		}
	} else if queue.IsBusyState(row.State) {
		if kind == "generate_video" {
			out["poll_after_seconds"] = 8
		} else {
			out["poll_after_seconds"] = 4
		}
		flowMeta := queue.ExtractFlowJobMetadata(row.Request)
		if s.queueStore.HasCancelMarker(row.ID) || (flowMeta != nil && flowMeta.CancelRequested) {
			out["cancel_requested"] = true
		}
	}

	if row.Error != nil && strings.TrimSpace(*row.Error) != "" {
		out["error"] = s.sanitize(*row.Error)
	} else {
		out["error"] = nil
	}

	if includeAnswer {
		if row.State == "done" {
			ans := ""
			if row.Answer != nil {
				ans = *row.Answer
			}
			out["answer"] = ans
			out["media"] = media.BuildSanitizedMediaList(s.opts.DataDir, row.ID, row.ImageManifest, row.VideoManifest)
		} else if !queue.IsBusyState(row.State) && row.Answer != nil && *row.Answer != "" {
			out["partial_answer"] = *row.Answer
			out["media"] = media.BuildSanitizedMediaList(s.opts.DataDir, row.ID, row.ImageManifest, row.VideoManifest)
		}
	}

	return out, nil
}

func (s *Server) handleCreateJob(w http.ResponseWriter, r *http.Request, key keystore.Record, clientIP string) {
	body, apiErr := s.readJSONBody(w, r, s.opts.MaxMediaBodyBytes)
	if apiErr != nil {
		s.writeAPIError(w, apiErr)
		return
	}
	if apiErr := checkForbiddenJobTopLevelFields(body); apiErr != nil {
		s.writeAPIError(w, apiErr)
		return
	}

	kind := "ask"
	kindExplicit := false
	if rawKind, ok := body["kind"]; ok && rawKind != nil {
		ks, ok := rawKind.(string)
		if !ok {
			s.writeAPIError(w, errBadRequest("invalid_parameter", "kind", "Parameter 'kind' must be a string."))
			return
		}
		kind = strings.ToLower(strings.TrimSpace(ks))
		kindExplicit = true
	}

	mode := "chat"
	if rawMode, ok := body["mode"]; ok && rawMode != nil {
		ms, ok := rawMode.(string)
		if !ok {
			s.writeAPIError(w, errBadRequest("invalid_parameter", "mode", "Parameter 'mode' must be a string ('task' or 'chat')."))
			return
		}
		mode = strings.ToLower(strings.TrimSpace(ms))
		if mode != "task" && mode != "chat" {
			s.writeAPIError(w, errBadRequest("invalid_parameter", "mode", fmt.Sprintf("Unsupported mode '%s'. Supported modes: task, chat.", mode)))
			return
		}
	}

	hasCallback := body["callback"] != nil
	noCallback, apiErr := parseOptionalNoCallback(body)
	if apiErr != nil {
		s.writeAPIError(w, apiErr)
		return
	}

	// Enforce Tier-A loopback + dedicated 'jobs' scope gate BEFORE touching the filesystem or queue DB.
	if mode == "task" || hasCallback {
		action := "mode=task"
		if mode != "task" {
			action = "job callback"
		}
		if apiErr := s.requireDirectLoopbackAndJobsScope(r, key, clientIP, action); apiErr != nil {
			s.writeAPIError(w, apiErr)
			return
		}
	}

	switch kind {
	case "ask":
		if !key.HasScope("chat") && !key.HasLocalJobsScope() {
			s.audit.Log("scope_denied ip=%s key=%s path=%s need=chat|jobs", clientIP, key.KeyID, r.URL.Path)
			s.writeAPIError(w, errForbidden("insufficient_scope", fmt.Sprintf("API key '%s' lacks required scope 'chat' or 'jobs'.", key.KeyID)))
			return
		}
	case "generate_image":
		if mode == "task" {
			s.writeAPIError(w, errBadRequest("invalid_parameter", "kind", "Parameter 'kind=generate_image' cannot be combined with mode='task'."))
			return
		}
		if apiErr := s.requireScope(key, "images"); apiErr != nil {
			s.writeAPIError(w, apiErr)
			return
		}
	case "generate_video":
		if mode == "task" {
			s.writeAPIError(w, errBadRequest("invalid_parameter", "kind", "Parameter 'kind=generate_video' cannot be combined with mode='task'."))
			return
		}
		if apiErr := s.requireScope(key, "videos"); apiErr != nil {
			s.writeAPIError(w, apiErr)
			return
		}
	case "task":
		s.writeAPIError(w, errBadRequest("forbidden_parameter", "kind", "Job kind 'task' is forbidden; use mode='task' on a loopback 'jobs'-scoped key."))
		return
	default:
		s.writeAPIError(w, errBadRequest("invalid_parameter", "kind", fmt.Sprintf("Unsupported job kind '%s'. Supported kinds: ask, generate_image, generate_video.", kind)))
		return
	}
	_ = kindExplicit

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

	dryRun := false
	if rawDry, exists := body["dry_run"]; exists && rawDry != nil {
		b, ok := rawDry.(bool)
		if !ok {
			s.writeAPIError(w, errBadRequest("invalid_parameter", "dry_run", "Parameter 'dry_run' must be a boolean."))
			return
		}
		dryRun = b
	}

	var (
		taskFolder  string
		taskProject string
		thinkingVal string
	)
	if mode == "task" {
		rawProj, ok := body["project"].(string)
		if !ok {
			s.writeAPIError(w, errBadRequest("invalid_parameter", "project", "Parameter 'project' is required and must be an existing absolute local directory when mode='task'."))
			return
		}
		taskFolder, taskProject, apiErr = resolveLocalTaskProject(rawProj, s.opts.ConfigPath)
		if apiErr != nil {
			s.writeAPIError(w, apiErr)
			return
		}
		if rawThinking, exists := body["thinking"]; exists && rawThinking != nil {
			s.writeAPIError(w, errBadRequest("invalid_parameter", "thinking", "Parameter 'thinking' is only supported for mode='chat' and forbidden in mode='task'."))
			return
		}
	} else {
		if rawProj, exists := body["project"]; exists && rawProj != nil {
			s.writeAPIError(w, errBadRequest("invalid_parameter", "project", "Parameter 'project' is forbidden when mode='chat'; use mode='task' for local project directories."))
			return
		}
		if kind == "ask" {
			if rawThinking, exists := body["thinking"]; exists && rawThinking != nil {
				ts, ok := rawThinking.(string)
				if !ok {
					s.writeAPIError(w, errBadRequest("invalid_parameter", "thinking", "Parameter 'thinking' must be a string ('low', 'medium', or 'high')."))
					return
				}
				norm := strings.ToLower(strings.TrimSpace(ts))
				if norm != "" {
					if _, ok := validThinking[norm]; !ok {
						s.writeAPIError(w, errBadRequest("invalid_parameter", "thinking", "Parameter 'thinking' must be one of: low, medium, high."))
						return
					}
					thinkingVal = norm
				}
			}
		}
	}

	var (
		startFrame  *media.DecodedImage
		endFrame    *media.DecodedImage
		decodedRefs []media.DecodedImage
	)
	if kind == "generate_video" {
		startFrame, endFrame, decodedRefs, apiErr = decodeVideoMediaInputs(body)
		if apiErr != nil {
			s.writeAPIError(w, apiErr)
			return
		}
	} else {
		// Optional inline base64 reference images (never local paths or external URLs).
		refEntries, apiErr := extractInlineImageEntries(body["reference_images"], "reference_images")
		if apiErr != nil {
			s.writeAPIError(w, apiErr)
			return
		}
		if len(refEntries) > 0 {
			var err error
			decodedRefs, err = media.DecodeInlineImageBatch(refEntries)
			if err != nil {
				s.writeAPIError(w, mapInlineImageError(err, "reference_images"))
				return
			}
		}
	}

	var cleanedPrompt string
	if rawPromptVal, hasPrompt := body["prompt"]; hasPrompt && rawPromptVal != nil {
		rawPrompt, ok := rawPromptVal.(string)
		if !ok {
			s.writeAPIError(w, errBadRequest("invalid_parameter", "prompt", "Parameter 'prompt' must be a string."))
			return
		}
		if apiErr := validatePromptSafety(rawPrompt, "prompt"); apiErr != nil {
			s.writeAPIError(w, apiErr)
			return
		}
		cleanedPrompt = strings.TrimSpace(strings.ReplaceAll(rawPrompt, "\r\n", "\n"))
	}
	if cleanedPrompt == "" {
		if kind == "generate_video" && startFrame != nil {
			cleanedPrompt = flow.DefaultAnimatePrompt
		} else {
			if _, hasPrompt := body["prompt"]; !hasPrompt || body["prompt"] == nil {
				s.writeAPIError(w, errBadRequest("invalid_parameter", "prompt", "Parameter 'prompt' is required and must be a string."))
			} else {
				s.writeAPIError(w, errBadRequest("invalid_prompt", "prompt", "Parameter 'prompt' must be non-empty."))
			}
			return
		}
	}
	if queue.UTF16Len(cleanedPrompt) > queue.MaxPromptChars {
		s.writeAPIError(w, errBadRequest("context_length_exceeded", "prompt", fmt.Sprintf("Prompt length (%d) exceeds the %d-character limit.", queue.UTF16Len(cleanedPrompt), queue.MaxPromptChars)))
		return
	}

	timeoutSec, apiErr := parseTimeoutSeconds(body, defaultTimeoutForMode(mode))
	if apiErr != nil {
		s.writeAPIError(w, apiErr)
		return
	}

	idemKey, apiErr := extractIdempotencyOrRequestID(r.Header, body)
	if apiErr != nil {
		s.writeAPIError(w, apiErr)
		return
	}

	var parentJobID string
	if rawParent, ok := body["parent_job_id"]; ok && rawParent != nil {
		ps, ok := rawParent.(string)
		if !ok {
			s.writeAPIError(w, errBadRequest("invalid_parameter", "parent_job_id", "Parameter 'parent_job_id' must be a string or null."))
			return
		}
		parentJobID = strings.TrimSpace(ps)
	}
	if parentJobID != "" && kind != "ask" {
		s.writeAPIError(w, errBadRequest("invalid_parameter", "parent_job_id", "parent_job_id is only supported for kind='ask'."))
		return
	}
	if parentJobID != "" && mode == "task" {
		s.writeAPIError(w, errBadRequest("invalid_parameter", "parent_job_id", "Use POST /v1/jobs/{id}/followup for follow-ups on existing task jobs."))
		return
	}

	var (
		reqPayload    map[string]any
		canonicalObj  map[string]any
		isMedia       bool
		useFlow       bool
		flowSpec      flowMediaSubmitSpec
		resolvedModel queue.ModelSpec
	)

	switch kind {
	case "ask":
		rawModel := "gemini-thinking"
		if mode == "task" {
			rawModel = resolveDefaultTaskModel(s.opts.ConfigPath)
		}
		if m, ok := body["model"]; ok && m != nil {
			ms, ok := m.(string)
			if !ok || strings.TrimSpace(ms) == "" {
				s.writeAPIError(w, errBadRequest("invalid_parameter", "model", "Parameter 'model' must be a non-empty string."))
				return
			}
			rawModel = ms
		}
		spec, ok := queue.ResolveModel(rawModel, s.opts.DataDir, s.opts.ConfigPath)
		if !ok {
			s.writeAPIError(w, errBadRequest("model_not_found", "model", fmt.Sprintf("Unknown model '%s'.", rawModel)))
			return
		}
		if spec.IsMedia {
			s.writeAPIError(w, errBadRequest("invalid_parameter", "model", fmt.Sprintf("Media model '%s' requires kind='generate_image' or 'generate_video'.", rawModel)))
			return
		}
		if mode == "task" && spec.InternalModel == "auto" {
			s.writeAPIError(w, errBadRequest("invalid_parameter", "model", "Model 'auto' is only supported in mode='chat', not mode='task'."))
			return
		}
		if mode == "chat" && thinkingVal != "" && spec.InternalModel == "auto" {
			s.writeAPIError(w, errBadRequest("invalid_parameter", "thinking", "Parameter 'thinking' cannot be combined with model 'auto'."))
			return
		}
		resolvedModel = spec

		finalPrompt := cleanedPrompt
		if mode == "task" {
			var fmtErr error
			finalPrompt, fmtErr = formatProjectPrompt(cleanedPrompt, taskProject, s.opts.ConfigPath)
			if fmtErr != nil {
				s.writeAPIError(w, errBadRequest("context_length_exceeded", "prompt", "Prompt with project context exceeds the 24000-character limit."))
				return
			}
		}

		var thinkingField any
		if thinkingVal != "" {
			thinkingField = thinkingVal
		}
		var folderField any
		if mode == "task" {
			folderField = taskFolder
		}
		reqPayload = map[string]any{
			"op":                      "submit",
			"mode":                    mode,
			"model":                   spec.InternalModel,
			"thinking":                thinkingField,
			"folder":                  folderField,
			"prompt":                  finalPrompt,
			"timeout":                 timeoutSec,
			"gateway_requested_model": spec.OpenAIID,
			"gateway_kind":            "ask",
		}
		if mode == "task" {
			reqPayload["project"] = taskProject
		}
		canonicalObj = map[string]any{
			"endpoint":        "jobs.create",
			"kind":            "ask",
			"model":           spec.OpenAIID,
			"prompt":          cleanedPrompt,
			"parent_job_id":   parentJobID,
			"timeout_seconds": timeoutSec,
		}
		if mode == "task" {
			canonicalObj["mode"] = "task"
			canonicalObj["project"] = taskProject
		}
		if thinkingVal != "" {
			canonicalObj["thinking"] = thinkingVal
		}

	case "generate_image":
		isMedia = true
		provider, apiErr := parseMediaProvider(body["provider"])
		if apiErr != nil {
			s.writeAPIError(w, apiErr)
			return
		}
		var explicitFlow bool
		var flowSettings flow.Settings
		useFlow, explicitFlow, flowSettings = s.shouldRouteFlowViaUDS(provider)
		flowImgOpts, apiErr := s.parseFlowImageOptions(body, provider, flowSettings)
		if apiErr != nil {
			s.writeAPIError(w, apiErr)
			return
		}
		aspectRatio, apiErr := parseImageAspectRatio(body["aspect_ratio"], body["size"])
		if apiErr != nil {
			s.writeAPIError(w, apiErr)
			return
		}
		if useFlow && !explicitFlow {
			if _, ok := flow.ImageAspectRatios[aspectRatio]; !ok {
				useFlow = false
			}
		}
		reqPayload = buildImageQueueRequest(cleanedPrompt, provider, aspectRatio, timeoutSec)
		canonicalObj = map[string]any{
			"endpoint":        "jobs.create",
			"kind":            "generate_image",
			"provider":        provider,
			"aspect_ratio":    aspectRatio,
			"prompt":          cleanedPrompt,
			"timeout_seconds": timeoutSec,
		}
		if flowImgOpts.HasFlowSpecific {
			canonicalObj["flow_model"] = flowImgOpts.FlowModel
			canonicalObj["resolution"] = flowImgOpts.Resolution
			canonicalObj["thinking"] = flowImgOpts.Thinking
			canonicalObj["download_quality"] = flowImgOpts.DownloadQuality
			canonicalObj["n"] = flowImgOpts.Count
			if flowImgOpts.ExplicitMaxCredits {
				canonicalObj["max_credits"] = flowImgOpts.MaxCredits
			}
		}
		flowSpec = flowMediaSubmitSpec{
			Kind:               "image",
			Prompt:             cleanedPrompt,
			AspectRatio:        aspectRatio,
			TimeoutSec:         timeoutSec,
			ExplicitFlow:       explicitFlow,
			ExplicitMaxCredits: flowImgOpts.ExplicitMaxCredits,
			ImageOpts:          flowImgOpts,
			ExtraRefs:          decodedRefs,
		}

	case "generate_video":
		isMedia = true
		provider, apiErr := parseMediaProvider(body["provider"])
		if apiErr != nil {
			s.writeAPIError(w, apiErr)
			return
		}
		var explicitFlow bool
		var flowSettings flow.Settings
		useFlow, explicitFlow, flowSettings = s.shouldRouteFlowViaUDS(provider)
		format, apiErr := parseVideoFormat(body["format"])
		if apiErr != nil {
			s.writeAPIError(w, apiErr)
			return
		}
		flowVidOpts, apiErr := s.parseFlowVideoOptions(body, provider, format, flowSettings)
		if apiErr != nil {
			s.writeAPIError(w, apiErr)
			return
		}
		if startFrame != nil && len(decodedRefs) > 0 {
			if explicitFlow {
				s.writeAPIError(w, errUnprocessable("invalid_parameter", "reference_images", "Google Flow /animate accepts start_frame and optional end_frame without extra reference_images.", nil))
				return
			}
			useFlow = false
		}
		duration, apiErr := parseVideoDuration(body["duration"], provider, format)
		if apiErr != nil {
			s.writeAPIError(w, apiErr)
			return
		}
		aspectRatio, apiErr := parseVideoAspectRatio(body["aspect_ratio"])
		if apiErr != nil {
			s.writeAPIError(w, apiErr)
			return
		}
		reqPayload = buildVideoQueueRequest(cleanedPrompt, provider, aspectRatio, format, duration, timeoutSec)
		canonicalObj = map[string]any{
			"endpoint":        "jobs.create",
			"kind":            "generate_video",
			"provider":        provider,
			"format":          format,
			"duration":        duration,
			"aspect_ratio":    aspectRatio,
			"prompt":          cleanedPrompt,
			"timeout_seconds": timeoutSec,
		}
		if flowVidOpts.HasFlowSpecific {
			canonicalObj["flow_model"] = flowVidOpts.FlowModel
			canonicalObj["resolution"] = flowVidOpts.Resolution
			canonicalObj["download_quality"] = flowVidOpts.DownloadQuality
			canonicalObj["n"] = flowVidOpts.Count
			if flowVidOpts.ExplicitMaxCredits {
				canonicalObj["max_credits"] = flowVidOpts.MaxCredits
			}
		}
		flowKind := "video"
		if startFrame != nil {
			flowKind = "animate"
		}
		flowSpec = flowMediaSubmitSpec{
			Kind:               flowKind,
			Prompt:             cleanedPrompt,
			AspectRatio:        aspectRatio,
			VideoFormat:        format,
			Duration:           duration,
			TimeoutSec:         timeoutSec,
			ExplicitFlow:       explicitFlow,
			ExplicitMaxCredits: flowVidOpts.ExplicitMaxCredits,
			VideoOpts:          flowVidOpts,
			StartFrame:         startFrame,
			EndFrame:           endFrame,
			ExtraRefs:          decodedRefs,
		}
	}

	if startFrame != nil {
		h := sha256.Sum256(startFrame.Bytes)
		canonicalObj["start_frame_hash"] = hex.EncodeToString(h[:])
	}
	if endFrame != nil {
		h := sha256.Sum256(endFrame.Bytes)
		canonicalObj["end_frame_hash"] = hex.EncodeToString(h[:])
	}
	if len(decodedRefs) > 0 {
		hashes := make([]string, 0, len(decodedRefs))
		for _, img := range decodedRefs {
			h := sha256.Sum256(img.Bytes)
			hashes = append(hashes, hex.EncodeToString(h[:]))
		}
		canonicalObj["reference_image_hashes"] = hashes
	}
	if cbSpec != nil {
		canonicalObj["callback"] = cbSpec
	}
	if noCallback {
		canonicalObj["no_callback"] = true
	}

	payloadHash, err := canonicalSHA256(canonicalObj)
	if err != nil {
		s.writeAPIError(w, errInternal("Failed to hash canonical request."))
		return
	}
	reqPayload["gateway_payload_sha256"] = payloadHash
	dedup := scopedDedupKey(key.KeyID, "jobs.create", idemKey)
	exposeLocal := s.isDirectLoopback(r, clientIP) && key.HasLocalJobsScope()

	// Perform read-only idempotency lookup BEFORE enforcing callback policy so that:
	// 1. Payload-mismatched retries on an existing request_id return 409 idempotency_key_conflict (not 400);
	// 2. Exact zero-side-effect replays of pre-policy jobs continue to succeed after require_callback is enabled.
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
		dryConv := ""
		if parentJobID != "" {
			parent, pErr := s.queueStore.GetOwnedJob(r.Context(), parentJobID, key.KeyID)
			if pErr != nil {
				s.writeAPIError(w, errInternal("Failed to query parent job for dry_run."))
				return
			}
			if parent == nil {
				s.writeAPIError(w, errNotFound("job_not_found", fmt.Sprintf("Parent job '%s' not found.", parentJobID)))
				return
			}
			parentReq := queue.DecodeRequestMap(parent.Request)
			if pm, _ := parentReq["mode"].(string); pm == "task" {
				s.writeAPIError(w, errForbidden("task_parent_forbidden", "Follow-ups on mode='task' jobs are strictly restricted to POST /v1/jobs/{id}/followup over direct loopback with 'jobs' scope."))
				return
			}
			if !dryReplayMatch {
				if parent.State != "done" || parent.Conversation == nil || strings.TrimSpace(*parent.Conversation) == "" || strings.HasPrefix(*parent.Conversation, "google-flow:") {
					s.writeAPIError(w, errConflict("parent_job_not_ready", "parent_job_id", "Parent job must be in 'done' state with an active Gemini chat conversation."))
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
			if parent.Conversation != nil {
				dryConv = strings.TrimSpace(*parent.Conversation)
			}
		}
		s.respondJobDryRun(w, r, key, clientIP, dryRunInput{
			Mode:              mode,
			Kind:              kind,
			InternalModel:     resolvedModel.InternalModel,
			OpenAIModel:       resolvedModel.OpenAIID,
			Thinking:          thinkingVal,
			Project:           taskProject,
			ParentJobID:       parentJobID,
			Conversation:      dryConv,
			ScopedDedup:       dedup,
			PayloadHash:       payloadHash,
			HasCallback:       cbSpec != nil,
			CallbackInherited: false,
			AllowAdmin:        s.isLoopbackJobsAdmin(r, key, clientIP),
			ExposeLocal:       exposeLocal,
		})
		return
	}

	var enqueued queue.EnqueueResult
	if idempotentHit != nil {
		enqueued = queue.EnqueueResult{
			Row:      *idempotentHit,
			Replayed: true,
			UTCDay:   queue.ComputeUTCDayBounds(s.now()),
		}
	} else if isMedia && useFlow {
		flowSpec.ScopedDedup = dedup
		flowSpec.PayloadHash = payloadHash
		flowSpec.BaseQueueReq = reqPayload
		enqueued, apiErr = s.submitFlowMediaJob(r.Context(), key, flowSpec)
	} else {
		var flatRefs []media.DecodedImage
		if startFrame != nil {
			flatRefs = append(flatRefs, *startFrame)
		}
		if endFrame != nil {
			flatRefs = append(flatRefs, *endFrame)
		}
		flatRefs = append(flatRefs, decodedRefs...)
		enqueued, apiErr = s.enqueueWithOptionalStaging(r.Context(), key, dedup, payloadHash, parentJobID, reqPayload, isMedia, flatRefs)
	}
	if apiErr != nil {
		s.writeAPIError(w, apiErr)
		return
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
		s.writeAPIError(w, errInternal("Failed to serialize created job."))
		return
	}
	jobObj["replayed"] = enqueued.Replayed
	jobObj["callback_configured"] = cbSpec != nil
	jobObj["callback_inherited"] = false

	s.audit.Log("job_created ip=%s key=%s job=%s kind=%s mode=%s cb=%v replayed=%v", clientIP, key.KeyID, enqueued.Row.ID, kind, mode, cbSpec != nil, enqueued.Replayed)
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

func (s *Server) handleListJobs(w http.ResponseWriter, r *http.Request, key keystore.Record, clientIP string) {
	q := r.URL.Query()
	limit := 20
	if raw := strings.TrimSpace(q.Get("limit")); raw != "" {
		v, err := strconv.Atoi(raw)
		if err != nil || v < 1 || v > 100 {
			s.writeAPIError(w, errBadRequest("invalid_parameter", "limit", "Query parameter 'limit' must be an integer between 1 and 100."))
			return
		}
		limit = v
	}
	stateFilter := ""
	if raw := strings.TrimSpace(q.Get("state")); raw != "" {
		lower := strings.ToLower(raw)
		if _, ok := queue.KnownStates[lower]; !ok {
			s.writeAPIError(w, errBadRequest("invalid_parameter", "state", fmt.Sprintf("Unknown state '%s'.", raw)))
			return
		}
		stateFilter = lower
	}

	listAll := false
	if rawAll := strings.ToLower(strings.TrimSpace(q.Get("all"))); rawAll == "true" || rawAll == "1" {
		if !s.isDirectLoopback(r, clientIP) {
			s.audit.Log("loopback_denied ip=%s key=%s path=%s action=list_all_jobs", clientIP, key.KeyID, r.URL.Path)
			s.writeAPIError(w, errForbidden("loopback_only", "Listing all jobs across keys requires a direct loopback connection."))
			return
		}
		if !key.HasJobsAdminScope() {
			s.audit.Log("scope_denied ip=%s key=%s path=%s need=jobs:admin", clientIP, key.KeyID, r.URL.Path)
			s.writeAPIError(w, errForbidden("insufficient_scope", fmt.Sprintf("API key '%s' lacks required scope 'jobs:admin' for all=true.", key.KeyID)))
			return
		}
		listAll = true
	}

	var (
		rows []queue.JobRow
		err  error
	)
	if listAll {
		rows, err = s.queueStore.ListAllJobs(r.Context(), stateFilter, limit)
	} else {
		rows, err = s.queueStore.ListOwnedJobs(r.Context(), key.KeyID, stateFilter, limit)
	}
	if err != nil {
		s.writeAPIError(w, errInternal("Failed to list jobs."))
		return
	}
	exposeLocal := s.isDirectLoopback(r, clientIP) && key.HasLocalJobsScope()
	items := make([]map[string]any, 0, len(rows))
	for i := range rows {
		obj, err := s.serializeSanitizedJob(r.Context(), &rows[i], rows[i].OwnerKeyID, false, exposeLocal)
		if err != nil {
			s.writeAPIError(w, errInternal("Failed to serialize job list."))
			return
		}
		items = append(items, obj)
	}
	s.audit.Log("jobs_list ip=%s key=%s count=%d all=%v", clientIP, key.KeyID, len(items), listAll)
	s.writeJSON(w, http.StatusOK, map[string]any{
		"object": "list",
		"data":   items,
	})
}

func (s *Server) handleGetJob(w http.ResponseWriter, r *http.Request, jobID string, key keystore.Record, clientIP string) {
	q := r.URL.Query()
	waitSeconds := 0
	rawWait := strings.TrimSpace(q.Get("wait_seconds"))
	waitParam := "wait_seconds"
	if rawWait == "" {
		rawWait = strings.TrimSpace(q.Get("wait"))
		waitParam = "wait"
	}
	if rawWait != "" {
		v, err := strconv.Atoi(rawWait)
		if err != nil || v < 0 || v > 45 {
			s.writeAPIError(w, errBadRequest("invalid_parameter", waitParam, fmt.Sprintf("Query parameter '%s' must be an integer between 0 and 45.", waitParam)))
			return
		}
		waitSeconds = v
	}

	isAdmin := s.isLoopbackJobsAdmin(r, key, clientIP)
	fetchJob := func() (*queue.JobRow, error) {
		if isAdmin {
			return s.queueStore.GetJobByID(r.Context(), jobID)
		}
		return s.queueStore.GetOwnedJob(r.Context(), jobID, key.KeyID)
	}

	current, err := fetchJob()
	if err != nil {
		s.writeAPIError(w, errInternal("Failed to query job."))
		return
	}
	if current == nil {
		s.writeAPIError(w, errNotFound("job_not_found", "Job not found."))
		return
	}

	s.maybeResumeFlowSyncers(current, current.OwnerKeyID)

	if waitSeconds > 0 && (queue.IsBusyState(current.State) || hasPendingFlowExports(current)) {
		timer := time.NewTimer(time.Duration(waitSeconds) * time.Second)
		defer timer.Stop()
		ticker := time.NewTicker(s.pollInterval())
		defer ticker.Stop()

	waitLoop:
		for queue.IsBusyState(current.State) || hasPendingFlowExports(current) {
			select {
			case <-r.Context().Done():
				return
			case <-timer.C:
				break waitLoop
			case <-ticker.C:
				refreshed, err := fetchJob()
				if err != nil {
					if r.Context().Err() != nil {
						return
					}
					s.audit.Log("job_poll_transient_db_err job=%s err=%v", jobID, err)
					continue
				}
				if refreshed == nil {
					s.writeAPIError(w, errNotFound("job_not_found", "Job not found."))
					return
				}
				current = refreshed
			}
		}
	}

	if !queue.IsBusyState(current.State) {
		media.CleanupJobStaging(s.opts.DataDir, current.ID)
	}

	exposeLocal := s.isDirectLoopback(r, clientIP) && key.HasLocalJobsScope()
	payload, err := s.serializeSanitizedJob(r.Context(), current, current.OwnerKeyID, true, exposeLocal)
	if err != nil {
		s.writeAPIError(w, errInternal("Failed to serialize job."))
		return
	}
	s.audit.Log("job_get ip=%s key=%s job=%s state=%s", clientIP, key.KeyID, jobID, current.State)
	w.Header().Set("X-Gemini-Job-Id", current.ID)
	s.writeJSON(w, http.StatusOK, payload)
}

func (s *Server) handleCancelJob(w http.ResponseWriter, r *http.Request, jobID string, key keystore.Record, clientIP string) {
	force := false
	if r.Method == http.MethodPost {
		body, apiErr := s.readJSONBodyAllowEmpty(w, r, s.opts.MaxJSONBodyBytes)
		if apiErr != nil {
			s.writeAPIError(w, apiErr)
			return
		}
		if rawForce, ok := body["force"]; ok && rawForce != nil {
			b, ok := rawForce.(bool)
			if !ok {
				s.writeAPIError(w, errBadRequest("invalid_parameter", "force", "Parameter 'force' must be a boolean."))
				return
			}
			force = b
		}
	}

	if force {
		if apiErr := s.requireDirectLoopbackAndJobsScope(r, key, clientIP, "force cancel job"); apiErr != nil {
			s.writeAPIError(w, apiErr)
			return
		}
	} else if !key.CanCancelJobs() {
		s.writeAPIError(w, errForbidden("insufficient_scope", fmt.Sprintf("API key '%s' lacks scope to cancel jobs.", key.KeyID)))
		return
	}

	isAdmin := s.isLoopbackJobsAdmin(r, key, clientIP)
	var (
		existing *queue.JobRow
		qErr     error
	)
	if isAdmin {
		existing, qErr = s.queueStore.GetJobByID(r.Context(), jobID)
	} else {
		existing, qErr = s.queueStore.GetOwnedJob(r.Context(), jobID, key.KeyID)
	}
	if qErr != nil {
		s.writeAPIError(w, errInternal("Failed to query job."))
		return
	}
	if existing == nil {
		s.writeAPIError(w, errNotFound("job_not_found", "Job not found."))
		return
	}

	// Canceling a mode=task job strictly requires direct loopback + jobs scope.
	existingReq := queue.DecodeRequestMap(existing.Request)
	if mode, _ := existingReq["mode"].(string); mode == "task" {
		if apiErr := s.requireDirectLoopbackAndJobsScope(r, key, clientIP, "cancel task job"); apiErr != nil {
			s.writeAPIError(w, apiErr)
			return
		}
	}

	exposeLocal := s.isDirectLoopback(r, clientIP) && key.HasLocalJobsScope()

	// Gateway-managed Flow UDS jobs are NEVER canceled via Swift .cancel files.
	if existing.Conversation != nil && strings.HasPrefix(*existing.Conversation, queue.FlowGatewayConversationPrefix) {
		if !queue.IsBusyState(existing.State) {
			s.writeAPIError(w, errConflict("job_not_cancellable", "", fmt.Sprintf("Job '%s' is already in terminal state '%s' and cannot be canceled.", jobID, existing.State)))
			return
		}
		updatedFlow, apiErr := s.cancelGatewayFlowJob(r.Context(), existing, existing.OwnerKeyID)
		if apiErr != nil {
			s.writeAPIError(w, apiErr)
			return
		}
		if s.cbDispatcher != nil {
			s.cbDispatcher.TriggerScan()
		}
		payload, err := s.serializeSanitizedJob(r.Context(), updatedFlow, updatedFlow.OwnerKeyID, true, exposeLocal)
		if err != nil {
			s.writeAPIError(w, errInternal("Failed to serialize canceled job."))
			return
		}
		s.audit.Log("job_cancel_flow ip=%s key=%s job=%s state=%s", clientIP, key.KeyID, jobID, updatedFlow.State)
		w.Header().Set("X-Gemini-Job-Id", updatedFlow.ID)
		s.writeJSON(w, http.StatusOK, payload)
		return
	}

	updated, signaled, err := s.queueStore.CancelJob(r.Context(), jobID, key.KeyID, force, isAdmin)
	if err != nil {
		if errors.Is(err, queue.ErrJobNotFound) {
			s.writeAPIError(w, errNotFound("job_not_found", "Job not found."))
			return
		}
		if errors.Is(err, queue.ErrJobNotCancellable) {
			s.writeAPIError(w, errConflict("job_not_cancellable", "", fmt.Sprintf("Job '%s' is already in terminal state '%s' and cannot be canceled.", jobID, updated.State)))
			return
		}
		s.writeAPIError(w, errInternal("Failed to cancel job."))
		return
	}

	if signaled {
		// Brief grace window so cooperative cancellation reflects immediately if runner reacts quickly.
		deadline := time.Now().Add(350 * time.Millisecond)
		for time.Now().Before(deadline) {
			var latest *queue.JobRow
			if isAdmin {
				latest, qErr = s.queueStore.GetJobByID(r.Context(), jobID)
			} else {
				latest, qErr = s.queueStore.GetOwnedJob(r.Context(), jobID, key.KeyID)
			}
			if qErr == nil && latest != nil {
				updated = *latest
				if !queue.IsBusyState(updated.State) {
					break
				}
			}
			select {
			case <-r.Context().Done():
				return
			case <-time.After(75 * time.Millisecond):
			}
		}
	}

	if !queue.IsBusyState(updated.State) {
		media.CleanupJobStaging(s.opts.DataDir, updated.ID)
		if s.cbDispatcher != nil {
			s.cbDispatcher.TriggerScan()
		}
	}

	payload, err := s.serializeSanitizedJob(r.Context(), &updated, updated.OwnerKeyID, true, exposeLocal)
	if err != nil {
		s.writeAPIError(w, errInternal("Failed to serialize canceled job."))
		return
	}
	if force && updated.State == "canceled" {
		payload["force_canceled"] = true
	}
	s.audit.Log("job_cancel ip=%s key=%s job=%s state=%s force=%v", clientIP, key.KeyID, jobID, updated.State, force)
	w.Header().Set("X-Gemini-Job-Id", updated.ID)
	s.writeJSON(w, http.StatusOK, payload)
}

func (s *Server) enqueueWithOptionalStaging(
	ctx context.Context,
	key keystore.Record,
	scopedDedup string,
	payloadHash string,
	parentJobID string,
	reqPayload map[string]any,
	isMedia bool,
	decodedRefs []media.DecodedImage,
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

	provider, _ := reqPayload["mediaProvider"].(string)
	if apiErr := s.verifyUpstreamReadyAndQuotaForSubmission(isMedia, provider); apiErr != nil {
		return queue.EnqueueResult{}, apiErr
	}

	jobID, err := queue.NewJobID()
	if err != nil {
		return queue.EnqueueResult{}, errInternal("Failed to allocate job ID.")
	}

	staged := false
	cleanup := func() {}
	if len(decodedRefs) > 0 {
		paths, cl, stageErr := media.StageReferenceImages(s.opts.DataDir, jobID, decodedRefs)
		if stageErr != nil {
			return queue.EnqueueResult{}, errInternal("Failed to stage inline reference images.")
		}
		staged = true
		cleanup = cl
		reqPayload["attachments"] = paths
	}

	enqueued, err := s.queueStore.EnqueueJob(ctx, queue.EnqueueParams{
		JobID:             jobID,
		OwnerKeyID:        key.KeyID,
		ScopedDedup:       scopedDedup,
		PayloadSHA256:     payloadHash,
		ParentJobID:       parentJobID,
		RequestPayload:    reqPayload,
		IsMedia:           isMedia,
		MaxConcurrentJobs: key.MaxConcurrentJobs,
		DailyJobQuota:     key.DailyJobQuota,
		DailyMediaQuota:   key.DailyMediaQuota,
	})
	if err != nil {
		if staged {
			cleanup()
		}
		return queue.EnqueueResult{}, s.mapEnqueueError(err, key, parentJobID, enqueued.UTCDay)
	}
	if enqueued.Replayed && staged {
		cleanup()
	}
	return enqueued, nil
}
