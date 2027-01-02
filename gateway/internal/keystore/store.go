package keystore

import (
	"crypto/hmac"
	"crypto/rand"
	"crypto/sha256"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"regexp"
	"strconv"
	"strings"
	"sync"
	"syscall"
	"time"

	"golang.org/x/sys/unix"

	"github.com/ginhoor/gemini-worker-mcp/gateway/internal/security"
)

const (
	RegistryFileName        = "api-keys.json"
	LockFileName            = "api-keys.lock"
	CurrentRegistryVersion  = 1
	DefaultRPMLimit         = 20
	DefaultMaxConcurrentJob = 3
	DefaultDailyJobQuota    = 200
	DefaultDailyMediaQuota  = 30
	MaxConcurrentJobsCap    = 15

	dummySalt   = "00000000000000000000000000000000"
	dummyDigest = "0000000000000000000000000000000000000000000000000000000000000000"
)

// DefaultAllowedCIDRs matches Phase 1 loopback + Tailscale CGNAT/ULA allowlist.
var DefaultAllowedCIDRs = []string{
	"127.0.0.1/32",
	"::1/128",
	"100.64.0.0/10",
	"fd7a:115c:a1e0::/48",
}

// DefaultScopes matches Phase 1 least-privilege chat-only defaults.
// Callers explicitly opt in to "images", "videos", or "media" scopes when minting media keys.
var DefaultScopes = []string{
	"chat",
	"jobs:read",
	"usage:read",
}

var (
	validScopes = map[string]struct{}{
		"chat":       {},
		"images":     {},
		"videos":     {},
		"media":      {},
		"jobs":       {},
		"local_jobs": {},
		"jobs:admin": {},
		"jobs:read":  {},
		"usage:read": {},
		"read":       {},
	}

	keyIDRegex  = regexp.MustCompile(`^[a-z0-9][a-z0-9-]{1,23}$`)
	secretRegex = regexp.MustCompile(`^[A-Za-z0-9_-]{16,128}$`)
	hex64Regex  = regexp.MustCompile(`^[0-9a-f]{64}$`)
)

var (
	ErrInvalidAPIKey   = errors.New("invalid_api_key")
	ErrIPNotAllowed    = errors.New("ip_not_allowed")
	ErrRegistryCorrupt = errors.New("registry_corrupt")
)

// Record represents one persisted API key entry in api-keys.json.
// Plaintext secrets are never stored.
type Record struct {
	KeyID             string   `json:"key_id"`
	Label             string   `json:"label"`
	Salt              string   `json:"salt"`
	SecretSHA256      string   `json:"secret_sha256"`
	Scopes            []string `json:"scopes"`
	AllowedCIDRs      []string `json:"allowed_cidrs"`
	RPMLimit          int      `json:"rpm_limit"`
	MaxConcurrentJobs int      `json:"max_concurrent_jobs"`
	DailyJobQuota     int      `json:"daily_job_quota"`
	DailyMediaQuota   int      `json:"daily_media_quota"`
	RequireCallback   bool     `json:"require_callback,omitempty"`
	Enabled           bool     `json:"enabled"`
	CreatedAt         float64  `json:"created_at"`
	ExpiresAt         *float64 `json:"expires_at"`
	RevokedAt         *float64 `json:"revoked_at"`
}

