package security

import (
	"math"
	"sort"
	"strings"
	"sync"
	"time"
)

const (
	DefaultFail2BanWindow      = 5 * time.Minute
	DefaultFail2BanMaxFailures = 5
	DefaultFail2BanBanDuration = 15 * time.Minute
	DefaultFail2BanMaxEntries  = 4096
)

// DefaultFail2BanTrustedCIDRs defines the always-exempted loopback ranges (IPv4 127.0.0.0/8 and IPv6 ::1/128).
var DefaultFail2BanTrustedCIDRs = []string{
	"127.0.0.0/8",
	"::1/128",
}

// BanEntry represents one active IP ban in a status snapshot.
type BanEntry struct {
	IP               string `json:"ip"`
	ExpiresAt        int64  `json:"expires_at"`
	ExpiresAtISO     string `json:"expires_at_iso"`
	RemainingSeconds int64  `json:"remaining_seconds"`
}

// Fail2BanSnapshot captures current fail2ban parameters, active bans, and tracked entry counts.
type Fail2BanSnapshot struct {
	WindowSeconds      int64      `json:"window_seconds"`
	MaxFailures        int        `json:"max_failures"`
	BanDurationSeconds int64      `json:"ban_duration_seconds"`
	MaxEntries         int        `json:"max_entries"`
	TrustedCIDRs       []string   `json:"trusted_cidrs"`
	TrackedEntries     int        `json:"tracked_entries"`
	ActiveBansCount    int        `json:"active_bans_count"`
	ActiveBans         []BanEntry `json:"active_bans"`
}

// MergeFail2BanTrustedCIDRs validates extra CIDR entries via ValidateCIDR and appends them
// onto the default loopback ranges (127.0.0.0/8 and ::1/128) without duplicates.
func MergeFail2BanTrustedCIDRs(extra []string) ([]string, error) {
	out := make([]string, 0, len(DefaultFail2BanTrustedCIDRs)+len(extra))
	seen := make(map[string]struct{}, len(DefaultFail2BanTrustedCIDRs)+len(extra))
	for _, def := range DefaultFail2BanTrustedCIDRs {
		seen[def] = struct{}{}
		out = append(out, def)
	}
	for _, raw := range extra {
		for _, part := range strings.Split(raw, ",") {
			c := strings.TrimSpace(part)
			if c == "" {
				continue
			}
			if !ValidateCIDR(c) {
				return nil, &InvalidCIDRError{CIDR: c}
			}
			if _, dup := seen[c]; !dup {
				seen[c] = struct{}{}
				out = append(out, c)
			}
		}
	}
	return out, nil
}

// InvalidCIDRError indicates a malformed CIDR string in trusted_cidrs configuration.
type InvalidCIDRError struct {
	CIDR string
}

func (e *InvalidCIDRError) Error() string {
	return "invalid trusted CIDR \"" + e.CIDR + "\""
}

// IPFail2Ban tracks per-IP authentication failures with lazy expiry and a strict bounded capacity
// to prevent memory exhaustion DoS from spoofed or high-cardinality clients.
type IPFail2Ban struct {
	mu           sync.Mutex
	window       time.Duration
	maxFailures  int
	banDuration  time.Duration
	maxEntries   int
	trustedCIDRs []string
	failures     map[string][]time.Time
	bannedUntil  map[string]time.Time
	opsSincePrun int
	nowFn        func() time.Time
}

// NewIPFail2Ban creates an IPFail2Ban instance with P1/P2 defaults (5 failures in 5m => 15m ban, max 4096 entries)
// and exempts loopback (127.0.0.0/8, ::1) plus any additional valid trustedCIDRs.
func NewIPFail2Ban(window time.Duration, maxFailures int, banDuration time.Duration, maxEntries int, trustedCIDRs ...string) *IPFail2Ban {
	if window <= 0 {
		window = DefaultFail2BanWindow
	}
	if maxFailures <= 0 {
		maxFailures = DefaultFail2BanMaxFailures
	}
	if banDuration <= 0 {
		banDuration = DefaultFail2BanBanDuration
	}
	if maxEntries <= 0 {
		maxEntries = DefaultFail2BanMaxEntries
	}
	merged := make([]string, 0, len(DefaultFail2BanTrustedCIDRs)+len(trustedCIDRs))
	seen := make(map[string]struct{}, len(DefaultFail2BanTrustedCIDRs)+len(trustedCIDRs))
	for _, def := range DefaultFail2BanTrustedCIDRs {
		seen[def] = struct{}{}
		merged = append(merged, def)
	}
	for _, raw := range trustedCIDRs {
		for _, part := range strings.Split(raw, ",") {
			c := strings.TrimSpace(part)
			if c == "" || !ValidateCIDR(c) {
				continue
			}
			if _, dup := seen[c]; !dup {
				seen[c] = struct{}{}
				merged = append(merged, c)
			}
		}
	}
	return &IPFail2Ban{
		window:       window,
		maxFailures:  maxFailures,
		banDuration:  banDuration,
		maxEntries:   maxEntries,
		trustedCIDRs: merged,
		failures:     make(map[string][]time.Time),
		bannedUntil:  make(map[string]time.Time),
		nowFn:        time.Now,
	}
}

