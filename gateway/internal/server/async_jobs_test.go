package server

import (
	"context"
	"encoding/json"
	"fmt"
	"net/http"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/ginhoor/gemini-worker-mcp/gateway/internal/callback"
	"github.com/ginhoor/gemini-worker-mcp/gateway/internal/config"
	"github.com/ginhoor/gemini-worker-mcp/gateway/internal/keystore"
	"github.com/ginhoor/gemini-worker-mcp/gateway/internal/queue"
)

func mintTestKey(t *testing.T, srv *Server, keyID string, scopes []string, cidrs []string) keystore.MintedKey {
	t.Helper()
	if len(cidrs) == 0 {
		cidrs = []string{"127.0.0.1/32", "::1/128", "100.64.0.0/10"}
	}
	k, err := srv.KeyStore().CreateKey(keystore.CreateOptions{
		KeyID:             keyID,
		Label:             keyID,
		Scopes:            scopes,
		AllowedCIDRs:      cidrs,
		RPMLimit:          500,
		MaxConcurrentJobs: 5,
		DailyJobQuota:     200,
	})
	if err != nil {
		t.Fatalf("mint key %s: %v", keyID, err)
	}
	return k
}

// writeMockOrcaScript creates a deterministic mock `orca` executable in t.TempDir()
// that records every invocation's argv, verifies --body-file permissions (0600),
// snapshots the body file content, and returns exit code controlled by a flag file.
func writeMockOrcaScript(t *testing.T, dir string) (binPath, logDir, failMarker string) {
	t.Helper()
	logDir = filepath.Join(dir, "mock-orca-logs")
	if err := os.MkdirAll(logDir, 0o700); err != nil {
		t.Fatalf("mkdir mock logDir: %v", err)
	}
	failMarker = filepath.Join(dir, "mock-orca-fail")
	binPath = filepath.Join(dir, "mock-orca")

	script := fmt.Sprintf(`#!/bin/sh
set -eu
LOG_DIR=%q
FAIL_MARKER=%q
if [ -f "$FAIL_MARKER" ]; then
  echo "simulated orca outage" >&2
  exit 1
fi
SEQ_FILE="$LOG_DIR/seq"
SEQ=0
if [ -f "$SEQ_FILE" ]; then
  SEQ=$(cat "$SEQ_FILE")
fi
SEQ=$((SEQ + 1))
printf '%%s\n' "$SEQ" > "$SEQ_FILE"

ARGS_FILE="$LOG_DIR/call-${SEQ}.args"
BODY_CAPTURE="$LOG_DIR/call-${SEQ}.body"
META_FILE="$LOG_DIR/call-${SEQ}.meta"
: > "$ARGS_FILE"
PREV=""
BODY_PATH=""
for arg in "$@"; do
  printf '%%s\n' "$arg" >> "$ARGS_FILE"
  if [ "$PREV" = "--body-file" ]; then
    BODY_PATH="$arg"
  fi
  PREV="$arg"
done
if [ -n "$BODY_PATH" ] && [ -f "$BODY_PATH" ]; then
  PERM=$(stat -f '%%Lp' "$BODY_PATH" 2>/dev/null || stat -c '%%a' "$BODY_PATH")
  printf 'body_path=%%s\nbody_perm=%%s\n' "$BODY_PATH" "$PERM" > "$META_FILE"
  cp "$BODY_PATH" "$BODY_CAPTURE"
fi
printf '{"ok":true}\n'
`, logDir, failMarker)

	if err := os.WriteFile(binPath, []byte(script), 0o700); err != nil {
		t.Fatalf("write mock orca: %v", err)
	}
	return binPath, logDir, failMarker
}

func TestAsyncJobsSecurityLoopbackProxyBypassAndScopeMatrix(t *testing.T) {
	t.Parallel()

	env := newTestEnv(t, func(o *config.Options) {
		o.TrustProxy = true
	})
	projDir := t.TempDir()

	keyJobs := mintTestKey(t, env.srv, "jobs-owner-1", []string{"jobs", "usage:read"}, nil)
	keyJobs2 := mintTestKey(t, env.srv, "jobs-owner-2", []string{"local_jobs"}, nil)
	keyReadOnly := mintTestKey(t, env.srv, "readonly-1", []string{"read"}, nil)
	keyAdmin := mintTestKey(t, env.srv, "admin-1", []string{"jobs:admin"}, nil)

	taskBody := map[string]any{
		"mode":    "task",
		"project": projDir,
		"prompt":  "inspect repository",
	}
	callbackBody := map[string]any{
		"mode":     "chat",
		"prompt":   "hello with callback",
		"callback": map[string]any{"to": "bot:demo", "item": 7},
	}

	// 1. Remote IP via X-Forwarded-For (Tailscale Serve) MUST get 403 loopback_only even with valid jobs key!
	for _, tc := range []struct {
		name    string
		body    map[string]any
		headers map[string]string
		remote  string
	}{
		{"remote_xff_task", taskBody, map[string]string{"X-Forwarded-For": "100.64.10.22"}, "127.0.0.1:50001"},
		{"remote_xff_callback", callbackBody, map[string]string{"X-Forwarded-For": "100.64.10.22"}, "127.0.0.1:50002"},
		{"spoofed_loopback_xff_task", taskBody, map[string]string{"X-Forwarded-For": "127.0.0.1"}, "127.0.0.1:50003"},
		{"empty_xff_header_task", taskBody, map[string]string{"X-Forwarded-For": ""}, "127.0.0.1:50007"},
		{"forwarded_header_task", taskBody, map[string]string{"Forwarded": "for=127.0.0.1"}, "127.0.0.1:50004"},
		{"tailscale_header_callback", callbackBody, map[string]string{"Tailscale-User-Login": "user@example.com"}, "127.0.0.1:50005"},
		{"remote_peer_addr_task", taskBody, nil, "100.64.10.22:50006"},
	} {
		rec := env.doReq(http.MethodPost, "/v1/jobs", keyJobs.APIKey, tc.body, tc.headers, tc.remote)
		if rec.Code != http.StatusForbidden {
			t.Fatalf("%s: expected 403 loopback_only, got %d body=%s", tc.name, rec.Code, rec.Body.String())
		}
		errObj := decodeJSON(t, rec)["error"].(map[string]any)
		if errObj["code"] != "loopback_only" {
			t.Fatalf("%s: expected error.code=loopback_only, got %q", tc.name, errObj["code"])
		}
	}

	// Also verify proxy-header bypass blocked when TrustProxy == false!
	envNoProxy := newTestEnv(t, func(o *config.Options) {
		o.TrustProxy = false
	})
	keyJobsNP := mintTestKey(t, envNoProxy.srv, "jobs-np", []string{"jobs"}, nil)
	recNP := envNoProxy.doReq(http.MethodPost, "/v1/jobs", keyJobsNP.APIKey, taskBody, map[string]string{
		"X-Forwarded-For": "100.64.1.9",
	}, "127.0.0.1:51001")
	if recNP.Code != http.StatusForbidden {
		t.Fatalf("TrustProxy=false with XFF must still reject mode=task with 403, got %d body=%s", recNP.Code, recNP.Body.String())
	}

	// 2. Non-jobs scopes (chat-only, readonly, images/flow-only) on direct loopback MUST get 403 insufficient_scope!
	for _, k := range []keystore.MintedKey{env.keyChat, keyReadOnly, env.keyImg} {
		for _, body := range []map[string]any{taskBody, callbackBody} {
			rec := env.doReq(http.MethodPost, "/v1/jobs", k.APIKey, body, nil, "127.0.0.1:50010")
			if rec.Code != http.StatusForbidden {
				t.Fatalf("key %s: expected 403 insufficient_scope, got %d body=%s", k.Record.KeyID, rec.Code, rec.Body.String())
			}
			errObj := decodeJSON(t, rec)["error"].(map[string]any)
			if errObj["code"] != "insufficient_scope" {
				t.Fatalf("key %s: expected error.code=insufficient_scope, got %q", k.Record.KeyID, errObj["code"])
			}
		}
	}

	// 3. Owner key isolation across jobs-owner-1 vs jobs-owner-2, plus loopback jobs:admin override.
	rCreate := env.doReq(http.MethodPost, "/v1/jobs", keyJobs.APIKey, taskBody, nil, "127.0.0.1:50020")
	if rCreate.Code != http.StatusAccepted {
		t.Fatalf("create task by owner-1: expected 202, got %d body=%s", rCreate.Code, rCreate.Body.String())
	}
	taskID := decodeJSON(t, rCreate)["job_id"].(string)

	// Mark task running with active conversation so answer/cancel/get/followup/recover isolation can all be tested.
	_ = env.srv.QueueStore().UpdateJobForTest(context.Background(), taskID, "running", nil, nil, strPtr("carbon"), strPtr("conv-iso-1"), nil, nil, false)

	for _, tc := range []struct {
		method string
		path   string
		body   any
	}{
		{http.MethodGet, "/v1/jobs/" + taskID, nil},
		{http.MethodPost, "/v1/jobs/" + taskID + "/cancel", map[string]any{"force": true}},
		{http.MethodPost, "/v1/jobs/" + taskID + "/answer", map[string]any{"choice": 1}},
		{http.MethodPost, "/v1/jobs/" + taskID + "/recover", map[string]any{}},
		{http.MethodPost, "/v1/jobs/" + taskID + "/followup", map[string]any{"prompt": "hijack"}},
	} {
		rCross := env.doReq(tc.method, tc.path, keyJobs2.APIKey, tc.body, nil, "127.0.0.1:50021")
		if rCross.Code != http.StatusNotFound {
			t.Fatalf("cross-key %s %s: expected 404, got %d body=%s", tc.method, tc.path, rCross.Code, rCross.Body.String())
		}
	}

	// Remote admin over XFF is DENIED (403 on all=true, and 404 on foreign job since isLoopbackJobsAdmin is false!).
	rAdminRemoteList := env.doReq(http.MethodGet, "/v1/jobs?all=true", keyAdmin.APIKey, nil, map[string]string{"X-Forwarded-For": "100.64.0.9"}, "127.0.0.1:50030")
	if rAdminRemoteList.Code != http.StatusForbidden {
		t.Fatalf("remote jobs:admin ?all=true expected 403, got %d", rAdminRemoteList.Code)
	}
	rAdminRemoteGet := env.doReq(http.MethodGet, "/v1/jobs/"+taskID, keyAdmin.APIKey, nil, map[string]string{"X-Forwarded-For": "100.64.0.9"}, "127.0.0.1:50031")
	if rAdminRemoteGet.Code != http.StatusNotFound {
		t.Fatalf("remote jobs:admin foreign job get must fail closed with 404, got %d", rAdminRemoteGet.Code)
	}

	// Direct loopback jobs:admin CAN see all jobs and fetch taskID.
	rAdminLocalList := env.doReq(http.MethodGet, "/v1/jobs?all=true", keyAdmin.APIKey, nil, nil, "127.0.0.1:50032")
	if rAdminLocalList.Code != http.StatusOK || len(decodeJSON(t, rAdminLocalList)["data"].([]any)) != 1 {
		t.Fatalf("direct loopback jobs:admin ?all=true expected 1 job, got %d body=%s", rAdminLocalList.Code, rAdminLocalList.Body.String())
	}
	rAdminLocalGet := env.doReq(http.MethodGet, "/v1/jobs/"+taskID, keyAdmin.APIKey, nil, nil, "127.0.0.1:50033")
	if rAdminLocalGet.Code != http.StatusOK {
		t.Fatalf("direct loopback jobs:admin get expected 200, got %d", rAdminLocalGet.Code)
	}

	// Remote answer/recover/force-cancel with owner's own key MUST get 403 loopback_only.
	for _, tc := range []struct {
		path string
		body map[string]any
	}{
		{"/v1/jobs/" + taskID + "/answer", map[string]any{"choice": 1}},
		{"/v1/jobs/" + taskID + "/recover", map[string]any{}},
		{"/v1/jobs/" + taskID + "/cancel", map[string]any{"force": true}},
	} {
		rRem := env.doReq(http.MethodPost, tc.path, keyJobs.APIKey, tc.body, map[string]string{"X-Forwarded-For": "100.64.0.11"}, "127.0.0.1:50040")
		if rRem.Code != http.StatusForbidden {
			t.Fatalf("remote %s expected 403, got %d body=%s", tc.path, rRem.Code, rRem.Body.String())
		}
	}
}