// UnmarshalJSON preserves backward compatibility for older api-keys.json records
// that may omit P2 fields (e.g., daily_media_quota) while preserving explicit zeros.
func (r *Record) UnmarshalJSON(data []byte) error {
	type rawRecord struct {
		KeyID             string   `json:"key_id"`
		Label             string   `json:"label"`
		Salt              string   `json:"salt"`
		SecretSHA256      string   `json:"secret_sha256"`
		Scopes            []string `json:"scopes"`
		AllowedCIDRs      []string `json:"allowed_cidrs"`
		RPMLimit          *int     `json:"rpm_limit"`
		MaxConcurrentJobs *int     `json:"max_concurrent_jobs"`
		DailyJobQuota     *int     `json:"daily_job_quota"`
		DailyMediaQuota   *int     `json:"daily_media_quota"`
		RequireCallback   *bool    `json:"require_callback"`
		Enabled           *bool    `json:"enabled"`
		CreatedAt         float64  `json:"created_at"`
		ExpiresAt         *float64 `json:"expires_at"`
		RevokedAt         *float64 `json:"revoked_at"`
	}
	var raw rawRecord
	if err := json.Unmarshal(data, &raw); err != nil {
		return err
	}
	r.KeyID = raw.KeyID
	r.Label = raw.Label
	r.Salt = raw.Salt
	r.SecretSHA256 = raw.SecretSHA256
	r.Scopes = raw.Scopes
	r.AllowedCIDRs = raw.AllowedCIDRs
	if raw.RPMLimit != nil {
		r.RPMLimit = *raw.RPMLimit
	} else {
		r.RPMLimit = DefaultRPMLimit
	}
	if raw.MaxConcurrentJobs != nil {
		r.MaxConcurrentJobs = *raw.MaxConcurrentJobs
	} else {
		r.MaxConcurrentJobs = DefaultMaxConcurrentJob
	}
	if raw.DailyJobQuota != nil {
		r.DailyJobQuota = *raw.DailyJobQuota
	} else {
		r.DailyJobQuota = DefaultDailyJobQuota
	}
	if raw.DailyMediaQuota != nil {
		r.DailyMediaQuota = *raw.DailyMediaQuota
	} else {
		r.DailyMediaQuota = DefaultDailyMediaQuota
	}
	if raw.RequireCallback != nil {
		r.RequireCallback = *raw.RequireCallback
	} else {
		r.RequireCallback = false
	}
	if raw.Enabled != nil {
		r.Enabled = *raw.Enabled
	} else {
		r.Enabled = false
	}
	r.CreatedAt = raw.CreatedAt
	r.ExpiresAt = raw.ExpiresAt
	r.RevokedAt = raw.RevokedAt
	return nil
}

// HasScope evaluates fine-grained P2 scopes while staying 100% compatible with P1 scope names.
func (r Record) HasScope(target string) bool {
	want := strings.ToLower(strings.TrimSpace(target))
	for _, s := range r.Scopes {
		cur := strings.ToLower(strings.TrimSpace(s))
		if cur == want {
			return true
		}
		switch want {
		case "images", "videos":
			if cur == "media" {
				return true
			}
		case "jobs", "local_jobs":
			if cur == "jobs" || cur == "local_jobs" || cur == "jobs:admin" {
				return true
			}
		case "jobs:read":
			if cur == "read" || cur == "jobs" || cur == "local_jobs" || cur == "jobs:admin" {
				return true
			}
		case "usage:read":
			if cur == "read" {
				return true
			}
		}
	}
	return false
}

// HasLocalJobsScope returns true when the key is authorized for loopback async job orchestration
// (mode=task, callbacks, force-cancel, interactive answer, and read-only recover).
func (r Record) HasLocalJobsScope() bool {
	return r.HasScope("jobs")
}

// HasJobsAdminScope returns true ONLY when the key has explicit cross-key jobs:admin scope.
func (r Record) HasJobsAdminScope() bool {
	return r.HasScope("jobs:admin")
}

// CanCancelJobs returns true when the key has any job-mutation scope.
func (r Record) CanCancelJobs() bool {
	return r.HasScope("chat") || r.HasScope("images") || r.HasScope("videos") || r.HasScope("jobs")
}

// CanDownloadMedia returns true when the key may fetch media artifacts from its own jobs.
func (r Record) CanDownloadMedia() bool {
	return r.HasScope("jobs:read") || r.HasScope("images") || r.HasScope("videos")
}