// SetClock overrides the time source (used in deterministic tests).
func (f *IPFail2Ban) SetClock(fn func() time.Time) {
	f.mu.Lock()
	defer f.mu.Unlock()
	if fn == nil {
		f.nowFn = time.Now
		return
	}
	f.nowFn = fn
}

// TrustedCIDRs returns a copy of the active trusted CIDR exemption list.
func (f *IPFail2Ban) TrustedCIDRs() []string {
	out := make([]string, len(f.trustedCIDRs))
	copy(out, f.trustedCIDRs)
	return out
}

// IsTrusted reports whether ip is exempted from fail2ban checks and failure counting.
func (f *IPFail2Ban) IsTrusted(ip string) bool {
	if IsLoopbackIP(ip) {
		return true
	}
	for _, cidr := range f.trustedCIDRs {
		if IPMatchesCIDR(ip, cidr) {
			return true
		}
	}
	return false
}

// TrackedEntries returns total tracked IP entries across failure windows and active bans.
func (f *IPFail2Ban) TrackedEntries() int {
	f.mu.Lock()
	defer f.mu.Unlock()
	return len(f.failures) + len(f.bannedUntil)
}

// IsBanned returns true when ip is currently banned (exempting trusted CIDRs).
func (f *IPFail2Ban) IsBanned(ip string) bool {
	ip = NormalizeIP(ip)
	if f.IsTrusted(ip) {
		return false
	}
	f.mu.Lock()
	defer f.mu.Unlock()
	now := f.nowFn()
	f.opsSincePrun++
	if f.opsSincePrun >= 64 || len(f.failures)+len(f.bannedUntil) > f.maxEntries {
		f.pruneLocked(now)
	}
	until, ok := f.bannedUntil[ip]
	if !ok {
		return false
	}
	if !now.Before(until) {
		delete(f.bannedUntil, ip)
		return false
	}
	return true
}

// RecordFailure records an authentication failure for ip and returns true if the IP is now banned.
// Trusted CIDRs completely skip failure counting and always return false.
func (f *IPFail2Ban) RecordFailure(ip string) bool {
	ip = NormalizeIP(ip)
	if f.IsTrusted(ip) {
		return false
	}
	f.mu.Lock()
	defer f.mu.Unlock()
	now := f.nowFn()
	f.opsSincePrun++

	if until, ok := f.bannedUntil[ip]; ok {
		if now.Before(until) {
			return true
		}
		delete(f.bannedUntil, ip)
	}

	if f.opsSincePrun >= 64 || len(f.failures)+len(f.bannedUntil) >= f.maxEntries {
		f.pruneLocked(now)
	}

	cutoff := now.Add(-f.window)
	prev := f.failures[ip]
	recent := prev[:0]
	for _, ts := range prev {
		if ts.After(cutoff) {
			recent = append(recent, ts)
		}
	}
	recent = append(recent, now)

	if len(recent) >= f.maxFailures {
		delete(f.failures, ip)
		f.bannedUntil[ip] = now.Add(f.banDuration)
		f.enforceCapLocked()
		return true
	}

	f.failures[ip] = recent
	f.enforceCapLocked()
	return false
}

// Ban immediately places a non-trusted IP into active ban for banDuration.
func (f *IPFail2Ban) Ban(ip string) bool {
	ip = NormalizeIP(ip)
	if f.IsTrusted(ip) {
		return false
	}
	f.mu.Lock()
	defer f.mu.Unlock()
	now := f.nowFn()
	f.opsSincePrun++
	if f.opsSincePrun >= 64 || len(f.failures)+len(f.bannedUntil) >= f.maxEntries {
		f.pruneLocked(now)
	}
	delete(f.failures, ip)
	f.bannedUntil[ip] = now.Add(f.banDuration)
	f.enforceCapLocked()
	return true
}

