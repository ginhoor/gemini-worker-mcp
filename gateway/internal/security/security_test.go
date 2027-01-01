package security

import (
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

func TestResolveClientIPAndXFFAntiSpoofing(t *testing.T) {
	t.Parallel()

	// Default trustProxy=false ignores all XFF headers.
	got := ResolveClientIP("127.0.0.1:54321", []string{"203.0.113.5, 100.64.0.10"}, false)
	if got != "127.0.0.1" {
		t.Fatalf("expected XFF ignored when trustProxy=false, got %q", got)
	}

	// trustProxy=true with non-loopback peer still ignores XFF.
	got = ResolveClientIP("192.168.1.50:54321", []string{"100.64.0.10"}, true)
	if got != "192.168.1.50" {
		t.Fatalf("expected XFF ignored for non-loopback peer, got %q", got)
	}

	// trustProxy=true with loopback peer merges multiple XFF headers and takes rightmost valid IP.
	got = ResolveClientIP("127.0.0.1:54321", []string{"198.51.100.1, 203.0.113.9", "100.64.12.34"}, true)
	if got != "100.64.12.34" {
		t.Fatalf("expected rightmost merged XFF IP 100.64.12.34, got %q", got)
	}

	// IPv6 loopback peer works with IPv6 rightmost XFF.
	got = ResolveClientIP("[::1]:54321", []string{"198.51.100.2, fd7a:115c:a1e0::12"}, true)
	if got != "fd7a:115c:a1e0::12" {
		t.Fatalf("expected IPv6 rightmost XFF, got %q", got)
	}

	// Malformed rightmost token under trustProxy fails closed with non-IP sentinel (never falls back to 127.0.0.1).
	got = ResolveClientIP("127.0.0.1:54321", []string{"100.64.12.34, not-an-ip"}, true)
	if got != InvalidProxyClientIP {
		t.Fatalf("expected fail-closed sentinel %q on malformed rightmost XFF, got %q", InvalidProxyClientIP, got)
	}
	if IPMatchesCIDR(got, "127.0.0.1/32") || IPMatchesCIDR(got, "100.64.0.0/10") || IPMatchesCIDR(got, "::1/128") {
		t.Fatalf("expected sentinel %q to fail all CIDR allowlists", got)
	}
}

func TestCIDRMatching(t *testing.T) {
	t.Parallel()

	if !ValidateCIDR("127.0.0.1/32") || !ValidateCIDR("100.64.0.0/10") || !ValidateCIDR("fd7a:115c:a1e0::/48") {
		t.Fatal("expected valid CIDRs to pass")
	}
	if ValidateCIDR("127.0.0.1") || ValidateCIDR("100.64.0.0/33") || ValidateCIDR("invalid") {
		t.Fatal("expected invalid CIDRs to fail")
	}
	if !IPMatchesCIDR("100.100.1.2", "100.64.0.0/10") {
		t.Fatal("expected Tailscale CGNAT IP to match 100.64.0.0/10")
	}
	if IPMatchesCIDR("203.0.113.5", "100.64.0.0/10") {
		t.Fatal("expected public IP not to match 100.64.0.0/10")
	}
	if IPMatchesCIDR("127.0.0.1", "::1/128") {
		t.Fatal("expected IPv4 not to match IPv6 CIDR")
	}
	if !IPMatchesCIDR("::ffff:127.0.0.1", "127.0.0.1/32") {
		t.Fatal("expected IPv4-mapped loopback to match 127.0.0.1/32")
	}
}

func TestIPFail2BanExpiryAndCap4096(t *testing.T) {
	t.Parallel()

	now := time.Date(2026, 12, 29, 12, 0, 0, 0, time.UTC)
	f := NewIPFail2Ban(5*time.Minute, 5, 15*time.Minute, DefaultFail2BanMaxEntries)
	f.SetClock(func() time.Time { return now })

	ip := "100.64.0.99"
	for i := 0; i < 4; i++ {
		if banned := f.RecordFailure(ip); banned {
			t.Fatalf("unexpected ban on failure #%d", i+1)
		}
	}
	if banned := f.RecordFailure(ip); !banned {
		t.Fatal("expected ban on failure #5")
	}
	if !f.IsBanned(ip) {
		t.Fatal("expected IP to be banned")
	}

	// Advance past ban duration -> lazily unbanned.
	now = now.Add(15*time.Minute + time.Second)
	if f.IsBanned(ip) {
		t.Fatal("expected IP ban to expire after 15 minutes")
	}

	// Flood > 5000 unique IPs -> strict cap <= 4096 enforced at all times.
	for i := 0; i < 5200; i++ {
		fakeIP := fmt.Sprintf("10.%d.%d.%d", (i>>16)&255, (i>>8)&255, i&255)
		f.RecordFailure(fakeIP)
		if count := f.TrackedEntries(); count > DefaultFail2BanMaxEntries {
			t.Fatalf("tracked entries %d exceeded strict cap %d", count, DefaultFail2BanMaxEntries)
		}
	}
	if f.TrackedEntries() != DefaultFail2BanMaxEntries {
		t.Fatalf("expected tracked entries to saturate at %d, got %d", DefaultFail2BanMaxEntries, f.TrackedEntries())
	}

	// Advance past failure window -> lazy cleanup reclaims stale entries.
	now = now.Add(6 * time.Minute)
	f.RecordFailure("100.64.0.1")
	if count := f.TrackedEntries(); count != 1 {
		t.Fatalf("expected stale failure entries pruned to 1, got %d", count)
	}
}

func TestIPFail2BanTrustedCIDRExemptionSnapshotAndUnban(t *testing.T) {
	t.Parallel()

	now := time.Date(2027, 1, 1, 9, 54, 0, 0, time.UTC)
	f := NewIPFail2Ban(5*time.Minute, 5, 15*time.Minute, DefaultFail2BanMaxEntries, "100.64.0.0/10")
	f.SetClock(func() time.Time { return now })

	// Loopback (127.0.0.0/8 + ::1) and configured Tailscale CIDR (100.64.0.0/10) must be exempted completely.
	exemptIPs := []string{
		"127.0.0.1",
		"127.0.0.2",
		"127.255.255.254",
		"::1",
		"[::1]",
		"::ffff:127.0.0.1",
		"::ffff:127.0.1.9",
		"100.64.12.34",
		"100.127.255.1",
	}
	for _, ip := range exemptIPs {
		for i := 0; i < 10; i++ {
			if f.RecordFailure(ip) {
				t.Fatalf("exempt IP %q must never be banned on failure #%d", ip, i+1)
			}
		}
		if f.IsBanned(ip) {
			t.Fatalf("exempt IP %q must never report IsBanned=true", ip)
		}
	}
	if f.TrackedEntries() != 0 {
		t.Fatalf("exempt IPs must not consume fail2ban entries, got tracked=%d", f.TrackedEntries())
	}

	// Non-exempt IP gets banned after 5 failures, appears in Snapshot, and Unban clears it immediately.
	untrusted := "203.0.113.42"
	for i := 0; i < 5; i++ {
		banned := f.RecordFailure(untrusted)
		if i < 4 && banned {
			t.Fatalf("unexpected early ban at #%d", i+1)
		}
		if i == 4 && !banned {
			t.Fatal("expected ban on 5th failure")
		}
	}
	snap := f.Snapshot()
	if snap.ActiveBansCount != 1 || snap.TrackedEntries != 1 || len(snap.ActiveBans) != 1 {
		t.Fatalf("expected 1 active ban in snapshot, got %+v", snap)
	}
	if snap.ActiveBans[0].IP != untrusted || snap.ActiveBans[0].RemainingSeconds != 900 || snap.ActiveBans[0].ExpiresAt != now.Add(15*time.Minute).Unix() {
		t.Fatalf("unexpected active ban entry: %+v", snap.ActiveBans[0])
	}

	if !f.Unban(untrusted) {
		t.Fatal("expected Unban to report true for active ban")
	}
	if f.IsBanned(untrusted) || f.TrackedEntries() != 0 {
		t.Fatalf("expected unbanned IP cleared, isBanned=%v tracked=%d", f.IsBanned(untrusted), f.TrackedEntries())
	}
	if f.Unban(untrusted) {
		t.Fatal("expected second Unban on already unbanned IP to report false")
	}

	// MergeFail2BanTrustedCIDRs rejects malformed CIDRs via ValidateCIDR.
	if _, err := MergeFail2BanTrustedCIDRs([]string{"not-a-cidr"}); err == nil {
		t.Fatal("expected MergeFail2BanTrustedCIDRs to reject invalid CIDR")
	}
	merged, err := MergeFail2BanTrustedCIDRs([]string{"100.64.0.0/10, 127.0.0.0/8", "fd7a:115c:a1e0::/48"})
	if err != nil {
		t.Fatalf("MergeFail2BanTrustedCIDRs failed: %v", err)
	}
	if len(merged) != 4 || merged[0] != "127.0.0.0/8" || merged[1] != "::1/128" {
		t.Fatalf("unexpected merged trusted CIDRs: %v", merged)
	}
}

func TestRedactorAndDirectiveGuard(t *testing.T) {
	t.Parallel()

	// Test gw_sk_, _gw_sk_ prefix, and trailing '-' variants.
	keyCases := []string{
		"leak gw_sk_k01_abcdefghijklmnopqrstuvwxyz012345 here",
		"prefix _gw_sk_k01_abcdefghijklmnopqrstuvwxyz012345- trailing dash",
		"trailing dash gw_sk_dev1_abcDEF0123456789-_xyz-",
		"Authorization: Bearer gw_sk_k01_0123456789abcdef0123456789",
	}
	for _, sample := range keyCases {
		redacted := SanitizeText(sample)
		if strings.Contains(redacted, "gw_sk_") || strings.Contains(redacted, "012345") {
			t.Fatalf("failed to redact key in %q -> %q", sample, redacted)
		}
		if _, blocked := DetectBlockedOutboundSecret(sample); !blocked {
			t.Fatalf("expected DetectBlockedOutboundSecret to block %q", sample)
		}
	}

	// Test spaced macOS absolute paths, emails, cookies, OAuth tokens, and stack traces.
	pathSample := "failed opening /Users/example/Library/Application Support/Gemini Worker/queue.sqlite and /Applications/Gemini Worker.app/Contents/MacOS/GeminiWorker for user@example.com Cookie: sid=abc ya29.a0AfH6SMabcdef123456\n    at submit (/Users/example/ipc.mjs:12:3)"
	sanitizedPath := SanitizeText(pathSample)
	if strings.Contains(sanitizedPath, "/Users/") ||
		strings.Contains(sanitizedPath, "Application Support") ||
		strings.Contains(sanitizedPath, "Gemini Worker.app") ||
		strings.Contains(sanitizedPath, "queue.sqlite") ||
		strings.Contains(sanitizedPath, "user@example.com") ||
		strings.Contains(sanitizedPath, "sid=abc") ||
		strings.Contains(sanitizedPath, "ya29.a0") ||
		strings.Contains(sanitizedPath, "ipc.mjs:12") {
		t.Fatalf("failed to redact sensitive paths/tokens/emails/stack: %q", sanitizedPath)
	}

	// Test # gemini-worker:run case & whitespace variants.
	directives := []string{
		"# gemini-worker:run",
		"  #   GEMINI-WORKER : RUN  ",
		"#\tgemini-worker:run\necho hi",
		"# Gemini-AX:Run",
		"# gemini-worker:end",
	}
	for _, d := range directives {
		if _, bad := DetectForbiddenDirective(d); !bad {
			t.Fatalf("expected forbidden directive detection for %q", d)
		}
	}
	if _, bad := DetectForbiddenDirective("Explain how gemini works in production"); bad {
		t.Fatal("false positive on benign prompt")
	}
}

func TestRedactorAuthSchemesAndQueryParamParity(t *testing.T) {
	t.Parallel()

	cases := []struct {
		name   string
		input  string
		secret string
	}{
		{"auth_basic", "Authorization: Basic dXNlcjpzZWNyZXRwYXNz", "dXNlcjpzZWNyZXRwYXNz"},
		{"auth_digest", "authorization: Digest username_secret_nonce", "username_secret_nonce"},
		{"auth_token", "Authorization: Token ghp_supersecretvalue12345", "ghp_supersecretvalue12345"},
		{"auth_raw", "Authorization: rawsecretval999", "rawsecretval999"},
		{"query_api_key", "https://example.test/v1?api_key=sk_live_secret123&ok=1", "sk_live_secret123"},
		{"query_apikey", "https://example.test/v1?apikey=mysecretapikey456", "mysecretapikey456"},
		{"query_refresh_token", "https://example.test/cb?refresh_token=rt_secret_789&state=ok", "rt_secret_789"},
		{"query_id_token", "https://example.test/cb?id_token=eyJhbGciOiJSUzI1NiJ9.secret", "eyJhbGciOiJSUzI1NiJ9"},
		{"query_client_secret", "https://example.test/oauth?client_secret=cs_topsecret_xyz", "cs_topsecret_xyz"},
	}
	for _, tc := range cases {
		got := SanitizeText(tc.input)
		if strings.Contains(got, tc.secret) {
			t.Fatalf("%s: failed to redact %q from %q -> %q", tc.name, tc.secret, tc.input, got)
		}
	}
}

func TestAuditLoggerPermissionsControlCharsAndRotation(t *testing.T) {
	t.Parallel()

	dir := t.TempDir()
	logger := NewAuditLogger(dir, 256)
	logger.Log("auth_failed ip=127.0.0.1\r\nFAKE_LOG_LINE\x1b[31m key=_gw_sk_k01_abcdef0123456789xyz- path=/Users/demo/Library/Application Support/Gemini Worker/api-keys.json img=data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAAAEAAAAB")

	logPath := filepath.Join(dir, "api-gateway.log")
	info, err := os.Stat(logPath)
	if err != nil {
		t.Fatalf("stat audit log: %v", err)
	}
	if perm := info.Mode().Perm(); perm != 0o600 {
		t.Fatalf("expected audit log mode 0600, got %04o", perm)
	}
	raw, err := os.ReadFile(logPath)
	if err != nil {
		t.Fatalf("read audit log: %v", err)
	}
	text := string(raw)
	if strings.Count(text, "\n") != 1 {
		t.Fatalf("control-char injection produced multiple lines: %q", text)
	}
	if strings.Contains(text, "\x1b") || strings.Contains(text, "\r") {
		t.Fatalf("audit log retained control chars: %q", text)
	}
	if strings.Contains(text, "gw_sk_") || strings.Contains(text, "Application Support") || strings.Contains(text, "iVBORw0K") {
		t.Fatalf("audit log leaked sensitive content: %q", text)
	}

	// Trigger rotation.
	for i := 0; i < 6; i++ {
		logger.Log("event=%d payload=0123456789abcdef0123456789abcdef0123456789abcdef", i)
	}
	backupPath := filepath.Join(dir, "api-gateway.log.1")
	bInfo, err := os.Stat(backupPath)
	if err != nil {
		t.Fatalf("expected rotated backup log at %s: %v", backupPath, err)
	}
	if perm := bInfo.Mode().Perm(); perm != 0o600 {
		t.Fatalf("expected rotated backup mode 0600, got %04o", perm)
	}
}
