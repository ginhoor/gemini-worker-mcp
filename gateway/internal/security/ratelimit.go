package security

import (
	"math"
	"sync"
	"time"
)

// RateLimiter implements a thread-safe per-key sliding-window RPM rate limiter.
type RateLimiter struct {
	mu     sync.Mutex
	window time.Duration
	hits   map[string][]time.Time
	nowFn  func() time.Time
}

// NewRateLimiter creates a sliding-window rate limiter (default 60s window).
func NewRateLimiter(window time.Duration) *RateLimiter {
	if window <= 0 {
		window = 60 * time.Second
	}
	return &RateLimiter{
		window: window,
		hits:   make(map[string][]time.Time),
		nowFn:  time.Now,
	}
}

// SetClock overrides the clock for deterministic testing.
func (r *RateLimiter) SetClock(fn func() time.Time) {
	r.mu.Lock()
	defer r.mu.Unlock()
	if fn == nil {
		r.nowFn = time.Now
		return
	}
	r.nowFn = fn
}

// CheckAndConsume evaluates and consumes one request slot for keyID.
func (r *RateLimiter) CheckAndConsume(keyID string, rpmLimit int) (allowed bool, retryAfterSec int, remaining int) {
	if rpmLimit <= 0 {
		return true, 0, math.MaxInt
	}
	r.mu.Lock()
	defer r.mu.Unlock()

	now := r.nowFn()
	cutoff := now.Add(-r.window)
	prev := r.hits[keyID]
	recent := prev[:0]
	for _, ts := range prev {
		if ts.After(cutoff) {
			recent = append(recent, ts)
		}
	}
	if len(recent) >= rpmLimit {
		r.hits[keyID] = recent
		oldest := recent[0]
		wait := r.window - now.Sub(oldest)
		sec := int(math.Ceil(wait.Seconds()))
		if sec < 1 {
			sec = 1
		}
		return false, sec, 0
	}
	recent = append(recent, now)
	r.hits[keyID] = recent
	return true, 0, rpmLimit - len(recent)
}
