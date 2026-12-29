package queue

import (
	"context"
	"database/sql"
	"errors"
	"fmt"
	"path/filepath"
	"sync"
	"testing"
	"time"
)

type noopNotifier struct{}

func (noopNotifier) NotifyQueueChanged() {}

func TestSchemaV2SteadyStateZeroWriteLockAndSpacedPath(t *testing.T) {
	t.Parallel()

	// Intentionally test a path containing spaces matching macOS "Application Support/Gemini Worker".
	dir := filepath.Join(t.TempDir(), "Application Support", "Gemini Worker")
	st, err := Open(dir)
	if err != nil {
		t.Fatalf("Open initial: %v", err)
	}
	st.SetNotifier(noopNotifier{})

	ctx := context.Background()
	mode, err := st.JournalMode(ctx)
	if err != nil || mode != "wal" {
		t.Fatalf("expected WAL journal mode, got %q (err=%v)", mode, err)
	}
	ver, err := st.UserVersion(ctx)
	if err != nil || ver != 2 {
		t.Fatalf("expected user_version=2, got %d (err=%v)", ver, err)
	}

	// Verify readDB strictly refuses writes (PRAGMA query_only=ON + mode=ro).
	if _, err := st.readDB.ExecContext(ctx, "DELETE FROM jobs"); err == nil {
		t.Fatal("expected readDB to reject write statements")
	}

	// Re-open on an existing v2 DB while an external connection holds a write transaction:
	// steady-state Open MUST NOT attempt DDL or PRAGMA user_version writes!
	holdConn, err := st.writeDB.Conn(ctx)
	if err != nil {
		t.Fatalf("writeDB conn: %v", err)
	}
	if _, err := holdConn.ExecContext(ctx, "BEGIN IMMEDIATE"); err != nil {
		t.Fatalf("BEGIN IMMEDIATE: %v", err)
	}
	done := make(chan error, 1)
	go func() {
		st2, err := Open(dir)
		if err == nil {
			_ = st2.Close()
		}
		done <- err
	}()
	select {
	case err := <-done:
		if err != nil {
			t.Fatalf("steady-state Open while writer holds lock failed: %v", err)
		}
	case <-time.After(3 * time.Second):
		t.Fatal("steady-state Open blocked on active writer lock (attempted unnecessary DDL write!)")
	}
	_, _ = holdConn.ExecContext(ctx, "ROLLBACK")
	_ = holdConn.Close()
	_ = st.Close()
}

func TestWALConcurrentReadersAndWritersStress(t *testing.T) {
	t.Parallel()

	dir := t.TempDir()
	st, err := Open(dir)
	if err != nil {
		t.Fatalf("Open: %v", err)
	}
	defer st.Close()
	st.SetNotifier(noopNotifier{})

	ctx := context.Background()
	const writers = 4
	const jobsPerWriter = 15
	const readers = 8

	var wg sync.WaitGroup
	errCh := make(chan error, writers*jobsPerWriter+readers*30)

	for w := 0; w < writers; w++ {
		wg.Add(1)
		go func(wid int) {
			defer wg.Done()
			keyID := fmt.Sprintf("key-%d", wid)
			for j := 0; j < jobsPerWriter; j++ {
				_, err := st.EnqueueJob(ctx, EnqueueParams{
					OwnerKeyID:        keyID,
					PayloadSHA256:     fmt.Sprintf("hash-%d-%d", wid, j),
					RequestPayload:    map[string]any{"op": "submit", "mode": "chat", "model": "hydrogen", "prompt": "hi", "timeout": 600},
					MaxConcurrentJobs: 100,
					DailyJobQuota:     500,
					DailyMediaQuota:   50,
				})
				if err != nil {
					errCh <- fmt.Errorf("writer %d job %d: %w", wid, j, err)
				}
			}
		}(w)
	}

	for r := 0; r < readers; r++ {
		wg.Add(1)
		go func(rid int) {
			defer wg.Done()
			keyID := fmt.Sprintf("key-%d", rid%writers)
			for k := 0; k < 25; k++ {
				if _, err := st.ListOwnedJobs(ctx, keyID, "", 20); err != nil {
					errCh <- fmt.Errorf("reader %d list: %w", rid, err)
				}
				if _, _, _, err := st.HealthCounts(ctx, keyID); err != nil {
					errCh <- fmt.Errorf("reader %d health: %w", rid, err)
				}
			}
		}(r)
	}

	wg.Wait()
	close(errCh)
	for err := range errCh {
		t.Fatalf("WAL stress error: %v", err)
	}

	// Verify strict cross-key isolation across all 4 keys.
	for w := 0; w < writers; w++ {
		keyID := fmt.Sprintf("key-%d", w)
		list, err := st.ListOwnedJobs(ctx, keyID, "", 100)
		if err != nil {
			t.Fatalf("ListOwnedJobs %s: %v", keyID, err)
		}
		if len(list) != jobsPerWriter {
			t.Fatalf("expected %d jobs for %s, got %d", jobsPerWriter, keyID, len(list))
		}
		for _, row := range list {
			if row.OwnerKeyID != keyID {
				t.Fatalf("tenant leak: got owner %q in %q list", row.OwnerKeyID, keyID)
			}
		}
	}
}

