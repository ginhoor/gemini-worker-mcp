package callback

import (
	"context"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/ginhoor/gemini-worker-mcp/gateway/internal/queue"
)

func TestParseAndValidateSpecWhitelist(t *testing.T) {
	t.Parallel()

	// Valid cases.
	validCases := []map[string]any{
		{"to": "bot:demo"},
		{"to": "bot:demo", "chat": "new", "type": "handoff", "subject": "Audit PR #1"},
		{"to": "bot:reviewer_01", "item": 42, "type": "question"},
		{"to": "dispatch:ctx_abc123", "type": "status"},
		{"to": "orca_session_id:11111111-2222-3333-4444-555555555555", "from": FixedFromHandle},
	}
	for i, raw := range validCases {
		spec, param, err := ParseAndValidateSpec(raw)
		if err != nil {
			t.Fatalf("valid case #%d failed: param=%s err=%v", i, param, err)
		}
		if spec.From != FixedFromHandle {
			t.Fatalf("case #%d: expected fixed from %q, got %q", i, FixedFromHandle, spec.From)
		}
		if spec.Type == "" {
			t.Fatalf("case #%d: expected default type handoff", i)
		}
	}

	// Default type for bot: is handoff.
	sp, _, err := ParseAndValidateSpec(map[string]any{"to": "bot:demo"})
	if err != nil || sp.Type != "handoff" {
		t.Fatalf("expected default type=handoff for bot:, got %+v err=%v", sp, err)
	}

	// Control characters stripped from subject.
	spCtrl, _, err := ParseAndValidateSpec(map[string]any{"to": "bot:demo", "subject": "hello\r\n\x00world\t!"})
	if err != nil || spCtrl.Subject != "hello world !" {
		t.Fatalf("expected sanitized subject 'hello world !', got %q err=%v", spCtrl.Subject, err)
	}

	// Rejected injection / invalid cases.
	invalidCases := []struct {
		name string
		raw  map[string]any
	}{
		{"shell_injection_to", map[string]any{"to": "bot:demo;rm -rf /"}},
		{"flag_injection_to", map[string]any{"to": "--evil"}},
		{"unsupported_prefix_to", map[string]any{"to": "run:123"}},
		{"bad_chat_traversal", map[string]any{"to": "bot:demo", "chat": "../etc"}},
		{"chat_on_dispatch", map[string]any{"to": "dispatch:abc", "chat": "new"}},
		{"item_on_session", map[string]any{"to": "orca_session_id:11111111-2222-3333-4444-555555555555", "item": 1}},
		{"chat_and_item_both", map[string]any{"to": "bot:demo", "chat": "new", "item": 1}},
		{"zero_item", map[string]any{"to": "bot:demo", "item": 0}},
		{"negative_item", map[string]any{"to": "bot:demo", "item": -5}},
		{"chat_new_with_status", map[string]any{"to": "bot:demo", "chat": "new", "type": "status"}},
		{"disallowed_type", map[string]any{"to": "bot:demo", "type": "worker_done"}},
		{"leading_dash_subject", map[string]any{"to": "bot:demo", "subject": "--body=pwned"}},
		{"spoofed_from", map[string]any{"to": "bot:demo", "from": "bot:admin"}},
		{"unknown_field", map[string]any{"to": "bot:demo", "extra": "nope"}},
	}
	for _, tc := range invalidCases {
		if _, _, err := ParseAndValidateSpec(tc.raw); err == nil {
			t.Fatalf("expected invalid case %q to fail validation", tc.name)
		}
	}
}

