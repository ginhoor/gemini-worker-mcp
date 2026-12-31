package queue

import (
	"context"
	"crypto/rand"
	"database/sql"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"math"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"sync"
	"syscall"
	"time"

	"golang.org/x/sys/unix"
	_ "modernc.org/sqlite"
)

const (
	QueueChangedNotificationName = "io.github.ginhoor.gemini-worker.queue-changed"
	MaxPromptChars               = 24000
	DefaultMaxRunning            = 5
	MaxRunningLowerBound         = 1
	MaxRunningUpperBound         = 15
	MaxExportsPerJob             = 16
)

var (
	ErrJobNotFound           = errors.New("job_not_found")
	ErrIdempotencyConflict   = errors.New("idempotency_key_conflict")
	ErrParentNotReady        = errors.New("parent_job_not_ready")
	ErrTaskParentForbidden   = errors.New("task_parent_forbidden")
	ErrConversationBranched  = errors.New("conversation_already_branched")
	ErrConcurrencyLimit      = errors.New("max_concurrent_jobs_exceeded")
	ErrDailyJobQuota         = errors.New("daily_job_quota_exceeded")
	ErrDailyMediaQuota       = errors.New("daily_media_quota_exceeded")
	ErrMaxExportsPerJob      = errors.New("max_exports_per_job_exceeded")
	ErrJobNotCancellable     = errors.New("job_not_cancellable")
	ErrContextLengthExceeded = errors.New("context_length_exceeded")
)

// UTCDayBounds describes the current UTC calendar day boundaries for daily quota enforcement.
type UTCDayBounds struct {
	DateString          string
	StartTS             float64
	SecondsUntilNextDay int
}

// ComputeUTCDayBounds returns the UTC day string, Unix start timestamp, and seconds remaining until next UTC midnight.
func ComputeUTCDayBounds(now time.Time) UTCDayBounds {
	u := now.UTC()
	start := time.Date(u.Year(), u.Month(), u.Day(), 0, 0, 0, 0, time.UTC)
	next := start.Add(24 * time.Hour)
	rem := int(math.Ceil(next.Sub(u).Seconds()))
	if rem < 1 {
		rem = 1
	}
	return UTCDayBounds{
		DateString:          start.Format("2006-01-02"),
		StartTS:             float64(start.Unix()),
		SecondsUntilNextDay: rem,
	}
}

// NewJobID returns a 32-char lowercase hex job identifier matching Swift UUID().uuidString without dashes.
func NewJobID() (string, error) {
	var b [16]byte
	if _, err := rand.Read(b[:]); err != nil {
		return "", fmt.Errorf("generate job_id: %w", err)
	}
	return hex.EncodeToString(b[:]), nil
}

// Notifier posts cross-process queue-changed notifications (Darwin notify_post via notifyutil).
type Notifier interface {
	NotifyQueueChanged()
}

type darwinNotifier struct {
	ch     chan struct{}
	stopCh chan struct{}
	once   sync.Once
	bin    string
}

func newDarwinNotifier() *darwinNotifier {
	bin, _ := exec.LookPath("notifyutil")
	if bin == "" {
		if _, err := os.Stat("/usr/bin/notifyutil"); err == nil {
			bin = "/usr/bin/notifyutil"
		}
	}
	n := &darwinNotifier{
		ch:     make(chan struct{}, 1),
		stopCh: make(chan struct{}),
		bin:    bin,
	}
	if bin != "" {
		go n.loop()
	}
	return n
}

func (n *darwinNotifier) NotifyQueueChanged() {
	if n == nil || n.bin == "" {
		return
	}
	select {
	case n.ch <- struct{}{}:
	default:
	}
}

func (n *darwinNotifier) Close() {
	if n == nil {
		return
	}
	n.once.Do(func() {
		close(n.stopCh)
	})
}

func (n *darwinNotifier) loop() {
	for {
		select {
		case <-n.stopCh:
			return
		case <-n.ch:
			ctx, cancel := context.WithTimeout(context.Background(), 1500*time.Millisecond)
			cmd := exec.CommandContext(ctx, n.bin, "-p", QueueChangedNotificationName)
			_ = cmd.Run()
			cancel()
		}
	}
}

// Store provides dual-pool SQLite WAL access to queue.sqlite:
//   - readDB is opened read-only (mode=ro, PRAGMA query_only=ON) so reads NEVER acquire SQLite write locks.
//   - writeDB uses MaxOpenConns(1) with BEGIN IMMEDIATE + busy_timeout(8000) for short atomic writes.
type Store struct {
	dataDir  string
	dbPath   string
	readDB   *sql.DB
	writeDB  *sql.DB
	notifier Notifier
	ownedNot *darwinNotifier

	mu    sync.RWMutex
	nowFn func() time.Time
}

// sqliteURI encodes a filesystem path into a valid SQLite file: URI (safely supporting spaces, #, ?, %).
func sqliteURI(fsPath, query string) string {
	esc := strings.NewReplacer(
		"%", "%25",
		"?", "%3F",
		"#", "%23",
	).Replace(fsPath)
	if query == "" {
		return "file:" + esc
	}
	return "file:" + esc + "?" + query
}

// Open initializes a WAL-mode Store on <dataDir>/queue.sqlite without causing steady-state write locks
// when schema v2 is already present.
func Open(dataDir string) (*Store, error) {
	if err := os.MkdirAll(dataDir, 0o700); err != nil {
		return nil, fmt.Errorf("create data dir: %w", err)
	}
	dbPath := filepath.Join(dataDir, "queue.sqlite")

	// Open writer pool (no unconditional DDL pragmas in DSN so steady-state open never takes a write lock).
	writeDSN := sqliteURI(dbPath, "_pragma=busy_timeout(8000)&_pragma=synchronous(NORMAL)")
	writeDB, err := sql.Open("sqlite", writeDSN)
	if err != nil {
		return nil, fmt.Errorf("open sqlite writer: %w", err)
	}
	writeDB.SetMaxOpenConns(1)
	writeDB.SetMaxIdleConns(1)
	writeDB.SetConnMaxLifetime(0)

	if err := ensureSchemaV2(context.Background(), writeDB); err != nil {
		_ = writeDB.Close()
		return nil, err
	}

	// Open strictly read-only pool AFTER ensuring DB exists and is schema v2.
	readDSN := sqliteURI(dbPath, "mode=ro&_pragma=busy_timeout(8000)&_pragma=query_only(ON)")
	readDB, err := sql.Open("sqlite", readDSN)
	if err != nil {
		_ = writeDB.Close()
		return nil, fmt.Errorf("open sqlite reader: %w", err)
	}
	readDB.SetMaxOpenConns(8)
	readDB.SetMaxIdleConns(4)
	readDB.SetConnMaxLifetime(0)

	if err := readDB.Ping(); err != nil {
		_ = readDB.Close()
		_ = writeDB.Close()
		return nil, fmt.Errorf("ping sqlite reader: %w", err)
	}

	dn := newDarwinNotifier()
	return &Store{
		dataDir:  dataDir,
		dbPath:   dbPath,
		readDB:   readDB,
		writeDB:  writeDB,
		notifier: dn,
		ownedNot: dn,
		nowFn:    time.Now,
	}, nil
}

// Close closes both SQLite pools and background notifier goroutine.
func (s *Store) Close() error {
	if s.ownedNot != nil {
		s.ownedNot.Close()
	}
	var firstErr error
	if s.readDB != nil {
		if err := s.readDB.Close(); err != nil && firstErr == nil {
			firstErr = err
		}
	}
	if s.writeDB != nil {
		if err := s.writeDB.Close(); err != nil && firstErr == nil {
			firstErr = err
		}
	}
	return firstErr
}

// SetNotifier replaces the cross-process notifier (e.g., no-op mock in unit tests).
func (s *Store) SetNotifier(n Notifier) {
	s.mu.Lock()
	defer s.mu.Unlock()
	s.notifier = n
}

// SetClock overrides the wall clock (used for deterministic UTC quota rollover tests).
func (s *Store) SetClock(fn func() time.Time) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if fn == nil {
		s.nowFn = time.Now
		return
	}
	s.nowFn = fn
}

func (s *Store) now() time.Time {
	s.mu.RLock()
	fn := s.nowFn
	s.mu.RUnlock()
	return fn()
}

func (s *Store) notify() {
	s.mu.RLock()
	n := s.notifier
	s.mu.RUnlock()
	if n != nil {
		n.NotifyQueueChanged()
	}
}

func (s *Store) DataDir() string {
	return s.dataDir
}

func ensureSchemaV2(ctx context.Context, db *sql.DB) error {
	// Fast steady-state check: pure read queries -> ZERO DDL, ZERO UPDATE, ZERO user_version write when v2 is already live.
	var userVersion int
	if err := db.QueryRowContext(ctx, "PRAGMA user_version").Scan(&userVersion); err != nil {
		return fmt.Errorf("read PRAGMA user_version: %w", err)
	}
	cols, err := tableColumns(ctx, db, "jobs")
	if err != nil {
		return fmt.Errorf("inspect jobs table_info: %w", err)
	}
	needsMigration := userVersion < 2 || !cols["owner_key_id"]
	if !needsMigration {
		var mode string
		if err := db.QueryRowContext(ctx, "PRAGMA journal_mode").Scan(&mode); err == nil {
			if strings.ToLower(mode) != "wal" {
				_, _ = db.ExecContext(ctx, "PRAGMA journal_mode=WAL")
			}
		}
		return nil
	}

	var mode string
	if err := db.QueryRowContext(ctx, "PRAGMA journal_mode").Scan(&mode); err != nil || strings.ToLower(mode) != "wal" {
		if _, err := db.ExecContext(ctx, "PRAGMA journal_mode=WAL"); err != nil {
			return fmt.Errorf("enable WAL mode: %w", err)
		}
	}

	if _, err := db.ExecContext(ctx, `
		CREATE TABLE IF NOT EXISTS jobs (
			id TEXT PRIMARY KEY,
			created REAL,
			changed REAL,
			state TEXT,
			request TEXT,
			conversation TEXT,
			answer TEXT,
			error TEXT,
			parent TEXT UNIQUE,
			restored INTEGER,
			dedup TEXT UNIQUE,
			image_manifest TEXT,
			video_manifest TEXT,
			actual_model TEXT,
			incomplete INTEGER,
			owner_key_id TEXT NOT NULL DEFAULT 'local'
		)`); err != nil {
		return fmt.Errorf("create jobs table: %w", err)
	}

	cols, err = tableColumns(ctx, db, "jobs")
	if err != nil {
		return err
	}
	alterCols := []struct {
		name string
		typ  string
	}{
		{"image_manifest", "TEXT"},
		{"video_manifest", "TEXT"},
		{"actual_model", "TEXT"},
		{"incomplete", "INTEGER"},
		{"owner_key_id", "TEXT NOT NULL DEFAULT 'local'"},
	}
	for _, c := range alterCols {
		if !cols[c.name] {
			if _, err := db.ExecContext(ctx, fmt.Sprintf("ALTER TABLE jobs ADD COLUMN %s %s", c.name, c.typ)); err != nil {
				checkCols, _ := tableColumns(ctx, db, "jobs")
				if !checkCols[c.name] {
					return fmt.Errorf("alter jobs add %s: %w", c.name, err)
				}
			}
		}
	}

	_, _ = db.ExecContext(ctx, "UPDATE jobs SET owner_key_id='local' WHERE owner_key_id IS NULL OR owner_key_id=''")
	for _, stmt := range []string{
		"CREATE INDEX IF NOT EXISTS worker_state ON jobs(state)",
		"CREATE INDEX IF NOT EXISTS worker_state_changed ON jobs(state, changed)",
		"CREATE INDEX IF NOT EXISTS idx_jobs_owner_created ON jobs(owner_key_id, created DESC)",
		"CREATE INDEX IF NOT EXISTS idx_jobs_conversation_owner ON jobs(conversation, owner_key_id)",
		`CREATE TABLE IF NOT EXISTS recovery (
			id TEXT PRIMARY KEY, requested REAL, error TEXT, allow_switch INTEGER
		)`,
		`CREATE TABLE IF NOT EXISTS maintenance (
			id TEXT PRIMARY KEY, op TEXT, requested REAL, done REAL, result TEXT, error TEXT, payload TEXT
		)`,
	} {
		if _, err := db.ExecContext(ctx, stmt); err != nil {
			return fmt.Errorf("schema migration statement failed: %w", err)
		}
	}
	_, _ = db.ExecContext(ctx, "ALTER TABLE recovery ADD COLUMN allow_switch INTEGER")
	_, _ = db.ExecContext(ctx, "ALTER TABLE maintenance ADD COLUMN payload TEXT")
	if _, err := db.ExecContext(ctx, "PRAGMA user_version = 2"); err != nil {
		return fmt.Errorf("set user_version=2: %w", err)
	}
	return nil
}