// PublicSummary returns a sanitized metadata map excluding salt and secret_sha256.
func (r Record) PublicSummary() map[string]any {
	out := map[string]any{
		"key_id":              r.KeyID,
		"label":               r.Label,
		"scopes":              append([]string(nil), r.Scopes...),
		"allowed_cidrs":       append([]string(nil), r.AllowedCIDRs...),
		"rpm_limit":           r.RPMLimit,
		"max_concurrent_jobs": r.MaxConcurrentJobs,
		"daily_job_quota":     r.DailyJobQuota,
		"daily_media_quota":   r.DailyMediaQuota,
		"require_callback":    r.RequireCallback,
		"enabled":             r.Enabled,
		"created_at":          int64(r.CreatedAt),
		"created_at_iso":      time.Unix(int64(r.CreatedAt), 0).UTC().Format(time.RFC3339),
		"expires_at":          nil,
		"revoked_at":          nil,
	}
	if r.ExpiresAt != nil {
		ts := int64(*r.ExpiresAt)
		out["expires_at"] = ts
		out["expires_at_iso"] = time.Unix(ts, 0).UTC().Format(time.RFC3339)
	}
	if r.RevokedAt != nil {
		ts := int64(*r.RevokedAt)
		out["revoked_at"] = ts
		out["revoked_at_iso"] = time.Unix(ts, 0).UTC().Format(time.RFC3339)
	}
	return out
}

// RegistryFile matches the on-disk api-keys.json structure.
type RegistryFile struct {
	Version int      `json:"version"`
	Keys    []Record `json:"keys"`
}

// MintedKey holds the one-time plaintext API key and its persisted record.
type MintedKey struct {
	APIKey string
	Record Record
}

// CreateOptions specifies optional parameters when issuing a new API key.
type CreateOptions struct {
	KeyID             string
	Label             string
	Scopes            []string
	AllowedCIDRs      []string
	RPMLimit          int
	MaxConcurrentJobs int
	DailyJobQuota     int
	DailyMediaQuota   *int // nil uses DefaultDailyMediaQuota; explicit 0 disables media generation.
	RequireCallback   bool
	ExpiresAt         *float64
	Now               time.Time
}

type fileFingerprint struct {
	modTimeNano int64
	size        int64
	inode       uint64
}

// Store manages api-keys.json with flock synchronization, 0600 permissions, and fail-closed reload caching.
type Store struct {
	dataDir string

	mu          sync.Mutex
	cached      *RegistryFile
	fingerprint *fileFingerprint
}

// NewStore creates a Store rooted at dataDir.
func NewStore(dataDir string) *Store {
	return &Store{dataDir: dataDir}
}

func (s *Store) RegistryPath() string {
	return filepath.Join(s.dataDir, RegistryFileName)
}

func (s *Store) LockPath() string {
	return filepath.Join(s.dataDir, LockFileName)
}

// ValidateKeyID enforces key_id rules and reserves "local" for CLI/stdio MCP jobs.
func ValidateKeyID(raw string) (string, error) {
	trimmed := strings.ToLower(strings.TrimSpace(raw))
	if trimmed == "local" {
		return "", errors.New("key_id 'local' is reserved for local CLI and stdio MCP jobs")
	}
	if !keyIDRegex.MatchString(trimmed) {
		return "", fmt.Errorf("invalid key_id %q: use 2-24 lowercase letters, digits, or hyphens (no underscores)", raw)
	}
	return trimmed, nil
}

// ParseScopes parses comma-separated scope strings and rejects unknown scopes.
func ParseScopes(rawList []string) ([]string, error) {
	if len(rawList) == 0 {
		return append([]string(nil), DefaultScopes...), nil
	}
	var ordered []string
	seen := make(map[string]struct{})
	for _, raw := range rawList {
		for _, part := range strings.Split(raw, ",") {
			s := strings.ToLower(strings.TrimSpace(part))
			if s == "" {
				continue
			}
			if _, ok := validScopes[s]; !ok {
				return nil, fmt.Errorf("invalid scope %q: supported scopes are chat, images, videos, media, jobs, local_jobs, jobs:admin, jobs:read, usage:read, read", s)
			}
			if _, dup := seen[s]; !dup {
				seen[s] = struct{}{}
				ordered = append(ordered, s)
			}
		}
	}
	if len(ordered) == 0 {
		return nil, errors.New("at least one valid scope is required")
	}
	return ordered, nil
}

