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

	"github.com/ginhoor/gemini-worker-mcp/gateway/internal/flow"
	"github.com/ginhoor/gemini-worker-mcp/gateway/internal/keystore"
	"github.com/ginhoor/gemini-worker-mcp/gateway/internal/media"
	"github.com/ginhoor/gemini-worker-mcp/gateway/internal/queue"
)

func (s *Server) serializeSanitizedJob(ctx context.Context, row *queue.JobRow, ownerKeyID string, includeAnswer bool) (map[string]any, error) {
	reqMap := queue.DecodeRequestMap(row.Request)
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
	updatedTS := int64(row.Changed)
	if updatedTS <= 0 {
		updatedTS = int64(row.Created)
	}

	links := map[string]any{
		"self":   "/v1/jobs/" + row.ID,
		"cancel": "/v1/jobs/" + row.ID + "/cancel",
	}
	if row.State == "done" && (kind == "generate_image" || kind == "generate_video") && extractUpstreamFlowJobID(row) != "" {
		links["export"] = "/v1/jobs/" + row.ID + "/export"
	}

	out := map[string]any{
		"job_id":           row.ID,
		"object":           "job",
		"kind":             kind,
		"state":            row.State,
		"requested_model":  requestedModel,
		"actual_model":     actualVal,
		"model_downgraded": downgraded,
		"incomplete":       row.Incomplete,
		"created_at":       int64(row.Created),
		"updated_at":       updatedTS,
		"parent_job_id":    parentVal,
		"links":            links,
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
	if apiErr := checkForbiddenTopLevelFields(body); apiErr != nil {
		s.writeAPIError(w, apiErr)
		return
	}

	kind := "ask"
	if rawKind, ok := body["kind"]; ok && rawKind != nil {
		ks, ok := rawKind.(string)
		if !ok {
			s.writeAPIError(w, errBadRequest("invalid_parameter", "kind", "Parameter 'kind' must be a string."))
			return
		}
		kind = strings.ToLower(strings.TrimSpace(ks))
	}

	switch kind {
	case "ask":
		if apiErr := s.requireScope(key, "chat"); apiErr != nil {
			s.writeAPIError(w, apiErr)
			return
		}
	case "generate_image":
		if apiErr := s.requireScope(key, "images"); apiErr != nil {
			s.writeAPIError(w, apiErr)
			return
		}
	case "generate_video":
		if apiErr := s.requireScope(key, "videos"); apiErr != nil {
			s.writeAPIError(w, apiErr)
			return
		}
	case "task":
		s.writeAPIError(w, errBadRequest("forbidden_parameter", "kind", "Job kind 'task' is strictly forbidden on the HTTP API Gateway."))
		return
	default:
		s.writeAPIError(w, errBadRequest("invalid_parameter", "kind", fmt.Sprintf("Unsupported job kind '%s'. Supported kinds: ask, generate_image, generate_video.", kind)))
		return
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
	if len([]rune(cleanedPrompt)) > queue.MaxPromptChars {
		s.writeAPIError(w, errBadRequest("context_length_exceeded", "prompt", fmt.Sprintf("Prompt length (%d) exceeds the 24000-character limit.", len([]rune(cleanedPrompt)))))
		return
	}

	timeoutSec := 600
	if rawTimeout, ok := body["timeout_seconds"]; ok && rawTimeout != nil {
		tVal, ok := asStrictInt(rawTimeout)
		if !ok || tVal < 30 || tVal > 3600 {
			s.writeAPIError(w, errBadRequest("invalid_parameter", "timeout_seconds", "Parameter 'timeout_seconds' must be an integer between 30 and 3600."))
			return
		}
		timeoutSec = tVal
	}

	idemKey, apiErr := extractIdempotencyKey(r.Header, body)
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

	var (
		reqPayload   map[string]any
		canonicalObj map[string]any
		isMedia      bool
		useFlow      bool
		flowSpec     flowMediaSubmitSpec
	)

	switch kind {
	case "ask":
		rawModel := "gemini-thinking"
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
		reqPayload = map[string]any{
			"op":                      "submit",
			"mode":                    "chat",
			"model":                   spec.InternalModel,
			"thinking":                nil,
			"folder":                  nil,
			"prompt":                  cleanedPrompt,
			"timeout":                 timeoutSec,
			"gateway_requested_model": spec.OpenAIID,
			"gateway_kind":            "ask",
		}
		canonicalObj = map[string]any{
			"endpoint":        "jobs.create",
			"kind":            "ask",
			"model":           spec.OpenAIID,
			"prompt":          cleanedPrompt,
			"parent_job_id":   parentJobID,
			"timeout_seconds": timeoutSec,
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

	payloadHash, err := canonicalSHA256(canonicalObj)
	if err != nil {
		s.writeAPIError(w, errInternal("Failed to hash canonical request."))
		return
	}
	reqPayload["gateway_payload_sha256"] = payloadHash
	dedup := scopedDedupKey(key.KeyID, "jobs.create", idemKey)

	var enqueued queue.EnqueueResult
	if isMedia && useFlow {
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

	includeAnswer := !queue.IsBusyState(enqueued.Row.State)
	jobObj, err := s.serializeSanitizedJob(r.Context(), &enqueued.Row, key.KeyID, includeAnswer)
	if err != nil {
		s.writeAPIError(w, errInternal("Failed to serialize created job."))
		return
	}

	s.audit.Log("job_created ip=%s key=%s job=%s kind=%s replayed=%v", clientIP, key.KeyID, enqueued.Row.ID, kind, enqueued.Replayed)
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

	rows, err := s.queueStore.ListOwnedJobs(r.Context(), key.KeyID, stateFilter, limit)
	if err != nil {
		s.writeAPIError(w, errInternal("Failed to list jobs."))
		return
	}
	items := make([]map[string]any, 0, len(rows))
	for i := range rows {
		obj, err := s.serializeSanitizedJob(r.Context(), &rows[i], key.KeyID, false)
		if err != nil {
			s.writeAPIError(w, errInternal("Failed to serialize job list."))
			return
		}
		items = append(items, obj)
	}
	s.audit.Log("jobs_list ip=%s key=%s count=%d", clientIP, key.KeyID, len(items))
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
		if err != nil || v < 0 || v > 30 {
			s.writeAPIError(w, errBadRequest("invalid_parameter", waitParam, fmt.Sprintf("Query parameter '%s' must be an integer between 0 and 30.", waitParam)))
			return
		}
		waitSeconds = v
	}

	current, err := s.queueStore.GetOwnedJob(r.Context(), jobID, key.KeyID)
	if err != nil {
		s.writeAPIError(w, errInternal("Failed to query job."))
		return
	}
	if current == nil {
		s.writeAPIError(w, errNotFound("job_not_found", "Job not found."))
		return
	}

	s.maybeResumeFlowSyncers(current, key.KeyID)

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
				refreshed, err := s.queueStore.GetOwnedJob(r.Context(), jobID, key.KeyID)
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

	payload, err := s.serializeSanitizedJob(r.Context(), current, key.KeyID, true)
	if err != nil {
		s.writeAPIError(w, errInternal("Failed to serialize job."))
		return
	}
	s.audit.Log("job_get ip=%s key=%s job=%s state=%s", clientIP, key.KeyID, jobID, current.State)
	w.Header().Set("X-Gemini-Job-Id", current.ID)
	s.writeJSON(w, http.StatusOK, payload)
}

func (s *Server) handleCancelJob(w http.ResponseWriter, r *http.Request, jobID string, key keystore.Record, clientIP string) {
	existing, qErr := s.queueStore.GetOwnedJob(r.Context(), jobID, key.KeyID)
	if qErr != nil {
		s.writeAPIError(w, errInternal("Failed to query job."))
		return
	}
	if existing == nil {
		s.writeAPIError(w, errNotFound("job_not_found", "Job not found."))
		return
	}
	// Gateway-managed Flow UDS jobs are NEVER canceled via Swift .cancel files.
	if existing.Conversation != nil && strings.HasPrefix(*existing.Conversation, queue.FlowGatewayConversationPrefix) {
		if !queue.IsBusyState(existing.State) {
			s.writeAPIError(w, errConflict("job_not_cancellable", "", fmt.Sprintf("Job '%s' is already in terminal state '%s' and cannot be canceled.", jobID, existing.State)))
			return
		}
		updatedFlow, apiErr := s.cancelGatewayFlowJob(r.Context(), existing, key.KeyID)
		if apiErr != nil {
			s.writeAPIError(w, apiErr)
			return
		}
		payload, err := s.serializeSanitizedJob(r.Context(), updatedFlow, key.KeyID, true)
		if err != nil {
			s.writeAPIError(w, errInternal("Failed to serialize canceled job."))
			return
		}
		s.audit.Log("job_cancel_flow ip=%s key=%s job=%s state=%s", clientIP, key.KeyID, jobID, updatedFlow.State)
		w.Header().Set("X-Gemini-Job-Id", updatedFlow.ID)
		s.writeJSON(w, http.StatusOK, payload)
		return
	}

	updated, signaled, err := s.queueStore.CancelOwnedJob(r.Context(), jobID, key.KeyID)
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
			if latest, qErr := s.queueStore.GetOwnedJob(r.Context(), jobID, key.KeyID); qErr == nil && latest != nil {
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
	}

	payload, err := s.serializeSanitizedJob(r.Context(), &updated, key.KeyID, true)
	if err != nil {
		s.writeAPIError(w, errInternal("Failed to serialize canceled job."))
		return
	}
	s.audit.Log("job_cancel ip=%s key=%s job=%s state=%s", clientIP, key.KeyID, jobID, updated.State)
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
