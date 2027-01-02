package main

import (
	"bytes"
	"context"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"github.com/ginhoor/gemini-worker-mcp/gateway/internal/config"
	"github.com/ginhoor/gemini-worker-mcp/gateway/internal/keystore"
	"github.com/ginhoor/gemini-worker-mcp/gateway/internal/server"
)

func TestJobCLINoCallbackConflictRejectionWithoutHTTP(t *testing.T) {
	t.Parallel()

	var hitCount atomic.Int32
	mockSrv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		hitCount.Add(1)
		w.WriteHeader(http.StatusOK)
	}))
	defer mockSrv.Close()

	keyFile := filepath.Join(t.TempDir(), "local-gateway.key")
	if err := os.WriteFile(keyFile, []byte("gw_sk_test_0123456789abcdef012345\n"), 0o600); err != nil {
		t.Fatalf("write keyFile: %v", err)
	}

	cases := []struct {
		name string
		args []string
	}{
		{"submit_no_callback_and_bot", []string{"submit", "--prompt", "hi", "--no-callback", "--callback-bot", "ops"}},
		{"submit_no_callback_and_to", []string{"submit", "--prompt", "hi", "--no-callback", "--callback-to", "bot:ops"}},
		{"submit_no_callback_and_chat", []string{"submit", "--prompt", "hi", "--no-callback", "--callback-chat", "new"}},
		{"submit_no_callback_and_item", []string{"submit", "--prompt", "hi", "--no-callback", "--callback-item", "7"}},
		{"submit_no_callback_and_item_zero", []string{"submit", "--prompt", "hi", "--no-callback", "--callback-item", "0"}},
		{"submit_no_callback_and_type", []string{"submit", "--prompt", "hi", "--no-callback", "--callback-type", "handoff"}},
		{"submit_no_callback_and_subject", []string{"submit", "--prompt", "hi", "--no-callback", "--callback-subject", "S"}},
		{"followup_no_callback_and_bot", []string{"followup", "job-123", "--prompt", "next", "--no-callback", "--callback-bot", "ops"}},
		{"followup_no_callback_and_chat", []string{"followup", "job-123", "--prompt", "next", "--no-callback", "--callback-chat", "new"}},
		{"followup_no_callback_and_type", []string{"followup", "job-123", "--prompt", "next", "--no-callback", "--callback-type", "status"}},
	}

	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			var outBuf, errBuf bytes.Buffer
			full := append(append([]string(nil), tc.args...), "--base-url", mockSrv.URL, "--key-file", keyFile)
			code := runJobCLIWithWriters(full, &outBuf, &errBuf)
			if code != 2 {
				t.Fatalf("expected exit 2, got %d stdout=%q stderr=%q", code, outBuf.String(), errBuf.String())
			}
			var errResp map[string]any
			if err := json.Unmarshal(errBuf.Bytes(), &errResp); err != nil {
				t.Fatalf("expected JSON error on stderr, got %q (err=%v)", errBuf.String(), err)
			}
			errObj, _ := errResp["error"].(map[string]any)
			msg, _ := errObj["message"].(string)
			if !strings.Contains(msg, "--no-callback") || !strings.Contains(msg, "--callback-") {
				t.Fatalf("expected conflict message mentioning --no-callback and --callback-*, got %q", msg)
			}
		})
	}

	if got := hitCount.Load(); got != 0 {
		t.Fatalf("CLI conflict cases must fail before HTTP call, got %d HTTP hits", got)
	}
}