// ParseCIDRs validates comma-separated CIDR allowlist entries.
func ParseCIDRs(rawList []string) ([]string, error) {
	if len(rawList) == 0 {
		return append([]string(nil), DefaultAllowedCIDRs...), nil
	}
	var ordered []string
	seen := make(map[string]struct{})
	for _, raw := range rawList {
		for _, part := range strings.Split(raw, ",") {
			c := strings.TrimSpace(part)
			if c == "" {
				continue
			}
			if !security.ValidateCIDR(c) {
				return nil, fmt.Errorf("invalid CIDR %q (example: 127.0.0.1/32 or 100.64.0.0/10)", c)
			}
			if _, dup := seen[c]; !dup {
				seen[c] = struct{}{}
				ordered = append(ordered, c)
			}
		}
	}
	if len(ordered) == 0 {
		return nil, errors.New("at least one valid CIDR is required")
	}
	return ordered, nil
}

// ParseTTL parses duration strings like 30m, 24h, 30d, or raw seconds (1s..3650d).
func ParseTTL(raw string) (time.Duration, error) {
	s := strings.ToLower(strings.TrimSpace(raw))
	if s == "" {
		return 0, errors.New("invalid TTL: empty")
	}
	mult := 1.0
	numPart := s
	switch {
	case strings.HasSuffix(s, "d"):
		mult = 86400
		numPart = strings.TrimSuffix(s, "d")
	case strings.HasSuffix(s, "h"):
		mult = 3600
		numPart = strings.TrimSuffix(s, "h")
	case strings.HasSuffix(s, "m"):
		mult = 60
		numPart = strings.TrimSuffix(s, "m")
	case strings.HasSuffix(s, "s"):
		mult = 1
		numPart = strings.TrimSuffix(s, "s")
	}
	val, err := strconv.ParseFloat(numPart, 64)
	if err != nil || val <= 0 {
		return 0, fmt.Errorf("invalid TTL %q: use e.g. 30m, 24h, 30d, or 3600", raw)
	}
	totalSec := val * mult
	if totalSec < 1.0 || totalSec > 3650.0*86400.0 {
		return 0, errors.New("API key TTL must be between 1s and 3650d")
	}
	return time.Duration(totalSec * float64(time.Second)), nil
}

// ComputeSecretDigest computes lowercase hex HMAC-SHA256(key=salt, msg=secret),
// byte-for-byte compatible with Swift APIKeyStore.computeSecretDigest.
func ComputeSecretDigest(salt, secret string) string {
	mac := hmac.New(sha256.New, []byte(salt))
	mac.Write([]byte(secret))
	return hex.EncodeToString(mac.Sum(nil))
}

func randomBytes(n int) ([]byte, error) {
	buf := make([]byte, n)
	if _, err := rand.Read(buf); err != nil {
		return nil, fmt.Errorf("csprng failed: %w", err)
	}
	return buf, nil
}

func generateKeyID(existing map[string]struct{}) (string, error) {
	for i := 0; i < 32; i++ {
		b, err := randomBytes(4)
		if err != nil {
			return "", err
		}
		cand := "k" + hex.EncodeToString(b)
		if _, exists := existing[cand]; !exists {
			return cand, nil
		}
	}
	return "", errors.New("failed to allocate unique key_id")
}