func tableColumns(ctx context.Context, db *sql.DB, table string) (map[string]bool, error) {
	rows, err := db.QueryContext(ctx, fmt.Sprintf("PRAGMA table_info(%s)", table))
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	cols := make(map[string]bool)
	for rows.Next() {
		var cid int
		var name, ctype string
		var notnull, pk int
		var dflt sql.NullString
		if err := rows.Scan(&cid, &name, &ctype, &notnull, &dflt, &pk); err != nil {
			return nil, err
		}
		cols[name] = true
	}
	return cols, rows.Err()
}

// JournalMode returns the current SQLite journal_mode (read-only).
func (s *Store) JournalMode(ctx context.Context) (string, error) {
	var mode string
	err := s.readDB.QueryRowContext(ctx, "PRAGMA journal_mode").Scan(&mode)
	return strings.ToLower(mode), err
}

// UserVersion returns the current SQLite user_version (read-only).
func (s *Store) UserVersion(ctx context.Context) (int, error) {
	var v int
	err := s.readDB.QueryRowContext(ctx, "PRAGMA user_version").Scan(&v)
	return v, err
}

const jobSelectCols = `id, COALESCE(created, 0), COALESCE(changed, 0), COALESCE(state, ''), COALESCE(request, '{}'),
	conversation, answer, image_manifest, video_manifest, error, parent, COALESCE(restored, 0),
	dedup, actual_model, COALESCE(incomplete, 0), COALESCE(NULLIF(TRIM(owner_key_id), ''), 'local')`

type rowScanner interface {
	Scan(dest ...any) error
}

func scanJobRow(sc rowScanner) (JobRow, error) {
	var row JobRow
	var conv, ans, imgMan, vidMan, errStr, parent, dedup, actModel sql.NullString
	var restored, incomplete int
	if err := sc.Scan(
		&row.ID,
		&row.Created,
		&row.Changed,
		&row.State,
		&row.Request,
		&conv,
		&ans,
		&imgMan,
		&vidMan,
		&errStr,
		&parent,
		&restored,
		&dedup,
		&actModel,
		&incomplete,
		&row.OwnerKeyID,
	); err != nil {
		return JobRow{}, err
	}
	if conv.Valid {
		v := conv.String
		row.Conversation = &v
	}
	if ans.Valid {
		v := ans.String
		row.Answer = &v
	}
	if imgMan.Valid {
		v := imgMan.String
		row.ImageManifest = &v
	}
	if vidMan.Valid {
		v := vidMan.String
		row.VideoManifest = &v
	}
	if errStr.Valid {
		v := errStr.String
		row.Error = &v
	}
	if parent.Valid {
		v := parent.String
		row.Parent = &v
	}
	if dedup.Valid {
		v := dedup.String
		row.Dedup = &v
	}
	if actModel.Valid {
		v := actModel.String
		row.ActualModel = &v
	}
	row.Restored = restored != 0
	row.Incomplete = incomplete != 0
	return row, nil
}

// GetOwnedJob strictly fetches a job belonging to ownerKeyID via readDB (zero write lock).
func (s *Store) GetOwnedJob(ctx context.Context, id, ownerKeyID string) (*JobRow, error) {
	row, err := scanJobRow(s.readDB.QueryRowContext(
		ctx,
		"SELECT "+jobSelectCols+" FROM jobs WHERE id=? AND owner_key_id=?",
		id, ownerKeyID,
	))
	if errors.Is(err, sql.ErrNoRows) {
		return nil, nil
	}
	if err != nil {
		return nil, err
	}
	return &row, nil
}

// GetJobByID fetches a job by ID without owner filtering via readDB (zero write lock).
// Callers MUST enforce authorization (internal callback watcher or direct-loopback jobs:admin).
func (s *Store) GetJobByID(ctx context.Context, id string) (*JobRow, error) {
	row, err := scanJobRow(s.readDB.QueryRowContext(
		ctx,
		"SELECT "+jobSelectCols+" FROM jobs WHERE id=?",
		id,
	))
	if errors.Is(err, sql.ErrNoRows) {
		return nil, nil
	}
	if err != nil {
		return nil, err
	}
	return &row, nil
}

// ListAllJobs lists jobs across all owners ordered by newest first (read-only; for loopback jobs:admin).
func (s *Store) ListAllJobs(ctx context.Context, stateFilter string, limit int) ([]JobRow, error) {
	if limit < 1 {
		limit = 20
	}
	if limit > 100 {
		limit = 100
	}
	var (
		rows *sql.Rows
		err  error
	)
	if stateFilter != "" {
		rows, err = s.readDB.QueryContext(
			ctx,
			"SELECT "+jobSelectCols+" FROM jobs WHERE state=? ORDER BY COALESCE(changed, created, 0) DESC, rowid DESC LIMIT ?",
			stateFilter, limit,
		)
	} else {
		rows, err = s.readDB.QueryContext(
			ctx,
			"SELECT "+jobSelectCols+" FROM jobs ORDER BY COALESCE(changed, created, 0) DESC, rowid DESC LIMIT ?",
			limit,
		)
	}
	if err != nil {
		return nil, err
	}
	defer rows.Close()

	out := make([]JobRow, 0, limit)
	for rows.Next() {
		r, err := scanJobRow(rows)
		if err != nil {
			return nil, err
		}
		out = append(out, r)
	}
	return out, rows.Err()
}

// ListActiveAndQueuedJobs returns all in-flight (starting/sending/running) and queued rows ordered by rowid ASC (read-only).
func (s *Store) ListActiveAndQueuedJobs(ctx context.Context) (inflight []JobRow, queued []JobRow, err error) {
	rows, err := s.readDB.QueryContext(
		ctx,
		"SELECT "+jobSelectCols+" FROM jobs WHERE state IN ('queued','starting','sending','running') ORDER BY rowid ASC",
	)
	if err != nil {
		return nil, nil, err
	}
	defer rows.Close()
	for rows.Next() {
		r, scanErr := scanJobRow(rows)
		if scanErr != nil {
			return nil, nil, scanErr
		}
		if r.State == "queued" {
			queued = append(queued, r)
		} else {
			inflight = append(inflight, r)
		}
	}
	return inflight, queued, rows.Err()
}

// HasChildJob checks whether parentJobID already has a follow-up child job (read-only).
func (s *Store) HasChildJob(ctx context.Context, parentJobID string) (childID string, exists bool, err error) {
	err = s.readDB.QueryRowContext(ctx, "SELECT id FROM jobs WHERE parent=?", parentJobID).Scan(&childID)
	if errors.Is(err, sql.ErrNoRows) {
		return "", false, nil
	}
	if err != nil {
		return "", false, err
	}
	return childID, true, nil
}

// GetJobState returns the current state of any job ID (internal use only, e.g., staging cleanup GC).
func (s *Store) GetJobState(ctx context.Context, id string) (state string, exists bool, err error) {
	err = s.readDB.QueryRowContext(ctx, "SELECT COALESCE(state, '') FROM jobs WHERE id=?", id).Scan(&state)
	if errors.Is(err, sql.ErrNoRows) {
		return "", false, nil
	}
	if err != nil {
		return "", false, err
	}
	return state, true, nil
}

// ListOwnedJobs lists jobs owned by ownerKeyID ordered by newest first (read-only).
func (s *Store) ListOwnedJobs(ctx context.Context, ownerKeyID, stateFilter string, limit int) ([]JobRow, error) {
	if limit < 1 {
		limit = 20
	}
	if limit > 100 {
		limit = 100
	}
	var (
		rows *sql.Rows
		err  error
	)
	if stateFilter != "" {
		rows, err = s.readDB.QueryContext(
			ctx,
			"SELECT "+jobSelectCols+" FROM jobs WHERE owner_key_id=? AND state=? ORDER BY COALESCE(changed, created, 0) DESC, rowid DESC LIMIT ?",
			ownerKeyID, stateFilter, limit,
		)
	} else {
		rows, err = s.readDB.QueryContext(
			ctx,
			"SELECT "+jobSelectCols+" FROM jobs WHERE owner_key_id=? ORDER BY COALESCE(changed, created, 0) DESC, rowid DESC LIMIT ?",
			ownerKeyID, limit,
		)
	}
	if err != nil {
		return nil, err
	}
	defer rows.Close()

	out := make([]JobRow, 0, limit)
	for rows.Next() {
		r, err := scanJobRow(rows)
		if err != nil {
			return nil, err
		}
		out = append(out, r)
	}
	return out, rows.Err()
}

// CountActiveOwnedJobs counts queued/starting/sending/running jobs plus in-flight Flow exports for ownerKeyID (read-only).
func (s *Store) CountActiveOwnedJobs(ctx context.Context, ownerKeyID string) (int, error) {
	return countActiveOwnedWorkQuery(ctx, s.readDB, ownerKeyID)
}

