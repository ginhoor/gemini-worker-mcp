package keystore

import (
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"
)

func TestCreateAuthenticateRevokeRotateAndPermissions(t *testing.T) {
	t.Parallel()

	dir := t.TempDir()
	st := NewStore(dir)

	mediaQuota := 12
	minted, err := st.CreateKey(CreateOptions{
		KeyID:           "dev-mac",
		Label:           "Dev Mac",
		Scopes:          []string{"chat,images", "jobs:read,usage:read"},
		AllowedCIDRs:    []string{"127.0.0.1/32", "100.64.0.0/10"},
		RPMLimit:        30,
		DailyMediaQuota: &mediaQuota,
	})
	if err != nil {
		t.Fatalf("CreateKey failed: %v", err)
	}
	if !strings.HasPrefix(minted.APIKey, "gw_sk_dev-mac_") {
		t.Fatalf("unexpected api key prefix: %s", minted.APIKey)
	}

	// Verify 0600 permissions on api-keys.json and api-keys.lock, and zero plaintext secret on disk.
	for _, name := range []string{RegistryFileName, LockFileName} {
		info, err := os.Stat(filepath.Join(dir, name))
		if err != nil {
			t.Fatalf("stat %s: %v", name, err)
		}
		if perm := info.Mode().Perm(); perm != 0o600 {
			t.Fatalf("expected %s mode 0600, got %04o", name, perm)
		}
	}
	rawJSON, err := os.ReadFile(st.RegistryPath())
	if err != nil {
		t.Fatalf("read registry: %v", err)
	}
	if strings.Contains(string(rawJSON), minted.APIKey) {
		t.Fatal("plaintext API key leaked into api-keys.json")
	}

	reg, err := st.LoadCached()
	if err != nil {
		t.Fatalf("LoadCached failed: %v", err)
	}
	rec, err := Authenticate(minted.APIKey, reg, "127.0.0.1", time.Now())
	if err != nil {
		t.Fatalf("Authenticate loopback failed: %v", err)
	}
	if !rec.HasScope("images") || rec.HasScope("videos") {
		t.Fatalf("unexpected scope evaluation: images=%v videos=%v", rec.HasScope("images"), rec.HasScope("videos"))
	}
	if rec.DailyMediaQuota != 12 {
		t.Fatalf("expected daily_media_quota=12, got %d", rec.DailyMediaQuota)
	}

	// Tailnet CIDR succeeds, public IP fails with ErrIPNotAllowed.
	if _, err := Authenticate(minted.APIKey, reg, "100.88.1.5", time.Now()); err != nil {
		t.Fatalf("expected tailscale IP to pass CIDR check: %v", err)
	}
	if _, err := Authenticate(minted.APIKey, reg, "203.0.113.42", time.Now()); !errors.Is(err, ErrIPNotAllowed) {
		t.Fatalf("expected ErrIPNotAllowed for public IP, got %v", err)
	}

	// Rotate invalidates old secret and activates new secret.
	rotated, err := st.RotateKey("dev-mac", false)
	if err != nil {
		t.Fatalf("RotateKey failed: %v", err)
	}
	if rotated.APIKey == minted.APIKey {
		t.Fatal("rotated key must differ from original")
	}
	reg, err = st.LoadCached()
	if err != nil {
		t.Fatalf("LoadCached after rotate failed: %v", err)
	}
	if _, err := Authenticate(minted.APIKey, reg, "127.0.0.1", time.Now()); !errors.Is(err, ErrInvalidAPIKey) {
		t.Fatalf("expected old key rejected after rotation, got %v", err)
	}
	if _, err := Authenticate(rotated.APIKey, reg, "127.0.0.1", time.Now()); err != nil {
		t.Fatalf("expected rotated key accepted, got %v", err)
	}

	// Revoke invalidates rotated secret.
	if _, err := st.RevokeKey("dev-mac", time.Now()); err != nil {
		t.Fatalf("RevokeKey failed: %v", err)
	}
	reg, err = st.LoadCached()
	if err != nil {
		t.Fatalf("LoadCached after revoke failed: %v", err)
	}
	if _, err := Authenticate(rotated.APIKey, reg, "127.0.0.1", time.Now()); !errors.Is(err, ErrInvalidAPIKey) {
		t.Fatalf("expected revoked key rejected, got %v", err)
	}
}

