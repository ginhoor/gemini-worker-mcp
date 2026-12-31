package main

import (
	"bytes"
	"context"
	"encoding/json"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/ginhoor/gemini-worker-mcp/gateway/internal/config"
	"github.com/ginhoor/gemini-worker-mcp/gateway/internal/keystore"
	"github.com/ginhoor/gemini-worker-mcp/gateway/internal/server"
)

func TestCLISelfCheckAndHardRefusals(t *testing.T) {
	t.Parallel()

	if code := run([]string{"check"}); code != 0 {
		t.Fatalf("expected check exit 0, got %d", code)
	}
	if code := run([]string{"version"}); code != 0 {
		t.Fatalf("expected version exit 0, got %d", code)
	}

	// Hard-refused remote bind & funnel CLI flags must exit non-zero immediately.
	refused := [][]string{
		{"serve", "--host", "0.0.0.0", "--port", "0"},
		{"serve", "--host", "::", "--port", "0"},
		{"serve", "--tailscale", "funnel", "--port", "0"},
		{"serve", "--funnel", "--port", "0"},
		{"serve", "--allow-remote-bind", "--port", "0"},
	}
	for _, args := range refused {
		if code := run(args); code == 0 {
			t.Fatalf("expected CLI args %v to be refused (non-zero exit), got 0", args)
		}
	}

	// Key lifecycle CLI commands in isolated temp dir.
	dir := t.TempDir()
	if code := run([]string{"key", "create", "--data-dir", dir, "--key-id", "cli-test", "--scopes", "chat,images,jobs,jobs:read"}); code != 0 {
		t.Fatalf("key create failed: exit %d", code)
	}
	if code := run([]string{"key", "list", "--data-dir", dir}); code != 0 {
		t.Fatalf("key list failed: exit %d", code)
	}
	if code := run([]string{"key", "rotate", "--data-dir", dir, "cli-test"}); code != 0 {
		t.Fatalf("key rotate failed: exit %d", code)
	}
	if code := run([]string{"key", "revoke", "--data-dir", dir, "cli-test"}); code != 0 {
		t.Fatalf("key revoke failed: exit %d", code)
	}
}

func TestJobCLIEndToEnd(t *testing.T) {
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

	minted, err := srv.KeyStore().CreateKey(keystore.CreateOptions{
		KeyID:        "cli-jobs",
		Label:        "CLI Jobs",
		Scopes:       []string{"jobs"},
		AllowedCIDRs: []string{"127.0.0.1/32", "::1/128"},
	})
	if err != nil {
		t.Fatalf("create key: %v", err)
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

	// 1. Dry-run submit returns compact single-line JSON.
	code, out, errOut := execJob("submit", "--mode", "task", "--project", projDir, "--prompt", "check repo", "--dry-run", "--callback-bot", "demo", "--callback-item", "5")
	if code != 0 {
		t.Fatalf("job submit --dry-run failed: code=%d stderr=%s", code, errOut)
	}
	if strings.Contains(out, "\n") {
		t.Fatalf("expected compact single-line JSON output, got:\n%s", out)
	}
	var dryMap map[string]any
	if err := json.Unmarshal([]byte(out), &dryMap); err != nil || dryMap["dry_run"] != true || dryMap["callback_configured"] != true {
		t.Fatalf("unexpected dry_run json: %s (err=%v)", out, err)
	}

	// 2. Real submit + status + list + cancel.
	code, out, errOut = execJob("submit", "--mode", "task", "--project", projDir, "--prompt", "real task", "--request-id", "cli-req-1")
	if code != 0 {
		t.Fatalf("job submit failed: code=%d stderr=%s", code, errOut)
	}
	var subMap map[string]any
	if err := json.Unmarshal([]byte(out), &subMap); err != nil {
		t.Fatalf("decode submit json: %v", err)
	}
	jobID, _ := subMap["job_id"].(string)
	if jobID == "" {
		t.Fatalf("missing job_id in submit output: %s", out)
	}

	code, out, errOut = execJob("list", "--state", "queued", "--limit", "10")
	if code != 0 || !strings.Contains(out, jobID) {
		t.Fatalf("job list failed: code=%d out=%s err=%s", code, out, errOut)
	}

	code, out, errOut = execJob("status", jobID)
	if code != 0 || !strings.Contains(out, `"mode":"task"`) {
		t.Fatalf("job status failed: code=%d out=%s err=%s", code, out, errOut)
	}

	// Complete job, test followup, then cancel followup.
	ans := "CLI answer ok"
	conv := "conv-cli-1"
	mod := "carbon"
	_ = srv.QueueStore().UpdateJobForTest(context.Background(), jobID, "done", &ans, nil, &mod, &conv, nil, nil, false)

	code, out, errOut = execJob("followup", jobID, "--prompt", "next step")
	if code != 0 {
		t.Fatalf("job followup failed: code=%d stderr=%s", code, errOut)
	}
	var folMap map[string]any
	_ = json.Unmarshal([]byte(out), &folMap)
	folID, _ := folMap["job_id"].(string)
	if folID == "" {
		t.Fatalf("missing followup job_id: %s", out)
	}

	code, out, errOut = execJob("cancel", folID, "--force")
	if code != 0 || !strings.Contains(out, `"state":"canceled"`) {
		t.Fatalf("job cancel failed: code=%d out=%s err=%s", code, out, errOut)
	}
}