func countActiveOwnedWorkQuery(ctx context.Context, q querier, ownerKeyID string) (int, error) {
	var c int
	if err := q.QueryRowContext(
		ctx,
		"SELECT COUNT(*) FROM jobs WHERE owner_key_id=? AND state IN ('queued','starting','sending','running')",
		ownerKeyID,
	).Scan(&c); err != nil {
		return 0, err
	}
	activeExports, err := countActiveOwnedExportsQuery(ctx, q, ownerKeyID)
	if err != nil {
		return 0, err
	}
	return c + activeExports, nil
}

func countActiveOwnedExportsQuery(ctx context.Context, q querier, ownerKeyID string) (int, error) {
	rows, err := q.QueryContext(
		ctx,
		`SELECT request FROM jobs WHERE owner_key_id=? AND request LIKE '%"exports":%'`,
		ownerKeyID,
	)
	if err != nil {
		return 0, err
	}
	defer rows.Close()
	count := 0
	for rows.Next() {
		var reqText sql.NullString
		if err := rows.Scan(&reqText); err != nil {
			return 0, err
		}
		if !reqText.Valid {
			continue
		}
		if meta := ExtractFlowJobMetadata(reqText.String); meta != nil {
			for _, exp := range meta.Exports {
				if !IsFlowTerminalState(exp.State) {
					count++
				}
			}
		}
	}
	return count, rows.Err()
}

func countDailyOwnedExportsQuery(ctx context.Context, q querier, ownerKeyID string, sinceUTCStart float64) (int, error) {
	rows, err := q.QueryContext(
		ctx,
		`SELECT request FROM jobs WHERE owner_key_id=? AND request LIKE '%"exports":%'`,
		ownerKeyID,
	)
	if err != nil {
		return 0, err
	}
	defer rows.Close()
	sinceSec := int64(sinceUTCStart)
	count := 0
	for rows.Next() {
		var reqText sql.NullString
		if err := rows.Scan(&reqText); err != nil {
			return 0, err
		}
		if !reqText.Valid {
			continue
		}
		if meta := ExtractFlowJobMetadata(reqText.String); meta != nil {
			for _, exp := range meta.Exports {
				if exp.CreatedAt >= sinceSec {
					count++
				}
			}
		}
	}
	return count, rows.Err()
}

// CountDailyOwnedJobs counts jobs (and Flow exports) created by ownerKeyID since UTC day start (read-only).
func (s *Store) CountDailyOwnedJobs(ctx context.Context, ownerKeyID string, sinceUTCStart float64, mediaOnly bool) (int, error) {
	return countDailyOwnedJobsQuery(ctx, s.readDB, ownerKeyID, sinceUTCStart, mediaOnly)
}

type querier interface {
	QueryContext(ctx context.Context, query string, args ...any) (*sql.Rows, error)
	QueryRowContext(ctx context.Context, query string, args ...any) *sql.Row
}

func countDailyOwnedJobsQuery(ctx context.Context, q querier, ownerKeyID string, sinceUTCStart float64, mediaOnly bool) (int, error) {
	exportsToday, err := countDailyOwnedExportsQuery(ctx, q, ownerKeyID, sinceUTCStart)
	if err != nil {
		return 0, err
	}
	if !mediaOnly {
		var c int
		err := q.QueryRowContext(
			ctx,
			"SELECT COUNT(*) FROM jobs WHERE owner_key_id=? AND created>=?",
			ownerKeyID, sinceUTCStart,
		).Scan(&c)
		return c + exportsToday, err
	}
	rows, err := q.QueryContext(
		ctx,
		"SELECT request FROM jobs WHERE owner_key_id=? AND created>=?",
		ownerKeyID, sinceUTCStart,
	)
	if err != nil {
		return 0, err
	}
	defer rows.Close()

	count := 0
	for rows.Next() {
		var reqText sql.NullString
		if err := rows.Scan(&reqText); err != nil {
			return 0, err
		}
		if reqText.Valid && isMediaRequestJSON(reqText.String) {
			count++
		}
	}
	if err := rows.Err(); err != nil {
		return 0, err
	}
	return count + exportsToday, nil
}

func isMediaRequestJSON(raw string) bool {
	var m struct {
		ExpectImage bool `json:"expectImage"`
		ExpectVideo bool `json:"expectVideo"`
	}
	if err := json.Unmarshal([]byte(raw), &m); err != nil {
		return false
	}
	return m.ExpectImage || m.ExpectVideo
}

// QueuePositionForOwnedJob computes the caller's queued position and global queued depth (read-only).
func (s *Store) QueuePositionForOwnedJob(ctx context.Context, id, ownerKeyID string) (forKey int, globalDepth int, err error) {
	if err = s.readDB.QueryRowContext(ctx, "SELECT COUNT(*) FROM jobs WHERE state='queued'").Scan(&globalDepth); err != nil {
		return 0, 0, err
	}
	if err = s.readDB.QueryRowContext(
		ctx,
		"SELECT COUNT(*) FROM jobs WHERE owner_key_id=? AND state='queued' AND rowid <= COALESCE((SELECT rowid FROM jobs WHERE id=? AND owner_key_id=?), 0)",
		ownerKeyID, id, ownerKeyID,
	).Scan(&forKey); err != nil {
		return 0, 0, err
	}
	if forKey < 1 {
		forKey = 1
	}
	if globalDepth < 1 {
		globalDepth = 1
	}
	return forKey, globalDepth, nil
}

// HealthCounts returns global active, global queued, and caller active counts (read-only).
func (s *Store) HealthCounts(ctx context.Context, ownerKeyID string) (activeTotal, queuedTotal, myActive int, err error) {
	if err = s.readDB.QueryRowContext(ctx, "SELECT COUNT(*) FROM jobs WHERE state IN ('starting','sending','running')").Scan(&activeTotal); err != nil {
		return
	}
	if err = s.readDB.QueryRowContext(ctx, "SELECT COUNT(*) FROM jobs WHERE state='queued'").Scan(&queuedTotal); err != nil {
		return
	}
	myActive, err = s.CountActiveOwnedJobs(ctx, ownerKeyID)
	return
}

// LookupIdempotent performs a zero-write-lock fast-path check on readDB for an existing idempotent job.
func (s *Store) LookupIdempotent(ctx context.Context, scopedDedup, ownerKeyID, expectedPayloadSHA256 string) (*JobRow, error) {
	if scopedDedup == "" {
		return nil, nil
	}
	row, err := scanJobRow(s.readDB.QueryRowContext(
		ctx,
		"SELECT "+jobSelectCols+" FROM jobs WHERE dedup=? AND owner_key_id=?",
		scopedDedup, ownerKeyID,
	))
	if errors.Is(err, sql.ErrNoRows) {
		return nil, nil
	}
	if err != nil {
		return nil, err
	}
	storedHash := ExtractStoredPayloadHash(row.Request)
	if storedHash != expectedPayloadSHA256 {
		return nil, ErrIdempotencyConflict
	}
	return &row, nil
}

// DecodeRequestMap decodes a job's request JSON into a map.
func DecodeRequestMap(raw string) map[string]any {
	var m map[string]any
	if err := json.Unmarshal([]byte(raw), &m); err != nil || m == nil {
		return map[string]any{}
	}
	return m
}

// ExtractStoredPayloadHash extracts gateway_payload_sha256 from a stored job request JSON.
func ExtractStoredPayloadHash(raw string) string {
	m := DecodeRequestMap(raw)
	s, _ := m["gateway_payload_sha256"].(string)
	return s
}

// EnqueueParams contains validated parameters for atomic tenant-scoped job insertion.
type EnqueueParams struct {
	JobID                   string // Optional pre-generated 32-hex ID (required when staging attachments before insert).
	OwnerKeyID              string
	AllowCrossOwnerParent   bool // Only true for direct-loopback jobs:admin callers.
	AllowTaskParent         bool // Only true for POST /v1/jobs/{id}/followup after direct-loopback + jobs scope verification.
	ScopedDedup             string
	PayloadSHA256           string
	ParentJobID             string
	FollowupPromptFormatter func(prompt, project string) (string, error)
	RequestPayload          map[string]any
	IsMedia                 bool
	MaxConcurrentJobs       int
	DailyJobQuota           int
	DailyMediaQuota         int
}

// EnqueueResult reports the enqueued or replayed job row.
type EnqueueResult struct {
	Row      JobRow
	Replayed bool
	UTCDay   UTCDayBounds
}

