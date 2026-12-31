package callback

import (
	"context"
	"database/sql"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"time"

	_ "modernc.org/sqlite"
)

const SidecarDBFileName = "gateway-callbacks.sqlite"

// Record mirrors one persisted row in <data-dir>/gateway-callbacks.sqlite.
type Record struct {
	JobID             string
	OwnerKeyID        string
	Spec              Spec
	Status            string // pending | delivering | delivered | failed
	Attempts          int
	NextRetryAt       float64
	LastError         string
	ResultPath        string
	NotifiedEvent     string
	LastPauseEvent    string
	TerminalDelivered bool
	CreatedAt         float64
	UpdatedAt         float64
}

// Store manages the sidecar <data-dir>/gateway-callbacks.sqlite database (0600 + WAL).
// It never touches or modifies queue.sqlite's schema.
type Store struct {
	dataDir string
	dbPath  string
	db      *sql.DB
}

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

// Open initializes <data-dir>/gateway-callbacks.sqlite with 0600 permissions and WAL mode.
func Open(dataDir string) (*Store, error) {
	if err := os.MkdirAll(dataDir, 0o700); err != nil {
		return nil, fmt.Errorf("create data dir for callbacks: %w", err)
	}
	dbPath := filepath.Join(dataDir, SidecarDBFileName)

	// Pre-create with 0600 permissions if absent.
	if _, err := os.Stat(dbPath); errors.Is(err, os.ErrNotExist) {
		f, cErr := os.OpenFile(dbPath, os.O_CREATE|os.O_RDWR, 0o600)
		if cErr != nil {
			return nil, fmt.Errorf("create callback sqlite file: %w", cErr)
		}
		_ = f.Close()
	}

	dsn := sqliteURI(dbPath, "_pragma=busy_timeout(8000)&_pragma=synchronous(NORMAL)")
	db, err := sql.Open("sqlite", dsn)
	if err != nil {
		return nil, fmt.Errorf("open callback sqlite: %w", err)
	}
	db.SetMaxOpenConns(1)
	db.SetMaxIdleConns(1)
	db.SetConnMaxLifetime(0)

	ctx := context.Background()
	if _, err := db.ExecContext(ctx, "PRAGMA journal_mode=WAL"); err != nil {
		_ = db.Close()
		return nil, fmt.Errorf("enable WAL on callback sqlite: %w", err)
	}
	if _, err := db.ExecContext(ctx, `
		CREATE TABLE IF NOT EXISTS job_callbacks (
			job_id              TEXT PRIMARY KEY,
			owner_key_id        TEXT NOT NULL,
			target_to           TEXT NOT NULL,
			target_chat         TEXT NOT NULL DEFAULT '',
			target_item         INTEGER NOT NULL DEFAULT 0,
			msg_type            TEXT NOT NULL DEFAULT 'handoff',
			subject             TEXT NOT NULL DEFAULT '',
			status              TEXT NOT NULL DEFAULT 'pending',
			attempts            INTEGER NOT NULL DEFAULT 0,
			next_retry_at       REAL NOT NULL DEFAULT 0,
			last_error          TEXT NOT NULL DEFAULT '',
			result_path         TEXT NOT NULL DEFAULT '',
			notified_event      TEXT NOT NULL DEFAULT '',
			last_pause_event    TEXT NOT NULL DEFAULT '',
			terminal_delivered  INTEGER NOT NULL DEFAULT 0,
			created_at          REAL NOT NULL,
			updated_at          REAL NOT NULL
		);
		CREATE INDEX IF NOT EXISTS idx_callbacks_active
			ON job_callbacks(terminal_delivered, status, next_retry_at);
	`); err != nil {
		_ = db.Close()
		return nil, fmt.Errorf("init callback schema: %w", err)
	}

	// Tighten file permissions on main DB and WAL/SHM sidecars if present.
	_ = os.Chmod(dbPath, 0o600)
	_ = os.Chmod(dbPath+"-wal", 0o600)
	_ = os.Chmod(dbPath+"-shm", 0o600)

	return &Store{
		dataDir: dataDir,
		dbPath:  dbPath,
		db:      db,
	}, nil
}

// Close closes the sidecar SQLite database.
func (s *Store) Close() error {
	if s == nil || s.db == nil {
		return nil
	}
	return s.db.Close()
}

// DBPath returns the filesystem path of gateway-callbacks.sqlite.
func (s *Store) DBPath() string {
	return s.dbPath
}

