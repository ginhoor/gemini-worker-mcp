package security

import (
	"sort"
	"sync"
	"time"
)

const (
	DefaultFail2BanWindow      = 5 * time.Minute
	DefaultFail2BanMaxFailures = 5
	DefaultFail2BanBanDuration = 15 * time.Minute
	DefaultFail2BanMaxEntries  = 4096
)

// IPFail2Ban tracks per-IP authentication failures with lazy expiry and a strict bounded capacity
// to prevent memory exhaustion DoS from spoofed or high-cardinality clients.
type IPFail2Ban struct {
	mu           sync.Mutex
	window       time.Duration
	maxFailures  int
	banDuration  time.Duration
	maxEntries   int
	failures     map[string][]time.Time
	bannedUntil  map[string]time.Time
	opsSincePrun int
	nowFn        func() time.Time
}

// NewIPFail2Ban creates an IPFail2Ban instance with P1/P2 defaults (5 failures in 5m => 15m ban, max 4096 entries).
func NewIPFail2Ban(window time.Duration, maxFailures int, banDuration time.Duration, maxEntries int) *IPFail2Ban {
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
	return &IPFail2Ban{
		window:      window,
		maxFailures: maxFailures,
		banDuration: banDuration,
		maxEntries:  maxEntries,
		failures:    make(map[string][]time.Time),
		bannedUntil: make(map[string]time.Time),
		nowFn:       time.Now,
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

// TrackedEntries returns total tracked IP entries across failure windows and active bans.
func (f *IPFail2Ban) TrackedEntries() int {
	f.mu.Lock()
	defer f.mu.Unlock()
	return len(f.failures) + len(f.bannedUntil)
}

// IsBanned returns true when ip is currently banned.
func (f *IPFail2Ban) IsBanned(ip string) bool {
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
func (f *IPFail2Ban) RecordFailure(ip string) bool {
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
