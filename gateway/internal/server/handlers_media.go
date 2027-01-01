package server

import (
	"context"
	"crypto/sha256"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"io"
	"math"
	"net/http"
	"strings"
	"time"

	"github.com/ginhoor/gemini-worker-mcp/gateway/internal/flow"
	"github.com/ginhoor/gemini-worker-mcp/gateway/internal/keystore"
	"github.com/ginhoor/gemini-worker-mcp/gateway/internal/media"
	"github.com/ginhoor/gemini-worker-mcp/gateway/internal/queue"
)

const maxInlineB64ResponseBytes = 24 * 1024 * 1024

func parseMediaProvider(raw any) (string, *apiError) {
	if raw == nil {
		return "auto", nil
	}
	s, ok := raw.(string)
	if !ok {
		return "", errBadRequest("invalid_parameter", "provider", "Parameter 'provider' must be a string ('auto', 'flow', or 'gemini').")
	}
	p := strings.ToLower(strings.TrimSpace(s))
	if p == "" {
		return "auto", nil
	}
	switch p {
	case "auto", "flow", "gemini":
		return p, nil
	default:
		return "", errBadRequest("invalid_parameter", "provider", "Use provider 'auto', 'flow', or 'gemini'.")
	}
}

func parseImageAspectRatio(rawAspect, rawSize any) (string, *apiError) {
	if rawAspect != nil {
		s, ok := rawAspect.(string)
		if !ok {
			return "", errBadRequest("invalid_parameter", "aspect_ratio", "Parameter 'aspect_ratio' must be a string such as '1:1' or '16:9'.")
		}
		trimmed := strings.TrimSpace(s)
		if trimmed != "" {
			if !aspectRatioRx.MatchString(trimmed) {
				return "", errBadRequest("invalid_parameter", "aspect_ratio", "Use an aspect_ratio such as '1:1', '16:9', or '9:16'.")
			}
			return trimmed, nil
		}
	}
	if rawSize != nil {
		s, ok := rawSize.(string)
		if !ok {
			return "", errBadRequest("invalid_parameter", "size", "Parameter 'size' must be a string.")
		}
		switch strings.ToLower(strings.TrimSpace(s)) {
		case "", "1024x1024", "512x512", "2048x2048":
			return "1:1", nil
		case "1792x1024", "1536x1024", "1920x1080":
			return "16:9", nil
		case "1024x1792", "1024x1536", "1080x1920":
			return "9:16", nil
		case "1408x768":
			return "16:9", nil
		default:
			return "", errBadRequest("unsupported_parameter", "size", fmt.Sprintf("Unsupported size '%s'; use 'aspect_ratio' (e.g. '1:1', '16:9', '9:16') or standard sizes.", s))
		}
	}
	return "1:1", nil
}

func parseVideoFormat(raw any) (string, *apiError) {
	if raw == nil {
		return "video", nil
	}
	s, ok := raw.(string)
	if !ok {
		return "", errBadRequest("invalid_parameter", "format", "Parameter 'format' must be 'video' or 'gif'.")
	}
	f := strings.ToLower(strings.TrimSpace(s))
	if f == "" {
		return "video", nil
	}
	if f != "video" && f != "gif" {
		return "", errBadRequest("invalid_parameter", "format", "Use video format 'video' (MP4) or 'gif'.")
	}
	return f, nil
}

func parseVideoDuration(raw any, provider, format string) (*int, *apiError) {
	if format == "gif" {
		return nil, nil
	}
	dur := 10
	if provider == "flow" {
		dur = 8
	}
	if raw != nil {
		v, ok := asStrictInt(raw)
		if !ok {
			return nil, errBadRequest("invalid_parameter", "duration", "Parameter 'duration' must be an integer.")
		}
		dur = v
	}
	if provider == "gemini" {
		if dur != 10 && dur != 15 {
			return nil, errBadRequest("invalid_parameter", "duration", "Use video duration 10 or 15 seconds (Gemini Omni native durations).")
		}
	} else {
		if dur < 3 || dur > 15 {
			return nil, errBadRequest("invalid_parameter", "duration", "Use video duration 3 to 15 seconds for Google Flow.")
		}
	}
	return &dur, nil
}