// Register persists a validated callback registration for jobID (idempotent on duplicate job_id).
func (s *Store) Register(ctx context.Context, jobID, ownerKeyID string, spec Spec, now time.Time) error {
	if err := ValidateJobID(jobID); err != nil {
		return err
	}
	if _, err := ValidateAndNormalizeSpec(&spec); err != nil {
		return err
	}
	if now.IsZero() {
		now = time.Now()
	}
	ts := float64(now.UnixNano()) / 1e9
	_, err := s.db.ExecContext(
		ctx,
		`INSERT OR IGNORE INTO job_callbacks(
			job_id, owner_key_id, target_to, target_chat, target_item, msg_type, subject,
			status, attempts, next_retry_at, last_error, result_path, notified_event, last_pause_event,
			terminal_delivered, created_at, updated_at
		) VALUES(?,?,?,?,?,?,?,'pending',0,0,'','','','',0,?,?)`,
		jobID, ownerKeyID, spec.To, spec.Chat, spec.Item, spec.Type, spec.Subject, ts, ts,
	)
	return err
}

const selectCols = `job_id, owner_key_id, target_to, target_chat, target_item, msg_type, subject,
	status, attempts, next_retry_at, last_error, result_path, notified_event, last_pause_event,
	terminal_delivered, created_at, updated_at`

type scanner interface {
	Scan(dest ...any) error
}

func scanRecord(sc scanner) (Record, error) {
	var r Record
	var term int
	if err := sc.Scan(
		&r.JobID,
		&r.OwnerKeyID,
		&r.Spec.To,
		&r.Spec.Chat,
		&r.Spec.Item,
		&r.Spec.Type,
		&r.Spec.Subject,
		&r.Status,
		&r.Attempts,
		&r.NextRetryAt,
		&r.LastError,
		&r.ResultPath,
		&r.NotifiedEvent,
		&r.LastPauseEvent,
		&term,
		&r.CreatedAt,
		&r.UpdatedAt,
	); err != nil {
		return Record{}, err
	}
	r.Spec.From = FixedFromHandle
	r.TerminalDelivered = term != 0
	return r, nil
}

// Get fetches the callback record for jobID, or nil if no callback is registered.
func (s *Store) Get(ctx context.Context, jobID string) (*Record, error) {
	r, err := scanRecord(s.db.QueryRowContext(
		ctx,
		"SELECT "+selectCols+" FROM job_callbacks WHERE job_id=?",
		jobID,
	))
	if errors.Is(err, sql.ErrNoRows) {
		return nil, nil
	}
	if err != nil {
		return nil, err
	}
	return &r, nil
}

// ResetDeliveringOnStartup recovers any interrupted 'delivering' rows back to 'pending' on gateway startup.
func (s *Store) ResetDeliveringOnStartup(ctx context.Context, now time.Time) (int64, error) {
	if now.IsZero() {
		now = time.Now()
	}
	ts := float64(now.UnixNano()) / 1e9
	res, err := s.db.ExecContext(
		ctx,
		`UPDATE job_callbacks
		 SET status='pending', next_retry_at=0, updated_at=?
		 WHERE terminal_delivered=0 AND status='delivering'`,
		ts,
	)
	if err != nil {
		return 0, err
	}
	return res.RowsAffected()
}

// ListActive returns all callback registrations whose terminal notification has not yet settled.
func (s *Store) ListActive(ctx context.Context) ([]Record, error) {
	rows, err := s.db.QueryContext(
		ctx,
		"SELECT "+selectCols+" FROM job_callbacks WHERE terminal_delivered=0 ORDER BY created_at ASC",
	)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var out []Record
	for rows.Next() {
		r, err := scanRecord(rows)
		if err != nil {
			return nil, err
		}
		out = append(out, r)
	}
	return out, rows.Err()
}

// BeginAttempt transitions a callback row to 'delivering' for eventKey, resetting attempts if eventKey changed.
func (s *Store) BeginAttempt(ctx context.Context, jobID, eventKey, resultPath string, now time.Time) (int, error) {
	ts := float64(now.UnixNano()) / 1e9
	tx, err := s.db.BeginTx(ctx, nil)
	if err != nil {
		return 0, err
	}
	committed := false
	defer func() {
		if !committed {
			_ = tx.Rollback()
		}
	}()

	var prevEvent string
	var prevAttempts int
	if err := tx.QueryRowContext(
		ctx,
		"SELECT notified_event, attempts FROM job_callbacks WHERE job_id=?",
		jobID,
	).Scan(&prevEvent, &prevAttempts); err != nil {
		return 0, err
	}
	attempts := prevAttempts + 1
	if prevEvent != eventKey {
		attempts = 1
	}
	if _, err := tx.ExecContext(
		ctx,
		`UPDATE job_callbacks
		 SET status='delivering', attempts=?, notified_event=?,
		     result_path=CASE WHEN ?!='' THEN ? ELSE result_path END,
		     next_retry_at=0, updated_at=?
		 WHERE job_id=?`,
		attempts, eventKey, resultPath, resultPath, ts, jobID,
	); err != nil {
		return 0, err
	}
	if err := tx.Commit(); err != nil {
		return 0, err
	}
	committed = true
	return attempts, nil
}