func TestCorruptRegistryFailsClosedWithoutStaleFallback(t *testing.T) {
	t.Parallel()

	dir := t.TempDir()
	st := NewStore(dir)
	minted, err := st.CreateKey(CreateOptions{KeyID: "good1"})
	if err != nil {
		t.Fatalf("CreateKey: %v", err)
	}
	if _, err := st.LoadCached(); err != nil {
		t.Fatalf("initial LoadCached: %v", err)
	}

	// Corrupt api-keys.json -> LoadCached must fail closed and drop cache.
	if err := os.WriteFile(st.RegistryPath(), []byte("{corrupt json"), 0o600); err != nil {
		t.Fatalf("corrupt write: %v", err)
	}
	if _, err := st.LoadCached(); !errors.Is(err, ErrRegistryCorrupt) {
		t.Fatalf("expected ErrRegistryCorrupt on corrupt file, got %v", err)
	}
	if _, err := Authenticate(minted.APIKey, RegistryFile{}, "127.0.0.1", time.Now()); !errors.Is(err, ErrInvalidAPIKey) {
		t.Fatalf("expected empty registry auth failure, got %v", err)
	}
}

func TestP1LegacyRegistryCompatibility(t *testing.T) {
	t.Parallel()

	dir := t.TempDir()
	st := NewStore(dir)

	// Simulate a Phase 1 Swift-generated api-keys.json record with P1 scopes ("media") and omitted daily_media_quota.
	salt := "0123456789abcdef0123456789abcdef"
	secret := "SwiftCompatibleSecretToken_0123456789abcdef"
	digest := ComputeSecretDigest(salt, secret)

	legacyJSON := fmt.Sprintf(`{
  "version": 1,
  "keys": [
    {
      "key_id": "p1-key",
      "label": "Legacy P1 Key",
      "salt": %q,
      "secret_sha256": %q,
      "scopes": ["chat", "media", "jobs:read", "usage:read"],
      "allowed_cidrs": ["127.0.0.1/32"],
      "rpm_limit": 20,
      "max_concurrent_jobs": 3,
      "daily_job_quota": 200,
      "enabled": true,
      "created_at": 1767000000
    }
  ]
}`, salt, digest)

	if err := os.WriteFile(st.RegistryPath(), []byte(legacyJSON), 0o600); err != nil {
		t.Fatalf("write legacy json: %v", err)
	}
	reg, err := st.LoadCached()
	if err != nil {
		t.Fatalf("LoadCached legacy failed: %v", err)
	}
	rec, err := Authenticate("gw_sk_p1-key_"+secret, reg, "127.0.0.1", time.Now())
	if err != nil {
		t.Fatalf("Authenticate legacy key failed: %v", err)
	}
	if !rec.HasScope("images") || !rec.HasScope("videos") || !rec.HasScope("chat") {
		t.Fatal("expected legacy 'media' scope to grant both images and videos")
	}
	if rec.DailyMediaQuota != DefaultDailyMediaQuota {
		t.Fatalf("expected omitted daily_media_quota to default to %d, got %d", DefaultDailyMediaQuota, rec.DailyMediaQuota)
	}
}

func TestConcurrentFlockCreateNoLostUpdates(t *testing.T) {
	t.Parallel()

	dir := t.TempDir()
	st := NewStore(dir)

	const workers = 16
	var wg sync.WaitGroup
	errs := make(chan error, workers)
	for i := 0; i < workers; i++ {
		wg.Add(1)
		go func(idx int) {
			defer wg.Done()
			_, err := st.CreateKey(CreateOptions{
				KeyID: fmt.Sprintf("worker-%02d", idx),
				Label: fmt.Sprintf("Worker %d", idx),
			})
			if err != nil {
				errs <- err
			}
		}(i)
	}
	wg.Wait()
	close(errs)
	for err := range errs {
		t.Fatalf("concurrent CreateKey error: %v", err)
	}

	keys, err := st.ListKeys()
	if err != nil {
		t.Fatalf("ListKeys: %v", err)
	}
	if len(keys) != workers {
		t.Fatalf("lost update detected under flock: expected %d keys, got %d", workers, len(keys))
	}
}