// EnqueueJob atomically enforces idempotency, parent ownership/single-branching, per-key concurrency,
// daily job quota, and daily media quota inside a single BEGIN IMMEDIATE transaction.
func (s *Store) EnqueueJob(ctx context.Context, params EnqueueParams) (EnqueueResult, error) {
	now := s.now()
	utc := ComputeUTCDayBounds(now)

	// Fast read-only idempotency check (zero write lock on replay!).
	if params.ScopedDedup != "" {
		existing, err := s.LookupIdempotent(ctx, params.ScopedDedup, params.OwnerKeyID, params.PayloadSHA256)
		if err != nil {
			return EnqueueResult{UTCDay: utc}, err
		}
		if existing != nil {
			return EnqueueResult{Row: *existing, Replayed: true, UTCDay: utc}, nil
		}
	}

	conn, err := s.writeDB.Conn(ctx)
	if err != nil {
		return EnqueueResult{UTCDay: utc}, err
	}
	defer conn.Close()

	if _, err := conn.ExecContext(ctx, "BEGIN IMMEDIATE"); err != nil {
		return EnqueueResult{UTCDay: utc}, err
	}
	committed := false
	defer func() {
		if !committed {
			_, _ = conn.ExecContext(context.Background(), "ROLLBACK")
		}
	}()

	// Re-check idempotency inside write transaction to prevent concurrent race on same key.
	if params.ScopedDedup != "" {
		existing, err := scanJobRow(conn.QueryRowContext(
			ctx,
			"SELECT "+jobSelectCols+" FROM jobs WHERE dedup=? AND owner_key_id=?",
			params.ScopedDedup, params.OwnerKeyID,
		))
		if err == nil {
			if ExtractStoredPayloadHash(existing.Request) != params.PayloadSHA256 {
				return EnqueueResult{UTCDay: utc}, ErrIdempotencyConflict
			}
			if _, err := conn.ExecContext(ctx, "COMMIT"); err != nil {
				return EnqueueResult{UTCDay: utc}, err
			}
			committed = true
			return EnqueueResult{Row: existing, Replayed: true, UTCDay: utc}, nil
		} else if !errors.Is(err, sql.ErrNoRows) {
			return EnqueueResult{UTCDay: utc}, err
		}
	}

	finalReq := cloneMap(params.RequestPayload)
	if params.ParentJobID != "" {
		var (
			prior JobRow
			err   error
		)
		if params.AllowCrossOwnerParent {
			prior, err = scanJobRow(conn.QueryRowContext(
				ctx,
				"SELECT "+jobSelectCols+" FROM jobs WHERE id=?",
				params.ParentJobID,
			))
		} else {
			prior, err = scanJobRow(conn.QueryRowContext(
				ctx,
				"SELECT "+jobSelectCols+" FROM jobs WHERE id=? AND owner_key_id=?",
				params.ParentJobID, params.OwnerKeyID,
			))
		}
		if errors.Is(err, sql.ErrNoRows) {
			return EnqueueResult{UTCDay: utc}, ErrJobNotFound
		}
		if err != nil {
			return EnqueueResult{UTCDay: utc}, err
		}

		oldDict := DecodeRequestMap(prior.Request)
		oldPrompt, _ := oldDict["prompt"].(string)
		parentMode, _ := oldDict["mode"].(string)
		if parentMode != "task" {
			parentMode = "chat"
		}
		// P0-1 fail-closed gate: never allow follow-ups onto mode='task' parents unless caller
		// explicitly passed loopback + jobs scope authorization via POST /v1/jobs/{id}/followup.
		if parentMode == "task" && !params.AllowTaskParent {
			return EnqueueResult{UTCDay: utc}, ErrTaskParentForbidden
		}

		if prior.State != "done" || prior.Conversation == nil || strings.TrimSpace(*prior.Conversation) == "" || strings.HasPrefix(*prior.Conversation, "google-flow:") {
			return EnqueueResult{UTCDay: utc}, ErrParentNotReady
		}

		var childID string
		err = conn.QueryRowContext(ctx, "SELECT id FROM jobs WHERE parent=?", params.ParentJobID).Scan(&childID)
		if err == nil {
			return EnqueueResult{UTCDay: utc}, ErrConversationBranched
		} else if !errors.Is(err, sql.ErrNoRows) {
			return EnqueueResult{UTCDay: utc}, err
		}

		oldProject, _ := oldDict["project"].(string)

		effectivePrompt, _ := finalReq["prompt"].(string)
		if parentMode == "task" && oldProject != "" && params.FollowupPromptFormatter != nil {
			formatted, fmtErr := params.FollowupPromptFormatter(effectivePrompt, oldProject)
			if fmtErr != nil {
				return EnqueueResult{UTCDay: utc}, fmtErr
			}
			effectivePrompt = formatted
		}
		if effectivePrompt == oldPrompt {
			const marker = "\n\n[turn-followup]"
			if UTF16Len(effectivePrompt)+UTF16Len(marker) > MaxPromptChars {
				return EnqueueResult{UTCDay: utc}, ErrContextLengthExceeded
			}
			effectivePrompt += marker
		}

		merged := cloneMap(oldDict)
		for _, dropKey := range []string{
			"imageOutputDirectory", "expectImage", "imageAspectRatio",
			"videoOutputDirectory", "expectVideo", "videoDuration", "videoAspectRatio", "videoFormat",
			"mediaRawPrompt", "mediaProvider", "flowAttempted", "flowFallbackReason",
			"attachments",
		} {
			delete(merged, dropKey)
		}
		merged["op"] = "submit"
		if parentMode == "task" {
			merged["mode"] = "task"
			merged["thinking"] = nil
		} else {
			delete(merged, "project")
			merged["mode"] = "chat"
			merged["folder"] = nil
		}
		merged["prompt"] = effectivePrompt
		if t, ok := finalReq["timeout"]; ok {
			merged["timeout"] = t
		}
		if atts, ok := finalReq["attachments"]; ok {
			merged["attachments"] = atts
		}
		merged["conversation"] = *prior.Conversation
		merged["previous"] = oldPrompt
		if prevModel, ok := oldDict["gateway_requested_model"].(string); ok && prevModel != "" {
			merged["gateway_requested_model"] = prevModel
		} else if reqModel, ok := finalReq["gateway_requested_model"]; ok {
			merged["gateway_requested_model"] = reqModel
		}
		merged["gateway_payload_sha256"] = params.PayloadSHA256
		merged["gateway_kind"] = "ask"
		finalReq = merged
	}

	// Enforce per-key active concurrency limit atomically (includes active Flow exports).
	if params.MaxConcurrentJobs > 0 {
		active, err := countActiveOwnedWorkQuery(ctx, conn, params.OwnerKeyID)
		if err != nil {
			return EnqueueResult{UTCDay: utc}, err
		}
		if active >= params.MaxConcurrentJobs {
			return EnqueueResult{UTCDay: utc}, ErrConcurrencyLimit
		}
	}

	// Enforce per-key daily total job quota atomically.
	if params.DailyJobQuota > 0 {
		usedToday, err := countDailyOwnedJobsQuery(ctx, conn, params.OwnerKeyID, utc.StartTS, false)
		if err != nil {
			return EnqueueResult{UTCDay: utc}, err
		}
		if usedToday >= params.DailyJobQuota {
			return EnqueueResult{UTCDay: utc}, ErrDailyJobQuota
		}
	}

	// Enforce per-key daily media generation quota atomically (explicit 0 blocks all media generation).
	if params.IsMedia {
		if params.DailyMediaQuota <= 0 {
			return EnqueueResult{UTCDay: utc}, ErrDailyMediaQuota
		}
		mediaUsedToday, err := countDailyOwnedJobsQuery(ctx, conn, params.OwnerKeyID, utc.StartTS, true)
		if err != nil {
			return EnqueueResult{UTCDay: utc}, err
		}
		if mediaUsedToday >= params.DailyMediaQuota {
			return EnqueueResult{UTCDay: utc}, ErrDailyMediaQuota
		}
	}

	jobID := params.JobID
	if jobID == "" {
		jobID, err = NewJobID()
		if err != nil {
			return EnqueueResult{UTCDay: utc}, err
		}
	}

	reqBytes, err := json.Marshal(finalReq)
	if err != nil {
		return EnqueueResult{UTCDay: utc}, fmt.Errorf("marshal job request: %w", err)
	}
	nowTS := float64(now.UnixNano()) / 1e9

	var parentVal any
	if params.ParentJobID != "" {
		parentVal = params.ParentJobID
	}
	var dedupVal any
	if params.ScopedDedup != "" {
		dedupVal = params.ScopedDedup
	}

	if _, err := conn.ExecContext(
		ctx,
		"INSERT INTO jobs(id,created,changed,state,request,parent,dedup,owner_key_id) VALUES(?,?,?,'queued',?,?,?,?)",
		jobID, nowTS, nowTS, string(reqBytes), parentVal, dedupVal, params.OwnerKeyID,
	); err != nil {
		return EnqueueResult{UTCDay: utc}, err
	}

	createdRow, err := scanJobRow(conn.QueryRowContext(ctx, "SELECT "+jobSelectCols+" FROM jobs WHERE id=?", jobID))
	if err != nil {
		return EnqueueResult{UTCDay: utc}, err
	}
	if _, err := conn.ExecContext(ctx, "COMMIT"); err != nil {
		return EnqueueResult{UTCDay: utc}, err
	}
	committed = true
	s.notify()
	return EnqueueResult{Row: createdRow, Replayed: false, UTCDay: utc}, nil
}

// CancelOwnedJob cancels an owned queued job directly or writes <job_id>.cancel for an in-flight job.
func (s *Store) CancelOwnedJob(ctx context.Context, jobID, ownerKeyID string) (row JobRow, signaledRunner bool, err error) {
	return s.CancelJob(ctx, jobID, ownerKeyID, false, false)
}

// CancelJob cancels a queued job directly, writes <job_id>.cancel for an in-flight job,
// or force-cancels any busy job when force=true (matching Swift WorkerClient.cancel(force: true)).
// When allowAnyOwner is false, strict owner_key_id isolation is enforced.
func (s *Store) CancelJob(ctx context.Context, jobID, ownerKeyID string, force, allowAnyOwner bool) (row JobRow, signaledRunner bool, err error) {
	conn, err := s.writeDB.Conn(ctx)
	if err != nil {
		return JobRow{}, false, err
	}
	defer conn.Close()

	if _, err := conn.ExecContext(ctx, "BEGIN IMMEDIATE"); err != nil {
		return JobRow{}, false, err
	}
	committed := false
	defer func() {
		if !committed {
			_, _ = conn.ExecContext(context.Background(), "ROLLBACK")
		}
	}()

	var cur JobRow
	if allowAnyOwner {
		cur, err = scanJobRow(conn.QueryRowContext(
			ctx,
			"SELECT "+jobSelectCols+" FROM jobs WHERE id=?",
			jobID,
		))
	} else {
		cur, err = scanJobRow(conn.QueryRowContext(
			ctx,
			"SELECT "+jobSelectCols+" FROM jobs WHERE id=? AND owner_key_id=?",
			jobID, ownerKeyID,
		))
	}
	if errors.Is(err, sql.ErrNoRows) {
		return JobRow{}, false, ErrJobNotFound
	}
	if err != nil {
		return JobRow{}, false, err
	}

	if cur.State == "done" || cur.State == "error" || cur.State == "unconfirmed" {
		return cur, false, ErrJobNotCancellable
	}

	nowTS := float64(s.now().UnixNano()) / 1e9
	if cur.State == "queued" {
		if allowAnyOwner {
			_, err = conn.ExecContext(
				ctx,
				"UPDATE jobs SET state='canceled', changed=?, parent=NULL WHERE id=? AND state='queued'",
				nowTS, jobID,
			)
		} else {
			_, err = conn.ExecContext(
				ctx,
				"UPDATE jobs SET state='canceled', changed=?, parent=NULL WHERE id=? AND owner_key_id=? AND state='queued'",
				nowTS, jobID, ownerKeyID,
			)
		}
		if err != nil {
			return JobRow{}, false, err
		}
	} else if IsBusyState(cur.State) {
		if force {
			if allowAnyOwner {
				_, err = conn.ExecContext(
					ctx,
					"UPDATE jobs SET state='canceled', changed=?, error='force_canceled', parent=NULL WHERE id=? AND state IN ('queued','starting','sending','running')",
					nowTS, jobID,
				)
			} else {
				_, err = conn.ExecContext(
					ctx,
					"UPDATE jobs SET state='canceled', changed=?, error='force_canceled', parent=NULL WHERE id=? AND owner_key_id=? AND state IN ('queued','starting','sending','running')",
					nowTS, jobID, ownerKeyID,
				)
			}
			if err != nil {
				return JobRow{}, false, err
			}
			_ = os.Remove(filepath.Join(s.dataDir, jobID+".cancel"))
		} else {
			_ = writeCancelMarker(s.dataDir, jobID)
			signaledRunner = true
		}
	}

	var updated JobRow
	if allowAnyOwner {
		updated, err = scanJobRow(conn.QueryRowContext(
			ctx,
			"SELECT "+jobSelectCols+" FROM jobs WHERE id=?",
			jobID,
		))
	} else {
		updated, err = scanJobRow(conn.QueryRowContext(
			ctx,
			"SELECT "+jobSelectCols+" FROM jobs WHERE id=? AND owner_key_id=?",
			jobID, ownerKeyID,
		))
	}
	if err != nil {
		return JobRow{}, false, err
	}
	if _, err := conn.ExecContext(ctx, "COMMIT"); err != nil {
		return JobRow{}, false, err
	}
	committed = true
	s.notify()
	return updated, signaledRunner, nil
}