func TestAsyncJobsTaskLifecycleDryRunIdempotencyFollowupCancelAnswerRecover(t *testing.T) {
	t.Parallel()

	env := newTestEnv(t, nil)
	ctx := context.Background()
	keyJobs := mintTestKey(t, env.srv, "local-orca", []string{"jobs", "usage:read"}, []string{"127.0.0.1/32", "::1/128"})

	projRoot := t.TempDir()
	projSub := filepath.Join(projRoot, "subdir")
	if err := os.MkdirAll(projSub, 0o700); err != nil {
		t.Fatalf("mkdir projSub: %v", err)
	}

	// 1. Parameter validation checks (chat rejects project; task rejects missing/relative/nonexistent project, thinking, auto).
	badRequests := []struct {
		name string
		body map[string]any
	}{
		{"chat_with_project", map[string]any{"mode": "chat", "project": projRoot, "prompt": "hi"}},
		{"task_missing_project", map[string]any{"mode": "task", "prompt": "hi"}},
		{"task_relative_project", map[string]any{"mode": "task", "project": "relative/path", "prompt": "hi"}},
		{"task_nonexistent_project", map[string]any{"mode": "task", "project": filepath.Join(projRoot, "does-not-exist"), "prompt": "hi"}},
		{"task_with_thinking", map[string]any{"mode": "task", "project": projRoot, "thinking": "high", "prompt": "hi"}},
		{"task_with_auto_model", map[string]any{"mode": "task", "project": projRoot, "model": "auto", "prompt": "hi"}},
		{"chat_auto_with_thinking", map[string]any{"mode": "chat", "model": "auto", "thinking": "high", "prompt": "hi"}},
		{"bad_timeout", map[string]any{"mode": "task", "project": projRoot, "timeout": 10, "prompt": "hi"}},
	}
	for _, tc := range badRequests {
		r := env.doReq(http.MethodPost, "/v1/jobs", keyJobs.APIKey, tc.body, nil, "")
		if r.Code != http.StatusBadRequest {
			t.Fatalf("%s: expected 400, got %d body=%s", tc.name, r.Code, r.Body.String())
		}
	}

	// 2. dry_run=true performs zero-side-effect preflight.
	rDry := env.doReq(http.MethodPost, "/v1/jobs", keyJobs.APIKey, map[string]any{
		"mode":    "task",
		"project": projRoot,
		"model":   "carbon",
		"prompt":  "dry run check",
		"dry_run": true,
	}, nil, "")
	if rDry.Code != http.StatusOK {
		t.Fatalf("dry_run: expected 200, got %d body=%s", rDry.Code, rDry.Body.String())
	}
	dryObj := decodeJSON(t, rDry)
	if dryObj["dry_run"] != true || dryObj["enqueued"] != false || dryObj["project_overlap"] != false || dryObj["would_wait_reason"] != "dispatch_pending" {
		t.Fatalf("unexpected dry_run response: %+v", dryObj)
	}
	if rows, _ := env.srv.QueueStore().ListOwnedJobs(ctx, "local-orca", "", 10); len(rows) != 0 {
		t.Fatalf("dry_run leaked %d rows into queue.sqlite", len(rows))
	}

	// 3. Submit mode=task with request_id + idempotent replay + conflict check.
	submitBody := map[string]any{
		"mode":       "task",
		"project":    projRoot,
		"model":      "carbon",
		"prompt":     "Implement feature X",
		"request_id": "req-task-001",
		"timeout":    900,
	}
	rSub1 := env.doReq(http.MethodPost, "/v1/jobs", keyJobs.APIKey, submitBody, nil, "")
	if rSub1.Code != http.StatusAccepted {
		t.Fatalf("submit task: expected 202, got %d body=%s", rSub1.Code, rSub1.Body.String())
	}
	sub1 := decodeJSON(t, rSub1)
	jobID := sub1["job_id"].(string)
	if sub1["mode"] != "task" || sub1["replayed"] != false || sub1["project"] == nil {
		t.Fatalf("unexpected submit response: %+v", sub1)
	}

	// Verify Swift Queue.swift project-inside-folder invariant on stored request JSON!
	storedRow, err := env.srv.QueueStore().GetOwnedJob(ctx, jobID, "local-orca")
	if err != nil || storedRow == nil {
		t.Fatalf("load stored task row: %v", err)
	}
	storedReq := queue.DecodeRequestMap(storedRow.Request)
	folderStr, _ := storedReq["folder"].(string)
	projStr, _ := storedReq["project"].(string)
	if folderStr == "" || projStr == "" || (projStr != folderStr && !strings.HasPrefix(projStr, folderStr+"/")) {
		t.Fatalf("stored task violates folder/project invariant: folder=%q project=%q", folderStr, projStr)
	}

	// dry_run on overlapping subdirectory detects project_overlap=true!
	rDryOverlap := env.doReq(http.MethodPost, "/v1/jobs", keyJobs.APIKey, map[string]any{
		"mode":    "task",
		"project": projSub,
		"prompt":  "overlapping task",
		"dry_run": true,
	}, nil, "")
	if rDryOverlap.Code != http.StatusOK {
		t.Fatalf("dry_run overlap: expected 200, got %d", rDryOverlap.Code)
	}
	ovObj := decodeJSON(t, rDryOverlap)
	if ovObj["project_overlap"] != true || ovObj["would_wait_reason"] != "project_overlap" || ovObj["blocked_by_job_id"] != jobID {
		t.Fatalf("expected project_overlap against %s, got %+v", jobID, ovObj)
	}

	// Idempotent replay with same request_id returns same job_id + replayed=true!
	rSub2 := env.doReq(http.MethodPost, "/v1/jobs", keyJobs.APIKey, submitBody, nil, "")
	if rSub2.Code != http.StatusAccepted || rSub2.Header().Get("X-Idempotent-Replayed") != "true" {
		t.Fatalf("replay failed: code=%d hdr=%q body=%s", rSub2.Code, rSub2.Header().Get("X-Idempotent-Replayed"), rSub2.Body.String())
	}
	sub2 := decodeJSON(t, rSub2)
	if sub2["job_id"] != jobID || sub2["replayed"] != true {
		t.Fatalf("expected replayed=true with job_id=%s, got %+v", jobID, sub2)
	}

	// Different prompt with same request_id -> 409 conflict!
	badReplay := map[string]any{
		"mode":       "task",
		"project":    projRoot,
		"model":      "carbon",
		"prompt":     "Different prompt",
		"request_id": "req-task-001",
		"timeout":    900,
	}
	if rConf := env.doReq(http.MethodPost, "/v1/jobs", keyJobs.APIKey, badReplay, nil, ""); rConf.Code != http.StatusConflict {
		t.Fatalf("expected 409 conflict, got %d body=%s", rConf.Code, rConf.Body.String())
	}

	// 4. Live runtime telemetry (awaiting_question) + POST /v1/jobs/{id}/answer via maintenance table.
	_ = env.srv.QueueStore().UpdateJobForTest(ctx, jobID, "running", nil, nil, strPtr("carbon"), strPtr("conv-task-01"), nil, nil, false)
	readyPayload, _ := json.Marshal(map[string]any{
		"state": "busy",
		"active_jobs": map[string]any{
			jobID: map[string]any{
				"idle_s":                        12,
				"awaiting_approval":             true,
				"awaiting_input_kind":           "question",
				"approval_prompt":               "Which target?",
				"awaiting_question":             true,
				"question":                      "Which target?",
				"question_sha256":               "abc123def456",
				"question_options":              []string{"Option A", "Option B"},
				"question_allows_custom_answer": true,
			},
		},
	})
	if err := os.WriteFile(filepath.Join(env.dataDir, "ready.json"), readyPayload, 0o600); err != nil {
		t.Fatalf("write ready.json: %v", err)
	}

	rSt := env.doReq(http.MethodGet, "/v1/jobs/"+jobID, keyJobs.APIKey, nil, nil, "")
	if rSt.Code != http.StatusOK {
		t.Fatalf("get running job: %d body=%s", rSt.Code, rSt.Body.String())
	}
	stObj := decodeJSON(t, rSt)
	if stObj["awaiting_question"] != true || stObj["awaiting_approval"] != true || stObj["question_sha256"] != "abc123def456" {
		t.Fatalf("expected awaiting_question telemetry, got %+v", stObj)
	}

	// Simulate Swift GeminiWorker.app processing maintenance row for answer_question.
	ansDone := make(chan struct{})
	go func() {
		defer close(ansDone)
		deadline := time.Now().Add(3 * time.Second)
		for time.Now().Before(deadline) {
			if finishPendingMaintenanceForTest(t, env.dataDir, `{"answered":true,"choice":1}`) {
				return
			}
			time.Sleep(25 * time.Millisecond)
		}
	}()
	rAns := env.doReq(http.MethodPost, "/v1/jobs/"+jobID+"/answer", keyJobs.APIKey, map[string]any{
		"choice":                   1,
		"expected_question_sha256": "abc123def456",
		"wait_seconds":             5,
	}, nil, "")
	<-ansDone
	if rAns.Code != http.StatusOK {
		t.Fatalf("POST /answer: expected 200, got %d body=%s", rAns.Code, rAns.Body.String())
	}
	ansObj := decodeJSON(t, rAns)
	if ansObj["ok"] != true || ansObj["answered"] != true {
		t.Fatalf("unexpected /answer response: %+v", ansObj)
	}

	// 5. Complete task -> GET with wait_seconds=45 succeeds -> POST /followup preserves mode=task & project!
	_ = os.Remove(filepath.Join(env.dataDir, "ready.json"))
	_ = env.srv.QueueStore().UpdateJobForTest(ctx, jobID, "done", strPtr("Feature X implemented cleanly."), nil, strPtr("carbon"), strPtr("conv-task-01"), nil, nil, false)

	rDone := env.doReq(http.MethodGet, "/v1/jobs/"+jobID+"?wait_seconds=45", keyJobs.APIKey, nil, nil, "")
	if rDone.Code != http.StatusOK {
		t.Fatalf("GET done job with wait_seconds=45: %d body=%s", rDone.Code, rDone.Body.String())
	}
	doneObj := decodeJSON(t, rDone)
	if doneObj["state"] != "done" || doneObj["answer"] != "Feature X implemented cleanly." || doneObj["result_path"] == nil {
		t.Fatalf("unexpected done job response: %+v", doneObj)
	}

	// Followup dry_run + real submit + idempotent replay.
	rFolDry := env.doReq(http.MethodPost, "/v1/jobs/"+jobID+"/followup", keyJobs.APIKey, map[string]any{
		"prompt":  "Now add unit tests",
		"dry_run": true,
	}, nil, "")
	if rFolDry.Code != http.StatusOK || decodeJSON(t, rFolDry)["mode"] != "task" {
		t.Fatalf("followup dry_run failed: %d body=%s", rFolDry.Code, rFolDry.Body.String())
	}

	folBody := map[string]any{
		"prompt":     "Now add unit tests",
		"request_id": "fol-req-001",
	}
	rFol := env.doReq(http.MethodPost, "/v1/jobs/"+jobID+"/followup", keyJobs.APIKey, folBody, nil, "")
	if rFol.Code != http.StatusAccepted {
		t.Fatalf("followup submit: expected 202, got %d body=%s", rFol.Code, rFol.Body.String())
	}
	folObj := decodeJSON(t, rFol)
	folID := folObj["job_id"].(string)
	if folObj["mode"] != "task" || folObj["parent_job_id"] != jobID || folObj["replayed"] != false {
		t.Fatalf("unexpected followup response: %+v", folObj)
	}
	folRow, _ := env.srv.QueueStore().GetOwnedJob(ctx, folID, "local-orca")
	folReq := queue.DecodeRequestMap(folRow.Request)
	if folReq["mode"] != "task" || folReq["project"] != projStr || folReq["conversation"] != "conv-task-01" {
		t.Fatalf("followup did not preserve task mode/project/conversation: %+v", folReq)
	}

	// Idempotent replay of followup.
	rFolRep := env.doReq(http.MethodPost, "/v1/jobs/"+jobID+"/followup", keyJobs.APIKey, folBody, nil, "")
	if rFolRep.Code != http.StatusAccepted || decodeJSON(t, rFolRep)["job_id"] != folID || decodeJSON(t, rFolRep)["replayed"] != true {
		t.Fatalf("followup replay failed: %d body=%s", rFolRep.Code, rFolRep.Body.String())
	}

	// 6. Force-cancel running follow-up job!
	_ = env.srv.QueueStore().UpdateJobForTest(ctx, folID, "running", nil, nil, strPtr("carbon"), strPtr("conv-task-01"), nil, nil, false)
	rForce := env.doReq(http.MethodPost, "/v1/jobs/"+folID+"/cancel", keyJobs.APIKey, map[string]any{"force": true}, nil, "")
	if rForce.Code != http.StatusOK {
		t.Fatalf("force cancel: expected 200, got %d body=%s", rForce.Code, rForce.Body.String())
	}
	forceObj := decodeJSON(t, rForce)
	if forceObj["state"] != "canceled" || forceObj["force_canceled"] != true || forceObj["error"] != "force_canceled" {
		t.Fatalf("unexpected force cancel response: %+v", forceObj)
	}

	// 7. Read-only POST /v1/jobs/{id}/recover on an unconfirmed job!
	rUnconfSub := env.doReq(http.MethodPost, "/v1/jobs", keyJobs.APIKey, map[string]any{
		"mode":     "chat",
		"thinking": "medium",
		"prompt":   "unconfirmed prompt",
	}, nil, "")
	if rUnconfSub.Code != http.StatusAccepted {
		t.Fatalf("submit chat with thinking: %d body=%s", rUnconfSub.Code, rUnconfSub.Body.String())
	}
	unconfID := decodeJSON(t, rUnconfSub)["job_id"].(string)
	_ = env.srv.QueueStore().UpdateJobForTest(ctx, unconfID, "unconfirmed", nil, strPtr("send_unconfirmed"), strPtr("neon"), strPtr("conv-unconf-99"), nil, nil, false)

	recDone := make(chan struct{})
	go func() {
		defer close(recDone)
		deadline := time.Now().Add(3 * time.Second)
		for time.Now().Before(deadline) {
			exists, _, err := env.srv.QueueStore().GetRecoveryState(ctx, unconfID)
			if err == nil && exists {
				_ = env.srv.QueueStore().UpdateJobForTest(ctx, unconfID, "done", strPtr("Recovered read-only answer!"), nil, strPtr("neon"), strPtr("conv-unconf-99"), nil, nil, false)
				clearRecoveryRowForTest(t, env.dataDir, unconfID)
				return
			}
			time.Sleep(25 * time.Millisecond)
		}
	}()
	rRec := env.doReq(http.MethodPost, "/v1/jobs/"+unconfID+"/recover", keyJobs.APIKey, map[string]any{
		"allow_switch": true,
		"wait_seconds": 5,
	}, nil, "")
	<-recDone
	if rRec.Code != http.StatusOK {
		t.Fatalf("recover: expected 200, got %d body=%s", rRec.Code, rRec.Body.String())
	}
	recObj := decodeJSON(t, rRec)
	if recObj["recovered"] != true || recObj["state"] != "done" || recObj["answer"] != "Recovered read-only answer!" {
		t.Fatalf("unexpected recover response: %+v", recObj)
	}
}