func validateRegistry(reg *RegistryFile) error {
	if reg.Version != CurrentRegistryVersion {
		return fmt.Errorf("%w: unsupported registry version %d", ErrRegistryCorrupt, reg.Version)
	}
	seen := make(map[string]struct{}, len(reg.Keys))
	for _, k := range reg.Keys {
		if _, err := ValidateKeyID(k.KeyID); err != nil {
			return fmt.Errorf("%w: invalid key_id %q", ErrRegistryCorrupt, k.KeyID)
		}
		if _, dup := seen[k.KeyID]; dup {
			return fmt.Errorf("%w: duplicate key_id %q", ErrRegistryCorrupt, k.KeyID)
		}
		seen[k.KeyID] = struct{}{}
		if strings.TrimSpace(k.Salt) == "" {
			return fmt.Errorf("%w: empty salt for key %q", ErrRegistryCorrupt, k.KeyID)
		}
		if !hex64Regex.MatchString(strings.ToLower(k.SecretSHA256)) {
			return fmt.Errorf("%w: invalid secret_sha256 for key %q", ErrRegistryCorrupt, k.KeyID)
		}
	}
	return nil
}

// Load reads and validates api-keys.json. Missing file yields an empty v1 registry;
// malformed/unreadable files fail closed with ErrRegistryCorrupt.
func (s *Store) Load() (RegistryFile, error) {
	path := s.RegistryPath()
	data, err := os.ReadFile(path)
	if err != nil {
		if errors.Is(err, os.ErrNotExist) {
			return RegistryFile{Version: CurrentRegistryVersion, Keys: []Record{}}, nil
		}
		return RegistryFile{}, fmt.Errorf("%w: %v", ErrRegistryCorrupt, err)
	}
	var reg RegistryFile
	if err := json.Unmarshal(data, &reg); err != nil {
		return RegistryFile{}, fmt.Errorf("%w: %v", ErrRegistryCorrupt, err)
	}
	if reg.Keys == nil {
		reg.Keys = []Record{}
	}
	if err := validateRegistry(&reg); err != nil {
		return RegistryFile{}, err
	}
	return reg, nil
}

// LoadCached reloads api-keys.json when stat fingerprint changes and strictly fails closed
// (never returning a stale cached registry) if the file becomes corrupt or unreadable.
func (s *Store) LoadCached() (RegistryFile, error) {
	path := s.RegistryPath()
	s.mu.Lock()
	defer s.mu.Unlock()

	info, err := os.Stat(path)
	if err != nil {
		s.cached = nil
		s.fingerprint = nil
		if errors.Is(err, os.ErrNotExist) {
			empty := RegistryFile{Version: CurrentRegistryVersion, Keys: []Record{}}
			return empty, nil
		}
		return RegistryFile{}, fmt.Errorf("%w: stat failed: %v", ErrRegistryCorrupt, err)
	}

	var ino uint64
	if st, ok := info.Sys().(*syscall.Stat_t); ok {
		ino = st.Ino
	}
	fp := fileFingerprint{
		modTimeNano: info.ModTime().UnixNano(),
		size:        info.Size(),
		inode:       ino,
	}
	if s.cached != nil && s.fingerprint != nil && *s.fingerprint == fp {
		return *s.cached, nil
	}

	reg, loadErr := s.Load()
	if loadErr != nil {
		// Fail closed: evict any prior cached registry immediately.
		s.cached = nil
		s.fingerprint = nil
		return RegistryFile{}, loadErr
	}
	copyReg := reg
	s.cached = &copyReg
	s.fingerprint = &fp
	return reg, nil
}

func (s *Store) withLock(fn func() error) error {
	if err := os.MkdirAll(s.dataDir, 0o700); err != nil {
		return fmt.Errorf("create data dir: %w", err)
	}
	lockPath := s.LockPath()
	fd, err := unix.Open(lockPath, unix.O_CREAT|unix.O_RDWR|unix.O_CLOEXEC, 0o600)
	if err != nil {
		return fmt.Errorf("open registry lock: %w", err)
	}
	defer func() {
		_ = unix.Flock(fd, unix.LOCK_UN)
		_ = unix.Close(fd)
	}()
	_ = unix.Fchmod(fd, 0o600)
	for {
		err = unix.Flock(fd, unix.LOCK_EX)
		if err == nil {
			break
		}
		if errors.Is(err, syscall.EINTR) {
			continue
		}
		return fmt.Errorf("lock registry: %w", err)
	}
	return fn()
}