func parseVideoAspectRatio(raw any) (string, *apiError) {
	if raw == nil {
		return "16:9", nil
	}
	s, ok := raw.(string)
	if !ok {
		return "", errBadRequest("invalid_parameter", "aspect_ratio", "Parameter 'aspect_ratio' must be '16:9' or '9:16'.")
	}
	switch strings.ToLower(strings.TrimSpace(s)) {
	case "", "16:9", "landscape", "horizontal", "横向":
		return "16:9", nil
	case "9:16", "portrait", "vertical", "纵向":
		return "9:16", nil
	default:
		return "", errBadRequest("invalid_parameter", "aspect_ratio", "Use video aspect_ratio '16:9' (landscape) or '9:16' (portrait).")
	}
}

func buildImageQueueRequest(prompt, provider, aspectRatio string, timeoutSec int) map[string]any {
	instruction := "Use Gemini's built-in image generation to create and display the requested image."
	if aspectRatio != "" {
		instruction += " Requested aspect ratio: " + aspectRatio + "."
	}
	instruction += " Include a short caption outside the image. If image generation is unavailable, say so."

	req := map[string]any{
		"op":                      "submit",
		"mode":                    "chat",
		"model":                   "neon",
		"thinking":                nil,
		"folder":                  nil,
		"prompt":                  instruction + "\n\n" + prompt,
		"timeout":                 timeoutSec,
		"expectImage":             true,
		"mediaRawPrompt":          prompt,
		"mediaProvider":           provider,
		"gateway_requested_model": "gemini-image",
		"gateway_kind":            "generate_image",
	}
	if aspectRatio != "" {
		req["imageAspectRatio"] = aspectRatio
	}
	return req
}

func buildVideoQueueRequest(prompt, provider, aspectRatio, format string, duration *int, timeoutSec int) map[string]any {
	req := map[string]any{
		"op":                      "submit",
		"mode":                    "chat",
		"model":                   "neon",
		"thinking":                nil,
		"folder":                  nil,
		"prompt":                  prompt,
		"timeout":                 timeoutSec,
		"expectVideo":             true,
		"mediaRawPrompt":          prompt,
		"mediaProvider":           provider,
		"videoAspectRatio":        aspectRatio,
		"videoFormat":             format,
		"gateway_requested_model": "gemini-video",
		"gateway_kind":            "generate_video",
	}
	if duration != nil {
		req["videoDuration"] = *duration
	}
	return req
}