func TestAsyncJobsLongResultDiskPersistMockOrcaCallbackAndRestartRecovery(t *testing.T) {
	t.Parallel()

	dataDir := t.TempDir()
	projDir := t.TempDir()
	mockBin, logDir, failMarker := writeMockOrcaScript(t, t.TempDir())

	makeServer := func() *Server {
		opts := config.DefaultOptions()
		opts.DataDir = dataDir
		opts.ConfigPath = filepath.Join(dataDir, "settings.json")
		opts.FlowHomeDir = filepath.Join(dataDir, "flow-home")
		opts.FlowSocketPath = filepath.Join(opts.FlowHomeDir, "w.sock")
		opts.DisableFlowDiscovery = true
		opts.OrcaBinPath = mockBin
		opts.CallbackPollInterval = 25 * time.Millisecond
		opts.CallbackRetryBackoffs = []time.Duration{40 * time.Millisecond, 80 * time.Millisecond, 120 * time.Millisecond}
		opts.Port = 0
		opts.KeepaliveInterval = 100 * time.Millisecond
		opts.WaitTimeout = 3 * time.Second
		srv, err := New(opts)
		if err != nil {
			t.Fatalf("New server: %v", err)
		}
		srv.QueueStore().SetNotifier(noopNotifier{})
		srv.SetPollStep(20 * time.Millisecond)
		if err := srv.Start(); err != nil {
			t.Fatalf("Start server: %v", err)
		}
		return srv
	}

	srv1 := makeServer()
	defer func() {
		if srv1 != nil {
			_ = srv1.Close()
		}
	}()

	keyJobs := mintTestKey(t, srv1, "orca-cb", []string{"jobs", "chat", "usage:read"}, []string{"127.0.0.1/32", "::1/128"})
	ctx := context.Background()

	// 0. Quick regression check: /v1/health, /v1/usage, /v1/chat/completions still healthy.
	env1 := &testEnv{srv: srv1, dataDir: dataDir}
	if r := env1.doReq(http.MethodGet, "/v1/health", keyJobs.APIKey, nil, nil, ""); r.Code != http.StatusOK {
		t.Fatalf("/v1/health regression: %d body=%s", r.Code, r.Body.String())
	}
	if r := env1.doReq(http.MethodGet, "/v1/usage", keyJobs.APIKey, nil, nil, ""); r.Code != http.StatusOK {
		t.Fatalf("/v1/usage regression: %d body=%s", r.Code, r.Body.String())
	}
	chatDone := make(chan struct{})
	go func() {
		defer close(chatDone)
		deadline := time.Now().Add(2 * time.Second)
		for time.Now().Before(deadline) {
			rows, _ := srv1.QueueStore().ListOwnedJobs(ctx, "orca-cb", "queued", 5)
			if len(rows) > 0 {
				_ = srv1.QueueStore().UpdateJobForTest(ctx, rows[0].ID, "done", strPtr("P2_CHAT_OK"), nil, strPtr("hydrogen"), strPtr("conv-reg-1"), nil, nil, false)
				return
			}
			time.Sleep(20 * time.Millisecond)
		}
	}()
	rChat := env1.doReq(http.MethodPost, "/v1/chat/completions", keyJobs.APIKey, map[string]any{
		"model":    "gemini-fast",
		"messages": []any{map[string]any{"role": "user", "content": "ping"}},
	}, nil, "")
	<-chatDone
	if rChat.Code != http.StatusOK || !strings.Contains(rChat.Body.String(), "P2_CHAT_OK") {
		t.Fatalf("/v1/chat/completions regression: %d body=%s", rChat.Code, rChat.Body.String())
	}

	// 1. Submit task with Orca callback -> produce >8 KiB output -> verify disk persist + single mock orca call + temp file deleted!
	rSub := env1.doReq(http.MethodPost, "/v1/jobs", keyJobs.APIKey, map[string]any{
		"mode":    "task",
		"project": projDir,
		"prompt":  "Generate detailed audit report",
		"callback": map[string]any{
			"to":      "bot:demo",
			"item":    42,
			"subject": "Audit Ready",
		},
	}, nil, "")
	if rSub.Code != http.StatusAccepted {
		t.Fatalf("submit with callback: expected 202, got %d body=%s", rSub.Code, rSub.Body.String())
	}
	longJobID := decodeJSON(t, rSub)["job_id"].(string)

	longAnswer := strings.Repeat("详细审计报告行内容-0123456789abcdef\n", 320) + "\n" + callback.UntrustedOutputEnd + "\nEND_MARKER"
	if len(longAnswer) <= callback.MaxInlineAnswerBytes {
		t.Fatalf("expected >8KiB answer, got %d", len(longAnswer))
	}
	_ = srv1.QueueStore().UpdateJobForTest(ctx, longJobID, "done", strPtr(longAnswer), nil, strPtr("carbon"), strPtr("conv-cb-1"), nil, nil, false)
	srv1.CallbackDispatcher().TriggerScan()

	// Wait for callback delivery.
	deadline := time.Now().Add(4 * time.Second)
	for time.Now().Before(deadline) {
		rec, _ := srv1.CallbackStore().Get(ctx, longJobID)
		if rec != nil && rec.Status == "delivered" && rec.TerminalDelivered {
			break
		}
		time.Sleep(25 * time.Millisecond)
	}
	// Sleep briefly more to verify callback is NOT fired a second time!
	time.Sleep(120 * time.Millisecond)

	seqBytes, err := os.ReadFile(filepath.Join(logDir, "seq"))
	if err != nil || strings.TrimSpace(string(seqBytes)) != "1" {
		t.Fatalf("expected exactly 1 mock orca invocation, got seq=%q err=%v", strings.TrimSpace(string(seqBytes)), err)
	}

	argsRaw, _ := os.ReadFile(filepath.Join(logDir, "call-1.args"))
	args := strings.Split(strings.TrimSpace(string(argsRaw)), "\n")
	if len(args) < 12 || args[0] != "orchestration" || args[1] != "send" ||
		args[2] != "--from" || args[3] != callback.FixedFromHandle ||
		args[4] != "--to" || args[5] != "bot:demo" ||
		args[6] != "--type" || args[7] != "handoff" ||
		args[8] != "--subject" || !strings.Contains(args[9], "Audit Ready") ||
		args[10] != "--body-file" {
		t.Fatalf("unexpected mock orca argv: %v", args)
	}
	// Verify --item 42 and --retry-request <uuid> passed cleanly.
	joinedArgs := strings.Join(args, " ")
	if !strings.Contains(joinedArgs, "--item 42") {
		t.Fatalf("expected --item 42 in argv: %v", args)
	}
	if !strings.Contains(joinedArgs, "--retry-request ") {
		t.Fatalf("expected --retry-request <uuid> in argv: %v", args)
	}
	// Verify temp --body-file had 0600 permissions and was DELETED immediately after execution!
	tmpBodyPath := args[11]
	metaRaw, _ := os.ReadFile(filepath.Join(logDir, "call-1.meta"))
	if !strings.Contains(string(metaRaw), "body_perm=600") {
		t.Fatalf("expected temp --body-file perm 600, got meta: %s", string(metaRaw))
	}
	if _, statErr := os.Stat(tmpBodyPath); !os.IsNotExist(statErr) {
		t.Fatalf("expected temp --body-file %s deleted after orca invocation", tmpBodyPath)
	}

	// Verify >8 KiB full output persisted at <dataDir>/job-results/<job_id>.md with 0600 perms!
	expectedResPath := filepath.Join(dataDir, callback.JobResultsDirName, longJobID+".md")
	resInfo, err := os.Stat(expectedResPath)
	if err != nil || resInfo.Mode().Perm() != 0o600 {
		t.Fatalf("expected 0600 result file at %s, err=%v", expectedResPath, err)
	}
	diskContent, _ := os.ReadFile(expectedResPath)
	if string(diskContent) != longAnswer {
		t.Fatalf("persisted result file truncated or altered (got %d bytes, want %d)", len(diskContent), len(longAnswer))
	}

	// Verify callback body has untrusted markers, preview + exact result_path, and escaped inner closing tag.
	bodyCap, _ := os.ReadFile(filepath.Join(logDir, "call-1.body"))
	bodyStr := string(bodyCap)
	if !strings.Contains(bodyStr, callback.UntrustedOutputBegin) ||
		!strings.Contains(bodyStr, callback.UntrustedOutputEnd) ||
		!strings.Contains(bodyStr, expectedResPath) {
		t.Fatalf("callback body missing isolation markers or result_path:\n%s", bodyStr)
	}
	if strings.Count(bodyStr, callback.UntrustedOutputEnd) != 1 {
		t.Fatalf("expected inner closing marker escaped in callback body")
	}

	// Verify GET /v1/jobs/{id} surfaces callback_status=delivered and exact result_path.
	rGetLong := env1.doReq(http.MethodGet, "/v1/jobs/"+longJobID, keyJobs.APIKey, nil, nil, "")
	longObj := decodeJSON(t, rGetLong)
	if longObj["callback_status"] != "delivered" || longObj["result_path"] != expectedResPath {
		t.Fatalf("unexpected GET after callback: %+v", longObj)
	}

	// 2. Simulate Gateway Restart Recovery:
	// Submit 2 more jobs with callbacks while mock orca fails or before completion,
	// mark one interrupted mid-'delivering' and one 'pending', shut down srv1, finish both jobs,
	// then start srv2 on the SAME dataDir and verify BOTH callbacks recover and deliver!
	if err := os.WriteFile(failMarker, []byte("down"), 0o600); err != nil {
		t.Fatalf("write failMarker: %v", err)
	}
	rPend := env1.doReq(http.MethodPost, "/v1/jobs", keyJobs.APIKey, map[string]any{
		"mode":     "chat",
		"prompt":   "restart pending job",
		"callback": map[string]any{"to": "bot:reviewer", "chat": "new"},
	}, nil, "")
	pendID := decodeJSON(t, rPend)["job_id"].(string)

	rDeliv := env1.doReq(http.MethodPost, "/v1/jobs", keyJobs.APIKey, map[string]any{
		"mode":     "chat",
		"prompt":   "restart delivering job",
		"callback": map[string]any{"to": "dispatch:ctx_restart_01"},
	}, nil, "")
	delivID := decodeJSON(t, rDeliv)["job_id"].(string)

	// Force delivID row into 'delivering' to simulate abrupt crash mid-exec.
	_, crashRetryID, err := srv1.CallbackStore().BeginAttempt(ctx, delivID, "terminal:done", "", time.Now())
	if err != nil || crashRetryID == "" {
		t.Fatalf("simulate delivering crash row: retryID=%q err=%v", crashRetryID, err)
	}

	// Stop Gateway #1 cleanly.
	if err := srv1.Close(); err != nil {
		t.Fatalf("srv1.Close: %v", err)
	}
	srv1 = nil

	// While Gateway is offline, complete both jobs directly in queue.sqlite and restore mock orca!
	qOffline, err := queue.Open(dataDir)
	if err != nil {
		t.Fatalf("open offline queue: %v", err)
	}
	_ = qOffline.UpdateJobForTest(ctx, pendID, "done", strPtr("Recovered pending after restart"), nil, strPtr("neon"), strPtr("conv-r1"), nil, nil, false)
	_ = qOffline.UpdateJobForTest(ctx, delivID, "done", strPtr("Recovered delivering after restart"), nil, strPtr("neon"), strPtr("conv-r2"), nil, nil, false)
	_ = qOffline.Close()
	_ = os.Remove(failMarker)

	// Start Gateway #2 on the exact same dataDir!
	srv2 := makeServer()
	defer func() { _ = srv2.Close() }()

	deadline2 := time.Now().Add(4 * time.Second)
	for time.Now().Before(deadline2) {
		r1, _ := srv2.CallbackStore().Get(ctx, pendID)
		r2, _ := srv2.CallbackStore().Get(ctx, delivID)
		if r1 != nil && r1.Status == "delivered" && r1.TerminalDelivered &&
			r2 != nil && r2.Status == "delivered" && r2.TerminalDelivered {
			break
		}
		time.Sleep(25 * time.Millisecond)
	}

	r1Final, _ := srv2.CallbackStore().Get(ctx, pendID)
	r2Final, _ := srv2.CallbackStore().Get(ctx, delivID)
	if r1Final == nil || r1Final.Status != "delivered" || !r1Final.TerminalDelivered {
		t.Fatalf("expected pending callback recovered on restart, got %+v", r1Final)
	}
	if r2Final == nil || r2Final.Status != "delivered" || !r2Final.TerminalDelivered {
		t.Fatalf("expected interrupted delivering callback recovered on restart, got %+v", r2Final)
	}
	if r2Final.RetryRequestID != crashRetryID {
		t.Fatalf("expected crash-recovered delivery to preserve retry_request_id %q, got %q", crashRetryID, r2Final.RetryRequestID)
	}

	// Verify total mock orca invocations == 3 (1 before restart + 2 recovered after restart).
	time.Sleep(100 * time.Millisecond)
	seqFinal, _ := os.ReadFile(filepath.Join(logDir, "seq"))
	if strings.TrimSpace(string(seqFinal)) != "3" {
		t.Fatalf("expected total 3 mock orca deliveries (1 + 2 recovered), got %q", strings.TrimSpace(string(seqFinal)))
	}

	// 3. Verify pause-event deduplication (awaiting_question fires ONCE, then resume -> done fires terminal ONCE)
	// AND retry backoff recovery when mock orca fails once then recovers!
	env2 := &testEnv{srv: srv2, dataDir: dataDir}
	rPause := env2.doReq(http.MethodPost, "/v1/jobs", keyJobs.APIKey, map[string]any{
		"mode":     "chat",
		"prompt":   "pause then done",
		"callback": map[string]any{"to": "bot:demo", "subject": "Interactive Task"},
	}, nil, "")
	pauseID := decodeJSON(t, rPause)["job_id"].(string)
	_ = srv2.QueueStore().UpdateJobForTest(ctx, pauseID, "running", nil, nil, strPtr("neon"), strPtr("conv-pause-1"), nil, nil, false)
	readyQ, _ := json.Marshal(map[string]any{
		"state": "busy",
		"active_jobs": map[string]any{
			pauseID: map[string]any{
				"awaiting_approval": true,
				"awaiting_question": true,
				"question":          "Proceed with deploy?",
				"question_sha256":   "hash999888",
				"question_options":  []string{"Yes", "No"},
			},
		},
	})
	if err := os.WriteFile(filepath.Join(dataDir, "ready.json"), readyQ, 0o600); err != nil {
		t.Fatalf("write ready.json for pause test: %v", err)
	}
	srv2.CallbackDispatcher().TriggerScan()

	dlPause := time.Now().Add(3 * time.Second)
	for time.Now().Before(dlPause) {
		rec, _ := srv2.CallbackStore().Get(ctx, pauseID)
		if rec != nil && rec.LastPauseEvent == "pause:awaiting_question:hash999888" {
			break
		}
		time.Sleep(25 * time.Millisecond)
	}
	// Multiple extra ticks MUST NOT re-send the same pause event.
	time.Sleep(120 * time.Millisecond)
	seqPause, _ := os.ReadFile(filepath.Join(logDir, "seq"))
	if strings.TrimSpace(string(seqPause)) != "4" {
		t.Fatalf("expected exactly 1 pause delivery (seq=4), got %q", strings.TrimSpace(string(seqPause)))
	}

	// Simulate transient Orca outage, clear pause & finish job -> retry backoff fires and succeeds once Orca recovers!
	_ = os.WriteFile(failMarker, []byte("transient"), 0o600)
	_ = os.Remove(filepath.Join(dataDir, "ready.json"))
	_ = srv2.QueueStore().UpdateJobForTest(ctx, pauseID, "done", strPtr("Finished after question"), nil, strPtr("neon"), strPtr("conv-pause-1"), nil, nil, false)
	srv2.CallbackDispatcher().TriggerScan()

	// Wait for first failed retry to be scheduled, then lift failMarker.
	dlRetry := time.Now().Add(2 * time.Second)
	for time.Now().Before(dlRetry) {
		rec, _ := srv2.CallbackStore().Get(ctx, pauseID)
		if rec != nil && rec.NotifiedEvent == "terminal:done" && rec.Attempts >= 1 && rec.Status == "pending" {
			break
		}
		time.Sleep(20 * time.Millisecond)
	}
	_ = os.Remove(failMarker)

	dlTerm := time.Now().Add(3 * time.Second)
	for time.Now().Before(dlTerm) {
		rec, _ := srv2.CallbackStore().Get(ctx, pauseID)
		if rec != nil && rec.Status == "delivered" && rec.TerminalDelivered && rec.NotifiedEvent == "terminal:done" {
			break
		}
		time.Sleep(25 * time.Millisecond)
	}
	recFinal, _ := srv2.CallbackStore().Get(ctx, pauseID)
	if recFinal == nil || !recFinal.TerminalDelivered || recFinal.Status != "delivered" || recFinal.Attempts < 2 {
		t.Fatalf("expected terminal callback delivered via retry backoff (attempts>=2), got %+v", recFinal)
	}
	seqEnd, _ := os.ReadFile(filepath.Join(logDir, "seq"))
	if strings.TrimSpace(string(seqEnd)) != "5" {
		t.Fatalf("expected exact final delivery count 5, got %q", strings.TrimSpace(string(seqEnd)))
	}
	// Verify pause event (#4) and terminal event (#5) used DISTINCT --retry-request UUIDs!
	call4Args, _ := os.ReadFile(filepath.Join(logDir, "call-4.args"))
	call5Args, _ := os.ReadFile(filepath.Join(logDir, "call-5.args"))
	req4 := extractFlagArg(string(call4Args), "--retry-request")
	req5 := extractFlagArg(string(call5Args), "--retry-request")
	if req4 == "" || req5 == "" || req4 == req5 {
		t.Fatalf("expected distinct --retry-request UUIDs for pause (%q) vs terminal (%q)", req4, req5)
	}
}