func (s *Store) saveAtomicLocked(reg RegistryFile) error {
	if err := os.MkdirAll(s.dataDir, 0o700); err != nil {
		return fmt.Errorf("create data dir: %w", err)
	}
	if reg.Version == 0 {
		reg.Version = CurrentRegistryVersion
	}
	if reg.Keys == nil {
		reg.Keys = []Record{}
	}
	encoded, err := json.MarshalIndent(reg, "", "  ")
	if err != nil {
		return fmt.Errorf("marshal registry: %w", err)
	}
	encoded = append(encoded, '\n')

	tmp, err := os.CreateTemp(s.dataDir, ".api-keys-*.tmp")
	if err != nil {
		return fmt.Errorf("create temp registry file: %w", err)
	}
	tmpPath := tmp.Name()
	success := false
	defer func() {
		if !success {
			_ = os.Remove(tmpPath)
		}
	}()
	if err := tmp.Chmod(0o600); err != nil {
		_ = tmp.Close()
		return fmt.Errorf("chmod temp registry: %w", err)
	}
	if _, err := tmp.Write(encoded); err != nil {
		_ = tmp.Close()
		return fmt.Errorf("write temp registry: %w", err)
	}
	if err := tmp.Sync(); err != nil {
		_ = tmp.Close()
		return fmt.Errorf("sync temp registry: %w", err)
	}
	if err := tmp.Close(); err != nil {
		return fmt.Errorf("close temp registry: %w", err)
	}
	dest := s.RegistryPath()
	if err := os.Rename(tmpPath, dest); err != nil {
		return fmt.Errorf("rename temp registry: %w", err)
	}
	if err := os.Chmod(dest, 0o600); err != nil {
		return fmt.Errorf("chmod registry: %w", err)
	}
	success = true

	// Invalidate in-memory cache so the next LoadCached observes the fresh file immediately.
	s.mu.Lock()
	s.cached = nil
	s.fingerprint = nil
	s.mu.Unlock()
	return nil
}