// MarkDelivered records successful Orca delivery for eventKey.
func (s *Store) MarkDelivered(ctx context.Context, jobID, eventKey, resultPath string, isTerminal bool, now time.Time) error {
	ts := float64(now.UnixNano()) / 1e9
	if isTerminal {
		_, err := s.db.ExecContext(
			ctx,
			`UPDATE job_callbacks
			 SET status='delivered', notified_event=?, last_error='', next_retry_at=0,
			     result_path=CASE WHEN ?!='' THEN ? ELSE result_path END,
			     terminal_delivered=1, updated_at=?
			 WHERE job_id=?`,
			eventKey, resultPath, resultPath, ts, jobID,
		)
		return err
	}
	_, err := s.db.ExecContext(
		ctx,
		`UPDATE job_callbacks
		 SET status='delivered', notified_event=?, last_pause_event=?, last_error='', next_retry_at=0,
		     result_path=CASE WHEN ?!='' THEN ? ELSE result_path END,
		     updated_at=?
		 WHERE job_id=?`,
		eventKey, eventKey, resultPath, resultPath, ts, jobID,
	)
	return err
}

// MarkAttemptFailed records either a scheduled backoff retry or permanent failure for eventKey.
func (s *Store) MarkAttemptFailed(ctx context.Context, jobID, eventKey, resultPath, lastErr string, isTerminal bool, nextRetryAt float64, permanentFail bool, now time.Time) error {
	ts := float64(now.UnixNano()) / 1e9
	if permanentFail {
		if isTerminal {
			_, err := s.db.ExecContext(
				ctx,
				`UPDATE job_callbacks
				 SET status='failed', notified_event=?, last_error=?, next_retry_at=0,
				     result_path=CASE WHEN ?!='' THEN ? ELSE result_path END,
				     terminal_delivered=1, updated_at=?
				 WHERE job_id=?`,
				eventKey, lastErr, resultPath, resultPath, ts, jobID,
			)
			return err
		}
		// Pause event exhausted retries: record last_pause_event so we stop retrying this pause,
		// while keeping terminal_delivered=0 so the eventual terminal event still triggers!
		_, err := s.db.ExecContext(
			ctx,
			`UPDATE job_callbacks
			 SET status='failed', notified_event=?, last_pause_event=?, last_error=?, next_retry_at=0,
			     result_path=CASE WHEN ?!='' THEN ? ELSE result_path END,
			     updated_at=?
			 WHERE job_id=?`,
			eventKey, eventKey, lastErr, resultPath, resultPath, ts, jobID,
		)
		return err
	}
	_, err := s.db.ExecContext(
		ctx,
		`UPDATE job_callbacks
		 SET status='pending', notified_event=?, last_error=?, next_retry_at=?,
		     result_path=CASE WHEN ?!='' THEN ? ELSE result_path END,
		     updated_at=?
		 WHERE job_id=?`,
		eventKey, lastErr, nextRetryAt, resultPath, resultPath, ts, jobID,
	)
	return err
}

// MarkMissingJob settles a callback whose job row no longer exists in queue.sqlite.
func (s *Store) MarkMissingJob(ctx context.Context, jobID string, now time.Time) error {
	ts := float64(now.UnixNano()) / 1e9
	_, err := s.db.ExecContext(
		ctx,
		`UPDATE job_callbacks
		 SET status='failed', last_error='job_not_found', next_retry_at=0, terminal_delivered=1, updated_at=?
		 WHERE job_id=?`,
		ts, jobID,
	)
	return err
}

// ClearStalePauseRetry resets retry backoff if a paused job resumed cleanly before pause retries finished.
func (s *Store) ClearStalePauseRetry(ctx context.Context, jobID string, now time.Time) error {
	ts := float64(now.UnixNano()) / 1e9
	_, err := s.db.ExecContext(
		ctx,
		`UPDATE job_callbacks
		 SET status='pending', notified_event='', attempts=0, next_retry_at=0, updated_at=?
		 WHERE job_id=? AND terminal_delivered=0`,
		ts, jobID,
	)
	return err
}