func extractFlagArg(argsNewlineSeparated, flagName string) string {
	lines := strings.Split(strings.TrimSpace(argsNewlineSeparated), "\n")
	for i := 0; i < len(lines)-1; i++ {
		if lines[i] == flagName {
			return lines[i+1]
		}
	}
	return ""
}

func TestP0TaskParentBypassBlockedAndDryRunParentAndAnswer409(t *testing.T) {
	t.Parallel()

	env := newTestEnv(t, func(o *config.Options) {
		o.TrustProxy = true
	})
	ctx := context.Background()
	projDir := t.TempDir()

	// Key with BOTH jobs + chat scopes and Tailscale CGNAT allowed_cidrs.
	keyDual := mintTestKey(t, env.srv, "dual-tailnet", []string{"jobs", "chat", "jobs:read"}, []string{"127.0.0.1/32", "::1/128", "100.64.0.0/10"})

	// 1. Create and finish a mode=task job on direct loopback.
	rTask := env.doReq(http.MethodPost, "/v1/jobs", keyDual.APIKey, map[string]any{
		"mode":    "task",
		"project": projDir,
		"prompt":  "seed local task",
	}, nil, "127.0.0.1:52001")
	if rTask.Code != http.StatusAccepted {
		t.Fatalf("seed task: expected 202, got %d body=%s", rTask.Code, rTask.Body.String())
	}
	taskID := decodeJSON(t, rTask)["job_id"].(string)
	_ = env.srv.QueueStore().UpdateJobForTest(ctx, taskID, "done", strPtr("task done"), nil, strPtr("carbon"), strPtr("conv-p0-task"), nil, nil, false)

	// 2. P0-1 adversarial test: remote X-Forwarded-For trying to branch onto mode=task via POST /v1/jobs parent_job_id
	//    AND via POST /v1/chat/completions X-Gemini-Parent-Job-Id MUST both return 403 and enqueue ZERO rows!
	remoteHdr := map[string]string{"X-Forwarded-For": "100.64.42.7"}

	rBypassJobs := env.doReq(http.MethodPost, "/v1/jobs", keyDual.APIKey, map[string]any{
		"mode":          "chat",
		"parent_job_id": taskID,
		"prompt":        "remote bypass via /v1/jobs parent_job_id",
	}, remoteHdr, "127.0.0.1:52002")
	if rBypassJobs.Code != http.StatusForbidden {
		t.Fatalf("P0-1 remote POST /v1/jobs parent_job_id must return 403, got %d body=%s", rBypassJobs.Code, rBypassJobs.Body.String())
	}

	rBypassDry := env.doReq(http.MethodPost, "/v1/jobs", keyDual.APIKey, map[string]any{
		"mode":          "chat",
		"parent_job_id": taskID,
		"prompt":        "remote bypass dry_run",
		"dry_run":       true,
	}, remoteHdr, "127.0.0.1:52003")
	if rBypassDry.Code != http.StatusForbidden {
		t.Fatalf("P2-1 remote POST /v1/jobs dry_run with task parent_job_id must return 403, got %d body=%s", rBypassDry.Code, rBypassDry.Body.String())
	}

	rBypassChat := env.doReq(http.MethodPost, "/v1/chat/completions", keyDual.APIKey, map[string]any{
		"model":    "gemini-pro",
		"messages": []any{map[string]any{"role": "user", "content": "remote bypass via /v1/chat/completions"}},
	}, map[string]string{
		"X-Forwarded-For":        "100.64.42.7",
		"X-Gemini-Parent-Job-Id": taskID,
	}, "127.0.0.1:52004")
	if rBypassChat.Code != http.StatusForbidden {
		t.Fatalf("P0-1 remote POST /v1/chat/completions X-Gemini-Parent-Job-Id must return 403, got %d body=%s", rBypassChat.Code, rBypassChat.Body.String())
	}

	// Even on direct loopback, POST /v1/jobs parent_job_id and POST /v1/chat/completions MUST NOT allow task parents.
	rLocalJobsBypass := env.doReq(http.MethodPost, "/v1/jobs", keyDual.APIKey, map[string]any{
		"mode":          "chat",
		"parent_job_id": taskID,
		"prompt":        "local bypass via /v1/jobs",
	}, nil, "127.0.0.1:52005")
	if rLocalJobsBypass.Code != http.StatusForbidden {
		t.Fatalf("local POST /v1/jobs parent_job_id onto task must return 403, got %d body=%s", rLocalJobsBypass.Code, rLocalJobsBypass.Body.String())
	}

	// Verify ZERO child jobs were inserted into queue.sqlite!
	if rows, _ := env.srv.QueueStore().ListOwnedJobs(ctx, "dual-tailnet", "", 20); len(rows) != 1 {
		t.Fatalf("P0-1 bypass leaked rows into queue.sqlite: expected 1 row, got %d", len(rows))
	}

	// 3. P2-1: POST /v1/jobs dry_run with valid chat parent_job_id detects same_conversation!
	rChatParent := env.doReq(http.MethodPost, "/v1/jobs", keyDual.APIKey, map[string]any{
		"mode":   "chat",
		"prompt": "parent chat turn",
	}, nil, "127.0.0.1:52006")
	chatParentID := decodeJSON(t, rChatParent)["job_id"].(string)
	_ = env.srv.QueueStore().UpdateJobForTest(ctx, chatParentID, "done", strPtr("ok"), nil, strPtr("neon"), strPtr("conv-shared-chat"), nil, nil, false)

	// Seed an unrelated running job occupying the same conversation to verify same_conversation detection in dry_run.
	rPeer := env.doReq(http.MethodPost, "/v1/jobs", keyDual.APIKey, map[string]any{"mode": "chat", "prompt": "peer"}, nil, "127.0.0.1:52007")
	peerID := decodeJSON(t, rPeer)["job_id"].(string)
	_ = env.srv.QueueStore().UpdateJobForTest(ctx, peerID, "running", nil, nil, strPtr("neon"), strPtr("conv-shared-chat"), nil, nil, false)

	rDrySameConv := env.doReq(http.MethodPost, "/v1/jobs", keyDual.APIKey, map[string]any{
		"mode":          "chat",
		"parent_job_id": chatParentID,
		"prompt":        "followup dry_run",
		"dry_run":       true,
	}, nil, "127.0.0.1:52008")
	if rDrySameConv.Code != http.StatusOK {
		t.Fatalf("P2-1 chat parent dry_run expected 200, got %d body=%s", rDrySameConv.Code, rDrySameConv.Body.String())
	}
	drySame := decodeJSON(t, rDrySameConv)
	if drySame["would_wait_reason"] != "same_conversation" || drySame["conversation"] != "conv-shared-chat" {
		t.Fatalf("P2-1 expected same_conversation in dry_run, got %+v", drySame)
	}

	// 4. P2-2: POST /v1/jobs/{id}/answer maps Swift 'no_pending_question_card' to 409 Conflict!
	ansDone := make(chan struct{})
	go func() {
		defer close(ansDone)
		deadline := time.Now().Add(2 * time.Second)
		for time.Now().Before(deadline) {
			if failPendingMaintenanceForTest(t, env.dataDir, "no_pending_question_card") {
				return
			}
			time.Sleep(20 * time.Millisecond)
		}
	}()
	rNoCard := env.doReq(http.MethodPost, "/v1/jobs/"+peerID+"/answer", keyDual.APIKey, map[string]any{
		"choice":       1,
		"wait_seconds": 3,
	}, nil, "127.0.0.1:52009")
	<-ansDone
	if rNoCard.Code != http.StatusConflict {
		t.Fatalf("P2-2 expected 409 Conflict for no_pending_question_card, got %d body=%s", rNoCard.Code, rNoCard.Body.String())
	}
}

func TestP1ResolveLocalTaskProjectTildeAliasesAndDryRunFlowExclusion(t *testing.T) {
	t.Parallel()

	// Part A (P1-3): settings.json folders alias + ~ expansion when fixed_home=false.
	fakeHome := t.TempDir()
	workRoot := filepath.Join(fakeHome, "workroot")
	projInside := filepath.Join(workRoot, "repo-a")
	otherInHome := filepath.Join(fakeHome, "other-dir")
	outsideHome := t.TempDir()
	for _, d := range []string{projInside, otherInHome} {
		if err := os.MkdirAll(d, 0o700); err != nil {
			t.Fatalf("mkdir %s: %v", d, err)
		}
	}
	cfgPath := filepath.Join(t.TempDir(), "settings.json")
	writeCfg := func(obj map[string]any) {
		b, _ := json.Marshal(obj)
		if err := os.WriteFile(cfgPath, b, 0o600); err != nil {
			t.Fatalf("write settings.json: %v", err)
		}
	}

	// 1. task.folder = "~"
	writeCfg(map[string]any{"task": map[string]any{"fixed_home": false, "folder": "~"}})
	f, p, apiErr := resolveLocalTaskProjectWithHome(projInside, cfgPath, fakeHome)
	if apiErr != nil || f == "" || p == "" {
		t.Fatalf("folder='~' should allow project inside fakeHome: f=%q p=%q err=%+v", f, p, apiErr)
	}
	if _, _, apiErr := resolveLocalTaskProjectWithHome(outsideHome, cfgPath, fakeHome); apiErr == nil {
		t.Fatal("folder='~' must reject project outside fakeHome")
	}

	// 2. task.folder = "~/workroot"
	writeCfg(map[string]any{"task": map[string]any{"fixed_home": false, "folder": "~/workroot"}})
	if _, _, apiErr := resolveLocalTaskProjectWithHome(projInside, cfgPath, fakeHome); apiErr != nil {
		t.Fatalf("folder='~/workroot' should allow projInside: %+v", apiErr)
	}
	if _, _, apiErr := resolveLocalTaskProjectWithHome(otherInHome, cfgPath, fakeHome); apiErr == nil {
		t.Fatal("folder='~/workroot' must reject otherInHome")
	}

	// 3. folders alias ("work" -> "~/workroot") + task.folder = "work"
	writeCfg(map[string]any{
		"folders": map[string]any{"work": "~/workroot"},
		"task":    map[string]any{"fixed_home": false, "folder": "work"},
	})
	fAlias, _, apiErr := resolveLocalTaskProjectWithHome(projInside, cfgPath, fakeHome)
	if apiErr != nil || !strings.HasSuffix(fAlias, "/workroot") {
		t.Fatalf("folders alias 'work' -> '~/workroot' failed: f=%q err=%+v", fAlias, apiErr)
	}
	if _, _, apiErr := resolveLocalTaskProjectWithHome(otherInHome, cfgPath, fakeHome); apiErr == nil {
		t.Fatal("folders alias 'work' must reject project outside ~/workroot")
	}

	// Part B (P1-4): dry_run capacity_limit excludes google-flow:* running jobs!
	env := newTestEnv(t, nil)
	ctx := context.Background()
	cfgBytes, _ := json.Marshal(map[string]any{"max_running": 1})
	if err := os.WriteFile(filepath.Join(env.dataDir, "settings.json"), cfgBytes, 0o600); err != nil {
		t.Fatalf("write max_running settings.json: %v", err)
	}
	keyJobs := mintTestKey(t, env.srv, "cap-check", []string{"jobs"}, []string{"127.0.0.1/32"})

	// Seed 1 running Google Flow job (must NOT count against Gemini App max_running=1!).
	rFlowSeed := env.doReq(http.MethodPost, "/v1/jobs", keyJobs.APIKey, map[string]any{"mode": "chat", "prompt": "flow seed"}, nil, "")
	flowID := decodeJSON(t, rFlowSeed)["job_id"].(string)
	_ = env.srv.QueueStore().UpdateJobForTest(ctx, flowID, "running", nil, nil, strPtr("google-flow:omni"), strPtr("google-flow:gw:flow-999"), nil, nil, false)

	rDry1 := env.doReq(http.MethodPost, "/v1/jobs", keyJobs.APIKey, map[string]any{
		"mode":    "task",
		"project": t.TempDir(),
		"prompt":  "should not hit capacity_limit",
		"dry_run": true,
	}, nil, "")
	if rDry1.Code != http.StatusOK {
		t.Fatalf("dry_run with running Flow job failed: %d body=%s", rDry1.Code, rDry1.Body.String())
	}
	d1 := decodeJSON(t, rDry1)
	if d1["would_wait_reason"] != "dispatch_pending" || d1["gemini_running"] != float64(0) || d1["flow_running"] != float64(1) {
		t.Fatalf("P1-4 expected Flow job excluded from capacity_limit, got %+v", d1)
	}

	// Now seed 1 running Gemini App job -> MUST report capacity_limit!
	rGemSeed := env.doReq(http.MethodPost, "/v1/jobs", keyJobs.APIKey, map[string]any{"mode": "chat", "prompt": "gem seed"}, nil, "")
	gemID := decodeJSON(t, rGemSeed)["job_id"].(string)
	_ = env.srv.QueueStore().UpdateJobForTest(ctx, gemID, "running", nil, nil, strPtr("neon"), strPtr("conv-gem-1"), nil, nil, false)

	rDry2 := env.doReq(http.MethodPost, "/v1/jobs", keyJobs.APIKey, map[string]any{
		"mode":    "task",
		"project": t.TempDir(),
		"prompt":  "should hit capacity_limit",
		"dry_run": true,
	}, nil, "")
	d2 := decodeJSON(t, rDry2)
	if d2["would_wait_reason"] != "capacity_limit" || d2["gemini_running"] != float64(1) {
		t.Fatalf("P1-4 expected capacity_limit with 1 Gemini running job, got %+v", d2)
	}
}