func TestLegacyV1MigrationAndDailyMediaQuotaRollover(t *testing.T) {
	t.Parallel()

	dir := t.TempDir()
	dbPath := filepath.Join(dir, "queue.sqlite")

	// Seed a legacy v1 SQLite database without owner_key_id.
	rawDB, err := sql.Open("sqlite", sqliteURI(dbPath, ""))
	if err != nil {
		t.Fatalf("open raw v1 db: %v", err)
	}
	_, err = rawDB.Exec(`
		CREATE TABLE jobs (
			id TEXT PRIMARY KEY, created REAL, changed REAL, state TEXT, request TEXT,
			conversation TEXT, answer TEXT, error TEXT, parent TEXT UNIQUE, restored INTEGER, dedup TEXT UNIQUE
		);
		INSERT INTO jobs(id, created, changed, state, request) VALUES('legacy00000000000000000000000001', 1000, 1000, 'done', '{}');
		PRAGMA user_version = 1;
	`)
	if err != nil {
		t.Fatalf("seed v1 db: %v", err)
	}
	_ = rawDB.Close()

	st, err := Open(dir)
	if err != nil {
		t.Fatalf("Open v1 migration: %v", err)
	}
	defer st.Close()
	st.SetNotifier(noopNotifier{})

	ctx := context.Background()
	legacyRow, err := st.GetOwnedJob(ctx, "legacy00000000000000000000000001", "local")
	if err != nil || legacyRow == nil {
		t.Fatalf("expected legacy job migrated to owner_key_id='local', got row=%v err=%v", legacyRow, err)
	}
	// API keys must never see local jobs.
	foreign, err := st.GetOwnedJob(ctx, "legacy00000000000000000000000001", "k01")
	if err != nil || foreign != nil {
		t.Fatalf("expected local job invisible to API key, got row=%v err=%v", foreign, err)
	}

	// Test daily_media_quota enforcement & UTC midnight rollover.
	day1 := time.Date(2026, 12, 29, 23, 59, 50, 0, time.UTC)
	st.SetClock(func() time.Time { return day1 })

	for i := 0; i < 2; i++ {
		_, err := st.EnqueueJob(ctx, EnqueueParams{
			OwnerKeyID:        "k-media",
			PayloadSHA256:     fmt.Sprintf("m-%d", i),
			RequestPayload:    map[string]any{"op": "submit", "mode": "chat", "expectImage": true, "prompt": "cat"},
			IsMedia:           true,
			MaxConcurrentJobs: 5,
			DailyJobQuota:     100,
			DailyMediaQuota:   2,
		})
		if err != nil {
			t.Fatalf("media job %d failed unexpectedly: %v", i, err)
		}
	}
	_, err = st.EnqueueJob(ctx, EnqueueParams{
		OwnerKeyID:        "k-media",
		PayloadSHA256:     "m-over",
		RequestPayload:    map[string]any{"op": "submit", "mode": "chat", "expectImage": true, "prompt": "dog"},
		IsMedia:           true,
		MaxConcurrentJobs: 5,
		DailyJobQuota:     100,
		DailyMediaQuota:   2,
	})
	if !errors.Is(err, ErrDailyMediaQuota) {
		t.Fatalf("expected ErrDailyMediaQuota on 3rd media job, got %v", err)
	}

	// Advance past UTC midnight -> daily media quota resets!
	day2 := time.Date(2026, 12, 30, 0, 0, 5, 0, time.UTC)
	st.SetClock(func() time.Time { return day2 })
	_, err = st.EnqueueJob(ctx, EnqueueParams{
		OwnerKeyID:        "k-media",
		PayloadSHA256:     "m-next-day",
		RequestPayload:    map[string]any{"op": "submit", "mode": "chat", "expectImage": true, "prompt": "sunrise"},
		IsMedia:           true,
		MaxConcurrentJobs: 5,
		DailyJobQuota:     100,
		DailyMediaQuota:   2,
	})
	if err != nil {
		t.Fatalf("expected daily media quota reset on next UTC day, got %v", err)
	}
}
