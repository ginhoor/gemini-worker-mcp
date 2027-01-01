package config

import (
	"os"
	"path/filepath"
	"reflect"
	"testing"
	"time"

	"github.com/ginhoor/gemini-worker-mcp/gateway/internal/security"
)

func TestValidateAndNormalizeLoopbackEnforcement(t *testing.T) {
	t.Parallel()

	allowed := []struct {
		in   string
		want string
	}{
		{"127.0.0.1", "127.0.0.1"},
		{"localhost", "127.0.0.1"},
		{" LOCALHOST ", "127.0.0.1"},
		{"::1", "::1"},
		{"[::1]", "::1"},
		{"::ffff:127.0.0.1", "127.0.0.1"},
	}
	for _, tc := range allowed {
		opts := DefaultOptions()
		opts.Host = tc.in
		if err := opts.ValidateAndNormalize(); err != nil {
			t.Fatalf("expected loopback host %q to succeed, got error: %v", tc.in, err)
		}
		if opts.Host != tc.want {
			t.Fatalf("host %q normalized to %q, want %q", tc.in, opts.Host, tc.want)
		}
	}

	rejected := []string{
		"0.0.0.0",
		"::",
		"[::]",
		"192.168.1.10",
		"10.0.0.5",
		"100.64.0.1",
		"127.0.0.2",
		"example.com",
		"::ffff:0.0.0.0",
	}
	for _, host := range rejected {
		opts := DefaultOptions()
		opts.Host = host
		if err := opts.ValidateAndNormalize(); err == nil {
			t.Fatalf("expected non-loopback host %q to be rejected", host)
		}
	}
}

func TestValidateTailscaleAndRawCLIArgsRejectFunnel(t *testing.T) {
	t.Parallel()

	badArgSets := [][]string{
		{"--tailscale", "funnel"},
		{"--tailscale=funnel"},
		{"--tailscale", "FUNNEL"},
		{"-tailscale", "funnel"},
		{"-tailscale=funnel"},
		{"--funnel"},
		{"--funnel=true"},
		{"-funnel"},
		{"-funnel=true"},
		{"--allow-remote-bind"},
		{"--allow-remote-bind=true"},
		{"-allow-remote-bind"},
		{"-allow-remote-bind=true"},
		{"--tailscale", "public"},
		{"--tailscale"},
		{"-tailscale"},
	}
	for _, args := range badArgSets {
		if err := ValidateRawCLIArgs(args); err == nil {
			t.Fatalf("expected args %v to fail closed", args)
		}
	}

	goodArgSets := [][]string{
		{"--host", "127.0.0.1", "--port", "18489"},
		{"--tailscale", "serve", "--trust-proxy"},
		{"--tailscale=off"},
	}
	for _, args := range goodArgSets {
		if err := ValidateRawCLIArgs(args); err != nil {
			t.Fatalf("expected args %v to pass, got error: %v", args, err)
		}
	}

	opts := DefaultOptions()
	opts.TailscaleMode = "funnel"
	if err := opts.ValidateAndNormalize(); err == nil {
		t.Fatal("expected TailscaleMode=funnel to be rejected")
	}

	opts = DefaultOptions()
	opts.TailscaleMode = "serve"
	if err := opts.ValidateAndNormalize(); err != nil {
		t.Fatalf("expected TailscaleMode=serve to succeed, got: %v", err)
	}
}

func TestValidateAndNormalizeAbsolutePaths(t *testing.T) {
	t.Parallel()

	opts := DefaultOptions()
	opts.DataDir = "./rel-runtime-data"
	opts.ConfigPath = "./rel-runtime-data/settings.json"
	opts.FlowHomeDir = "./rel-flow-home"
	opts.FlowSocketPath = "./rel-flow-home/worker.sock"
	opts.FlowBinPath = "./bin/google-flow-mcp"

	if err := opts.ValidateAndNormalize(); err != nil {
		t.Fatalf("ValidateAndNormalize failed: %v", err)
	}
	for name, val := range map[string]string{
		"DataDir":        opts.DataDir,
		"ConfigPath":     opts.ConfigPath,
		"FlowHomeDir":    opts.FlowHomeDir,
		"FlowSocketPath": opts.FlowSocketPath,
		"FlowBinPath":    opts.FlowBinPath,
	} {
		if !filepath.IsAbs(val) {
			t.Fatalf("expected %s to be normalized to an absolute path, got %q", name, val)
		}
	}
}