// EnqueueMaintenance inserts a maintenance command (such as answer_question) for Swift GeminiWorker.app
// without modifying the queue.sqlite schema.
func (s *Store) EnqueueMaintenance(ctx context.Context, op string, payload map[string]any) (string, error) {
	reqID, err := NewJobID()
	if err != nil {
		return "", err
	}
	var payloadVal any
	if payload != nil {
		b, err := json.Marshal(payload)
		if err != nil {
			return "", fmt.Errorf("marshal maintenance payload: %w", err)
		}
		payloadVal = string(b)
	}
	nowTS := float64(s.now().UnixNano()) / 1e9
	if _, err := s.writeDB.ExecContext(
		ctx,
		"INSERT INTO maintenance(id,op,requested,payload) VALUES(?,?,?,?)",
		reqID, op, nowTS, payloadVal,
	); err != nil {
		return "", err
	}
	_ = s.touchProbeFile()
	s.notify()
	return reqID, nil
}

// GetMaintenanceResult polls the maintenance table read-only for completion of reqID.
func (s *Store) GetMaintenanceResult(ctx context.Context, reqID string) (done bool, resultJSON string, errText string, err error) {
	var doneTS sql.NullFloat64
	var res, errCol sql.NullString
	err = s.readDB.QueryRowContext(
		ctx,
		"SELECT done, result, error FROM maintenance WHERE id=?",
		reqID,
	).Scan(&doneTS, &res, &errCol)
	if errors.Is(err, sql.ErrNoRows) {
		return false, "", "", nil
	}
	if err != nil {
		return false, "", "", err
	}
	if !doneTS.Valid {
		return false, "", "", nil
	}
	return true, res.String, errCol.String, nil
}

// RequestRecovery inserts or replaces a read-only recovery row for jobID in queue.sqlite.
// Never resends a prompt; instructs Swift GeminiWorker.app to re-read the existing conversation.
func (s *Store) RequestRecovery(ctx context.Context, jobID string, allowSwitch bool) error {
	nowTS := float64(s.now().UnixNano()) / 1e9
	sw := 0
	if allowSwitch {
		sw = 1
	}
	if _, err := s.writeDB.ExecContext(
		ctx,
		"INSERT OR REPLACE INTO recovery(id,requested,error,allow_switch) VALUES(?,?,NULL,?)",
		jobID, nowTS, sw,
	); err != nil {
		return err
	}
	s.notify()
	return nil
}

// GetRecoveryState polls the recovery table read-only for jobID.
// When Swift GeminiWorker.app completes recovery, it deletes the row (exists == false).
func (s *Store) GetRecoveryState(ctx context.Context, jobID string) (exists bool, errText string, err error) {
	var errCol sql.NullString
	err = s.readDB.QueryRowContext(
		ctx,
		"SELECT error FROM recovery WHERE id=?",
		jobID,
	).Scan(&errCol)
	if errors.Is(err, sql.ErrNoRows) {
		return false, "", nil
	}
	if err != nil {
		return false, "", err
	}
	return true, errCol.String, nil
}

// CompleteFirstPendingMaintenanceForTest marks the oldest pending maintenance row done (exported for integration tests).
func (s *Store) CompleteFirstPendingMaintenanceForTest(ctx context.Context, resultJSON, errText string) bool {
	var id string
	if err := s.readDB.QueryRowContext(ctx, "SELECT id FROM maintenance WHERE done IS NULL ORDER BY requested ASC LIMIT 1").Scan(&id); err != nil {
		return false
	}
	nowTS := float64(s.now().UnixNano()) / 1e9
	var errVal any
	if strings.TrimSpace(errText) != "" {
		errVal = errText
	}
	res, err := s.writeDB.ExecContext(
		ctx,
		"UPDATE maintenance SET done=?, result=?, error=? WHERE id=? AND done IS NULL",
		nowTS, resultJSON, errVal, id,
	)
	if err != nil {
		return false
	}
	n, _ := res.RowsAffected()
	return n > 0
}

// ClearRecoveryForTest deletes a recovery row to simulate Swift runner completing read-only recovery (exported for integration tests).
func (s *Store) ClearRecoveryForTest(ctx context.Context, jobID string) error {
	_, err := s.writeDB.ExecContext(ctx, "DELETE FROM recovery WHERE id=?", jobID)
	return err
}

func (s *Store) touchProbeFile() error {
	p := filepath.Join(s.dataDir, "probe")
	now := time.Now()
	if err := os.Chtimes(p, now, now); err == nil {
		return nil
	}
	return os.WriteFile(p, nil, 0o600)
}

// CancelOnDisconnect cancels a queued job immediately (or signals .cancel for a running job) when
// an exclusive caller disconnects. Never interrupts starting/sending mid-AX keystrokes.
func (s *Store) CancelOnDisconnect(ctx context.Context, jobID, ownerKeyID string) (action string) {
	// Read-only pre-check avoids touching writeDB when already terminal or mid-send.
	cur, err := s.GetOwnedJob(ctx, jobID, ownerKeyID)
	if err != nil || cur == nil {
		return ""
	}
	if cur.State == "queued" {
		nowTS := float64(s.now().UnixNano()) / 1e9
		res, err := s.writeDB.ExecContext(
			ctx,
			"UPDATE jobs SET state='canceled', error='client_disconnected', changed=?, parent=NULL WHERE id=? AND owner_key_id=? AND state='queued'",
			nowTS, jobID, ownerKeyID,
		)
		if err == nil {
			if n, _ := res.RowsAffected(); n > 0 {
				s.notify()
				return "canceled_queued"
			}
		}
		return ""
	}
	if cur.State == "running" {
		_ = writeCancelMarker(s.dataDir, jobID)
		s.notify()
		return "cancel_requested_running"
	}
	return ""
}

// HasCancelMarker checks if <dataDir>/<job_id>.cancel exists.
func (s *Store) HasCancelMarker(jobID string) bool {
	_, err := os.Stat(filepath.Join(s.dataDir, jobID+".cancel"))
	return err == nil
}

func writeCancelMarker(dataDir, jobID string) error {
	p := filepath.Join(dataDir, jobID+".cancel")
	return os.WriteFile(p, nil, 0o600)
}

// IsPaused reports whether <dataDir>/paused exists.
func (s *Store) IsPaused() bool {
	_, err := os.Stat(filepath.Join(s.dataDir, "paused"))
	return err == nil
}

// RunnerSnapshot loads <dataDir>/ready.json if present.
func (s *Store) RunnerSnapshot() map[string]any {
	return ReadJSONFileMap(filepath.Join(s.dataDir, "ready.json"))
}

// IsRunnerOnline probes <dataDir>/runner.lock with a non-blocking flock without creating missing files.
func (s *Store) IsRunnerOnline() bool {
	lockPath := filepath.Join(s.dataDir, "runner.lock")
	if _, err := os.Stat(lockPath); err != nil {
		return false
	}
	fd, err := unix.Open(lockPath, unix.O_RDWR|unix.O_CLOEXEC, 0o600)
	if err != nil {
		return false
	}
	defer unix.Close(fd)
	err = unix.Flock(fd, unix.LOCK_EX|unix.LOCK_NB)
	if err == nil {
		_ = unix.Flock(fd, unix.LOCK_UN)
		return false
	}
	return errors.Is(err, syscall.EWOULDBLOCK) || errors.Is(err, syscall.EAGAIN)
}

// FinishJobForTest updates a job state/answer/manifests directly (exported only for integration tests).
func (s *Store) UpdateJobForTest(ctx context.Context, id, state string, answer, errStr, actualModel, conversation, imageManifest, videoManifest *string, incomplete bool) error {
	nowTS := float64(s.now().UnixNano()) / 1e9
	inc := 0
	if incomplete {
		inc = 1
	}
	_, err := s.writeDB.ExecContext(
		ctx,
		`UPDATE jobs
		 SET state=?, changed=?, answer=COALESCE(?, answer), error=?, actual_model=COALESCE(?, actual_model),
		     conversation=COALESCE(?, conversation), image_manifest=COALESCE(?, image_manifest),
		     video_manifest=COALESCE(?, video_manifest), incomplete=?
		 WHERE id=?`,
		state, nowTS, answer, errStr, actualModel, conversation, imageManifest, videoManifest, inc, id,
	)
	return err
}

// FlowSubmittingConversation marks an atomically reserved Gateway-owned Flow UDS job before UDS enqueue settles.
const FlowSubmittingConversation = "google-flow:gw:submitting"

// FlowGatewayConversationPrefix marks a Gateway-managed Flow UDS job so Swift DesktopQueue ignores it in Gemini.app.
const FlowGatewayConversationPrefix = "google-flow:gw:"

