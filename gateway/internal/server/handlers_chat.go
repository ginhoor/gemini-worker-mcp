package server

import (
	"context"
	"encoding/json"
	"fmt"
	"math"
	"net/http"
	"time"

	"github.com/ginhoor/gemini-worker-mcp/gateway/internal/keystore"
	"github.com/ginhoor/gemini-worker-mcp/gateway/internal/media"
	"github.com/ginhoor/gemini-worker-mcp/gateway/internal/queue"
)

func (s *Server) handleChatCompletions(w http.ResponseWriter, r *http.Request, key keystore.Record, clientIP string) {
	body, apiErr := s.readJSONBody(w, r, s.opts.MaxMediaBodyBytes)
	if apiErr != nil {
		s.writeAPIError(w, apiErr)
		return
	}

	parsed, apiErr := parseChatCompletionRequest(body, r.Header, s.opts.DataDir, s.opts.ConfigPath)
	if apiErr != nil {
		s.audit.Log("chat_invalid ip=%s key=%s code=%s", clientIP, key.KeyID, apiErr.Code)
		s.writeAPIError(w, apiErr)
		return
	}

	dedup := scopedDedupKey(key.KeyID, "chat.completions", parsed.IdempotencyKey)

	// Fast read-only idempotency check BEFORE upstream preflight or staging files.
	var (
		enqueued queue.EnqueueResult
		err      error
		staged   bool
		cleanup  = func() {}
	)
	if dedup != "" {
		existing, lookupErr := s.queueStore.LookupIdempotent(r.Context(), dedup, key.KeyID, parsed.CanonicalPayloadHash)
		if lookupErr != nil {
			s.writeAPIError(w, s.mapEnqueueError(lookupErr, key, parsed.ParentJobID, queue.ComputeUTCDayBounds(s.now())))
			return
		}
		if existing != nil {
			enqueued = queue.EnqueueResult{Row: *existing, Replayed: true, UTCDay: queue.ComputeUTCDayBounds(s.now())}
		}
	}

	if enqueued.Row.ID == "" {
		if apiErr := s.verifyUpstreamReadyAndQuotaForSubmission(false, ""); apiErr != nil {
			s.writeAPIError(w, apiErr)
			return
		}

		jobID, idErr := queue.NewJobID()
		if idErr != nil {
			s.writeAPIError(w, errInternal("Failed to allocate job ID."))
			return
		}

		reqPayload := map[string]any{
			"op":                      "submit",
			"mode":                    "chat",
			"model":                   parsed.ModelSpec.InternalModel,
			"thinking":                nil,
			"folder":                  nil,
			"prompt":                  parsed.Prompt,
			"timeout":                 600,
			"gateway_requested_model": parsed.ModelSpec.OpenAIID,
			"gateway_payload_sha256":  parsed.CanonicalPayloadHash,
			"gateway_kind":            "ask",
		}
		if parsed.ModelSpec.DefaultThinking != "" {
			reqPayload["thinking"] = parsed.ModelSpec.DefaultThinking
		}
		if len(parsed.ReferenceImages) > 0 {
			paths, cl, stageErr := media.StageReferenceImages(s.opts.DataDir, jobID, parsed.ReferenceImages)
			if stageErr != nil {
				s.writeAPIError(w, errInternal("Failed to stage inline reference images."))
				return
			}
			staged = true
			cleanup = cl
			reqPayload["attachments"] = paths
		}

		enqueued, err = s.queueStore.EnqueueJob(r.Context(), queue.EnqueueParams{
			JobID:             jobID,
			OwnerKeyID:        key.KeyID,
			ScopedDedup:       dedup,
			PayloadSHA256:     parsed.CanonicalPayloadHash,
			ParentJobID:       parsed.ParentJobID,
			RequestPayload:    reqPayload,
			IsMedia:           false,
			MaxConcurrentJobs: key.MaxConcurrentJobs,
			DailyJobQuota:     key.DailyJobQuota,
			DailyMediaQuota:   key.DailyMediaQuota,
		})
		if err != nil {
			if staged {
				cleanup()
			}
			s.writeAPIError(w, s.mapEnqueueError(err, key, parsed.ParentJobID, enqueued.UTCDay))
			return
		}
		if enqueued.Replayed && staged {
			// Concurrent race resolved to an existing idempotent job: remove unused fresh staging dir.
			cleanup()
		}
	}

	jobID := enqueued.Row.ID
	// Critical invariant: idempotent replay connections MUST NEVER cancel the original caller's shared job!
	cancelOnDisconnect := parseCancelOnDisconnectHeader(r.Header) && !enqueued.Replayed

	waitTimeout := s.opts.WaitTimeout
	if parsed.WaitTimeoutOverride != nil {
		if *parsed.WaitTimeoutOverride < waitTimeout {
			waitTimeout = *parsed.WaitTimeoutOverride
		}
		if waitTimeout < 100*time.Millisecond {
			waitTimeout = 100 * time.Millisecond
		}
	}

	s.audit.Log("chat_enqueued ip=%s key=%s job=%s model=%s stream=%v replayed=%v", clientIP, key.KeyID, jobID, parsed.ModelSpec.OpenAIID, parsed.Stream, enqueued.Replayed)

	if parsed.Stream {
		s.streamChatCompletionSSE(w, r, &enqueued.Row, enqueued.Replayed, parsed, key, waitTimeout, cancelOnDisconnect)
		return
	}
	s.respondChatCompletionSync(w, r, &enqueued.Row, enqueued.Replayed, parsed, key, waitTimeout, cancelOnDisconnect)
}