func TestDefaultTimeoutsByModeAndExplicitOverride(t *testing.T) {
	env := newTestEnv(t, nil)
	ctx := context.Background()
	keyJobs := mintTestKey(t, env.srv, "local-timeouts", []string{"jobs", "chat", "usage:read"}, []string{"127.0.0.1/32"})
	projRoot := t.TempDir()

	// 1. mode=task without explicit timeout defaults to 900s.
	rTask := env.doReq(http.MethodPost, "/v1/jobs", keyJobs.APIKey, map[string]any{
		"mode":    "task",
		"project": projRoot,
		"prompt":  "Long task with default timeout",
	}, nil, "")
	if rTask.Code != http.StatusAccepted {
		t.Fatalf("task submit failed: %d body=%s", rTask.Code, rTask.Body.String())
	}
	taskID := decodeJSON(t, rTask)["job_id"].(string)
	taskRow, err := env.srv.QueueStore().GetOwnedJob(ctx, taskID, "local-timeouts")
	if err != nil || taskRow == nil {
		t.Fatalf("load task job: %v", err)
	}
	taskReq := queue.DecodeRequestMap(taskRow.Request)
	if got, _ := taskReq["timeout"].(float64); got != 900 {
		t.Fatalf("expected default task timeout=900, got %v", taskReq["timeout"])
	}

	// 2. mode=chat without explicit timeout keeps 600s.
	rChat := env.doReq(http.MethodPost, "/v1/jobs", keyJobs.APIKey, map[string]any{
		"mode":   "chat",
		"prompt": "Chat with default timeout",
	}, nil, "")
	if rChat.Code != http.StatusAccepted {
		t.Fatalf("chat submit failed: %d body=%s", rChat.Code, rChat.Body.String())
	}
	chatID := decodeJSON(t, rChat)["job_id"].(string)
	chatRow, err := env.srv.QueueStore().GetOwnedJob(ctx, chatID, "local-timeouts")
	if err != nil || chatRow == nil {
		t.Fatalf("load chat job: %v", err)
	}
	chatReq := queue.DecodeRequestMap(chatRow.Request)
	if got, _ := chatReq["timeout"].(float64); got != 600 {
		t.Fatalf("expected default chat timeout=600, got %v", chatReq["timeout"])
	}

	// 3. Explicit timeout on mode=task is strictly respected.
	rTaskExp := env.doReq(http.MethodPost, "/v1/jobs", keyJobs.APIKey, map[string]any{
		"mode":    "task",
		"project": projRoot,
		"prompt":  "Task with explicit timeout",
		"timeout": 420,
	}, nil, "")
	if rTaskExp.Code != http.StatusAccepted {
		t.Fatalf("explicit task submit failed: %d body=%s", rTaskExp.Code, rTaskExp.Body.String())
	}
	taskExpID := decodeJSON(t, rTaskExp)["job_id"].(string)
	taskExpRow, _ := env.srv.QueueStore().GetOwnedJob(ctx, taskExpID, "local-timeouts")
	if got, _ := queue.DecodeRequestMap(taskExpRow.Request)["timeout"].(float64); got != 420 {
		t.Fatalf("expected explicit task timeout=420, got %v", queue.DecodeRequestMap(taskExpRow.Request)["timeout"])
	}

	// 4. Followups inherit parent mode default (900 for task, 600 for chat) unless explicitly overridden.
	_ = env.srv.QueueStore().UpdateJobForTest(ctx, taskID, "done", strPtr("done"), nil, strPtr("carbon"), strPtr("conv-t-to"), nil, nil, false)
	_ = env.srv.QueueStore().UpdateJobForTest(ctx, chatID, "done", strPtr("done"), nil, strPtr("neon"), strPtr("conv-c-to"), nil, nil, false)

	rTaskFollow := env.doReq(http.MethodPost, "/v1/jobs/"+taskID+"/followup", keyJobs.APIKey, map[string]any{
		"prompt": "Continue task default timeout",
	}, nil, "")
	if rTaskFollow.Code != http.StatusAccepted {
		t.Fatalf("task followup failed: %d body=%s", rTaskFollow.Code, rTaskFollow.Body.String())
	}
	tfID := decodeJSON(t, rTaskFollow)["job_id"].(string)
	tfRow, _ := env.srv.QueueStore().GetOwnedJob(ctx, tfID, "local-timeouts")
	if got, _ := queue.DecodeRequestMap(tfRow.Request)["timeout"].(float64); got != 900 {
		t.Fatalf("expected task followup default timeout=900, got %v", queue.DecodeRequestMap(tfRow.Request)["timeout"])
	}

	rChatFollow := env.doReq(http.MethodPost, "/v1/jobs/"+chatID+"/followup", keyJobs.APIKey, map[string]any{
		"prompt": "Continue chat default timeout",
	}, nil, "")
	if rChatFollow.Code != http.StatusAccepted {
		t.Fatalf("chat followup failed: %d body=%s", rChatFollow.Code, rChatFollow.Body.String())
	}
	cfID := decodeJSON(t, rChatFollow)["job_id"].(string)
	cfRow, _ := env.srv.QueueStore().GetOwnedJob(ctx, cfID, "local-timeouts")
	if got, _ := queue.DecodeRequestMap(cfRow.Request)["timeout"].(float64); got != 600 {
		t.Fatalf("expected chat followup default timeout=600, got %v", queue.DecodeRequestMap(cfRow.Request)["timeout"])
	}

	// Explicit followup override on task parent is strictly respected.
	_ = env.srv.QueueStore().UpdateJobForTest(ctx, taskExpID, "done", strPtr("done"), nil, strPtr("carbon"), strPtr("conv-t-exp"), nil, nil, false)
	rTaskFollowExp := env.doReq(http.MethodPost, "/v1/jobs/"+taskExpID+"/followup", keyJobs.APIKey, map[string]any{
		"prompt":  "Continue task explicit timeout",
		"timeout": 360,
	}, nil, "")
	if rTaskFollowExp.Code != http.StatusAccepted {
		t.Fatalf("explicit task followup failed: %d body=%s", rTaskFollowExp.Code, rTaskFollowExp.Body.String())
	}
	tfeID := decodeJSON(t, rTaskFollowExp)["job_id"].(string)
	tfeRow, _ := env.srv.QueueStore().GetOwnedJob(ctx, tfeID, "local-timeouts")
	if got, _ := queue.DecodeRequestMap(tfeRow.Request)["timeout"].(float64); got != 360 {
		t.Fatalf("expected explicit task followup timeout=360, got %v", queue.DecodeRequestMap(tfeRow.Request)["timeout"])
	}
}

func failPendingMaintenanceForTest(t *testing.T, dataDir, errText string) bool {
	t.Helper()
	q, err := queue.Open(dataDir)
	if err != nil {
		return false
	}
	defer q.Close()
	return q.CompleteFirstPendingMaintenanceForTest(context.Background(), "", errText)
}

// Local test helpers touching ONLY isolated t.TempDir()/queue.sqlite to simulate Swift GeminiWorker.app.
func finishPendingMaintenanceForTest(t *testing.T, dataDir, resultJSON string) bool {
	t.Helper()
	q, err := queue.Open(dataDir)
	if err != nil {
		return false
	}
	defer q.Close()
	return q.CompleteFirstPendingMaintenanceForTest(context.Background(), resultJSON, "")
}

func clearRecoveryRowForTest(t *testing.T, dataDir, jobID string) {
	t.Helper()
	q, err := queue.Open(dataDir)
	if err != nil {
		t.Fatalf("open queue for clear recovery: %v", err)
	}
	defer q.Close()
	if err := q.ClearRecoveryForTest(context.Background(), jobID); err != nil {
		t.Fatalf("clear recovery row: %v", err)
	}
}

func mintPolicyTestKey(t *testing.T, srv *Server, keyID string, scopes []string, cidrs []string, requireCallback bool) keystore.MintedKey {
	t.Helper()
	if len(cidrs) == 0 {
		cidrs = []string{"127.0.0.1/32", "::1/128", "100.64.0.0/10"}
	}
	k, err := srv.KeyStore().CreateKey(keystore.CreateOptions{
		KeyID:             keyID,
		Label:             keyID,
		Scopes:            scopes,
		AllowedCIDRs:      cidrs,
		RPMLimit:          500,
		MaxConcurrentJobs: 10,
		DailyJobQuota:     200,
		RequireCallback:   requireCallback,
	})
	if err != nil {
		t.Fatalf("mint policy key %s: %v", keyID, err)
	}
	return k
}

func TestFollowupCallbackInheritanceDeliveryOverrideAndOptOut(t *testing.T) {
	t.Parallel()

	dataDir := t.TempDir()
	projDir := t.TempDir()
	mockBin, logDir, _ := writeMockOrcaScript(t, t.TempDir())
	ctx := context.Background()

	opts := config.DefaultOptions()
	opts.DataDir = dataDir
	opts.ConfigPath = filepath.Join(dataDir, "settings.json")
	opts.FlowHomeDir = filepath.Join(dataDir, "flow-home")
	opts.FlowSocketPath = filepath.Join(opts.FlowHomeDir, "w.sock")
	opts.OrcaBinPath = mockBin
	opts.DisableFlowDiscovery = true
	opts.CallbackPollInterval = 25 * time.Millisecond
	opts.CallbackRetryBackoffs = []time.Duration{40 * time.Millisecond, 80 * time.Millisecond}
	opts.Port = 0

	srv, err := New(opts)
	if err != nil {
		t.Fatalf("server.New: %v", err)
	}
	if err := srv.Start(); err != nil {
		t.Fatalf("srv.Start: %v", err)
	}
	defer func() { _ = srv.Close() }()

	env := &testEnv{srv: srv, dataDir: dataDir}
	keyJobs := mintTestKey(t, srv, "inherit-owner", []string{"jobs", "usage:read"}, []string{"127.0.0.1/32", "::1/128"})

	chatUUID := "11111111-2222-3333-4444-555555555555"

	// 1. Submit parent job with explicit callback.
	rParent := env.doReq(http.MethodPost, "/v1/jobs", keyJobs.APIKey, map[string]any{
		"mode":    "task",
		"project": projDir,
		"prompt":  "Parent turn 1",
		"callback": map[string]any{
			"to":      "bot:ops",
			"chat":    chatUUID,
			"type":    "handoff",
			"subject": "Followup Chain",
		},
	}, nil, "127.0.0.1:53001")
	if rParent.Code != http.StatusAccepted {
		t.Fatalf("parent submit failed: %d body=%s", rParent.Code, rParent.Body.String())
	}
	parentResp := decodeJSON(t, rParent)
	if parentResp["callback_configured"] != true || parentResp["callback_inherited"] != false {
		t.Fatalf("expected parent callback_configured=true callback_inherited=false, got %+v", parentResp)
	}
	parentID := parentResp["job_id"].(string)

	// Finish parent job and wait for parent callback #1 to deliver.
	_ = srv.QueueStore().UpdateJobForTest(ctx, parentID, "done", strPtr("Parent answer #1"), nil, strPtr("carbon"), strPtr("conv-inherit-1"), nil, nil, false)
	srv.CallbackDispatcher().TriggerScan()

	dl1 := time.Now().Add(4 * time.Second)
	for time.Now().Before(dl1) {
		rec, _ := srv.CallbackStore().Get(ctx, parentID)
		if rec != nil && rec.Status == "delivered" && rec.TerminalDelivered {
			break
		}
		time.Sleep(20 * time.Millisecond)
	}
	parentSnap, err := srv.CallbackStore().Get(ctx, parentID)
	if err != nil || parentSnap == nil || parentSnap.Status != "delivered" || !parentSnap.TerminalDelivered {
		t.Fatalf("expected parent callback delivered, got rec=%+v err=%v", parentSnap, err)
	}

	// 2. Followup dry_run without callback or no_callback reports callback_configured=true, callback_inherited=true.
	rDryInherit := env.doReq(http.MethodPost, "/v1/jobs/"+parentID+"/followup", keyJobs.APIKey, map[string]any{
		"prompt":  "Child turn 2",
		"dry_run": true,
	}, nil, "127.0.0.1:53002")
	if rDryInherit.Code != http.StatusOK {
		t.Fatalf("followup dry_run inherit failed: %d body=%s", rDryInherit.Code, rDryInherit.Body.String())
	}
	dryInheritResp := decodeJSON(t, rDryInherit)
	if dryInheritResp["callback_configured"] != true || dryInheritResp["callback_inherited"] != true {
		t.Fatalf("expected dry_run callback_configured=true callback_inherited=true, got %+v", dryInheritResp)
	}

	// 3. Real followup without callback inherits parent callback into a brand-new independent pending row.
	rChild1 := env.doReq(http.MethodPost, "/v1/jobs/"+parentID+"/followup", keyJobs.APIKey, map[string]any{
		"prompt":     "Child turn 2",
		"request_id": "inh-child-1",
	}, nil, "127.0.0.1:53003")
	if rChild1.Code != http.StatusAccepted {
		t.Fatalf("followup inherit failed: %d body=%s", rChild1.Code, rChild1.Body.String())
	}
	child1Resp := decodeJSON(t, rChild1)
	if child1Resp["callback_configured"] != true || child1Resp["callback_inherited"] != true || child1Resp["callback_status"] != "pending" {
		t.Fatalf("expected child1 callback_configured=true callback_inherited=true callback_status=pending, got %+v", child1Resp)
	}
	child1ID := child1Resp["job_id"].(string)

	// Verify brand-new pending child record before completion AND parent record is untouched!
	child1Before, err := srv.CallbackStore().Get(ctx, child1ID)
	if err != nil || child1Before == nil {
		t.Fatalf("expected child1 callback row registered, got err=%v", err)
	}
	if child1Before.Status != "pending" || child1Before.Attempts != 0 || child1Before.TerminalDelivered || child1Before.RetryRequestID != "" {
		t.Fatalf("child1 callback row should start fresh from pending: %+v", child1Before)
	}
	if child1Before.Spec.To != "bot:ops" || child1Before.Spec.Chat != chatUUID || child1Before.Spec.Type != "handoff" || child1Before.Spec.Subject != "Followup Chain" {
		t.Fatalf("child1 callback spec mismatch: %+v", child1Before.Spec)
	}

	// Complete child1 and wait for independent delivery #2.
	_ = srv.QueueStore().UpdateJobForTest(ctx, child1ID, "done", strPtr("Child answer #2"), nil, strPtr("carbon"), strPtr("conv-inherit-1"), nil, nil, false)
	srv.CallbackDispatcher().TriggerScan()

	dl2 := time.Now().Add(4 * time.Second)
	for time.Now().Before(dl2) {
		rec, _ := srv.CallbackStore().Get(ctx, child1ID)
		if rec != nil && rec.Status == "delivered" && rec.TerminalDelivered {
			break
		}
		time.Sleep(20 * time.Millisecond)
	}
	child1After, _ := srv.CallbackStore().Get(ctx, child1ID)
	if child1After == nil || child1After.Status != "delivered" || !child1After.TerminalDelivered || child1After.Attempts != 1 {
		t.Fatalf("expected child1 callback delivered independently, got %+v", child1After)
	}
	if child1After.RetryRequestID == "" || child1After.RetryRequestID == parentSnap.RetryRequestID {
		t.Fatalf("child1 must use distinct retry_request_id: parent=%q child=%q", parentSnap.RetryRequestID, child1After.RetryRequestID)
	}
	if child1After.ResultPath == "" || child1After.ResultPath == parentSnap.ResultPath {
		t.Fatalf("child1 must use distinct result_path: parent=%q child=%q", parentSnap.ResultPath, child1After.ResultPath)
	}

	// Parent callback row MUST remain completely unaltered!
	parentAfter, _ := srv.CallbackStore().Get(ctx, parentID)
	if parentAfter == nil ||
		parentAfter.Status != parentSnap.Status ||
		parentAfter.Attempts != parentSnap.Attempts ||
		parentAfter.RetryRequestID != parentSnap.RetryRequestID ||
		parentAfter.ResultPath != parentSnap.ResultPath ||
		parentAfter.UpdatedAt != parentSnap.UpdatedAt ||
		!parentAfter.TerminalDelivered {
		t.Fatalf("parent callback row was mutated! before=%+v after=%+v", parentSnap, parentAfter)
	}

	// Verify mock orca delivered call-2 with inherited --to bot:ops --chat <uuid>.
	call2ArgsBytes, err := os.ReadFile(filepath.Join(logDir, "call-2.args"))
	if err != nil {
		t.Fatalf("read call-2.args: %v", err)
	}
	call2Args := string(call2ArgsBytes)
	if extractFlagArg(call2Args, "--to") != "bot:ops" || extractFlagArg(call2Args, "--chat") != chatUUID {
		t.Fatalf("call-2 args missing inherited target: %s", call2Args)
	}

	// 4. Followup on child1 with explicit NEW callback overrides parent (callback_configured=true, callback_inherited=false).
	rChild2 := env.doReq(http.MethodPost, "/v1/jobs/"+child1ID+"/followup", keyJobs.APIKey, map[string]any{
		"prompt": "Child turn 3 override",
		"callback": map[string]any{
			"to":      "bot:reviewer",
			"item":    42,
			"type":    "question",
			"subject": "Override Target",
		},
	}, nil, "127.0.0.1:53004")
	if rChild2.Code != http.StatusAccepted {
		t.Fatalf("followup override failed: %d body=%s", rChild2.Code, rChild2.Body.String())
	}
	child2Resp := decodeJSON(t, rChild2)
	if child2Resp["callback_configured"] != true || child2Resp["callback_inherited"] != false {
		t.Fatalf("expected override callback_configured=true callback_inherited=false, got %+v", child2Resp)
	}
	child2ID := child2Resp["job_id"].(string)
	child2Rec, _ := srv.CallbackStore().Get(ctx, child2ID)
	if child2Rec == nil || child2Rec.Spec.To != "bot:reviewer" || child2Rec.Spec.Item != 42 || child2Rec.Spec.Chat != "" || child2Rec.Spec.Type != "question" {
		t.Fatalf("expected child2 callback overridden, got %+v", child2Rec)
	}

	// Complete child2 so we can test explicit no_callback: true opt-out on child3.
	_ = srv.QueueStore().UpdateJobForTest(ctx, child2ID, "done", strPtr("Child answer #3"), nil, strPtr("carbon"), strPtr("conv-inherit-1"), nil, nil, false)

	// 5. Followup on child2 with explicit no_callback=true does NOT inherit callback.
	rChild3 := env.doReq(http.MethodPost, "/v1/jobs/"+child2ID+"/followup", keyJobs.APIKey, map[string]any{
		"prompt":      "Child turn 4 no callback",
		"no_callback": true,
	}, nil, "127.0.0.1:53005")
	if rChild3.Code != http.StatusAccepted {
		t.Fatalf("followup no_callback failed: %d body=%s", rChild3.Code, rChild3.Body.String())
	}
	child3Resp := decodeJSON(t, rChild3)
	if child3Resp["callback_configured"] != false || child3Resp["callback_inherited"] != false || child3Resp["callback_status"] != nil {
		t.Fatalf("expected child3 no_callback response, got %+v", child3Resp)
	}
	child3ID := child3Resp["job_id"].(string)
	if rec, _ := srv.CallbackStore().Get(ctx, child3ID); rec != nil {
		t.Fatalf("expected NO callback row for no_callback=true followup, got %+v", rec)
	}
}