func (s *Server) handleImagesGenerations(w http.ResponseWriter, r *http.Request, key keystore.Record, clientIP string) {
	body, apiErr := s.readJSONBody(w, r, s.opts.MaxMediaBodyBytes)
	if apiErr != nil {
		s.writeAPIError(w, apiErr)
		return
	}
	if apiErr := checkForbiddenTopLevelFields(body); apiErr != nil {
		s.writeAPIError(w, apiErr)
		return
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
	if len([]rune(cleanedPrompt)) > queue.MaxPromptChars {
		s.writeAPIError(w, errBadRequest("context_length_exceeded", "prompt", "Prompt length exceeds the 24000-character limit."))
		return
	}

	if rawModel, ok := body["model"]; ok && rawModel != nil {
		ms, ok := rawModel.(string)
		if !ok || strings.TrimSpace(ms) == "" {
			s.writeAPIError(w, errBadRequest("invalid_parameter", "model", "Parameter 'model' must be a non-empty string."))
			return
		}
		lower := strings.ToLower(strings.TrimSpace(ms))
		if lower != "gemini-image" && lower != "image" {
			s.writeAPIError(w, errBadRequest("model_not_found", "model", fmt.Sprintf("Unsupported image model '%s'. Use 'gemini-image'.", ms)))
			return
		}
	}

	responseFormat := "url"
	if rawRF, ok := body["response_format"]; ok && rawRF != nil {
		rf, ok := rawRF.(string)
		if !ok {
			s.writeAPIError(w, errBadRequest("invalid_parameter", "response_format", "Parameter 'response_format' must be 'url' or 'b64_json'."))
			return
		}
		rf = strings.ToLower(strings.TrimSpace(rf))
		if rf != "url" && rf != "b64_json" {
			s.writeAPIError(w, errBadRequest("unsupported_parameter", "response_format", "Use response_format 'url' or 'b64_json'."))
			return
		}
		responseFormat = rf
	}

	asyncMode := false
	if rawAsync, ok := body["async"]; ok && rawAsync != nil {
		b, ok := rawAsync.(bool)
		if !ok {
			s.writeAPIError(w, errBadRequest("invalid_parameter", "async", "Parameter 'async' must be a boolean."))
			return
		}
		asyncMode = b
	}

	provider, apiErr := parseMediaProvider(body["provider"])
	if apiErr != nil {
		s.writeAPIError(w, apiErr)
		return
	}
	useFlow, explicitFlow, flowSettings := s.shouldRouteFlowViaUDS(provider)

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

	timeoutSec := 600
	if rawTimeout, ok := body["timeout_seconds"]; ok && rawTimeout != nil {
		tVal, ok := asStrictInt(rawTimeout)
		if !ok || tVal < 30 || tVal > 3600 {
			s.writeAPIError(w, errBadRequest("invalid_parameter", "timeout_seconds", "Parameter 'timeout_seconds' must be an integer between 30 and 3600."))
			return
		}
		timeoutSec = tVal
	}

	waitTimeout := s.opts.WaitTimeout
	if rawWait, ok := body["x_wait_timeout_seconds"]; ok && rawWait != nil {
		sec, ok := asStrictFloat(rawWait)
		if !ok || sec <= 0 {
			s.writeAPIError(w, errBadRequest("invalid_parameter", "x_wait_timeout_seconds", "x_wait_timeout_seconds must be a positive number."))
			return
		}
		d := time.Duration(sec * float64(time.Second))
		if d < waitTimeout {
			waitTimeout = d
		}
		if waitTimeout < 100*time.Millisecond {
			waitTimeout = 100 * time.Millisecond
		}
	}

	// Collect inline base64 reference images from reference_images / image / images fields.
	var refRaw []struct {
		Raw            string
		AllowRawBase64 bool
	}
	for _, field := range []string{"reference_images", "image", "images"} {
		if rawVal, exists := body[field]; exists && rawVal != nil {
			entries, apiErr := extractInlineImageEntries(rawVal, field)
			if apiErr != nil {
				s.writeAPIError(w, apiErr)
				return
			}
			refRaw = append(refRaw, entries...)
		}
	}
	var decodedRefs []media.DecodedImage
	if len(refRaw) > 0 {
		var err error
		decodedRefs, err = media.DecodeInlineImageBatch(refRaw)
		if err != nil {
			s.writeAPIError(w, mapInlineImageError(err, "reference_images"))
			return
		}
	}

	idemKey, apiErr := extractIdempotencyKey(r.Header, body)
	if apiErr != nil {
		s.writeAPIError(w, apiErr)
		return
	}

	canonicalObj := map[string]any{
		"endpoint":        "images.generations",
		"prompt":          cleanedPrompt,
		"provider":        provider,
		"aspect_ratio":    aspectRatio,
		"response_format": responseFormat,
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
		s.writeAPIError(w, errInternal("Failed to hash canonical image request."))
		return
	}

	reqPayload := buildImageQueueRequest(cleanedPrompt, provider, aspectRatio, timeoutSec)
	reqPayload["gateway_payload_sha256"] = payloadHash
	dedup := scopedDedupKey(key.KeyID, "images.generations", idemKey)

	var enqueued queue.EnqueueResult
	if useFlow {
		enqueued, apiErr = s.submitFlowMediaJob(r.Context(), key, flowMediaSubmitSpec{
			Kind:               "image",
			Prompt:             cleanedPrompt,
			AspectRatio:        aspectRatio,
			TimeoutSec:         timeoutSec,
			ExplicitFlow:       explicitFlow,
			ExplicitMaxCredits: flowImgOpts.ExplicitMaxCredits,
			ImageOpts:          flowImgOpts,
			ExtraRefs:          decodedRefs,
			ScopedDedup:        dedup,
			PayloadHash:        payloadHash,
			BaseQueueReq:       reqPayload,
		})
	} else {
		enqueued, apiErr = s.enqueueWithOptionalStaging(r.Context(), key, dedup, payloadHash, "", reqPayload, true, decodedRefs)
	}
	if apiErr != nil {
		s.writeAPIError(w, apiErr)
		return
	}

	s.audit.Log("image_enqueued ip=%s key=%s job=%s provider=%s async=%v replayed=%v refs=%d", clientIP, key.KeyID, enqueued.Row.ID, provider, asyncMode, enqueued.Replayed, len(decodedRefs))

	w.Header().Set("X-Gemini-Job-Id", enqueued.Row.ID)
	if enqueued.Replayed {
		w.Header().Set("X-Idempotent-Replayed", "true")
	}

	if asyncMode {
		asyncResp := map[string]any{
			"job_id":             enqueued.Row.ID,
			"object":             "image.generation.job",
			"kind":               "generate_image",
			"state":              enqueued.Row.State,
			"poll_url":           "/v1/jobs/" + enqueued.Row.ID,
			"poll_after_seconds": 4,
			"links": map[string]any{
				"self":   "/v1/jobs/" + enqueued.Row.ID,
				"cancel": "/v1/jobs/" + enqueued.Row.ID + "/cancel",
			},
		}
		if fm := queue.ExtractFlowJobMetadata(enqueued.Row.Request); fm != nil {
			asyncResp["provider"] = "google_flow"
			if fm.EstimatedCredits != nil {
				asyncResp["estimated_credits"] = *fm.EstimatedCredits
			}
		}
		s.writeJSON(w, http.StatusAccepted, asyncResp)
		return
	}

	// Synchronous wait mode.
	cancelOnDisconnect := parseCancelOnDisconnectHeader(r.Header) && !enqueued.Replayed
	current := &enqueued.Row
	if queue.IsBusyState(current.State) {
		timer := time.NewTimer(waitTimeout)
		defer timer.Stop()
		ticker := time.NewTicker(s.pollInterval())
		defer ticker.Stop()

		for queue.IsBusyState(current.State) {
			select {
			case <-r.Context().Done():
				if cancelOnDisconnect {
					if current.Conversation != nil && strings.HasPrefix(*current.Conversation, queue.FlowGatewayConversationPrefix) {
						_, _ = s.cancelGatewayFlowJob(context.Background(), current, key.KeyID)
						s.audit.Log("image_disconnect_flow_canceled key=%s job=%s", key.KeyID, current.ID)
						return
					}
					act := s.queueStore.CancelOnDisconnect(context.Background(), current.ID, key.KeyID)
					if act == "canceled_queued" {
						media.CleanupJobStaging(s.opts.DataDir, current.ID)
					}
					if act != "" {
						s.audit.Log("image_disconnect_%s key=%s job=%s", act, key.KeyID, current.ID)
					}
				}
				return
			case <-timer.C:
				s.writeAPIError(w, errGatewayTimeout(
					current.ID,
					fmt.Sprintf("Gateway wait timeout (%ds) exceeded; image job '%s' continues in the background and can be polled via GET /v1/jobs/%s.", int(math.Ceil(waitTimeout.Seconds())), current.ID, current.ID),
				))
				return
			case <-ticker.C:
				refreshed, err := s.queueStore.GetOwnedJob(r.Context(), current.ID, key.KeyID)
				if err != nil {
					if r.Context().Err() != nil {
						continue
					}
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

	media.CleanupJobStaging(s.opts.DataDir, current.ID)

	if current.State != "done" {
		s.writeAPIError(w, s.mapFailedJobError(current))
		return
	}

	dataItems, apiErr := s.buildImageGenerationData(current, responseFormat)
	if apiErr != nil {
		s.writeAPIError(w, apiErr)
		return
	}
	createdTS := int64(current.Changed)
	if createdTS <= 0 {
		createdTS = int64(current.Created)
	}
	actualProvider := "gemini_app"
	if current.Conversation != nil && strings.HasPrefix(*current.Conversation, "google-flow:") {
		actualProvider = "google_flow"
	}
	actualModel := "gemini-image"
	if current.ActualModel != nil && strings.TrimSpace(*current.ActualModel) != "" {
		actualModel = *current.ActualModel
	}
	xMeta := map[string]any{
		"job_id":          current.ID,
		"actual_provider": actualProvider,
		"actual_model":    actualModel,
	}
	if fm := queue.ExtractFlowJobMetadata(current.Request); fm != nil {
		if fm.EstimatedCredits != nil {
			xMeta["estimated_credits"] = *fm.EstimatedCredits
		}
		if fm.CreditsAfter != nil {
			xMeta["credits_after"] = *fm.CreditsAfter
		}
		if extractUpstreamFlowJobID(current) != "" {
			xMeta["export_url"] = "/v1/jobs/" + current.ID + "/export"
		}
	}
	if current.Answer != nil && strings.TrimSpace(*current.Answer) != "" {
		xMeta["caption"] = s.sanitize(*current.Answer)
	}

	s.writeJSON(w, http.StatusOK, map[string]any{
		"created":  createdTS,
		"data":     dataItems,
		"x_gemini": xMeta,
	})
}

func (s *Server) buildImageGenerationData(row *queue.JobRow, responseFormat string) ([]map[string]any, *apiError) {
	if row.ImageManifest == nil || strings.TrimSpace(*row.ImageManifest) == "" {
		return nil, errBadGateway("image_generation_empty", row.ID, "Image generation completed without producing image output.")
	}
	var man queue.ImageManifest
	if err := json.Unmarshal([]byte(*row.ImageManifest), &man); err != nil {
		return nil, errBadGateway("invalid_image_manifest", row.ID, "Generated image manifest is invalid.")
	}
	if len(man.Entries) == 0 {
		errMsg := "Image generation produced no images."
		if man.Error != nil && *man.Error != "" {
			errMsg = fmt.Sprintf("Image generation failed (%s).", s.sanitize(*man.Error))
		}
		return nil, errBadGateway("image_generation_empty", row.ID, errMsg)
	}

	items := make([]map[string]any, 0, len(man.Entries))
	remainingB64Budget := maxInlineB64ResponseBytes

	for _, entry := range man.Entries {
		ext := entry.ResolvedExtension()
		fname := strings.ToLower(entry.Digest) + "." + ext
		asset, err := media.OpenWhitelistedAsset(s.opts.DataDir, row.ID, fname, row.ImageManifest, nil, s.mediaVerifier)
		if err != nil {
			continue
		}
		item := map[string]any{
			"url":        fmt.Sprintf("/v1/jobs/%s/media/%s", row.ID, fname),
			"mime_type":  entry.ResolvedMimeType(),
			"width":      entry.Width,
			"height":     entry.Height,
			"size_bytes": entry.Size,
			"sha256":     strings.ToLower(entry.Digest),
		}
		if entry.Quality != "" {
			item["quality"] = entry.Quality
		}
		if entry.ClipIndex != nil {
			item["clip_index"] = *entry.ClipIndex
		}
		if responseFormat == "b64_json" {
			if int(asset.Size) > remainingB64Budget {
				_ = asset.Close()
				return nil, errBadRequest("image_payload_too_large", "response_format", "Total generated image bytes exceed 24 MiB inline limit; use response_format='url'.")
			}
			raw, readErr := io.ReadAll(io.LimitReader(asset.File, int64(remainingB64Budget)+1))
			_ = asset.Close()
			if readErr != nil || len(raw) > remainingB64Budget {
				return nil, errInternal("Failed to read generated image.")
			}
			remainingB64Budget -= len(raw)
			item["b64_json"] = base64.StdEncoding.EncodeToString(raw)
		} else {
			_ = asset.Close()
		}
		items = append(items, item)
	}
	if len(items) == 0 {
		return nil, errBadGateway("image_file_unavailable", row.ID, "Generated image files are unavailable.")
	}
	return items, nil
}

func decodeVideoMediaInputs(body map[string]any) (startFrame *media.DecodedImage, endFrame *media.DecodedImage, extraRefs []media.DecodedImage, apiErr *apiError) {
	// Require start_frame whenever end_frame is supplied (end-frame-only animation is invalid).
	if rawEnd, hasEnd := body["end_frame"]; hasEnd && rawEnd != nil {
		if rawStart, hasStart := body["start_frame"]; !hasStart || rawStart == nil {
			return nil, nil, nil, errBadRequest("invalid_parameter", "end_frame", "Parameter 'end_frame' requires 'start_frame' to also be provided.")
		}
	}

	var batch []struct {
		Raw            string
		AllowRawBase64 bool
	}
	hasStart := false
	hasEnd := false

	if rawStart, exists := body["start_frame"]; exists && rawStart != nil {
		entries, err := extractInlineImageEntries(rawStart, "start_frame")
		if err != nil {
			return nil, nil, nil, err
		}
		if len(entries) != 1 {
			return nil, nil, nil, errBadRequest("invalid_parameter", "start_frame", "Parameter 'start_frame' must contain exactly one inline base64 image.")
		}
		batch = append(batch, entries[0])
		hasStart = true
	}

	if rawEnd, exists := body["end_frame"]; exists && rawEnd != nil {
		entries, err := extractInlineImageEntries(rawEnd, "end_frame")
		if err != nil {
			return nil, nil, nil, err
		}
		if len(entries) != 1 {
			return nil, nil, nil, errBadRequest("invalid_parameter", "end_frame", "Parameter 'end_frame' must contain exactly one inline base64 image.")
		}
		batch = append(batch, entries[0])
		hasEnd = true
	}

	if rawRefs, exists := body["reference_images"]; exists && rawRefs != nil {
		entries, err := extractInlineImageEntries(rawRefs, "reference_images")
		if err != nil {
			return nil, nil, nil, err
		}
		batch = append(batch, entries...)
	}

	if len(batch) == 0 {
		return nil, nil, nil, nil
	}

	decoded, err := media.DecodeInlineImageBatch(batch)
	if err != nil {
		param := "reference_images"
		if hasStart && len(batch) == 1 {
			param = "start_frame"
		}
		return nil, nil, nil, mapInlineImageError(err, param)
	}

	idx := 0
	if hasStart {
		img := decoded[idx]
		startFrame = &img
		idx++
	}
	if hasEnd {
		img := decoded[idx]
		endFrame = &img
		idx++
	}
	if idx < len(decoded) {
		extraRefs = decoded[idx:]
	}
	return startFrame, endFrame, extraRefs, nil
}

func (s *Server) handleVideosGenerations(w http.ResponseWriter, r *http.Request, key keystore.Record, clientIP string) {
	body, apiErr := s.readJSONBody(w, r, s.opts.MaxMediaBodyBytes)
	if apiErr != nil {
		s.writeAPIError(w, apiErr)
		return
	}
	if apiErr := checkForbiddenTopLevelFields(body); apiErr != nil {
		s.writeAPIError(w, apiErr)
		return
	}

	startFrame, endFrame, extraRefs, apiErr := decodeVideoMediaInputs(body)
	if apiErr != nil {
		s.writeAPIError(w, apiErr)
		return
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
		if startFrame != nil {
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
		s.writeAPIError(w, errBadRequest("context_length_exceeded", "prompt", "Prompt length exceeds the 24000-character limit."))
		return
	}

	if rawModel, ok := body["model"]; ok && rawModel != nil {
		ms, ok := rawModel.(string)
		if !ok || strings.TrimSpace(ms) == "" {
			s.writeAPIError(w, errBadRequest("invalid_parameter", "model", "Parameter 'model' must be a non-empty string."))
			return
		}
		lower := strings.ToLower(strings.TrimSpace(ms))
		if lower != "gemini-video" && lower != "video" {
			s.writeAPIError(w, errBadRequest("model_not_found", "model", fmt.Sprintf("Unsupported video model '%s'. Use 'gemini-video'.", ms)))
			return
		}
	}

	provider, apiErr := parseMediaProvider(body["provider"])
	if apiErr != nil {
		s.writeAPIError(w, apiErr)
		return
	}
	useFlow, explicitFlow, flowSettings := s.shouldRouteFlowViaUDS(provider)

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
	if startFrame != nil && len(extraRefs) > 0 {
		if explicitFlow {
			s.writeAPIError(w, errUnprocessable("invalid_parameter", "reference_images", "Google Flow /animate accepts start_frame and optional end_frame without extra reference_images.", nil))
			return
		}
		// Under provider=auto, preserve all user-supplied reference images via Gemini App instead of dropping extraRefs on Flow /animate.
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

	canonicalObj := map[string]any{
		"endpoint":        "videos.generations",
		"prompt":          cleanedPrompt,
		"provider":        provider,
		"format":          format,
		"duration":        duration,
		"aspect_ratio":    aspectRatio,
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
	if startFrame != nil {
		h := sha256.Sum256(startFrame.Bytes)
		canonicalObj["start_frame_hash"] = hex.EncodeToString(h[:])
	}
	if endFrame != nil {
		h := sha256.Sum256(endFrame.Bytes)
		canonicalObj["end_frame_hash"] = hex.EncodeToString(h[:])
	}
	if len(extraRefs) > 0 {
		hashes := make([]string, 0, len(extraRefs))
		for _, img := range extraRefs {
			h := sha256.Sum256(img.Bytes)
			hashes = append(hashes, hex.EncodeToString(h[:]))
		}
		canonicalObj["reference_image_hashes"] = hashes
	}
	payloadHash, err := canonicalSHA256(canonicalObj)
	if err != nil {
		s.writeAPIError(w, errInternal("Failed to hash canonical video request."))
		return
	}

	reqPayload := buildVideoQueueRequest(cleanedPrompt, provider, aspectRatio, format, duration, timeoutSec)
	reqPayload["gateway_payload_sha256"] = payloadHash
	dedup := scopedDedupKey(key.KeyID, "videos.generations", idemKey)

	var enqueued queue.EnqueueResult
	if useFlow {
		flowKind := "video"
		if startFrame != nil {
			flowKind = "animate"
		}
		enqueued, apiErr = s.submitFlowMediaJob(r.Context(), key, flowMediaSubmitSpec{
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
			ExtraRefs:          extraRefs,
			ScopedDedup:        dedup,
			PayloadHash:        payloadHash,
			BaseQueueReq:       reqPayload,
		})
	} else {
		var flatRefs []media.DecodedImage
		if startFrame != nil {
			flatRefs = append(flatRefs, *startFrame)
		}
		if endFrame != nil {
			flatRefs = append(flatRefs, *endFrame)
		}
		flatRefs = append(flatRefs, extraRefs...)
		// Normalize duration for Gemini App queue when Flow is not available.
		if format != "gif" && duration != nil && *duration != 10 && *duration != 15 {
			d := 10
			if *duration > 10 {
				d = 15
			}
			reqPayload["videoDuration"] = d
		}
		enqueued, apiErr = s.enqueueWithOptionalStaging(r.Context(), key, dedup, payloadHash, "", reqPayload, true, flatRefs)
	}
	if apiErr != nil {
		s.writeAPIError(w, apiErr)
		return
	}

	totalRefs := len(extraRefs)
	if startFrame != nil {
		totalRefs++
	}
	if endFrame != nil {
		totalRefs++
	}
	s.audit.Log("video_enqueued ip=%s key=%s job=%s provider=%s animate=%v replayed=%v refs=%d", clientIP, key.KeyID, enqueued.Row.ID, provider, startFrame != nil, enqueued.Replayed, totalRefs)

	w.Header().Set("X-Gemini-Job-Id", enqueued.Row.ID)
	if enqueued.Replayed {
		w.Header().Set("X-Idempotent-Replayed", "true")
	}
	resp := map[string]any{
		"job_id":             enqueued.Row.ID,
		"object":             "video.generation.job",
		"kind":               "generate_video",
		"state":              enqueued.Row.State,
		"poll_url":           "/v1/jobs/" + enqueued.Row.ID,
		"poll_after_seconds": 8,
		"links": map[string]any{
			"self":   "/v1/jobs/" + enqueued.Row.ID,
			"cancel": "/v1/jobs/" + enqueued.Row.ID + "/cancel",
		},
	}
	if fm := queue.ExtractFlowJobMetadata(enqueued.Row.Request); fm != nil {
		resp["provider"] = "google_flow"
		if fm.FlowKind != "" {
			resp["flow_kind"] = fm.FlowKind
		}
		if fm.EstimatedCredits != nil {
			resp["estimated_credits"] = *fm.EstimatedCredits
		}
	}
	s.writeJSON(w, http.StatusAccepted, resp)
}

func (s *Server) handleGetJobMedia(w http.ResponseWriter, r *http.Request, jobID, filename string, key keystore.Record, clientIP string) {
	if !media.IsSafeMediaFilename(filename) {
		s.writeAPIError(w, errNotFound("media_not_found", "Requested media not found."))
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

	asset, err := media.OpenWhitelistedAsset(s.opts.DataDir, jobID, filename, row.ImageManifest, row.VideoManifest, s.mediaVerifier)
	if err != nil {
		s.audit.Log("media_not_found ip=%s key=%s job=%s file=%s", clientIP, key.KeyID, jobID, filename)
		s.writeAPIError(w, errNotFound("media_not_found", "Requested media not found."))
		return
	}
	defer asset.Close()

	s.audit.Log("media_stream ip=%s key=%s job=%s file=%s range=%s", clientIP, key.KeyID, jobID, filename, r.Header.Get("Range"))
	media.ServeAsset(w, r, jobID, asset)
}