func TestFail2BanConfigDefaultsOverridesAndValidation(t *testing.T) {
	t.Parallel()

	// 1. Unconfigured defaults match historical constants + loopback trusted CIDRs.
	dir := t.TempDir()
	opts := DefaultOptions()
	opts.DataDir = dir
	opts.ConfigPath = filepath.Join(dir, "settings.json")
	if err := opts.ValidateAndNormalize(); err != nil {
		t.Fatalf("default ValidateAndNormalize failed: %v", err)
	}
	if opts.Fail2BanWindow != security.DefaultFail2BanWindow ||
		opts.Fail2BanMaxFailures != security.DefaultFail2BanMaxFailures ||
		opts.Fail2BanBanDuration != security.DefaultFail2BanBanDuration ||
		opts.Fail2BanMaxEntries != security.DefaultFail2BanMaxEntries ||
		opts.Fail2BanAuthMissingMaxFailures != 0 ||
		!reflect.DeepEqual(opts.Fail2BanTrustedCIDRs, []string{"127.0.0.0/8", "::1/128"}) {
		t.Fatalf("unexpected default fail2ban config: %+v", opts)
	}

	// 2. settings.json overrides window/max_failures/ban_duration/max_entries/trusted_cidrs (appending onto loopback).
	cfgFile := filepath.Join(dir, "settings.json")
	if err := os.WriteFile(cfgFile, []byte(`{
  "fail2ban": {
    "window": "3m",
    "max_failures": 8,
    "ban_duration": "30m",
    "max_entries": 2048,
    "trusted_cidrs": ["100.64.0.0/10", "fd7a:115c:a1e0::/48"],
    "auth_missing_max_failures": 40
  }
}`), 0o600); err != nil {
		t.Fatalf("write settings.json: %v", err)
	}
	optsFromFile := DefaultOptions()
	optsFromFile.DataDir = dir
	optsFromFile.ConfigPath = cfgFile
	if err := optsFromFile.ValidateAndNormalize(); err != nil {
		t.Fatalf("settings.json ValidateAndNormalize failed: %v", err)
	}
	if optsFromFile.Fail2BanWindow != 3*time.Minute ||
		optsFromFile.Fail2BanMaxFailures != 8 ||
		optsFromFile.Fail2BanBanDuration != 30*time.Minute ||
		optsFromFile.Fail2BanMaxEntries != 2048 ||
		optsFromFile.Fail2BanAuthMissingMaxFailures != 40 ||
		!reflect.DeepEqual(optsFromFile.Fail2BanTrustedCIDRs, []string{"127.0.0.0/8", "::1/128", "100.64.0.0/10", "fd7a:115c:a1e0::/48"}) {
		t.Fatalf("unexpected settings.json fail2ban config: %+v", optsFromFile)
	}

	// 3. Invalid trusted_cidrs or negative values fail closed.
	badCIDR := DefaultOptions()
	badCIDR.DataDir = t.TempDir()
	badCIDR.Fail2BanTrustedCIDRs = []string{"100.64.0.1"} // missing prefix /mask
	if err := badCIDR.ValidateAndNormalize(); err == nil {
		t.Fatal("expected bare IP without CIDR prefix to fail closed")
	}

	badFileDir := t.TempDir()
	badFile := filepath.Join(badFileDir, "settings.json")
	_ = os.WriteFile(badFile, []byte(`{"fail2ban":{"max_failures":0}}`), 0o600)
	badFileOpts := DefaultOptions()
	badFileOpts.DataDir = badFileDir
	badFileOpts.ConfigPath = badFile
	if err := badFileOpts.ValidateAndNormalize(); err == nil {
		t.Fatal("expected fail2ban.max_failures=0 in settings.json to fail closed")
	}
}