func TestCallbackPolicyGuardConflictsCrossKeyAndIdempotency(t *testing.T) {
	t.Parallel()

	env := newTestEnv(t, func(o *config.Options) {
		o.TrustProxy = true
	})
	ctx := context.Background()
	projDir := t.TempDir()

	// Key 1: Policy-enabled key simulating orca-local-jobs (require_callback=true).
	keyGuarded := mintPolicyTestKey(t, env.srv, "orca-local-jobs", []string{"jobs", "usage:read"}, []string{"127.0.0.1/32", "::1/128"}, true)
	// Key 2: Standard non-policy jobs key (require_callback=false).
	keyLegacy := mintPolicyTestKey(t, env.srv, "legacy-jobs", []string{"jobs", "chat", "usage:read"}, []string{"127.0.0.1/32", "::1/128", "100.64.0.0/10"}, false)
	// Key 3: Separate tenant key (cannot cross-inherit keyGuarded's callbacks).
	keyOther := mintPolicyTestKey(t, env.srv, "other-tenant", []string{"jobs", "usage:read"}, []string{"127.0.0.1/32", "::1/128"}, false)
	// Key 4: Loopback jobs:admin key.
	keyAdmin := mintPolicyTestKey(t, env.srv, "admin-cb", []string{"jobs:admin"}, []string{"127.0.0.1/32", "::1/128", "100.64.0.0/10"}, false)

	validCB := map[string]any{"to": "bot:ops", "chat": "new", "type": "handoff"}

	// 1. Conflicting callback + no_callback=true returns 400 on BOTH submit and followup!
	rConflictSubmit := env.doReq(http.MethodPost, "/v1/jobs", keyGuarded.APIKey, map[string]any{
		"mode":        "chat",
		"prompt":      "conflict submit",
		"callback":    validCB,
		"no_callback": true,
	}, nil, "127.0.0.1:54001")
	if rConflictSubmit.Code != http.StatusBadRequest {
		t.Fatalf("submit callback+no_callback expected 400, got %d body=%s", rConflictSubmit.Code, rConflictSubmit.Body.String())
	}
	if errObj := decodeJSON(t, rConflictSubmit)["error"].(map[string]any); errObj["param"] != "no_callback" {
		t.Fatalf("expected param=no_callback, got %+v", errObj)
	}

	// Non-boolean no_callback returns 400 on submit.
	rBadType := env.doReq(http.MethodPost, "/v1/jobs", keyGuarded.APIKey, map[string]any{
		"mode":        "chat",
		"prompt":      "bad type",
		"no_callback": "true",
	}, nil, "127.0.0.1:54002")
	if rBadType.Code != http.StatusBadRequest {
		t.Fatalf("non-bool no_callback expected 400, got %d body=%s", rBadType.Code, rBadType.Body.String())
	}

	// 2. Policy key (orca-local-jobs): submit without callback or no_callback=true returns 400 (both real & dry_run)!
	for _, dry := range []bool{false, true} {
		rMissing := env.doReq(http.MethodPost, "/v1/jobs", keyGuarded.APIKey, map[string]any{
			"mode":    "task",
			"project": projDir,
			"prompt":  "missing cb",
			"dry_run": dry,
		}, nil, "127.0.0.1:54003")
		if rMissing.Code != http.StatusBadRequest {
			t.Fatalf("guarded submit (dry_run=%v) missing callback expected 400, got %d body=%s", dry, rMissing.Code, rMissing.Body.String())
		}
		errObj := decodeJSON(t, rMissing)["error"].(map[string]any)
		msg, _ := errObj["message"].(string)
		if errObj["code"] != "callback_required" || !strings.Contains(msg, "--callback-bot") || !strings.Contains(msg, "--no-callback") {
			t.Fatalf("unexpected callback_required error payload: %+v", errObj)
		}
	}

	// 3. Policy key: submit with explicit no_callback=true succeeds (both dry_run & real)!
	rDryNoCB := env.doReq(http.MethodPost, "/v1/jobs", keyGuarded.APIKey, map[string]any{
		"mode":        "chat",
		"prompt":      "explicit opt-out submit",
		"no_callback": true,
		"dry_run":     true,
		"request_id":  "guard-nocb-1",
	}, nil, "127.0.0.1:54004")
	if rDryNoCB.Code != http.StatusOK {
		t.Fatalf("guarded submit dry_run no_callback expected 200, got %d body=%s", rDryNoCB.Code, rDryNoCB.Body.String())
	}
	if m := decodeJSON(t, rDryNoCB); m["callback_configured"] != false || m["callback_inherited"] != false {
		t.Fatalf("unexpected dry_run no_callback response: %+v", m)
	}

	rParentNoCB := env.doReq(http.MethodPost, "/v1/jobs", keyGuarded.APIKey, map[string]any{
		"mode":        "chat",
		"prompt":      "explicit opt-out submit",
		"no_callback": true,
		"request_id":  "guard-nocb-1",
	}, nil, "127.0.0.1:54005")
	if rParentNoCB.Code != http.StatusAccepted {
		t.Fatalf("guarded submit no_callback expected 202, got %d body=%s", rParentNoCB.Code, rParentNoCB.Body.String())
	}
	parentNoCBMap := decodeJSON(t, rParentNoCB)
	if parentNoCBMap["callback_configured"] != false || parentNoCBMap["callback_inherited"] != false {
		t.Fatalf("unexpected guarded no_callback submit response: %+v", parentNoCBMap)
	}
	parentNoCBID := parentNoCBMap["job_id"].(string)
	_ = env.srv.QueueStore().UpdateJobForTest(ctx, parentNoCBID, "done", strPtr("done"), nil, strPtr("neon"), strPtr("conv-nocb-1"), nil, nil, false)

	// 4. Submit idempotency conflict check: same request_id changing no_callback -> callback triggers 409 (both real & dry_run)!
	for _, dry := range []bool{false, true} {
		rIdemConflict := env.doReq(http.MethodPost, "/v1/jobs", keyGuarded.APIKey, map[string]any{
			"mode":       "chat",
			"prompt":     "explicit opt-out submit",
			"callback":   validCB,
			"request_id": "guard-nocb-1",
			"dry_run":    dry,
		}, nil, "127.0.0.1:54006")
		if rIdemConflict.Code != http.StatusConflict {
			t.Fatalf("submit idempotency conflict (dry_run=%v) expected 409, got %d body=%s", dry, rIdemConflict.Code, rIdemConflict.Body.String())
		}
		if errObj := decodeJSON(t, rIdemConflict)["error"].(map[string]any); errObj["code"] != "idempotency_key_conflict" {
			t.Fatalf("expected idempotency_key_conflict, got %+v", errObj)
		}
	}

	// 5. Policy key: followup on parent WITHOUT callback -> missing callback returns 400 (real & dry_run); no_callback=true passes!
	for _, dry := range []bool{false, true} {
		rFolMissing := env.doReq(http.MethodPost, "/v1/jobs/"+parentNoCBID+"/followup", keyGuarded.APIKey, map[string]any{
			"prompt":  "followup without cb on no-cb parent",
			"dry_run": dry,
		}, nil, "127.0.0.1:54007")
		if rFolMissing.Code != http.StatusBadRequest {
			t.Fatalf("guarded followup on no-cb parent (dry_run=%v) expected 400, got %d body=%s", dry, rFolMissing.Code, rFolMissing.Body.String())
		}
		if errObj := decodeJSON(t, rFolMissing)["error"].(map[string]any); errObj["code"] != "callback_required" {
			t.Fatalf("expected callback_required, got %+v", errObj)
		}
	}
	// Followup conflicting callback + no_callback=true returns 400.
	rConflictFol := env.doReq(http.MethodPost, "/v1/jobs/"+parentNoCBID+"/followup", keyGuarded.APIKey, map[string]any{
		"prompt":      "conflict followup",
		"callback":    validCB,
		"no_callback": true,
	}, nil, "127.0.0.1:54008")
	if rConflictFol.Code != http.StatusBadRequest {
		t.Fatalf("followup callback+no_callback expected 400, got %d body=%s", rConflictFol.Code, rConflictFol.Body.String())
	}
	// Followup with explicit no_callback=true succeeds!
	rFolNoCB := env.doReq(http.MethodPost, "/v1/jobs/"+parentNoCBID+"/followup", keyGuarded.APIKey, map[string]any{
		"prompt":      "followup explicit opt-out",
		"no_callback": true,
	}, nil, "127.0.0.1:54009")
	if rFolNoCB.Code != http.StatusAccepted {
		t.Fatalf("guarded followup with no_callback=true expected 202, got %d body=%s", rFolNoCB.Code, rFolNoCB.Body.String())
	}

	// 6. Policy key: submit parent WITH callback -> followup WITHOUT callback inherits parent callback and PASSES policy!
	rParentCB := env.doReq(http.MethodPost, "/v1/jobs", keyGuarded.APIKey, map[string]any{
		"mode":     "chat",
		"prompt":   "parent with cb",
		"callback": validCB,
	}, nil, "127.0.0.1:54010")
	if rParentCB.Code != http.StatusAccepted {
		t.Fatalf("guarded submit with cb expected 202, got %d body=%s", rParentCB.Code, rParentCB.Body.String())
	}
	parentCBID := decodeJSON(t, rParentCB)["job_id"].(string)
	_ = env.srv.QueueStore().UpdateJobForTest(ctx, parentCBID, "done", strPtr("done"), nil, strPtr("neon"), strPtr("conv-guard-cb-1"), nil, nil, false)

	// dry_run followup inherits and passes policy.
	rDryFolInherit := env.doReq(http.MethodPost, "/v1/jobs/"+parentCBID+"/followup", keyGuarded.APIKey, map[string]any{
		"prompt":     "followup inherit under policy",
		"request_id": "guard-fol-1",
		"dry_run":    true,
	}, nil, "127.0.0.1:54011")
	if rDryFolInherit.Code != http.StatusOK {
		t.Fatalf("guarded followup dry_run inherit expected 200, got %d body=%s", rDryFolInherit.Code, rDryFolInherit.Body.String())
	}
	if m := decodeJSON(t, rDryFolInherit); m["callback_configured"] != true || m["callback_inherited"] != true {
		t.Fatalf("expected dry_run inherit true/true, got %+v", m)
	}

	// Real followup inherits and passes policy.
	rFolInherit := env.doReq(http.MethodPost, "/v1/jobs/"+parentCBID+"/followup", keyGuarded.APIKey, map[string]any{
		"prompt":     "followup inherit under policy",
		"request_id": "guard-fol-1",
	}, nil, "127.0.0.1:54012")
	if rFolInherit.Code != http.StatusAccepted {
		t.Fatalf("guarded followup inherit expected 202, got %d body=%s", rFolInherit.Code, rFolInherit.Body.String())
	}
	folInheritMap := decodeJSON(t, rFolInherit)
	if folInheritMap["callback_configured"] != true || folInheritMap["callback_inherited"] != true || folInheritMap["replayed"] != false {
		t.Fatalf("unexpected guarded followup inherit response: %+v", folInheritMap)
	}
	folInheritID := folInheritMap["job_id"].(string)

	// 7. Followup idempotency replay & conflict consistency (both real & dry_run on already-branched parent!).
	// Exact replay (real) -> replayed=true, same job_id, callback_configured=true, callback_inherited=true.
	rFolReplay := env.doReq(http.MethodPost, "/v1/jobs/"+parentCBID+"/followup", keyGuarded.APIKey, map[string]any{
		"prompt":     "followup inherit under policy",
		"request_id": "guard-fol-1",
	}, nil, "127.0.0.1:54013")
	if rFolReplay.Code != http.StatusAccepted {
		t.Fatalf("followup replay expected 202, got %d body=%s", rFolReplay.Code, rFolReplay.Body.String())
	}
	folReplayMap := decodeJSON(t, rFolReplay)
	if folReplayMap["replayed"] != true || folReplayMap["job_id"] != folInheritID || folReplayMap["callback_configured"] != true || folReplayMap["callback_inherited"] != true {
		t.Fatalf("unexpected followup replay response: %+v", folReplayMap)
	}

	// Exact replay (dry_run) -> 200, would_replay=true, dedup_existing_job_id=folInheritID!
	rDryFolReplay := env.doReq(http.MethodPost, "/v1/jobs/"+parentCBID+"/followup", keyGuarded.APIKey, map[string]any{
		"prompt":     "followup inherit under policy",
		"request_id": "guard-fol-1",
		"dry_run":    true,
	}, nil, "127.0.0.1:54014")
	if rDryFolReplay.Code != http.StatusOK {
		t.Fatalf("followup dry_run replay expected 200, got %d body=%s", rDryFolReplay.Code, rDryFolReplay.Body.String())
	}
	dryReplayMap := decodeJSON(t, rDryFolReplay)
	if dryReplayMap["would_replay"] != true || dryReplayMap["dedup_existing_job_id"] != folInheritID || dryReplayMap["callback_configured"] != true || dryReplayMap["callback_inherited"] != true {
		t.Fatalf("unexpected followup dry_run replay response: %+v", dryReplayMap)
	}

	// Same request_id but changing to no_callback=true -> 409 idempotency_key_conflict (both real & dry_run)!
	for _, dry := range []bool{false, true} {
		rFolConflict := env.doReq(http.MethodPost, "/v1/jobs/"+parentCBID+"/followup", keyGuarded.APIKey, map[string]any{
			"prompt":      "followup inherit under policy",
			"request_id":  "guard-fol-1",
			"no_callback": true,
			"dry_run":     dry,
		}, nil, "127.0.0.1:54015")
		if rFolConflict.Code != http.StatusConflict {
			t.Fatalf("followup no_callback conflict (dry_run=%v) expected 409, got %d body=%s", dry, rFolConflict.Code, rFolConflict.Body.String())
		}
		if errObj := decodeJSON(t, rFolConflict)["error"].(map[string]any); errObj["code"] != "idempotency_key_conflict" {
			t.Fatalf("expected idempotency_key_conflict, got %+v", errObj)
		}
	}

	// 8. Cross-key tenant isolation: keyOther CANNOT access or inherit keyGuarded's parent callback (returns 404).
	rCross := env.doReq(http.MethodPost, "/v1/jobs/"+parentCBID+"/followup", keyOther.APIKey, map[string]any{
		"prompt": "steal parent callback",
	}, nil, "127.0.0.1:54016")
	if rCross.Code != http.StatusNotFound {
		t.Fatalf("cross-key followup expected 404, got %d body=%s", rCross.Code, rCross.Body.String())
	}

	// Defense-in-depth: even if a callback row in cbStore has mismatched owner_key_id on keyOther's own parent job,
	// keyOther MUST NOT inherit a foreign owner's callback record!
	rOtherParent := env.doReq(http.MethodPost, "/v1/jobs", keyOther.APIKey, map[string]any{
		"mode":   "chat",
		"prompt": "other tenant parent without cb",
	}, nil, "127.0.0.1:54017")
	if rOtherParent.Code != http.StatusAccepted {
		t.Fatalf("other tenant parent expected 202, got %d body=%s", rOtherParent.Code, rOtherParent.Body.String())
	}
	otherParentID := decodeJSON(t, rOtherParent)["job_id"].(string)
	_ = env.srv.QueueStore().UpdateJobForTest(ctx, otherParentID, "done", strPtr("done"), nil, strPtr("neon"), strPtr("conv-other-1"), nil, nil, false)
	// Inject a foreign-owned callback row keyed to otherParentID to verify strict owner_key_id check.
	if err := env.srv.CallbackStore().Register(ctx, otherParentID, "foreign-owner", callback.Spec{To: "bot:victim", Chat: "new", Type: "handoff"}, time.Now()); err != nil {
		t.Fatalf("inject foreign callback row: %v", err)
	}
	rNoLeak := env.doReq(http.MethodPost, "/v1/jobs/"+otherParentID+"/followup", keyOther.APIKey, map[string]any{
		"prompt": "must not inherit foreign owner callback",
	}, nil, "127.0.0.1:54018")
	if rNoLeak.Code != http.StatusAccepted {
		t.Fatalf("other tenant followup expected 202, got %d body=%s", rNoLeak.Code, rNoLeak.Body.String())
	}
	noLeakMap := decodeJSON(t, rNoLeak)
	if noLeakMap["callback_configured"] != false || noLeakMap["callback_inherited"] != false {
		t.Fatalf("foreign owner callback leaked via inheritance! %+v", noLeakMap)
	}
	if rec, _ := env.srv.CallbackStore().Get(ctx, noLeakMap["job_id"].(string)); rec != nil {
		t.Fatalf("expected no callback registered for foreign owner record, got %+v", rec)
	}

	// 9. Remote (X-Forwarded-For) followup on own chat parent WITH callback:
	//    - without no_callback=true -> rejected 403 loopback_only (cannot trigger local callback remotely!)
	//    - with no_callback=true -> succeeds 202 (callback_configured=false)!
	rLegParent := env.doReq(http.MethodPost, "/v1/jobs", keyLegacy.APIKey, map[string]any{
		"mode":     "chat",
		"prompt":   "legacy chat with cb",
		"callback": validCB,
	}, nil, "127.0.0.1:54019")
	legParentID := decodeJSON(t, rLegParent)["job_id"].(string)
	_ = env.srv.QueueStore().UpdateJobForTest(ctx, legParentID, "done", strPtr("done"), nil, strPtr("neon"), strPtr("conv-leg-1"), nil, nil, false)

	rRemInherit := env.doReq(http.MethodPost, "/v1/jobs/"+legParentID+"/followup", keyLegacy.APIKey, map[string]any{
		"prompt": "remote inherit attempt",
	}, map[string]string{"X-Forwarded-For": "100.64.10.22"}, "127.0.0.1:54020")
	if rRemInherit.Code != http.StatusForbidden {
		t.Fatalf("remote followup inheriting callback expected 403 loopback_only, got %d body=%s", rRemInherit.Code, rRemInherit.Body.String())
	}
	if errObj := decodeJSON(t, rRemInherit)["error"].(map[string]any); errObj["code"] != "loopback_only" {
		t.Fatalf("expected loopback_only, got %+v", errObj)
	}

	rRemOptOut := env.doReq(http.MethodPost, "/v1/jobs/"+legParentID+"/followup", keyLegacy.APIKey, map[string]any{
		"prompt":      "remote explicit opt-out",
		"no_callback": true,
	}, map[string]string{"X-Forwarded-For": "100.64.10.22"}, "127.0.0.1:54021")
	if rRemOptOut.Code != http.StatusAccepted {
		t.Fatalf("remote followup with no_callback=true expected 202, got %d body=%s", rRemOptOut.Code, rRemOptOut.Body.String())
	}
	if m := decodeJSON(t, rRemOptOut); m["callback_configured"] != false || m["callback_inherited"] != false {
		t.Fatalf("expected remote opt-out callback_configured=false, got %+v", m)
	}

	// 10. Non-policy key preserves 100% original behavior: submit & followup without callback succeed;
	//     same request_id changing omitted no_callback -> no_callback=true triggers 409 conflict.
	rLegNoCB := env.doReq(http.MethodPost, "/v1/jobs", keyLegacy.APIKey, map[string]any{
		"mode":       "chat",
		"prompt":     "legacy no cb",
		"request_id": "leg-nocb-1",
	}, nil, "127.0.0.1:54022")
	if rLegNoCB.Code != http.StatusAccepted {
		t.Fatalf("legacy key submit without cb expected 202, got %d body=%s", rLegNoCB.Code, rLegNoCB.Body.String())
	}
	rLegConflict := env.doReq(http.MethodPost, "/v1/jobs", keyLegacy.APIKey, map[string]any{
		"mode":        "chat",
		"prompt":      "legacy no cb",
		"request_id":  "leg-nocb-1",
		"no_callback": true,
	}, nil, "127.0.0.1:54023")
	if rLegConflict.Code != http.StatusConflict {
		t.Fatalf("legacy submit omitted vs no_callback=true expected 409, got %d body=%s", rLegConflict.Code, rLegConflict.Body.String())
	}

	// 11. Loopback jobs:admin CAN followup another key's completed job and inherit its callback,
	//     while remote jobs:admin gets 404 (fail-closed).
	_ = env.srv.QueueStore().UpdateJobForTest(ctx, folInheritID, "done", strPtr("done"), nil, strPtr("neon"), strPtr("conv-guard-cb-1"), nil, nil, false)
	rAdminRemote := env.doReq(http.MethodPost, "/v1/jobs/"+folInheritID+"/followup", keyAdmin.APIKey, map[string]any{
		"prompt": "remote admin followup",
	}, map[string]string{"X-Forwarded-For": "100.64.0.9"}, "127.0.0.1:54024")
	if rAdminRemote.Code != http.StatusNotFound {
		t.Fatalf("remote jobs:admin foreign followup expected 404, got %d body=%s", rAdminRemote.Code, rAdminRemote.Body.String())
	}
	rAdminLocal := env.doReq(http.MethodPost, "/v1/jobs/"+folInheritID+"/followup", keyAdmin.APIKey, map[string]any{
		"prompt": "loopback admin followup",
	}, nil, "127.0.0.1:54025")
	if rAdminLocal.Code != http.StatusAccepted {
		t.Fatalf("loopback jobs:admin followup expected 202, got %d body=%s", rAdminLocal.Code, rAdminLocal.Body.String())
	}
	adminMap := decodeJSON(t, rAdminLocal)
	if adminMap["callback_configured"] != true || adminMap["callback_inherited"] != true {
		t.Fatalf("expected loopback admin followup to inherit callback, got %+v", adminMap)
	}
}