// ReserveFlowJob atomically checks idempotency, concurrency, daily job quota, and daily media quota,
// and reserves the row in state='running' with conversation='google-flow:gw:submitting'.
func (s *Store) ReserveFlowJob(ctx context.Context, params EnqueueParams) (EnqueueResult, error) {
	now := s.now()
	utc := ComputeUTCDayBounds(now)

	if params.ScopedDedup != "" {
		existing, err := s.LookupIdempotent(ctx, params.ScopedDedup, params.OwnerKeyID, params.PayloadSHA256)
		if err != nil {
			return EnqueueResult{UTCDay: utc}, err
		}
		if existing != nil {
			return EnqueueResult{Row: *existing, Replayed: true, UTCDay: utc}, nil
		}
	}

	conn, err := s.writeDB.Conn(ctx)
	if err != nil {
		return EnqueueResult{UTCDay: utc}, err
	}
	defer conn.Close()

	if _, err := conn.ExecContext(ctx, "BEGIN IMMEDIATE"); err != nil {
		return EnqueueResult{UTCDay: utc}, err
	}
	committed := false
	defer func() {
		if !committed {
			_, _ = conn.ExecContext(context.Background(), "ROLLBACK")
		}
	}()

	if params.ScopedDedup != "" {
		existing, err := scanJobRow(conn.QueryRowContext(
			ctx,
			"SELECT "+jobSelectCols+" FROM jobs WHERE dedup=? AND owner_key_id=?",
			params.ScopedDedup, params.OwnerKeyID,
		))
		if err == nil {
			if ExtractStoredPayloadHash(existing.Request) != params.PayloadSHA256 {
				return EnqueueResult{UTCDay: utc}, ErrIdempotencyConflict
			}
			if _, err := conn.ExecContext(ctx, "COMMIT"); err != nil {
				return EnqueueResult{UTCDay: utc}, err
			}
			committed = true
			return EnqueueResult{Row: existing, Replayed: true, UTCDay: utc}, nil
		} else if !errors.Is(err, sql.ErrNoRows) {
			return EnqueueResult{UTCDay: utc}, err
		}
	}

	if params.MaxConcurrentJobs > 0 {
		active, err := countActiveOwnedWorkQuery(ctx, conn, params.OwnerKeyID)
		if err != nil {
			return EnqueueResult{UTCDay: utc}, err
		}
		if active >= params.MaxConcurrentJobs {
			return EnqueueResult{UTCDay: utc}, ErrConcurrencyLimit
		}
	}

	if params.DailyJobQuota > 0 {
		usedToday, err := countDailyOwnedJobsQuery(ctx, conn, params.OwnerKeyID, utc.StartTS, false)
		if err != nil {
			return EnqueueResult{UTCDay: utc}, err
		}
		if usedToday >= params.DailyJobQuota {
			return EnqueueResult{UTCDay: utc}, ErrDailyJobQuota
		}
	}

	if params.IsMedia {
		if params.DailyMediaQuota <= 0 {
			return EnqueueResult{UTCDay: utc}, ErrDailyMediaQuota
		}
		mediaUsedToday, err := countDailyOwnedJobsQuery(ctx, conn, params.OwnerKeyID, utc.StartTS, true)
		if err != nil {
			return EnqueueResult{UTCDay: utc}, err
		}
		if mediaUsedToday >= params.DailyMediaQuota {
			return EnqueueResult{UTCDay: utc}, ErrDailyMediaQuota
		}
	}

	jobID := params.JobID
	if jobID == "" {
		jobID, err = NewJobID()
		if err != nil {
			return EnqueueResult{UTCDay: utc}, err
		}
	}

	reqBytes, err := json.Marshal(cloneMap(params.RequestPayload))
	if err != nil {
		return EnqueueResult{UTCDay: utc}, fmt.Errorf("marshal job request: %w", err)
	}
	nowTS := float64(now.UnixNano()) / 1e9

	var dedupVal any
	if params.ScopedDedup != "" {
		dedupVal = params.ScopedDedup
	}

	if _, err := conn.ExecContext(
		ctx,
		`INSERT INTO jobs(id,created,changed,state,request,conversation,actual_model,dedup,owner_key_id)
		 VALUES(?,?,?,'running',?,?,'google-flow:pending',?,?)`,
		jobID, nowTS, nowTS, string(reqBytes), FlowSubmittingConversation, dedupVal, params.OwnerKeyID,
	); err != nil {
		return EnqueueResult{UTCDay: utc}, err
	}

	createdRow, err := scanJobRow(conn.QueryRowContext(ctx, "SELECT "+jobSelectCols+" FROM jobs WHERE id=?", jobID))
	if err != nil {
		return EnqueueResult{UTCDay: utc}, err
	}
	if err := ctx.Err(); err != nil {
		return EnqueueResult{UTCDay: utc}, err
	}
	if _, err := conn.ExecContext(context.Background(), "COMMIT"); err != nil {
		return EnqueueResult{UTCDay: utc}, err
	}
	committed = true
	return EnqueueResult{Row: createdRow, Replayed: false, UTCDay: utc}, nil
}

// DeletePendingFlowJob deletes a reserved Flow job if pre-enqueue validation/credits failed before dispatch.
func (s *Store) DeletePendingFlowJob(ctx context.Context, jobID, ownerKeyID string) error {
	_, err := s.writeDB.ExecContext(
		ctx,
		"DELETE FROM jobs WHERE id=? AND owner_key_id=? AND state='running' AND conversation=?",
		jobID, ownerKeyID, FlowSubmittingConversation,
	)
	return err
}

// BindFlowJob binds a reserved Flow job row to its upstream Flow UDS job ID and initial metadata.
func (s *Store) BindFlowJob(ctx context.Context, jobID, flowJobID, actualModel string, meta FlowJobMetadata) (JobRow, error) {
	conn, err := s.writeDB.Conn(ctx)
	if err != nil {
		return JobRow{}, err
	}
	defer conn.Close()

	if _, err := conn.ExecContext(ctx, "BEGIN IMMEDIATE"); err != nil {
		return JobRow{}, err
	}
	committed := false
	defer func() {
		if !committed {
			_, _ = conn.ExecContext(context.Background(), "ROLLBACK")
		}
	}()

	cur, err := scanJobRow(conn.QueryRowContext(ctx, "SELECT "+jobSelectCols+" FROM jobs WHERE id=?", jobID))
	if err != nil {
		return JobRow{}, err
	}
	reqMap := DecodeRequestMap(cur.Request)
	reqMap["gateway_flow"] = meta
	reqBytes, err := json.Marshal(reqMap)
	if err != nil {
		return JobRow{}, err
	}
	nowTS := float64(s.now().UnixNano()) / 1e9
	conv := FlowGatewayConversationPrefix + flowJobID
	var actVal any
	if strings.TrimSpace(actualModel) != "" {
		actVal = actualModel
	}
	if _, err := conn.ExecContext(
		ctx,
		`UPDATE jobs SET changed=?, conversation=?, actual_model=COALESCE(?, actual_model), request=? WHERE id=?`,
		nowTS, conv, actVal, string(reqBytes), jobID,
	); err != nil {
		return JobRow{}, err
	}
	updated, err := scanJobRow(conn.QueryRowContext(ctx, "SELECT "+jobSelectCols+" FROM jobs WHERE id=?", jobID))
	if err != nil {
		return JobRow{}, err
	}
	if _, err := conn.ExecContext(ctx, "COMMIT"); err != nil {
		return JobRow{}, err
	}
	committed = true
	return updated, nil
}

// RequeueFlowFallbackToGemini transitions a Flow-reserved or Flow-failed auto job to 'queued' for single-shot Gemini App fallback.
func (s *Store) RequeueFlowFallbackToGemini(ctx context.Context, jobID, ownerKeyID, fallbackReason string, extraReqPatch map[string]any) (JobRow, error) {
	conn, err := s.writeDB.Conn(ctx)
	if err != nil {
		return JobRow{}, err
	}
	defer conn.Close()

	if _, err := conn.ExecContext(ctx, "BEGIN IMMEDIATE"); err != nil {
		return JobRow{}, err
	}
	committed := false
	defer func() {
		if !committed {
			_, _ = conn.ExecContext(context.Background(), "ROLLBACK")
		}
	}()

	cur, err := scanJobRow(conn.QueryRowContext(
		ctx,
		"SELECT "+jobSelectCols+" FROM jobs WHERE id=? AND owner_key_id=?",
		jobID, ownerKeyID,
	))
	if err != nil {
		return JobRow{}, err
	}
	if cur.State != "running" || cur.Conversation == nil || !strings.HasPrefix(*cur.Conversation, "google-flow:") {
		return cur, nil
	}
	reqMap := DecodeRequestMap(cur.Request)
	reqMap["flowAttempted"] = true
	if len(fallbackReason) > 300 {
		fallbackReason = fallbackReason[:300]
	}
	reqMap["flowFallbackReason"] = fallbackReason
	for k, v := range extraReqPatch {
		reqMap[k] = v
	}
	reqBytes, err := json.Marshal(reqMap)
	if err != nil {
		return JobRow{}, err
	}
	nowTS := float64(s.now().UnixNano()) / 1e9
	if _, err := conn.ExecContext(
		ctx,
		`UPDATE jobs
		 SET state='queued', changed=?, conversation=NULL, actual_model=NULL, restored=0,
		     error=NULL, answer=NULL, incomplete=0, request=?
		 WHERE id=? AND owner_key_id=? AND state='running'`,
		nowTS, string(reqBytes), jobID, ownerKeyID,
	); err != nil {
		return JobRow{}, err
	}
	updated, err := scanJobRow(conn.QueryRowContext(ctx, "SELECT "+jobSelectCols+" FROM jobs WHERE id=?", jobID))
	if err != nil {
		return JobRow{}, err
	}
	if _, err := conn.ExecContext(ctx, "COMMIT"); err != nil {
		return JobRow{}, err
	}
	committed = true
	s.notify()
	return updated, nil
}

// UpdateFlowJobState atomically updates Flow progress/terminal state, manifests, and gateway_flow metadata.
// Preserves existing exports[] so concurrent export records are never clobbered.
func (s *Store) UpdateFlowJobState(
	ctx context.Context,
	jobID string,
	state string,
	answer *string,
	errStr *string,
	actualModel *string,
	imageManifest *string,
	videoManifest *string,
	meta FlowJobMetadata,
) error {
	conn, err := s.writeDB.Conn(ctx)
	if err != nil {
		return err
	}
	defer conn.Close()

	if _, err := conn.ExecContext(ctx, "BEGIN IMMEDIATE"); err != nil {
		return err
	}
	committed := false
	defer func() {
		if !committed {
			_, _ = conn.ExecContext(context.Background(), "ROLLBACK")
		}
	}()

	cur, err := scanJobRow(conn.QueryRowContext(ctx, "SELECT "+jobSelectCols+" FROM jobs WHERE id=?", jobID))
	if err != nil {
		return err
	}
	// Never regress a terminal job back to a busy state.
	if !IsBusyState(cur.State) && IsBusyState(state) {
		if _, err := conn.ExecContext(ctx, "COMMIT"); err != nil {
			return err
		}
		committed = true
		return nil
	}

	reqMap := DecodeRequestMap(cur.Request)
	if existingMeta := ExtractFlowJobMetadata(cur.Request); existingMeta != nil {
		if len(meta.Exports) == 0 && len(existingMeta.Exports) > 0 {
			meta.Exports = existingMeta.Exports
		}
		if meta.FlowJobID == "" {
			meta.FlowJobID = existingMeta.FlowJobID
		}
		if meta.FlowKind == "" {
			meta.FlowKind = existingMeta.FlowKind
		}
		if meta.FlowModel == "" {
			meta.FlowModel = existingMeta.FlowModel
		}
		if meta.Resolution == "" {
			meta.Resolution = existingMeta.Resolution
		}
		if meta.DownloadQuality == "" {
			meta.DownloadQuality = existingMeta.DownloadQuality
		}
		if existingMeta.CancelRequested && IsBusyState(state) {
			meta.CancelRequested = true
		}
	}
	reqMap["gateway_flow"] = meta
	reqBytes, err := json.Marshal(reqMap)
	if err != nil {
		return err
	}

	nowTS := float64(s.now().UnixNano()) / 1e9
	if _, err := conn.ExecContext(
		ctx,
		`UPDATE jobs
		 SET state=?, changed=?, request=?,
		     answer=COALESCE(?, answer),
		     error=?,
		     actual_model=COALESCE(?, actual_model),
		     image_manifest=COALESCE(?, image_manifest),
		     video_manifest=COALESCE(?, video_manifest)
		 WHERE id=?`,
		state, nowTS, string(reqBytes), answer, errStr, actualModel, imageManifest, videoManifest, jobID,
	); err != nil {
		return err
	}
	if _, err := conn.ExecContext(ctx, "COMMIT"); err != nil {
		return err
	}
	committed = true
	return nil
}

// ReserveFlowExportParams defines atomic quota, concurrency, and per-job export cap parameters.
type ReserveFlowExportParams struct {
	SourceJobID       string
	OwnerKeyID        string
	ClipIndex         int
	Quality           string
	CallerRequestID   string
	MaxConcurrentJobs int
	DailyJobQuota     int
	DailyMediaQuota   int
	MaxExportsPerJob  int
}

