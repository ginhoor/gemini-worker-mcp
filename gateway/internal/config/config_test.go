package config

import (
	"path/filepath"
	"testing"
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