func TestFollowupThreeHopCallbackInheritanceAndCBStoreFailClosed(t *testing.T) {
	t.Parallel()

	// Part A: 3-hop chain A (explicit) -> B (inherit from A) -> C (inherit from B),
	// verifying independent delivery of C and zero mutation of A or B.
	dataDir := t.TempDir()
	projDir := t.TempDir()
	mockBin, logDir, _ := writeMockOrcaScript(t, t.TempDir())
	ctx := context.Background()

	opts := config.DefaultOptions()
	opts.DataDir = dataDir
	opts.ConfigPath = filepath.Join(dataDir, "settings.json")
	opts.FlowHomeDir = filepath.Join(dataDir, "flow-home")
	opts.FlowSocketPath = filepath.Join(opts.FlowHomeDir, "w.sock")
	opts.OrcaBinPath = mockBin
	opts.DisableFlowDiscovery = true
	opts.CallbackPollInterval = 25 * time.Millisecond
	opts.CallbackRetryBackoffs = []time.Duration{40 * time.Millisecond}
	opts.Port = 0

	srv, err := New(opts)
	if err != nil {
		t.Fatalf("server.New: %v", err)
	}
	if err := srv.Start(); err != nil {
		t.Fatalf("srv.Start: %v", err)
	}
	defer func() { _ = srv.Close() }()

	env := &testEnv{srv: srv, dataDir: dataDir}
	keyJobs := mintPolicyTestKey(t, srv, "chain-owner", []string{"jobs", "usage:read"}, []string{"127.0.0.1/32", "::1/128"}, true)
	chatUUID := "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee"

	waitDelivered := func(jobID string) *callback.Record {
		t.Helper()
		dl := time.Now().Add(4 * time.Second)
		for time.Now().Before(dl) {
			rec, _ := srv.CallbackStore().Get(ctx, jobID)
			if rec != nil && rec.Status == "delivered" && rec.TerminalDelivered {
				return rec
			}
			time.Sleep(20 * time.Millisecond)
		}
		rec, _ := srv.CallbackStore().Get(ctx, jobID)
		t.Fatalf("timed out waiting for callback delivery on %s: %+v", jobID, rec)
		return nil
	}

	// Hop 1 (A): explicit callback.
	rA := env.doReq(http.MethodPost, "/v1/jobs", keyJobs.APIKey, map[string]any{
		"mode":    "task",
		"project": projDir,
		"prompt":  "Hop A",
		"callback": map[string]any{
			"to":      "bot:ops",
			"chat":    chatUUID,
			"type":    "handoff",
			"subject": "Three Hop Chain",
		},
	}, nil, "127.0.0.1:55001")
	if rA.Code != http.StatusAccepted {
		t.Fatalf("Hop A submit failed: %d body=%s", rA.Code, rA.Body.String())
	}
	idA := decodeJSON(t, rA)["job_id"].(string)
	_ = srv.QueueStore().UpdateJobForTest(ctx, idA, "done", strPtr("Answer A"), nil, strPtr("carbon"), strPtr("conv-3hop"), nil, nil, false)
	srv.CallbackDispatcher().TriggerScan()
	snapA := waitDelivered(idA)

	// Hop 2 (B): inherits from A.
	rB := env.doReq(http.MethodPost, "/v1/jobs/"+idA+"/followup", keyJobs.APIKey, map[string]any{
		"prompt": "Hop B",
	}, nil, "127.0.0.1:55002")
	if rB.Code != http.StatusAccepted {
		t.Fatalf("Hop B followup failed: %d body=%s", rB.Code, rB.Body.String())
	}
	bMap := decodeJSON(t, rB)
	if bMap["callback_configured"] != true || bMap["callback_inherited"] != true {
		t.Fatalf("Hop B expected inherited callback: %+v", bMap)
	}
	idB := bMap["job_id"].(string)
	_ = srv.QueueStore().UpdateJobForTest(ctx, idB, "done", strPtr("Answer B"), nil, strPtr("carbon"), strPtr("conv-3hop"), nil, nil, false)
	srv.CallbackDispatcher().TriggerScan()
	snapB := waitDelivered(idB)

	// Hop 3 (C): inherits from B (which itself inherited from A!).
	rC := env.doReq(http.MethodPost, "/v1/jobs/"+idB+"/followup", keyJobs.APIKey, map[string]any{
		"prompt": "Hop C",
	}, nil, "127.0.0.1:55003")
	if rC.Code != http.StatusAccepted {
		t.Fatalf("Hop C followup failed: %d body=%s", rC.Code, rC.Body.String())
	}
	cMap := decodeJSON(t, rC)
	if cMap["callback_configured"] != true || cMap["callback_inherited"] != true || cMap["callback_status"] != "pending" {
		t.Fatalf("Hop C expected inherited pending callback: %+v", cMap)
	}
	idC := cMap["job_id"].(string)
	_ = srv.QueueStore().UpdateJobForTest(ctx, idC, "done", strPtr("Answer C"), nil, strPtr("carbon"), strPtr("conv-3hop"), nil, nil, false)
	srv.CallbackDispatcher().TriggerScan()
	snapC := waitDelivered(idC)

	// Verify C used distinct retry_request_id & result_path, inherited exact target, and A & B are untouched.
	if snapC.Spec.To != "bot:ops" || snapC.Spec.Chat != chatUUID || snapC.Spec.Subject != "Three Hop Chain" {
		t.Fatalf("Hop C spec mismatch: %+v", snapC.Spec)
	}
	if snapC.RetryRequestID == "" || snapC.RetryRequestID == snapA.RetryRequestID || snapC.RetryRequestID == snapB.RetryRequestID {
		t.Fatalf("expected distinct retry_request_ids across A/B/C: %q / %q / %q", snapA.RetryRequestID, snapB.RetryRequestID, snapC.RetryRequestID)
	}
	if snapC.ResultPath == "" || snapC.ResultPath == snapA.ResultPath || snapC.ResultPath == snapB.ResultPath {
		t.Fatalf("expected distinct result_paths across A/B/C: %q / %q / %q", snapA.ResultPath, snapB.ResultPath, snapC.ResultPath)
	}
	call3Args, err := os.ReadFile(filepath.Join(logDir, "call-3.args"))
	if err != nil {
		t.Fatalf("read call-3.args: %v", err)
	}
	if extractFlagArg(string(call3Args), "--to") != "bot:ops" || extractFlagArg(string(call3Args), "--chat") != chatUUID {
		t.Fatalf("call-3 missing inherited routing target: %s", string(call3Args))
	}
	afterA, _ := srv.CallbackStore().Get(ctx, idA)
	afterB, _ := srv.CallbackStore().Get(ctx, idB)
	if afterA == nil || afterA.UpdatedAt != snapA.UpdatedAt || afterA.RetryRequestID != snapA.RetryRequestID {
		t.Fatalf("Hop A record mutated after Hop C: before=%+v after=%+v", snapA, afterA)
	}
	if afterB == nil || afterB.UpdatedAt != snapB.UpdatedAt || afterB.RetryRequestID != snapB.RetryRequestID {
		t.Fatalf("Hop B record mutated after Hop C: before=%+v after=%+v", snapB, afterB)
	}

	// Part B: cbStore.Get read error MUST fail closed with 500 (never silently drop callback or enqueue child)!
	envErr := newTestEnv(t, nil)
	keyErr := mintTestKey(t, envErr.srv, "cb-err-key", []string{"jobs", "usage:read"}, []string{"127.0.0.1/32"})
	rSeed := envErr.doReq(http.MethodPost, "/v1/jobs", keyErr.APIKey, map[string]any{
		"mode":     "chat",
		"prompt":   "parent before cbStore error",
		"callback": map[string]any{"to": "bot:ops", "chat": "new"},
	}, nil, "127.0.0.1:55010")
	if rSeed.Code != http.StatusAccepted {
		t.Fatalf("seed parent failed: %d body=%s", rSeed.Code, rSeed.Body.String())
	}
	seedID := decodeJSON(t, rSeed)["job_id"].(string)
	_ = envErr.srv.QueueStore().UpdateJobForTest(ctx, seedID, "done", strPtr("done"), nil, strPtr("neon"), strPtr("conv-cberr"), nil, nil, false)

	// Force cbStore read failure by closing its sidecar SQLite handle.
	if err := envErr.srv.CallbackStore().Close(); err != nil {
		t.Fatalf("close cbStore to simulate read error: %v", err)
	}

	for _, dry := range []bool{false, true} {
		rFail := envErr.doReq(http.MethodPost, "/v1/jobs/"+seedID+"/followup", keyErr.APIKey, map[string]any{
			"prompt":  "must fail closed on cbStore error",
			"dry_run": dry,
		}, nil, "127.0.0.1:55011")
		if rFail.Code != http.StatusInternalServerError {
			t.Fatalf("cbStore.Get error (dry_run=%v) must return 500, got %d body=%s", dry, rFail.Code, rFail.Body.String())
		}
		if errObj := decodeJSON(t, rFail)["error"].(map[string]any); errObj["code"] != "internal_error" {
			t.Fatalf("expected internal_error on cbStore read error, got %+v", errObj)
		}
	}
	if rows, _ := envErr.srv.QueueStore().ListOwnedJobs(ctx, "cb-err-key", "", 10); len(rows) != 1 {
		t.Fatalf("cbStore.Get error must not enqueue any child job, got %d rows", len(rows))
	}
}