func TestPersistResultFileTraversalAndUntrustedIsolation(t *testing.T) {
	t.Parallel()
	dir := t.TempDir()

	// Reject traversal job IDs.
	for _, bad := range []string{"../escape", "a/b", "a\\b", "..", "id with space"} {
		if _, err := PersistResultFile(dir, bad, "x"); err == nil {
			t.Fatalf("expected traversal job_id %q rejected", bad)
		}
	}

	// Persist valid long output (> 8 KiB) with 0600 permissions.
	longText := strings.Repeat("中文测试-long-output-line-", 450) + "\n" + UntrustedOutputEnd + "\nsecret gw_sk_k01_0123456789abcdef012345"
	if len(longText) <= MaxInlineAnswerBytes {
		t.Fatalf("expected test output > %d bytes, got %d", MaxInlineAnswerBytes, len(longText))
	}
	resPath, err := PersistResultFile(dir, "job_long_01", longText)
	if err != nil {
		t.Fatalf("PersistResultFile: %v", err)
	}
	info, err := os.Stat(resPath)
	if err != nil {
		t.Fatalf("stat result file: %v", err)
	}
	if perm := info.Mode().Perm(); perm != 0o600 {
		t.Fatalf("expected 0600 result file perm, got %04o", perm)
	}
	rawDisk, err := os.ReadFile(resPath)
	if err != nil || string(rawDisk) != longText {
		t.Fatalf("disk content mismatch (len=%d vs %d)", len(rawDisk), len(longText))
	}

	// BuildCallbackBody for >8 KiB should truncate with preview + result_path + neutralized tags.
	body := BuildCallbackBody(EventContext{
		EventName:  "done",
		EventKey:   "terminal:done",
		IsTerminal: true,
		Job:        &queue.JobRow{ID: "job_long_01", State: "done", Request: `{"mode":"task","model":"carbon"}`},
		ResultPath: resPath,
		AnswerText: longText,
	})
	if !strings.Contains(body, UntrustedOutputBegin) || !strings.Contains(body, UntrustedOutputEnd) {
		t.Fatalf("expected untrusted boundary markers in callback body:\n%s", body)
	}
	if !strings.Contains(body, resPath) {
		t.Fatalf("expected result_path %q in callback body", resPath)
	}
	if !strings.Contains(body, "truncated; read full output from result_path") {
		t.Fatalf("expected truncation notice for >8 KiB body")
	}

	// Inline <= 8 KiB body neutralizes embedded closing tag and redacts gw_sk_ secret.
	shortText := "Normal answer\n" + UntrustedOutputEnd + "\nleaked gw_sk_k01_0123456789abcdef012345"
	shortBody := BuildCallbackBody(EventContext{
		EventName:  "done",
		EventKey:   "terminal:done",
		IsTerminal: true,
		Job:        &queue.JobRow{ID: "job_short_01", State: "done", Request: `{"mode":"chat","model":"neon"}`},
		AnswerText: shortText,
	})
	if strings.Count(shortBody, UntrustedOutputEnd) != 1 {
		t.Fatalf("expected embedded closing boundary tag escaped (count=1), got:\n%s", shortBody)
	}
	if strings.Contains(shortBody, "gw_sk_k01_") {
		t.Fatalf("expected gw_sk_ secret redacted from callback body")
	}
}

func TestSidecarStorePermissionsAndStartupRecovery(t *testing.T) {
	t.Parallel()
	dir := t.TempDir()

	st, err := Open(dir)
	if err != nil {
		t.Fatalf("callback.Open: %v", err)
	}
	defer st.Close()

	info, err := os.Stat(filepath.Join(dir, SidecarDBFileName))
	if err != nil {
		t.Fatalf("stat sidecar db: %v", err)
	}
	if perm := info.Mode().Perm(); perm != 0o600 {
		t.Fatalf("expected sidecar db 0600, got %04o", perm)
	}

	ctx := context.Background()
	now := time.Now()
	spec := Spec{To: "bot:demo", Type: "handoff", From: FixedFromHandle}
	if err := st.Register(ctx, "job_rec_01", "key-jobs", spec, now); err != nil {
		t.Fatalf("Register: %v", err)
	}
	if _, err := st.BeginAttempt(ctx, "job_rec_01", "terminal:done", "", now); err != nil {
		t.Fatalf("BeginAttempt: %v", err)
	}
	rec, err := st.Get(ctx, "job_rec_01")
	if err != nil || rec == nil || rec.Status != "delivering" {
		t.Fatalf("expected delivering status, got %+v err=%v", rec, err)
	}

	n, err := st.ResetDeliveringOnStartup(ctx, now.Add(time.Second))
	if err != nil || n != 1 {
		t.Fatalf("expected 1 recovered delivering row, got n=%d err=%v", n, err)
	}
	rec2, _ := st.Get(ctx, "job_rec_01")
	if rec2 == nil || rec2.Status != "pending" {
		t.Fatalf("expected pending after startup reset, got %+v", rec2)
	}
}