func TestRequireCallbackPersistenceLegacyAndCorrupt(t *testing.T) {
	t.Parallel()

	dir := t.TempDir()
	st := NewStore(dir)

	// 1. Default key omits require_callback (false).
	kDefault, err := st.CreateKey(CreateOptions{
		KeyID:  "default-jobs",
		Scopes: []string{"jobs"},
	})
	if err != nil {
		t.Fatalf("CreateKey default: %v", err)
	}
	if kDefault.Record.RequireCallback {
		t.Fatal("expected default RequireCallback=false")
	}
	if summary := kDefault.Record.PublicSummary(); summary["require_callback"] != false {
		t.Fatalf("expected PublicSummary require_callback=false, got %#v", summary["require_callback"])
	}

	// 2. Policy key persists require_callback=true and survives reload.
	kGuard, err := st.CreateKey(CreateOptions{
		KeyID:           "guarded-jobs",
		Label:           "Guarded Jobs",
		Scopes:          []string{"jobs", "usage:read"},
		AllowedCIDRs:    []string{"127.0.0.1/32", "::1/128"},
		RequireCallback: true,
	})
	if err != nil {
		t.Fatalf("CreateKey guarded: %v", err)
	}
	if !kGuard.Record.RequireCallback {
		t.Fatal("expected guarded RequireCallback=true")
	}
	if summary := kGuard.Record.PublicSummary(); summary["require_callback"] != true {
		t.Fatalf("expected PublicSummary require_callback=true, got %#v", summary["require_callback"])
	}

	reg, err := st.LoadCached()
	if err != nil {
		t.Fatalf("LoadCached: %v", err)
	}
	recDefault, err := Authenticate(kDefault.APIKey, reg, "127.0.0.1", time.Now())
	if err != nil || recDefault.RequireCallback {
		t.Fatalf("expected default key RequireCallback=false on reload, got rec=%+v err=%v", recDefault, err)
	}
	recGuard, err := Authenticate(kGuard.APIKey, reg, "127.0.0.1", time.Now())
	if err != nil || !recGuard.RequireCallback {
		t.Fatalf("expected guarded key RequireCallback=true on reload, got rec=%+v err=%v", recGuard, err)
	}

	// 3. Explicit null require_callback is accepted and defaults to false.
	nullDir := t.TempDir()
	nullStore := NewStore(nullDir)
	salt := "0123456789abcdef0123456789abcdef"
	secret := "TestSecretValue_0123456789abcdef"
	digest := ComputeSecretDigest(salt, secret)
	nullJSON := fmt.Sprintf(`{
  "version": 1,
  "keys": [
    {
      "key_id": "null-policy",
      "label": "Null Policy",
      "salt": %q,
      "secret_sha256": %q,
      "scopes": ["jobs"],
      "allowed_cidrs": ["127.0.0.1/32"],
      "require_callback": null,
      "enabled": true,
      "created_at": 1767000000
    }
  ]
}`, salt, digest)
	if err := os.WriteFile(nullStore.RegistryPath(), []byte(nullJSON), 0o600); err != nil {
		t.Fatalf("write null-policy registry: %v", err)
	}
	nullReg, err := nullStore.LoadCached()
	if err != nil {
		t.Fatalf("expected null require_callback to load cleanly, got %v", err)
	}
	nullRec, err := Authenticate("gw_sk_null-policy_"+secret, nullReg, "127.0.0.1", time.Now())
	if err != nil || nullRec.RequireCallback {
		t.Fatalf("expected null require_callback to default to false, got rec=%+v err=%v", nullRec, err)
	}

	// 4. Invalid non-boolean require_callback ("yes" or integer 1) fails closed with ErrRegistryCorrupt.
	for _, tc := range []struct {
		name  string
		value string
	}{
		{"string_yes", `"yes"`},
		{"int_one", `1`},
	} {
		badDir := t.TempDir()
		badStore := NewStore(badDir)
		badJSON := fmt.Sprintf(`{
  "version": 1,
  "keys": [
    {
      "key_id": "bad-policy",
      "label": "Bad Policy",
      "salt": %q,
      "secret_sha256": %q,
      "scopes": ["jobs"],
      "allowed_cidrs": ["127.0.0.1/32"],
      "require_callback": %s,
      "enabled": true,
      "created_at": 1767000000
    }
  ]
}`, salt, digest, tc.value)
		if err := os.WriteFile(badStore.RegistryPath(), []byte(badJSON), 0o600); err != nil {
			t.Fatalf("%s: write bad registry: %v", tc.name, err)
		}
		if _, err := badStore.LoadCached(); !errors.Is(err, ErrRegistryCorrupt) {
			t.Fatalf("%s: expected ErrRegistryCorrupt for require_callback=%s, got %v", tc.name, tc.value, err)
		}
	}
}