// ReserveFlowExportResult describes either an atomic export reservation or an existing idempotent replay.
type ReserveFlowExportResult struct {
	ReservationID string
	Replayed      bool
	Existing      *FlowExportRecord
	UTCDay        UTCDayBounds
}

// ReserveFlowExport atomically checks idempotent replay/conflict, per-job export cap,
// per-key concurrency, daily job quota, and daily media quota, and inserts a 'submitting'
// export placeholder inside a single BEGIN IMMEDIATE transaction.
func (s *Store) ReserveFlowExport(ctx context.Context, params ReserveFlowExportParams) (ReserveFlowExportResult, error) {
	now := s.now()
	utc := ComputeUTCDayBounds(now)
	maxPerJob := params.MaxExportsPerJob
	if maxPerJob <= 0 {
		maxPerJob = MaxExportsPerJob
	}

	conn, err := s.writeDB.Conn(ctx)
	if err != nil {
		return ReserveFlowExportResult{UTCDay: utc}, err
	}
	defer conn.Close()

	if _, err := conn.ExecContext(ctx, "BEGIN IMMEDIATE"); err != nil {
		return ReserveFlowExportResult{UTCDay: utc}, err
	}
	committed := false
	defer func() {
		if !committed {
			_, _ = conn.ExecContext(context.Background(), "ROLLBACK")
		}
	}()

	cur, err := scanJobRow(conn.QueryRowContext(
		ctx,
		"SELECT "+jobSelectCols+" FROM jobs WHERE id=? AND owner_key_id=?",
		params.SourceJobID, params.OwnerKeyID,
	))
	if errors.Is(err, sql.ErrNoRows) {
		return ReserveFlowExportResult{UTCDay: utc}, ErrJobNotFound
	}
	if err != nil {
		return ReserveFlowExportResult{UTCDay: utc}, err
	}

	reqMap := DecodeRequestMap(cur.Request)
	meta := ExtractFlowJobMetadata(cur.Request)
	if meta == nil {
		meta = &FlowJobMetadata{}
	}

	// 1. Check idempotent replay / conflict by caller request_id BEFORE consuming quotas.
	if params.CallerRequestID != "" {
		for i := range meta.Exports {
			ex := meta.Exports[i]
			if ex.RequestID == params.CallerRequestID {
				if ex.ClipIndex != params.ClipIndex || !strings.EqualFold(ex.Quality, params.Quality) {
					return ReserveFlowExportResult{UTCDay: utc}, ErrIdempotencyConflict
				}
				if _, err := conn.ExecContext(ctx, "COMMIT"); err != nil {
					return ReserveFlowExportResult{UTCDay: utc}, err
				}
				committed = true
				exCopy := ex
				return ReserveFlowExportResult{
					Replayed: true,
					Existing: &exCopy,
					UTCDay:   utc,
				}, nil
			}
		}
	}

	// 2. Per-job export cap prevents unbounded SQLite request JSON & media directory growth.
	if len(meta.Exports) >= maxPerJob {
		return ReserveFlowExportResult{UTCDay: utc}, ErrMaxExportsPerJob
	}

	// 3. Enforce per-key active concurrency limit (active jobs + active in-flight exports).
	if params.MaxConcurrentJobs > 0 {
		active, err := countActiveOwnedWorkQuery(ctx, conn, params.OwnerKeyID)
		if err != nil {
			return ReserveFlowExportResult{UTCDay: utc}, err
		}
		if active >= params.MaxConcurrentJobs {
			return ReserveFlowExportResult{UTCDay: utc}, ErrConcurrencyLimit
		}
	}

	// 4. Enforce per-key daily total job quota.
	if params.DailyJobQuota > 0 {
		usedToday, err := countDailyOwnedJobsQuery(ctx, conn, params.OwnerKeyID, utc.StartTS, false)
		if err != nil {
			return ReserveFlowExportResult{UTCDay: utc}, err
		}
		if usedToday >= params.DailyJobQuota {
			return ReserveFlowExportResult{UTCDay: utc}, ErrDailyJobQuota
		}
	}

	// 5. Enforce per-key daily media quota (explicit 0 blocks all exports too).
	if params.DailyMediaQuota <= 0 {
		return ReserveFlowExportResult{UTCDay: utc}, ErrDailyMediaQuota
	}
	mediaUsedToday, err := countDailyOwnedJobsQuery(ctx, conn, params.OwnerKeyID, utc.StartTS, true)
	if err != nil {
		return ReserveFlowExportResult{UTCDay: utc}, err
	}
	if mediaUsedToday >= params.DailyMediaQuota {
		return ReserveFlowExportResult{UTCDay: utc}, ErrDailyMediaQuota
	}

	rawID, err := NewJobID()
	if err != nil {
		return ReserveFlowExportResult{UTCDay: utc}, err
	}
	resID := "pending-" + rawID[:16]
	meta.Exports = append(meta.Exports, FlowExportRecord{
		ExportJobID: resID,
		RequestID:   params.CallerRequestID,
		ClipIndex:   params.ClipIndex,
		Quality:     params.Quality,
		State:       "submitting",
		CreatedAt:   now.Unix(),
	})
	reqMap["gateway_flow"] = meta
	reqBytes, err := json.Marshal(reqMap)
	if err != nil {
		return ReserveFlowExportResult{UTCDay: utc}, err
	}

	nowTS := float64(now.UnixNano()) / 1e9
	if _, err := conn.ExecContext(
		ctx,
		`UPDATE jobs SET changed=?, request=? WHERE id=? AND owner_key_id=?`,
		nowTS, string(reqBytes), params.SourceJobID, params.OwnerKeyID,
	); err != nil {
		return ReserveFlowExportResult{UTCDay: utc}, err
	}
	if err := ctx.Err(); err != nil {
		return ReserveFlowExportResult{UTCDay: utc}, err
	}
	if _, err := conn.ExecContext(context.Background(), "COMMIT"); err != nil {
		return ReserveFlowExportResult{UTCDay: utc}, err
	}
	committed = true
	return ReserveFlowExportResult{
		ReservationID: resID,
		Replayed:      false,
		UTCDay:        utc,
	}, nil
}

// DeletePendingFlowExport removes a 'submitting' export placeholder when Flow UDS rejects pre-enqueue.
func (s *Store) DeletePendingFlowExport(ctx context.Context, sourceJobID, ownerKeyID, reservationID string) error {
	if reservationID == "" {
		return nil
	}
	conn, err := s.writeDB.Conn(ctx)
	if err != nil {
		return err
	}
	defer conn.Close()

	if _, err := conn.ExecContext(ctx, "BEGIN IMMEDIATE"); err != nil {
		return err
	}
	committed := false
	defer func() {
		if !committed {
			_, _ = conn.ExecContext(context.Background(), "ROLLBACK")
		}
	}()

	cur, err := scanJobRow(conn.QueryRowContext(
		ctx,
		"SELECT "+jobSelectCols+" FROM jobs WHERE id=? AND owner_key_id=?",
		sourceJobID, ownerKeyID,
	))
	if errors.Is(err, sql.ErrNoRows) {
		return nil
	}
	if err != nil {
		return err
	}
	meta := ExtractFlowJobMetadata(cur.Request)
	if meta == nil {
		return nil
	}
	filtered := make([]FlowExportRecord, 0, len(meta.Exports))
	removed := false
	for _, ex := range meta.Exports {
		if ex.ExportJobID == reservationID && ex.State == "submitting" {
			removed = true
			continue
		}
		filtered = append(filtered, ex)
	}
	if !removed {
		if _, err := conn.ExecContext(ctx, "COMMIT"); err != nil {
			return err
		}
		committed = true
		return nil
	}
	reqMap := DecodeRequestMap(cur.Request)
	meta.Exports = filtered
	reqMap["gateway_flow"] = meta
	reqBytes, err := json.Marshal(reqMap)
	if err != nil {
		return err
	}
	nowTS := float64(s.now().UnixNano()) / 1e9
	if _, err := conn.ExecContext(
		ctx,
		`UPDATE jobs SET changed=?, request=? WHERE id=? AND owner_key_id=?`,
		nowTS, string(reqBytes), sourceJobID, ownerKeyID,
	); err != nil {
		return err
	}
	if _, err := conn.ExecContext(ctx, "COMMIT"); err != nil {
		return err
	}
	committed = true
	return nil
}