// CreateKey mints a new salted HMAC-SHA256 API key under flock.
func (s *Store) CreateKey(opts CreateOptions) (MintedKey, error) {
	rpm := opts.RPMLimit
	if rpm == 0 {
		rpm = DefaultRPMLimit
	}
	if rpm < 1 || rpm > 10000 {
		return MintedKey{}, errors.New("rpm_limit must be between 1 and 10000")
	}
	maxConc := opts.MaxConcurrentJobs
	if maxConc == 0 {
		maxConc = DefaultMaxConcurrentJob
	}
	if maxConc < 1 || maxConc > MaxConcurrentJobsCap {
		return MintedKey{}, fmt.Errorf("max_concurrent_jobs must be between 1 and %d", MaxConcurrentJobsCap)
	}
	dailyJob := opts.DailyJobQuota
	if dailyJob == 0 {
		dailyJob = DefaultDailyJobQuota
	}
	if dailyJob < 1 || dailyJob > 100000 {
		return MintedKey{}, errors.New("daily_job_quota must be between 1 and 100000")
	}
	dailyMedia := DefaultDailyMediaQuota
	if opts.DailyMediaQuota != nil {
		dailyMedia = *opts.DailyMediaQuota
	}
	if dailyMedia < 0 || dailyMedia > 100000 {
		return MintedKey{}, errors.New("daily_media_quota must be between 0 and 100000")
	}

	now := opts.Now
	if now.IsZero() {
		now = time.Now()
	}
	nowTS := float64(now.UnixNano()) / 1e9
	if opts.ExpiresAt != nil && *opts.ExpiresAt <= nowTS {
		return MintedKey{}, errors.New("expires_at must be in the future")
	}

	scopes, err := ParseScopes(opts.Scopes)
	if err != nil {
		return MintedKey{}, err
	}
	cidrs, err := ParseCIDRs(opts.AllowedCIDRs)
	if err != nil {
		return MintedKey{}, err
	}

	var minted MintedKey
	err = s.withLock(func() error {
		reg, err := s.Load()
		if err != nil {
			return err
		}
		existing := make(map[string]struct{}, len(reg.Keys))
		for _, k := range reg.Keys {
			existing[k.KeyID] = struct{}{}
		}

		var keyID string
		if trimmed := strings.TrimSpace(opts.KeyID); trimmed != "" {
			v, err := ValidateKeyID(trimmed)
			if err != nil {
				return err
			}
			if _, dup := existing[v]; dup {
				return fmt.Errorf("API key %q already exists", v)
			}
			keyID = v
		} else {
			keyID, err = generateKeyID(existing)
			if err != nil {
				return err
			}
		}

		label := strings.TrimSpace(opts.Label)
		if label == "" {
			label = keyID
		}
		if len(label) > 80 {
			label = label[:80]
		}

		secretBytes, err := randomBytes(32)
		if err != nil {
			return err
		}
		secretPart := base64.RawURLEncoding.EncodeToString(secretBytes)
		saltBytes, err := randomBytes(16)
		if err != nil {
			return err
		}
		salt := hex.EncodeToString(saltBytes)
		digest := ComputeSecretDigest(salt, secretPart)

		rec := Record{
			KeyID:             keyID,
			Label:             label,
			Salt:              salt,
			SecretSHA256:      digest,
			Scopes:            scopes,
			AllowedCIDRs:      cidrs,
			RPMLimit:          rpm,
			MaxConcurrentJobs: maxConc,
			DailyJobQuota:     dailyJob,
			DailyMediaQuota:   dailyMedia,
			RequireCallback:   opts.RequireCallback,
			Enabled:           true,
			CreatedAt:         nowTS,
			ExpiresAt:         opts.ExpiresAt,
			RevokedAt:         nil,
		}
		reg.Keys = append(reg.Keys, rec)
		if err := s.saveAtomicLocked(reg); err != nil {
			return err
		}
		minted = MintedKey{
			APIKey: fmt.Sprintf("gw_sk_%s_%s", keyID, secretPart),
			Record: rec,
		}
		return nil
	})
	return minted, err
}

// ListKeys returns all records in api-keys.json.
func (s *Store) ListKeys() ([]Record, error) {
	reg, err := s.Load()
	if err != nil {
		return nil, err
	}
	return reg.Keys, nil
}

// RevokeKey disables a key under flock and stamps revoked_at.
func (s *Store) RevokeKey(rawKeyID string, now time.Time) (Record, error) {
	keyID, err := ValidateKeyID(rawKeyID)
	if err != nil {
		return Record{}, err
	}
	if now.IsZero() {
		now = time.Now()
	}
	nowTS := float64(now.UnixNano()) / 1e9

	var updated Record
	err = s.withLock(func() error {
		reg, err := s.Load()
		if err != nil {
			return err
		}
		idx := -1
		for i := range reg.Keys {
			if reg.Keys[i].KeyID == keyID {
				idx = i
				break
			}
		}
		if idx < 0 {
			return fmt.Errorf("unknown key_id %q", keyID)
		}
		reg.Keys[idx].Enabled = false
		if reg.Keys[idx].RevokedAt == nil {
			ts := nowTS
			reg.Keys[idx].RevokedAt = &ts
		}
		if err := s.saveAtomicLocked(reg); err != nil {
			return err
		}
		updated = reg.Keys[idx]
		return nil
	})
	return updated, err
}