func (s *Server) buildXGeminiMetadata(row *queue.JobRow, requestedModel, actualModel string, downgraded bool, ignored []string) map[string]any {
	meta := map[string]any{
		"job_id":           row.ID,
		"requested_model":  requestedModel,
		"actual_model":     actualModel,
		"model_downgraded": downgraded,
		"usage_estimated":  true,
	}
	if len(ignored) > 0 {
		meta["ignored_parameters"] = ignored
	}
	if mediaList := media.BuildSanitizedMediaList(s.opts.DataDir, row.ID, row.ImageManifest, row.VideoManifest); len(mediaList) > 0 {
		meta["media"] = mediaList
	}
	return meta
}

func (s *Server) respondChatCompletionSync(
	w http.ResponseWriter,
	r *http.Request,
	initial *queue.JobRow,
	replayed bool,
	parsed *assembledChatRequest,
	key keystore.Record,
	waitTimeout time.Duration,
	cancelOnDisconnect bool,
) {
	current := initial
	if queue.IsBusyState(current.State) {
		timer := time.NewTimer(waitTimeout)
		defer timer.Stop()
		ticker := time.NewTicker(s.pollInterval())
		defer ticker.Stop()

		for queue.IsBusyState(current.State) {
			select {
			case <-r.Context().Done():
				if cancelOnDisconnect {
					act := s.queueStore.CancelOnDisconnect(context.Background(), current.ID, key.KeyID)
					if act == "canceled_queued" {
						media.CleanupJobStaging(s.opts.DataDir, current.ID)
					}
					if act != "" {
						s.audit.Log("disconnect_%s key=%s job=%s", act, key.KeyID, current.ID)
					}
				}
				return
			case <-timer.C:
				s.writeAPIError(w, errGatewayTimeout(
					current.ID,
					fmt.Sprintf("Gateway wait timeout (%ds) exceeded; job '%s' continues in the background and can be polled via GET /v1/jobs/%s.", int(math.Ceil(waitTimeout.Seconds())), current.ID, current.ID),
				))
				return
			case <-ticker.C:
				refreshed, err := s.queueStore.GetOwnedJob(r.Context(), current.ID, key.KeyID)
				if err != nil {
					if r.Context().Err() != nil {
						continue
					}
					s.audit.Log("sync_poll_transient_db_err job=%s err=%v", current.ID, err)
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

	reqMap := queue.DecodeRequestMap(current.Request)
	requestedModel, _ := reqMap["gateway_requested_model"].(string)
	if requestedModel == "" {
		requestedModel = parsed.ModelSpec.OpenAIID
	}
	internalModel, _ := reqMap["model"].(string)
	actualModel, downgraded := queue.ClassifyActualModel(requestedModel, internalModel, current.ActualModel)

	answerText := ""
	if current.Answer != nil {
		answerText = *current.Answer
	}
	promptTokens := estimateTokens(parsed.Prompt)
	completionTokens := estimateTokens(answerText)
	finishReason := "stop"
	if current.Incomplete {
		finishReason = "length"
	}
	createdTS := int64(current.Changed)
	if createdTS <= 0 {
		createdTS = int64(current.Created)
	}

	w.Header().Set("X-Gemini-Job-Id", current.ID)
	if replayed {
		w.Header().Set("X-Idempotent-Replayed", "true")
	}
	s.writeJSON(w, http.StatusOK, map[string]any{
		"id":      "chatcmpl-" + current.ID,
		"object":  "chat.completion",
		"created": createdTS,
		"model":   actualModel,
		"choices": []map[string]any{
			{
				"index": 0,
				"message": map[string]any{
					"role":    "assistant",
					"content": answerText,
				},
				"finish_reason": finishReason,
			},
		},
		"usage": map[string]any{
			"prompt_tokens":     promptTokens,
			"completion_tokens": completionTokens,
			"total_tokens":      promptTokens + completionTokens,
		},
		"x_gemini": s.buildXGeminiMetadata(current, requestedModel, actualModel, downgraded, parsed.IgnoredParameters),
	})
}

func (s *Server) streamChatCompletionSSE(
	w http.ResponseWriter,
	r *http.Request,
	initial *queue.JobRow,
	replayed bool,
	parsed *assembledChatRequest,
	key keystore.Record,
	waitTimeout time.Duration,
	cancelOnDisconnect bool,
) {
	flusher, ok := w.(http.Flusher)
	if !ok {
		s.writeAPIError(w, errInternal("Streaming is unsupported by response writer."))
		return
	}

	w.Header().Set("Content-Type", "text/event-stream; charset=utf-8")
	w.Header().Set("Cache-Control", "no-cache, no-transform")
	w.Header().Set("X-Accel-Buffering", "no")
	w.Header().Set("X-Content-Type-Options", "nosniff")
	w.Header().Set("X-Gemini-Job-Id", initial.ID)
	if replayed {
		w.Header().Set("X-Idempotent-Replayed", "true")
	}
	w.WriteHeader(http.StatusOK)

	writeSSEData := func(obj any) bool {
		b, err := json.Marshal(obj)
		if err != nil {
			return false
		}
		if _, err := w.Write([]byte("data: ")); err != nil {
			return false
		}
		if _, err := w.Write(b); err != nil {
			return false
		}
		if _, err := w.Write([]byte("\n\n")); err != nil {
			return false
		}
		flusher.Flush()
		return true
	}

	writeDone := func() {
		_, _ = w.Write([]byte("data: [DONE]\n\n"))
		flusher.Flush()
	}

	onDisconnect := func(jobID string) {
		if !cancelOnDisconnect {
			return
		}
		act := s.queueStore.CancelOnDisconnect(context.Background(), jobID, key.KeyID)
		if act == "canceled_queued" {
			media.CleanupJobStaging(s.opts.DataDir, jobID)
		}
		if act != "" {
			s.audit.Log("sse_disconnect_%s key=%s job=%s", act, key.KeyID, jobID)
		}
	}

	reqMapInit := queue.DecodeRequestMap(initial.Request)
	requestedModel, _ := reqMapInit["gateway_requested_model"].(string)
	if requestedModel == "" {
		requestedModel = parsed.ModelSpec.OpenAIID
	}

	// 1. Immediate assistant role handshake chunk.
	if !writeSSEData(map[string]any{
		"id":      "chatcmpl-" + initial.ID,
		"object":  "chat.completion.chunk",
		"created": int64(initial.Created),
		"model":   requestedModel,
		"choices": []map[string]any{
			{
				"index": 0,
				"delta": map[string]any{
					"role":    "assistant",
					"content": "",
				},
				"finish_reason": nil,
			},
		},
	}) {
		onDisconnect(initial.ID)
		return
	}

	// 2. Wait for terminal job state with periodic keepalive comments (: keepalive ...) every KeepaliveInterval (default 12s).
	current := initial
	if queue.IsBusyState(current.State) {
		waitTimer := time.NewTimer(waitTimeout)
		defer waitTimer.Stop()
		keepaliveTicker := time.NewTicker(s.opts.KeepaliveInterval)
		defer keepaliveTicker.Stop()
		pollTicker := time.NewTicker(s.pollInterval())
		defer pollTicker.Stop()

		for queue.IsBusyState(current.State) {
			select {
			case <-r.Context().Done():
				onDisconnect(current.ID)
				return
			case <-waitTimer.C:
				timeoutErr := errGatewayTimeout(
					current.ID,
					fmt.Sprintf("Gateway wait timeout (%ds) exceeded; job '%s' continues in the background and can be polled via GET /v1/jobs/%s.", int(math.Ceil(waitTimeout.Seconds())), current.ID, current.ID),
				)
				_ = writeSSEData(s.errorEnvelope(timeoutErr))
				writeDone()
				return
			case <-keepaliveTicker.C:
				stamp := s.now().UTC().Format(time.RFC3339)
				frame := fmt.Sprintf(": keepalive %s state=%s\n\n", stamp, current.State)
				if _, err := w.Write([]byte(frame)); err != nil {
					onDisconnect(current.ID)
					return
				}
				flusher.Flush()
			case <-pollTicker.C:
				refreshed, err := s.queueStore.GetOwnedJob(r.Context(), current.ID, key.KeyID)
				if err != nil {
					if r.Context().Err() != nil {
						continue
					}
					s.audit.Log("sse_poll_transient_db_err job=%s err=%v", current.ID, err)
					continue
				}
				if refreshed == nil {
					_ = writeSSEData(s.errorEnvelope(errNotFound("job_not_found", "Job not found.")))
					writeDone()
					return
				}
				current = refreshed
			}
		}
	}

	media.CleanupJobStaging(s.opts.DataDir, current.ID)

	// 3. Terminal non-done state -> emit structured error chunk + [DONE].
	if current.State != "done" {
		_ = writeSSEData(s.errorEnvelope(s.mapFailedJobError(current)))
		writeDone()
		return
	}

	// 4. Lossless UTF-8 ~1024-rune chunked content emission + final metadata chunk + [DONE].
	reqMap := queue.DecodeRequestMap(current.Request)
	internalModel, _ := reqMap["model"].(string)
	actualModel, downgraded := queue.ClassifyActualModel(requestedModel, internalModel, current.ActualModel)
	doneCreated := int64(current.Changed)
	if doneCreated <= 0 {
		doneCreated = int64(current.Created)
	}
	answerText := ""
	if current.Answer != nil {
		answerText = *current.Answer
	}

	for _, piece := range splitUTF8Chunks(answerText, 1024) {
		if !writeSSEData(map[string]any{
			"id":      "chatcmpl-" + current.ID,
			"object":  "chat.completion.chunk",
			"created": doneCreated,
			"model":   actualModel,
			"choices": []map[string]any{
				{
					"index": 0,
					"delta": map[string]any{
						"content": piece,
					},
					"finish_reason": nil,
				},
			},
		}) {
			return
		}
	}

	promptTokens := estimateTokens(parsed.Prompt)
	completionTokens := estimateTokens(answerText)
	finishReason := "stop"
	if current.Incomplete {
		finishReason = "length"
	}
	_ = writeSSEData(map[string]any{
		"id":      "chatcmpl-" + current.ID,
		"object":  "chat.completion.chunk",
		"created": doneCreated,
		"model":   actualModel,
		"choices": []map[string]any{
			{
				"index":         0,
				"delta":         map[string]any{},
				"finish_reason": finishReason,
			},
		},
		"usage": map[string]any{
			"prompt_tokens":     promptTokens,
			"completion_tokens": completionTokens,
			"total_tokens":      promptTokens + completionTokens,
		},
		"x_gemini": s.buildXGeminiMetadata(current, requestedModel, actualModel, downgraded, parsed.IgnoredParameters),
	})
	writeDone()
}