// Unban clears any active ban and in-window failure history for ip, returning true if an active ban was removed.
func (f *IPFail2Ban) Unban(ip string) bool {
	ip = NormalizeIP(ip)
	f.mu.Lock()
	defer f.mu.Unlock()
	now := f.nowFn()
	wasBanned := false
	if until, ok := f.bannedUntil[ip]; ok {
		if now.Before(until) {
			wasBanned = true
		}
		delete(f.bannedUntil, ip)
	}
	delete(f.failures, ip)
	return wasBanned
}

// Snapshot prunes expired entries and returns a deterministic read-only status snapshot.
func (f *IPFail2Ban) Snapshot() Fail2BanSnapshot {
	f.mu.Lock()
	defer f.mu.Unlock()
	now := f.nowFn()
	f.pruneLocked(now)

	bans := make([]BanEntry, 0, len(f.bannedUntil))
	for ip, until := range f.bannedUntil {
		if !now.Before(until) {
			continue
		}
		rem := int64(math.Ceil(until.Sub(now).Seconds()))
		if rem < 0 {
			rem = 0
		}
		bans = append(bans, BanEntry{
			IP:               ip,
			ExpiresAt:        until.Unix(),
			ExpiresAtISO:     until.UTC().Format(time.RFC3339),
			RemainingSeconds: rem,
		})
	}
	sort.Slice(bans, func(i, j int) bool {
		if bans[i].ExpiresAt != bans[j].ExpiresAt {
			return bans[i].ExpiresAt < bans[j].ExpiresAt
		}
		return bans[i].IP < bans[j].IP
	})

	return Fail2BanSnapshot{
		WindowSeconds:      int64(f.window / time.Second),
		MaxFailures:        f.maxFailures,
		BanDurationSeconds: int64(f.banDuration / time.Second),
		MaxEntries:         f.maxEntries,
		TrustedCIDRs:       f.TrustedCIDRs(),
		TrackedEntries:     len(f.failures) + len(f.bannedUntil),
		ActiveBansCount:    len(bans),
		ActiveBans:         bans,
	}
}

func (f *IPFail2Ban) pruneLocked(now time.Time) {
	f.opsSincePrun = 0
	for ip, until := range f.bannedUntil {
		if !now.Before(until) {
			delete(f.bannedUntil, ip)
		}
	}
	cutoff := now.Add(-f.window)
	for ip, stamps := range f.failures {
		kept := stamps[:0]
		for _, ts := range stamps {
			if ts.After(cutoff) {
				kept = append(kept, ts)
			}
		}
		if len(kept) == 0 {
			delete(f.failures, ip)
		} else {
			f.failures[ip] = kept
		}
	}
	f.enforceCapLocked()
}

func (f *IPFail2Ban) enforceCapLocked() {
	total := len(f.failures) + len(f.bannedUntil)
	if total <= f.maxEntries {
		return
	}
	overflow := total - f.maxEntries

	// Evict oldest unbanned failure entries first so active bans stay sticky under flood.
	if overflow > 0 && len(f.failures) > 0 {
		type item struct {
			ip   string
			last time.Time
		}
		list := make([]item, 0, len(f.failures))
		for ip, stamps := range f.failures {
			var last time.Time
			if len(stamps) > 0 {
				last = stamps[len(stamps)-1]
			}
			list = append(list, item{ip: ip, last: last})
		}
		sort.Slice(list, func(i, j int) bool {
			return list[i].last.Before(list[j].last)
		})
		evict := overflow
		if evict > len(list) {
			evict = len(list)
		}
		for i := 0; i < evict; i++ {
			delete(f.failures, list[i].ip)
		}
		overflow -= evict
	}

	// If active bans alone exceed maxEntries, evict soonest-expiring bans.
	if overflow > 0 && len(f.bannedUntil) > 0 {
		type item struct {
			ip    string
			until time.Time
		}
		list := make([]item, 0, len(f.bannedUntil))
		for ip, until := range f.bannedUntil {
			list = append(list, item{ip: ip, until: until})
		}
		sort.Slice(list, func(i, j int) bool {
			return list[i].until.Before(list[j].until)
		})
		evict := overflow
		if evict > len(list) {
			evict = len(list)
		}
		for i := 0; i < evict; i++ {
			delete(f.bannedUntil, list[i].ip)
		}
	}
}