// RotateKey replaces salt and secret_sha256 for an existing key under flock, returning the new plaintext key once.
func (s *Store) RotateKey(rawKeyID string, reEnable bool) (MintedKey, error) {
	keyID, err := ValidateKeyID(rawKeyID)
	if err != nil {
		return MintedKey{}, err
	}

	var minted MintedKey
	err = s.withLock(func() error {
		reg, err := s.Load()
		if err != nil {
			return err
		}
		idx := -1
		for i := range reg.Keys {
			if reg.Keys[i].KeyID == keyID {
				idx = i
				break
			}
		}
		if idx < 0 {
			return fmt.Errorf("unknown key_id %q", keyID)
		}
		if (!reg.Keys[idx].Enabled || reg.Keys[idx].RevokedAt != nil) && !reEnable {
			return fmt.Errorf("key %q is revoked; pass --re-enable to rotate and re-activate it", keyID)
		}

		secretBytes, err := randomBytes(32)
		if err != nil {
			return err
		}
		secretPart := base64.RawURLEncoding.EncodeToString(secretBytes)
		saltBytes, err := randomBytes(16)
		if err != nil {
			return err
		}
		salt := hex.EncodeToString(saltBytes)
		digest := ComputeSecretDigest(salt, secretPart)

		reg.Keys[idx].Salt = salt
		reg.Keys[idx].SecretSHA256 = digest
		if reEnable {
			reg.Keys[idx].Enabled = true
			reg.Keys[idx].RevokedAt = nil
		}
		if err := s.saveAtomicLocked(reg); err != nil {
			return err
		}
		minted = MintedKey{
			APIKey: fmt.Sprintf("gw_sk_%s_%s", keyID, secretPart),
			Record: reg.Keys[idx],
		}
		return nil
	})
	return minted, err
}

// ParseToken splits a bearer token `gw_sk_<key_id>_<secret>` and validates syntax.
func ParseToken(token string) (keyID string, secret string, ok bool) {
	if !strings.HasPrefix(token, "gw_sk_") || len(token) > 512 {
		return "", "", false
	}
	rest := token[len("gw_sk_"):]
	sep := strings.IndexByte(rest, '_')
	if sep <= 0 || sep >= len(rest)-1 {
		return "", "", false
	}
	keyID = rest[:sep]
	secret = rest[sep+1:]
	if keyID == "local" || !keyIDRegex.MatchString(keyID) || !secretRegex.MatchString(secret) {
		return "", "", false
	}
	return keyID, secret, true
}

// Authenticate performs constant-time HMAC-SHA256 validation, expiry/revocation check, and CIDR enforcement.
func Authenticate(bearerToken string, reg RegistryFile, clientIP string, now time.Time) (Record, error) {
	if now.IsZero() {
		now = time.Now()
	}
	nowTS := float64(now.UnixNano()) / 1e9

	keyID, secret, ok := ParseToken(bearerToken)
	if !ok {
		dummy := ComputeSecretDigest(dummySalt, "invalid")
		_ = hmac.Equal([]byte(dummy), []byte(dummyDigest))
		return Record{}, ErrInvalidAPIKey
	}

	var found *Record
	for i := range reg.Keys {
		if reg.Keys[i].KeyID == keyID {
			found = &reg.Keys[i]
			break
		}
	}
	if found == nil {
		dummy := ComputeSecretDigest(dummySalt, secret)
		_ = hmac.Equal([]byte(dummy), []byte(dummyDigest))
		return Record{}, ErrInvalidAPIKey
	}

	computed := ComputeSecretDigest(found.Salt, secret)
	matches := hmac.Equal([]byte(computed), []byte(strings.ToLower(found.SecretSHA256)))
	if !matches || !found.Enabled || found.RevokedAt != nil {
		return Record{}, ErrInvalidAPIKey
	}
	if found.ExpiresAt != nil && nowTS > *found.ExpiresAt {
		return Record{}, ErrInvalidAPIKey
	}
	if len(found.AllowedCIDRs) > 0 {
		allowed := false
		for _, cidr := range found.AllowedCIDRs {
			if security.IPMatchesCIDR(clientIP, cidr) {
				allowed = true
				break
			}
		}
		if !allowed {
			return Record{}, ErrIPNotAllowed
		}
	}
	return *found, nil
}
