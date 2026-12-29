package main

import (
	"testing"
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
	if code := run([]string{"key", "create", "--data-dir", dir, "--key-id", "cli-test", "--scopes", "chat,images,jobs:read"}); code != 0 {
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