func TestJobCLIFollowupInheritanceAndRequireCallbackPolicy(t *testing.T) {
	t.Parallel()

	dataDir := t.TempDir()
	projDir := t.TempDir()
	opts := config.DefaultOptions()
	opts.DataDir = dataDir
	opts.ConfigPath = filepath.Join(dataDir, "settings.json")
	opts.FlowHomeDir = filepath.Join(dataDir, "flow-home")
	opts.FlowSocketPath = filepath.Join(opts.FlowHomeDir, "w.sock")
	opts.DisableFlowDiscovery = true
	opts.Port = 0

	srv, err := server.New(opts)
	if err != nil {
		t.Fatalf("server.New: %v", err)
	}
	if err := srv.Start(); err != nil {
		t.Fatalf("srv.Start: %v", err)
	}
	t.Cleanup(func() {
		ctx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
		defer cancel()
		_ = srv.Shutdown(ctx)
	})

	// Mint guarded key with require_callback=true.
	minted, err := srv.KeyStore().CreateKey(keystore.CreateOptions{
		KeyID:           "cli-guarded",
		Label:           "CLI Guarded Jobs",
		Scopes:          []string{"jobs", "usage:read"},
		AllowedCIDRs:    []string{"127.0.0.1/32", "::1/128"},
		RequireCallback: true,
	})
	if err != nil {
		t.Fatalf("create guarded key: %v", err)
	}
	keyFile := filepath.Join(t.TempDir(), "local-gateway.key")
	if err := os.WriteFile(keyFile, []byte(minted.APIKey+"\n"), 0o600); err != nil {
		t.Fatalf("write keyFile: %v", err)
	}
	baseURL := "http://" + srv.BoundAddr()

	execJob := func(args ...string) (int, string, string) {
		var outBuf, errBuf bytes.Buffer
		full := append(args, "--base-url", baseURL, "--key-file", keyFile)
		code := runJobCLIWithWriters(full, &outBuf, &errBuf)
		return code, strings.TrimSpace(outBuf.String()), strings.TrimSpace(errBuf.String())
	}
	decodeMap := func(t *testing.T, raw string) map[string]any {
		t.Helper()
		var m map[string]any
		if err := json.Unmarshal([]byte(raw), &m); err != nil {
			t.Fatalf("decode JSON %q: %v", raw, err)
		}
		return m
	}

	// 1. Submit missing callback fails with exit 1 and 400 callback_required JSON error on stderr.
	code, _, errOut := execJob("submit", "--mode", "task", "--project", projDir, "--prompt", "no cb")
	if code != 1 {
		t.Fatalf("expected guarded submit without callback to fail with exit 1, got %d stderr=%s", code, errOut)
	}
	errMap := decodeMap(t, errOut)["error"].(map[string]any)
	if errMap["code"] != "callback_required" {
		t.Fatalf("expected callback_required error code, got %+v", errMap)
	}

	// 2. Submit with --no-callback --dry-run succeeds and reports callback_configured=false, callback_inherited=false.
	code, out, errOut := execJob("submit", "--mode", "chat", "--prompt", "dry nocb", "--no-callback", "--dry-run")
	if code != 0 {
		t.Fatalf("submit --no-callback --dry-run failed: code=%d stderr=%s", code, errOut)
	}
	dryNoCB := decodeMap(t, out)
	if dryNoCB["callback_configured"] != false || dryNoCB["callback_inherited"] != false {
		t.Fatalf("unexpected dry_run --no-callback output: %+v", dryNoCB)
	}

	// 3. Submit parent with callback -> complete -> followup inherits callback cleanly (both --dry-run & real).
	code, out, errOut = execJob("submit", "--mode", "task", "--project", projDir, "--prompt", "parent cb", "--callback-bot", "ops", "--callback-chat", "new")
	if code != 0 {
		t.Fatalf("parent submit failed: code=%d stderr=%s", code, errOut)
	}
	parentMap := decodeMap(t, out)
	if parentMap["callback_configured"] != true || parentMap["callback_inherited"] != false {
		t.Fatalf("unexpected parent submit output: %+v", parentMap)
	}
	parentID := parentMap["job_id"].(string)
	ans := "parent done"
	conv := "conv-cli-inh"
	mod := "carbon"
	_ = srv.QueueStore().UpdateJobForTest(context.Background(), parentID, "done", &ans, nil, &mod, &conv, nil, nil, false)

	code, out, errOut = execJob("followup", parentID, "--prompt", "child dry inherit", "--dry-run")
	if code != 0 {
		t.Fatalf("followup --dry-run inherit failed: code=%d stderr=%s", code, errOut)
	}
	folDry := decodeMap(t, out)
	if folDry["callback_configured"] != true || folDry["callback_inherited"] != true {
		t.Fatalf("unexpected followup --dry-run inherit output: %+v", folDry)
	}

	code, out, errOut = execJob("followup", parentID, "--prompt", "child inherit")
	if code != 0 {
		t.Fatalf("followup inherit failed: code=%d stderr=%s", code, errOut)
	}
	folMap := decodeMap(t, out)
	if folMap["callback_configured"] != true || folMap["callback_inherited"] != true {
		t.Fatalf("unexpected followup inherit output: %+v", folMap)
	}
	child1ID := folMap["job_id"].(string)
	_ = srv.QueueStore().UpdateJobForTest(context.Background(), child1ID, "done", &ans, nil, &mod, &conv, nil, nil, false)

	// 4. Followup with --no-callback skips inheritance and passes guarded policy.
	code, out, errOut = execJob("followup", child1ID, "--prompt", "child opt-out", "--no-callback")
	if code != 0 {
		t.Fatalf("followup --no-callback failed: code=%d stderr=%s", code, errOut)
	}
	folNoCB := decodeMap(t, out)
	if folNoCB["callback_configured"] != false || folNoCB["callback_inherited"] != false {
		t.Fatalf("unexpected followup --no-callback output: %+v", folNoCB)
	}
	child2ID := folNoCB["job_id"].(string)
	_ = srv.QueueStore().UpdateJobForTest(context.Background(), child2ID, "done", &ans, nil, &mod, &conv, nil, nil, false)

	// 5. Followup on child2 (which has NO callback) without --callback-* or --no-callback fails with 400 callback_required!
	code, _, errOut = execJob("followup", child2ID, "--prompt", "missing cb after opt-out")
	if code != 1 {
		t.Fatalf("expected guarded followup on no-cb parent to fail exit 1, got %d stderr=%s", code, errOut)
	}
	if errObj := decodeMap(t, errOut)["error"].(map[string]any); errObj["code"] != "callback_required" {
		t.Fatalf("expected callback_required on followup, got %+v", errObj)
	}

	// 6. Verify `key create --require-callback` persists require_callback=true in keystore.
	keyDir := t.TempDir()
	if c := run([]string{"key", "create", "--data-dir", keyDir, "--key-id", "cli-pol", "--scopes", "jobs", "--require-callback"}); c != 0 {
		t.Fatalf("key create --require-callback failed: exit %d", c)
	}
	keys, err := keystore.NewStore(keyDir).ListKeys()
	if err != nil || len(keys) != 1 || !keys[0].RequireCallback {
		t.Fatalf("expected persisted require_callback=true from CLI, got keys=%+v err=%v", keys, err)
	}
}
