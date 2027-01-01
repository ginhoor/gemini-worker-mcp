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

func TestJobCLISecurityKeyPermsBoundsRedirectsAndJSONErrors(t *testing.T) {
	t.Parallel()

	dir := t.TempDir()
	goodKeyFile := filepath.Join(dir, "good.key")
	if err := os.WriteFile(goodKeyFile, []byte("gw_sk_test_0123456789abcdef012345\n"), 0o600); err != nil {
		t.Fatalf("write goodKeyFile: %v", err)
	}
	badPermKeyFile := filepath.Join(dir, "world-readable.key")
	if err := os.WriteFile(badPermKeyFile, []byte("gw_sk_test_0123456789abcdef012345\n"), 0o644); err != nil {
		t.Fatalf("write badPermKeyFile: %v", err)
	}
	_ = os.Chmod(badPermKeyFile, 0o644)

	runCLI := func(args ...string) (int, string, string) {
		var outBuf, errBuf bytes.Buffer
		code := runJobCLIWithWriters(args, &outBuf, &errBuf)
		return code, strings.TrimSpace(outBuf.String()), strings.TrimSpace(errBuf.String())
	}
	assertValidErrJSON := func(name string, errOut string) {
		t.Helper()
		var m map[string]any
		if err := json.Unmarshal([]byte(errOut), &m); err != nil || m["error"] == nil {
			t.Fatalf("%s: expected structured JSON error on stderr, got %q (err=%v)", name, errOut, err)
		}
	}

	// 1. P1-5: Insecure 0644 key file rejected fail-closed.
	code, _, errOut := runCLI("list", "--base-url", "http://127.0.0.1:18489", "--key-file", badPermKeyFile)
	if code != 1 || !strings.Contains(errOut, "insecure permissions") {
		t.Fatalf("expected 0644 key file rejected with exit 1, got code=%d stderr=%s", code, errOut)
	}
	assertValidErrJSON("bad_perm_key", errOut)

	// Directory passed as --key-file rejected.
	code, _, errOut = runCLI("list", "--base-url", "http://127.0.0.1:18489", "--key-file", dir)
	if code != 1 || !strings.Contains(errOut, "regular file") {
		t.Fatalf("expected directory key-file rejected, got code=%d stderr=%s", code, errOut)
	}
	assertValidErrJSON("dir_key", errOut)

	// 2. P1-5 & P2-3: Negative/out-of-bounds numeric flags & FlagSet parse errors ALL return exit 2 + JSON error!
	badFlagCases := []struct {
		name string
		args []string
	}{
		{"negative_callback_item", []string{"submit", "--prompt", "hi", "--callback-bot", "demo", "--callback-item", "-1", "--key-file", goodKeyFile}},
		{"zero_callback_item", []string{"submit", "--prompt", "hi", "--callback-bot", "demo", "--callback-item", "0", "--key-file", goodKeyFile}},
		{"low_timeout", []string{"submit", "--prompt", "hi", "--timeout", "10", "--key-file", goodKeyFile}},
		{"high_timeout", []string{"submit", "--prompt", "hi", "--timeout", "9999", "--key-file", goodKeyFile}},
		{"negative_status_wait", []string{"status", "job123", "--wait", "-1", "--key-file", goodKeyFile}},
		{"over_status_wait", []string{"status", "job123", "--wait", "60", "--key-file", goodKeyFile}},
		{"zero_answer_wait", []string{"answer", "job123", "--choice", "1", "--wait", "0", "--key-file", goodKeyFile}},
		{"negative_answer_choice", []string{"answer", "job123", "--choice", "-2", "--key-file", goodKeyFile}},
		{"zero_list_limit", []string{"list", "--limit", "0", "--key-file", goodKeyFile}},
		{"negative_recover_wait", []string{"recover", "job123", "--wait", "-5", "--key-file", goodKeyFile}},
		{"unknown_flag_parse_error", []string{"list", "--definitely-unknown-flag", "--key-file", goodKeyFile}},
	}
	for _, tc := range badFlagCases {
		c, _, eo := runCLI(tc.args...)
		if c != 2 {
			t.Fatalf("%s: expected exit 2, got %d stderr=%q", tc.name, c, eo)
		}
		assertValidErrJSON(tc.name, eo)
	}

	// 3. P1-5: 3xx HTTP redirect MUST be refused without forwarding Authorization header!
	trapHit := false
	trapSrv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		trapHit = true
		w.WriteHeader(http.StatusOK)
	}))
	defer trapSrv.Close()

	redirSrv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		http.Redirect(w, r, trapSrv.URL+"/steal", http.StatusFound)
	}))
	defer redirSrv.Close()

	code, _, errOut = runCLI("status", "job123", "--base-url", redirSrv.URL, "--key-file", goodKeyFile)
	if code != 1 {
		t.Fatalf("expected 3xx redirect rejected with exit 1, got %d stderr=%q", code, errOut)
	}
	assertValidErrJSON("redirect_rejected", errOut)
	if trapHit {
		t.Fatal("HTTP redirect was followed to trap server!")
	}
}