// UpsertFlowExport atomically records or updates a secondary Flow export on a completed source job,
// optionally replacing a 'submitting' reservation placeholder and registering the exported asset into
// image_manifest or video_manifest.
// Guarantees:
//   - Never regresses a terminal export state (done/error/canceled/unconfirmed) back to a non-terminal state.
//   - Never overwrites an already-completed (state=done with DownloadURL & SHA256) export with a failed/empty replay.
func (s *Store) UpsertFlowExport(
	ctx context.Context,
	sourceJobID string,
	ownerKeyID string,
	exp FlowExportRecord,
	replacePendingID string,
	appendImage *ImageManifestEntry,
	appendVideo *VideoManifestEntry,
) (*JobRow, FlowExportRecord, error) {
	conn, err := s.writeDB.Conn(ctx)
	if err != nil {
		return nil, exp, err
	}
	defer conn.Close()

	if _, err := conn.ExecContext(ctx, "BEGIN IMMEDIATE"); err != nil {
		return nil, exp, err
	}
	committed := false
	defer func() {
		if !committed {
			_, _ = conn.ExecContext(context.Background(), "ROLLBACK")
		}
	}()

	cur, err := scanJobRow(conn.QueryRowContext(
		ctx,
		"SELECT "+jobSelectCols+" FROM jobs WHERE id=? AND owner_key_id=?",
		sourceJobID, ownerKeyID,
	))
	if errors.Is(err, sql.ErrNoRows) {
		return nil, exp, ErrJobNotFound
	}
	if err != nil {
		return nil, exp, err
	}

	reqMap := DecodeRequestMap(cur.Request)
	meta := ExtractFlowJobMetadata(cur.Request)
	if meta == nil {
		meta = &FlowJobMetadata{}
	}

	// Find any existing record matching ExportJobID / FlowExportJobID, and separately locate any pending placeholder.
	matchIdx := -1
	pendingIdx := -1
	for i := range meta.Exports {
		curExp := meta.Exports[i]
		if curExp.ExportJobID == exp.ExportJobID ||
			(exp.FlowExportJobID != "" && curExp.FlowExportJobID == exp.FlowExportJobID) {
			matchIdx = i
		}
		if replacePendingID != "" && curExp.ExportJobID == replacePendingID {
			pendingIdx = i
		}
	}

	// If both a canonical entry AND a duplicate pending reservation exist (concurrent replay race),
	// drop the redundant pending placeholder cleanly.
	if matchIdx >= 0 && pendingIdx >= 0 && matchIdx != pendingIdx {
		meta.Exports = append(meta.Exports[:pendingIdx], meta.Exports[pendingIdx+1:]...)
		if pendingIdx < matchIdx {
			matchIdx--
		}
		pendingIdx = -1
	}

	targetIdx := matchIdx
	if targetIdx < 0 && pendingIdx >= 0 {
		targetIdx = pendingIdx
	}

	finalExp := exp
	if targetIdx >= 0 {
		existing := meta.Exports[targetIdx]
		if finalExp.CreatedAt == 0 {
			finalExp.CreatedAt = existing.CreatedAt
		}
		if finalExp.RequestID == "" {
			finalExp.RequestID = existing.RequestID
		}
		// Guard #1: Never regress a terminal export back to a non-terminal state.
		if IsFlowTerminalState(existing.State) && !IsFlowTerminalState(finalExp.State) {
			finalExp = existing
		} else if existing.State == "done" && existing.DownloadURL != "" && existing.SHA256 != "" &&
			(finalExp.State != "done" || finalExp.DownloadURL == "") {
			// Guard #2: Never clobber a completed whitelisted export with an error or empty replay.
			finalExp = existing
		} else {
			meta.Exports[targetIdx] = finalExp
		}
	} else {
		meta.Exports = append(meta.Exports, finalExp)
	}

	reqMap["gateway_flow"] = meta
	reqBytes, err := json.Marshal(reqMap)
	if err != nil {
		return nil, finalExp, err
	}

	imgManifestVal := cur.ImageManifest
	if appendImage != nil {
		var man ImageManifest
		if cur.ImageManifest != nil && strings.TrimSpace(*cur.ImageManifest) != "" {
			_ = json.Unmarshal([]byte(*cur.ImageManifest), &man)
		}
		exists := false
		for i := range man.Entries {
			if strings.EqualFold(man.Entries[i].Digest, appendImage.Digest) &&
				man.Entries[i].ResolvedExtension() == appendImage.ResolvedExtension() {
				if appendImage.Quality != "" && man.Entries[i].Quality == "" {
					man.Entries[i].Quality = appendImage.Quality
				}
				exists = true
				break
			}
		}
		if !exists {
			man.Entries = append(man.Entries, *appendImage)
		}
		b, mErr := json.Marshal(man)
		if mErr != nil {
			return nil, finalExp, mErr
		}
		sVal := string(b)
		imgManifestVal = &sVal
	}

	vidManifestVal := cur.VideoManifest
	if appendVideo != nil {
		var man VideoManifest
		if cur.VideoManifest != nil && strings.TrimSpace(*cur.VideoManifest) != "" {
			_ = json.Unmarshal([]byte(*cur.VideoManifest), &man)
		}
		exists := false
		for i := range man.Entries {
			if strings.EqualFold(man.Entries[i].Digest, appendVideo.Digest) &&
				strings.EqualFold(man.Entries[i].FileExtension, appendVideo.FileExtension) {
				if appendVideo.Quality != "" && man.Entries[i].Quality == "" {
					man.Entries[i].Quality = appendVideo.Quality
				}
				exists = true
				break
			}
		}
		if !exists {
			man.Entries = append(man.Entries, *appendVideo)
		}
		b, mErr := json.Marshal(man)
		if mErr != nil {
			return nil, finalExp, mErr
		}
		sVal := string(b)
		vidManifestVal = &sVal
	}

	nowTS := float64(s.now().UnixNano()) / 1e9
	if _, err := conn.ExecContext(
		ctx,
		`UPDATE jobs SET changed=?, request=?, image_manifest=?, video_manifest=? WHERE id=? AND owner_key_id=?`,
		nowTS, string(reqBytes), imgManifestVal, vidManifestVal, sourceJobID, ownerKeyID,
	); err != nil {
		return nil, finalExp, err
	}
	updated, err := scanJobRow(conn.QueryRowContext(
		ctx,
		"SELECT "+jobSelectCols+" FROM jobs WHERE id=? AND owner_key_id=?",
		sourceJobID, ownerKeyID,
	))
	if err != nil {
		return nil, finalExp, err
	}
	if _, err := conn.ExecContext(ctx, "COMMIT"); err != nil {
		return nil, finalExp, err
	}
	committed = true
	return &updated, finalExp, nil
}

// ListSubmittingGatewayFlowJobs returns all gateway Flow rows left in 'google-flow:gw:submitting' (read-only).
func (s *Store) ListSubmittingGatewayFlowJobs(ctx context.Context) ([]JobRow, error) {
	rows, err := s.readDB.QueryContext(
		ctx,
		"SELECT "+jobSelectCols+" FROM jobs WHERE state='running' AND conversation=?",
		FlowSubmittingConversation,
	)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var out []JobRow
	for rows.Next() {
		r, err := scanJobRow(rows)
		if err != nil {
			return nil, err
		}
		out = append(out, r)
	}
	return out, rows.Err()
}

// ListRunningGatewayFlowJobs returns all bound in-flight gateway Flow UDS rows for startup syncer recovery (read-only).
func (s *Store) ListRunningGatewayFlowJobs(ctx context.Context) ([]JobRow, error) {
	rows, err := s.readDB.QueryContext(
		ctx,
		"SELECT "+jobSelectCols+" FROM jobs WHERE state='running' AND conversation LIKE 'google-flow:gw:%' AND conversation != ?",
		FlowSubmittingConversation,
	)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var out []JobRow
	for rows.Next() {
		r, err := scanJobRow(rows)
		if err != nil {
			return nil, err
		}
		out = append(out, r)
	}
	return out, rows.Err()
}

// ListJobsWithPendingFlowExports returns completed jobs that still have non-terminal Flow exports (read-only).
func (s *Store) ListJobsWithPendingFlowExports(ctx context.Context) ([]JobRow, error) {
	rows, err := s.readDB.QueryContext(
		ctx,
		`SELECT `+jobSelectCols+` FROM jobs WHERE state='done' AND request LIKE '%"exports":%'`,
	)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var out []JobRow
	for rows.Next() {
		r, err := scanJobRow(rows)
		if err != nil {
			return nil, err
		}
		meta := ExtractFlowJobMetadata(r.Request)
		if meta == nil {
			continue
		}
		for _, exp := range meta.Exports {
			if !IsFlowTerminalState(exp.State) {
				out = append(out, r)
				break
			}
		}
	}
	return out, rows.Err()
}

// MarkSubmittingFlowExportsUnconfirmed transitions any interrupted 'submitting' export placeholders on a job to 'unconfirmed'.
func (s *Store) MarkSubmittingFlowExportsUnconfirmed(ctx context.Context, sourceJobID, ownerKeyID, reason string) error {
	conn, err := s.writeDB.Conn(ctx)
	if err != nil {
		return err
	}
	defer conn.Close()

	if _, err := conn.ExecContext(ctx, "BEGIN IMMEDIATE"); err != nil {
		return err
	}
	committed := false
	defer func() {
		if !committed {
			_, _ = conn.ExecContext(context.Background(), "ROLLBACK")
		}
	}()

	cur, err := scanJobRow(conn.QueryRowContext(
		ctx,
		"SELECT "+jobSelectCols+" FROM jobs WHERE id=? AND owner_key_id=?",
		sourceJobID, ownerKeyID,
	))
	if errors.Is(err, sql.ErrNoRows) {
		return nil
	}
	if err != nil {
		return err
	}
	meta := ExtractFlowJobMetadata(cur.Request)
	if meta == nil {
		return nil
	}
	changed := false
	nowSec := s.now().Unix()
	errCode := "export_interrupted_unconfirmed"
	for i := range meta.Exports {
		if meta.Exports[i].State == "submitting" {
			meta.Exports[i].State = "unconfirmed"
			meta.Exports[i].Error = &reason
			meta.Exports[i].ErrorCode = &errCode
			meta.Exports[i].CompletedAt = &nowSec
			changed = true
		}
	}
	if !changed {
		if _, err := conn.ExecContext(ctx, "COMMIT"); err != nil {
			return err
		}
		committed = true
		return nil
	}
	reqMap := DecodeRequestMap(cur.Request)
	reqMap["gateway_flow"] = meta
	reqBytes, err := json.Marshal(reqMap)
	if err != nil {
		return err
	}
	nowTS := float64(s.now().UnixNano()) / 1e9
	if _, err := conn.ExecContext(
		ctx,
		`UPDATE jobs SET changed=?, request=? WHERE id=? AND owner_key_id=?`,
		nowTS, string(reqBytes), sourceJobID, ownerKeyID,
	); err != nil {
		return err
	}
	if _, err := conn.ExecContext(ctx, "COMMIT"); err != nil {
		return err
	}
	committed = true
	return nil
}

// CancelGatewayFlowJobLocally atomically marks an in-flight gateway Flow job (including 'submitting')
// as 'canceled' so zombie rows can always be canceled cleanly and never fall back to Swift .cancel files.
func (s *Store) CancelGatewayFlowJobLocally(ctx context.Context, jobID, ownerKeyID, errMsg string) (*JobRow, error) {
	conn, err := s.writeDB.Conn(ctx)
	if err != nil {
		return nil, err
	}
	defer conn.Close()

	if _, err := conn.ExecContext(ctx, "BEGIN IMMEDIATE"); err != nil {
		return nil, err
	}
	committed := false
	defer func() {
		if !committed {
			_, _ = conn.ExecContext(context.Background(), "ROLLBACK")
		}
	}()

	cur, err := scanJobRow(conn.QueryRowContext(
		ctx,
		"SELECT "+jobSelectCols+" FROM jobs WHERE id=? AND owner_key_id=?",
		jobID, ownerKeyID,
	))
	if errors.Is(err, sql.ErrNoRows) {
		return nil, ErrJobNotFound
	}
	if err != nil {
		return nil, err
	}
	if !IsBusyState(cur.State) {
		return &cur, ErrJobNotCancellable
	}
	nowTS := float64(s.now().UnixNano()) / 1e9
	var errVal any
	if strings.TrimSpace(errMsg) != "" {
		errVal = errMsg
	}
	if _, err := conn.ExecContext(
		ctx,
		`UPDATE jobs SET state='canceled', error=?, changed=?, parent=NULL WHERE id=? AND owner_key_id=? AND state IN ('queued','starting','sending','running')`,
		errVal, nowTS, jobID, ownerKeyID,
	); err != nil {
		return nil, err
	}
	updated, err := scanJobRow(conn.QueryRowContext(
		ctx,
		"SELECT "+jobSelectCols+" FROM jobs WHERE id=? AND owner_key_id=?",
		jobID, ownerKeyID,
	))
	if err != nil {
		return nil, err
	}
	if _, err := conn.ExecContext(ctx, "COMMIT"); err != nil {
		return nil, err
	}
	committed = true
	return &updated, nil
}

func cloneMap(src map[string]any) map[string]any {
	dst := make(map[string]any, len(src))
	for k, v := range src {
		dst[k] = v
	}
	return dst
}