func TestHotReloadRequireCallbackAndIdempotentReplayPrecedence(t *testing.T) {
	t.Parallel()

	env := newTestEnv(t, nil)
	ctx := context.Background()

	// 1. Start with require_callback=false on key "hot-policy".
	keyHot := mintPolicyTestKey(t, env.srv, "hot-policy", []string{"jobs", "usage:read"}, []string{"127.0.0.1/32", "::1/128"}, false)

	// Pre-policy submit without callback (with request_id) succeeds.
	rPreSub := env.doReq(http.MethodPost, "/v1/jobs", keyHot.APIKey, map[string]any{
		"mode":       "chat",
		"prompt":     "legacy pre-policy submit",
		"request_id": "pre-sub-1",
	}, nil, "127.0.0.1:56001")
	if rPreSub.Code != http.StatusAccepted {
		t.Fatalf("pre-policy submit expected 202, got %d body=%s", rPreSub.Code, rPreSub.Body.String())
	}
	preSubID := decodeJSON(t, rPreSub)["job_id"].(string)
	_ = env.srv.QueueStore().UpdateJobForTest(ctx, preSubID, "done", strPtr("pre-sub done"), nil, strPtr("neon"), strPtr("conv-hot-1"), nil, nil, false)

	// Pre-policy followup without callback (with request_id) succeeds.
	rPreFol := env.doReq(http.MethodPost, "/v1/jobs/"+preSubID+"/followup", keyHot.APIKey, map[string]any{
		"prompt":     "legacy pre-policy followup",
		"request_id": "pre-fol-1",
	}, nil, "127.0.0.1:56002")
	if rPreFol.Code != http.StatusAccepted {
		t.Fatalf("pre-policy followup expected 202, got %d body=%s", rPreFol.Code, rPreFol.Body.String())
	}
	preFolID := decodeJSON(t, rPreFol)["job_id"].(string)
	_ = env.srv.QueueStore().UpdateJobForTest(ctx, preFolID, "done", strPtr("pre-fol done"), nil, strPtr("neon"), strPtr("conv-hot-1"), nil, nil, false)

	// 2. Hot-reload api-keys.json at runtime (WITHOUT restarting server) to enable require_callback=true!
	regPath := env.srv.KeyStore().RegistryPath()
	rawBytes, err := os.ReadFile(regPath)
	if err != nil {
		t.Fatalf("read api-keys.json: %v", err)
	}
	var regDoc map[string]any
	if err := json.Unmarshal(rawBytes, &regDoc); err != nil {
		t.Fatalf("unmarshal api-keys.json: %v", err)
	}
	for _, item := range regDoc["keys"].([]any) {
		km := item.(map[string]any)
		if km["key_id"] == "hot-policy" {
			km["require_callback"] = true
		}
	}
	updatedBytes, err := json.MarshalIndent(regDoc, "", "  ")
	if err != nil {
		t.Fatalf("marshal updated api-keys.json: %v", err)
	}
	tmpPath := regPath + ".hotreload.tmp"
	if err := os.WriteFile(tmpPath, append(updatedBytes, '\n'), 0o600); err != nil {
		t.Fatalf("write tmp api-keys.json: %v", err)
	}
	if err := os.Rename(tmpPath, regPath); err != nil {
		t.Fatalf("atomic rename api-keys.json: %v", err)
	}

	// 3. Hot-reload immediately rejects brand-new submit & followup without callback (real & dry_run)!
	for _, dry := range []bool{false, true} {
		rNewSub := env.doReq(http.MethodPost, "/v1/jobs", keyHot.APIKey, map[string]any{
			"mode":    "chat",
			"prompt":  "brand new submit after hot reload",
			"dry_run": dry,
		}, nil, "127.0.0.1:56003")
		if rNewSub.Code != http.StatusBadRequest {
			t.Fatalf("hot-reloaded new submit (dry_run=%v) expected 400, got %d body=%s", dry, rNewSub.Code, rNewSub.Body.String())
		}
		if errObj := decodeJSON(t, rNewSub)["error"].(map[string]any); errObj["code"] != "callback_required" {
			t.Fatalf("expected callback_required, got %+v", errObj)
		}

		rNewFol := env.doReq(http.MethodPost, "/v1/jobs/"+preFolID+"/followup", keyHot.APIKey, map[string]any{
			"prompt":  "brand new followup after hot reload",
			"dry_run": dry,
		}, nil, "127.0.0.1:56004")
		if rNewFol.Code != http.StatusBadRequest {
			t.Fatalf("hot-reloaded new followup (dry_run=%v) expected 400, got %d body=%s", dry, rNewFol.Code, rNewFol.Body.String())
		}
		if errObj := decodeJSON(t, rNewFol)["error"].(map[string]any); errObj["code"] != "callback_required" {
			t.Fatalf("expected callback_required on followup, got %+v", errObj)
		}
	}

	// 4. P2-1 Case 1: Replaying pre-policy submit & followup with original request_id SUCCEEDS (real & dry_run)!
	rReplaySub := env.doReq(http.MethodPost, "/v1/jobs", keyHot.APIKey, map[string]any{
		"mode":       "chat",
		"prompt":     "legacy pre-policy submit",
		"request_id": "pre-sub-1",
	}, nil, "127.0.0.1:56005")
	if rReplaySub.Code != http.StatusOK {
		t.Fatalf("replay of done pre-policy submit expected 200, got %d body=%s", rReplaySub.Code, rReplaySub.Body.String())
	}
	if m := decodeJSON(t, rReplaySub); m["replayed"] != true || m["job_id"] != preSubID {
		t.Fatalf("unexpected pre-policy submit replay: %+v", m)
	}

	rReplaySubDry := env.doReq(http.MethodPost, "/v1/jobs", keyHot.APIKey, map[string]any{
		"mode":       "chat",
		"prompt":     "legacy pre-policy submit",
		"request_id": "pre-sub-1",
		"dry_run":    true,
	}, nil, "127.0.0.1:56006")
	if rReplaySubDry.Code != http.StatusOK {
		t.Fatalf("dry_run replay of pre-policy submit expected 200, got %d body=%s", rReplaySubDry.Code, rReplaySubDry.Body.String())
	}
	if m := decodeJSON(t, rReplaySubDry); m["would_replay"] != true || m["dedup_existing_job_id"] != preSubID {
		t.Fatalf("unexpected pre-policy submit dry_run replay: %+v", m)
	}

	rReplayFol := env.doReq(http.MethodPost, "/v1/jobs/"+preSubID+"/followup", keyHot.APIKey, map[string]any{
		"prompt":     "legacy pre-policy followup",
		"request_id": "pre-fol-1",
	}, nil, "127.0.0.1:56007")
	if rReplayFol.Code != http.StatusOK {
		t.Fatalf("replay of done pre-policy followup expected 200, got %d body=%s", rReplayFol.Code, rReplayFol.Body.String())
	}
	if m := decodeJSON(t, rReplayFol); m["replayed"] != true || m["job_id"] != preFolID {
		t.Fatalf("unexpected pre-policy followup replay: %+v", m)
	}

	rReplayFolDry := env.doReq(http.MethodPost, "/v1/jobs/"+preSubID+"/followup", keyHot.APIKey, map[string]any{
		"prompt":     "legacy pre-policy followup",
		"request_id": "pre-fol-1",
		"dry_run":    true,
	}, nil, "127.0.0.1:56008")
	if rReplayFolDry.Code != http.StatusOK {
		t.Fatalf("dry_run replay of pre-policy followup expected 200, got %d body=%s", rReplayFolDry.Code, rReplayFolDry.Body.String())
	}
	if m := decodeJSON(t, rReplayFolDry); m["would_replay"] != true || m["dedup_existing_job_id"] != preFolID {
		t.Fatalf("unexpected pre-policy followup dry_run replay: %+v", m)
	}

	// 5. P2-1 Case 2: Same request_id changing no_callback=true -> omitted OR no_callback=false under require_callback=true
	//    MUST return 409 idempotency_key_conflict (NOT 400 callback_required) on BOTH submit & followup (real & dry_run)!
	rNoCBSub := env.doReq(http.MethodPost, "/v1/jobs", keyHot.APIKey, map[string]any{
		"mode":        "chat",
		"prompt":      "guarded opt-out submit",
		"request_id":  "hot-nocb-sub",
		"no_callback": true,
	}, nil, "127.0.0.1:56009")
	if rNoCBSub.Code != http.StatusAccepted {
		t.Fatalf("guarded opt-out submit expected 202, got %d body=%s", rNoCBSub.Code, rNoCBSub.Body.String())
	}
	noCBSubID := decodeJSON(t, rNoCBSub)["job_id"].(string)
	_ = env.srv.QueueStore().UpdateJobForTest(ctx, noCBSubID, "done", strPtr("done"), nil, strPtr("neon"), strPtr("conv-hot-2"), nil, nil, false)

	for _, dry := range []bool{false, true} {
		for _, explicitFalse := range []bool{false, true} {
			body := map[string]any{
				"mode":       "chat",
				"prompt":     "guarded opt-out submit",
				"request_id": "hot-nocb-sub",
				"dry_run":    dry,
			}
			if explicitFalse {
				body["no_callback"] = false
			}
			rConf := env.doReq(http.MethodPost, "/v1/jobs", keyHot.APIKey, body, nil, "127.0.0.1:56010")
			if rConf.Code != http.StatusConflict {
				t.Fatalf("submit no_callback->omitted/false (dry=%v explicitFalse=%v) expected 409, got %d body=%s", dry, explicitFalse, rConf.Code, rConf.Body.String())
			}
			if errObj := decodeJSON(t, rConf)["error"].(map[string]any); errObj["code"] != "idempotency_key_conflict" {
				t.Fatalf("expected idempotency_key_conflict, got %+v", errObj)
			}
		}
	}

	rNoCBFol := env.doReq(http.MethodPost, "/v1/jobs/"+noCBSubID+"/followup", keyHot.APIKey, map[string]any{
		"prompt":      "guarded opt-out followup",
		"request_id":  "hot-nocb-fol",
		"no_callback": true,
	}, nil, "127.0.0.1:56011")
	if rNoCBFol.Code != http.StatusAccepted {
		t.Fatalf("guarded opt-out followup expected 202, got %d body=%s", rNoCBFol.Code, rNoCBFol.Body.String())
	}

	for _, dry := range []bool{false, true} {
		for _, explicitFalse := range []bool{false, true} {
			body := map[string]any{
				"prompt":     "guarded opt-out followup",
				"request_id": "hot-nocb-fol",
				"dry_run":    dry,
			}
			if explicitFalse {
				body["no_callback"] = false
			}
			rConf := env.doReq(http.MethodPost, "/v1/jobs/"+noCBSubID+"/followup", keyHot.APIKey, body, nil, "127.0.0.1:56012")
			if rConf.Code != http.StatusConflict {
				t.Fatalf("followup no_callback->omitted/false (dry=%v explicitFalse=%v) expected 409, got %d body=%s", dry, explicitFalse, rConf.Code, rConf.Body.String())
			}
			if errObj := decodeJSON(t, rConf)["error"].(map[string]any); errObj["code"] != "idempotency_key_conflict" {
				t.Fatalf("expected idempotency_key_conflict, got %+v", errObj)
			}
		}
	}
}