func TestServeCLIFail2BanFlagsAndSettingsFilePrecedence(t *testing.T) {
	t.Parallel()

	dir := t.TempDir()
	cfgPath := filepath.Join(dir, "settings.json")

	// 1. Unconfigured defaults remain unchanged.
	defOpts, code := parseServeOptions([]string{"--data-dir", dir, "--config", cfgPath})
	if code != 0 {
		t.Fatalf("expected parseServeOptions default exit 0, got %d", code)
	}
	if defOpts.Fail2BanWindow != 5*time.Minute ||
		defOpts.Fail2BanMaxFailures != 5 ||
		defOpts.Fail2BanBanDuration != 15*time.Minute ||
		defOpts.Fail2BanMaxEntries != 4096 ||
		defOpts.Fail2BanAuthMissingMaxFailures != 0 ||
		len(defOpts.Fail2BanTrustedCIDRs) != 2 {
		t.Fatalf("unexpected default fail2ban options: %+v", defOpts)
	}

	// 2. settings.json fail2ban section overrides defaults, and explicit CLI flags override settings.json.
	cfgJSON := `{
  "fail2ban": {
    "window": "2m",
    "max_failures": 3,
    "ban_duration": "10m",
    "max_entries": 1024,
    "trusted_cidrs": ["100.64.0.0/10"],
    "auth_missing_max_failures": 25
  }
}`
	if err := os.WriteFile(cfgPath, []byte(cfgJSON), 0o600); err != nil {
		t.Fatalf("write settings.json: %v", err)
	}

	fileOpts, code := parseServeOptions([]string{"--data-dir", dir, "--config", cfgPath})
	if code != 0 {
		t.Fatalf("expected parseServeOptions with settings.json exit 0, got %d", code)
	}
	if fileOpts.Fail2BanWindow != 2*time.Minute ||
		fileOpts.Fail2BanMaxFailures != 3 ||
		fileOpts.Fail2BanBanDuration != 10*time.Minute ||
		fileOpts.Fail2BanMaxEntries != 1024 ||
		fileOpts.Fail2BanAuthMissingMaxFailures != 25 ||
		len(fileOpts.Fail2BanTrustedCIDRs) != 3 ||
		fileOpts.Fail2BanTrustedCIDRs[2] != "100.64.0.0/10" {
		t.Fatalf("unexpected settings.json fail2ban options: %+v", fileOpts)
	}

	// CLI override (including overriding back to 5, which equals default!) beats settings.json.
	cliOpts, code := parseServeOptions([]string{
		"--data-dir", dir,
		"--config", cfgPath,
		"--fail2ban-window", "90s",
		"--fail2ban-max-failures", "5",
		"--fail2ban-ban-duration", "20m",
		"--fail2ban-max-entries", "2048",
		"--fail2ban-trusted-cidr", "fd7a:115c:a1e0::/48",
		"--fail2ban-auth-missing-max-failures", "0",
	})
	if code != 0 {
		t.Fatalf("expected parseServeOptions CLI override exit 0, got %d", code)
	}
	if cliOpts.Fail2BanWindow != 90*time.Second ||
		cliOpts.Fail2BanMaxFailures != 5 ||
		cliOpts.Fail2BanBanDuration != 20*time.Minute ||
		cliOpts.Fail2BanMaxEntries != 2048 ||
		cliOpts.Fail2BanAuthMissingMaxFailures != 0 ||
		len(cliOpts.Fail2BanTrustedCIDRs) != 3 ||
		cliOpts.Fail2BanTrustedCIDRs[2] != "fd7a:115c:a1e0::/48" {
		t.Fatalf("unexpected CLI override fail2ban options: %+v", cliOpts)
	}

	// Invalid CIDR or invalid threshold fails closed.
	if _, badCode := parseServeOptions([]string{"--data-dir", dir, "--fail2ban-trusted-cidr", "invalid-cidr"}); badCode == 0 {
		t.Fatal("expected invalid --fail2ban-trusted-cidr to exit non-zero")
	}
	if _, badCode := parseServeOptions([]string{"--data-dir", dir, "--fail2ban-max-failures", "0"}); badCode == 0 {
		t.Fatal("expected --fail2ban-max-failures 0 to exit non-zero")
	}
}
