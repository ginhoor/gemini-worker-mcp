package callback

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"os"
	"os/exec"
	"strconv"
	"strings"
	"sync"
	"time"

	"github.com/ginhoor/gemini-worker-mcp/gateway/internal/config"
	"github.com/ginhoor/gemini-worker-mcp/gateway/internal/queue"
	"github.com/ginhoor/gemini-worker-mcp/gateway/internal/security"
)

// Dispatcher watches queue.sqlite read-only for registered callback jobs,
// writes full results to <data-dir>/job-results/<job_id>.md, and executes the local
// Orca CLI via exec.CommandContext with strict whitelist arguments and 0600 temp --body-file.
type Dispatcher struct {
	dataDir       string
	orcaBin       string
	pollInterval  time.Duration
	retryBackoffs []time.Duration
	execTimeout   time.Duration
	queueStore    *queue.Store
	cbStore       *Store
	audit         *security.AuditLogger
	extraPaths    []string

	triggerCh chan struct{}

	mu    sync.RWMutex
	nowFn func() time.Time
}

// DispatcherConfig configures a Callback Dispatcher.
type DispatcherConfig struct {
	DataDir       string
	OrcaBinPath   string
	PollInterval  time.Duration
	RetryBackoffs []time.Duration
	ExecTimeout   time.Duration
	QueueStore    *queue.Store
	CallbackStore *Store
	AuditLogger   *security.AuditLogger
	ExtraPaths    []string
}

// NewDispatcher constructs a Dispatcher without starting its background loop yet.
func NewDispatcher(cfg DispatcherConfig) *Dispatcher {
	poll := cfg.PollInterval
	if poll <= 0 {
		poll = config.DefaultCallbackPollInterval
	}
	backoffs := append([]time.Duration(nil), cfg.RetryBackoffs...)
	if len(backoffs) == 0 {
		backoffs = append([]time.Duration(nil), config.DefaultCallbackRetryBackoffs...)
	}
	execTimeout := cfg.ExecTimeout
	if execTimeout <= 0 {
		execTimeout = 30 * time.Second
	}
	return &Dispatcher{
		dataDir:       cfg.DataDir,
		orcaBin:       cfg.OrcaBinPath,
		pollInterval:  poll,
		retryBackoffs: backoffs,
		execTimeout:   execTimeout,
		queueStore:    cfg.QueueStore,
		cbStore:       cfg.CallbackStore,
		audit:         cfg.AuditLogger,
		extraPaths:    cfg.ExtraPaths,
		triggerCh:     make(chan struct{}, 1),
		nowFn:         time.Now,
	}
}

// SetClock overrides the wall clock for deterministic unit tests.
func (d *Dispatcher) SetClock(fn func() time.Time) {
	d.mu.Lock()
	if fn == nil {
		d.nowFn = time.Now
	} else {
		d.nowFn = fn
	}
	d.mu.Unlock()
}

func (d *Dispatcher) now() time.Time {
	d.mu.RLock()
	fn := d.nowFn
	d.mu.RUnlock()
	return fn()
}

// TriggerScan wakes the background loop early.
func (d *Dispatcher) TriggerScan() {
	if d == nil {
		return
	}
	select {
	case d.triggerCh <- struct{}{}:
	default:
	}
}

// RecoverOnStartup resets any interrupted 'delivering' rows back to 'pending' so they resume on restart.
func (d *Dispatcher) RecoverOnStartup(ctx context.Context) {
	if d == nil || d.cbStore == nil {
		return
	}
	recovered, err := d.cbStore.ResetDeliveringOnStartup(ctx, d.now())
	if err != nil {
		d.logAudit("callback_startup_recovery_err err=%v", err)
		return
	}
	if recovered > 0 {
		d.logAudit("callback_startup_recovered count=%d", recovered)
	}
}

// RunLoop runs the background callback monitor until ctx is canceled.
func (d *Dispatcher) RunLoop(ctx context.Context) {
	if d == nil || d.cbStore == nil || d.queueStore == nil {
		return
	}
	d.RecoverOnStartup(ctx)
	d.RunOnce(ctx)

	ticker := time.NewTicker(d.pollInterval)
	defer ticker.Stop()
	for {
		select {
		case <-ctx.Done():
			return
		case <-d.triggerCh:
			d.RunOnce(ctx)
		case <-ticker.C:
			d.RunOnce(ctx)
		}
	}
}

// RunOnce scans all active callbacks once and delivers any ready events.
func (d *Dispatcher) RunOnce(ctx context.Context) {
	if d == nil || d.cbStore == nil || d.queueStore == nil {
		return
	}
	records, err := d.cbStore.ListActive(ctx)
	if err != nil {
		if ctx.Err() == nil {
			d.logAudit("callback_list_err err=%v", err)
		}
		return
	}
	if len(records) == 0 {
		return
	}

	snap := d.queueStore.RunnerSnapshot()
	paused := d.queueStore.IsPaused()

	for i := range records {
		if ctx.Err() != nil {
			return
		}
		d.processRecord(ctx, records[i], snap, paused)
	}
}

func (d *Dispatcher) processRecord(ctx context.Context, rec Record, snap map[string]any, paused bool) {
	now := d.now()
	nowTS := float64(now.UnixNano()) / 1e9

	row, err := d.queueStore.GetJobByID(ctx, rec.JobID)
	if err != nil {
		if ctx.Err() == nil {
			d.logAudit("callback_job_read_err job=%s err=%v", rec.JobID, err)
		}
		return
	}
	if row == nil {
		_ = d.cbStore.MarkMissingJob(ctx, rec.JobID, now)
		return
	}

	ev, hasEvent := d.detectEvent(row, snap, paused, nowTS)
	if !hasEvent {
		// If a previous pause event had pending retries and the job resumed normally, clear stale retry state.
		if rec.NotifiedEvent != "" && strings.HasPrefix(rec.NotifiedEvent, "pause:") && rec.Status == "pending" && rec.NextRetryAt > 0 {
			_ = d.cbStore.ClearStalePauseRetry(ctx, rec.JobID, now)
		}
		return
	}

	// Deduplicate already-notified pause events (terminal events still trigger when job later finishes).
	if !ev.IsTerminal && rec.LastPauseEvent == ev.EventKey {
		return
	}

	// Respect backoff schedule when retrying the same event.
	if rec.NotifiedEvent == ev.EventKey && rec.NextRetryAt > nowTS {
		return
	}

	// Persist full answer to <dataDir>/job-results/<job_id>.md before sending callback.
	resultPath := rec.ResultPath
	if ev.AnswerText != "" {
		persisted, pErr := PersistResultFile(d.dataDir, row.ID, ev.AnswerText)
		if pErr != nil {
			d.logAudit("callback_persist_result_err job=%s err=%v", row.ID, pErr)
		} else {
			resultPath = persisted
		}
	}
	ev.ResultPath = resultPath

	attempts, err := d.cbStore.BeginAttempt(ctx, rec.JobID, ev.EventKey, resultPath, now)
	if err != nil {
		d.logAudit("callback_begin_err job=%s err=%v", rec.JobID, err)
		return
	}

	execErr := d.deliverViaOrca(ctx, rec.Spec, ev)
	finishNow := d.now()
	if execErr == nil {
		if mErr := d.cbStore.MarkDelivered(ctx, rec.JobID, ev.EventKey, resultPath, ev.IsTerminal, finishNow); mErr != nil {
			d.logAudit("callback_mark_delivered_err job=%s err=%v", rec.JobID, mErr)
			return
		}
		d.logAudit("callback_delivered job=%s key=%s event=%s to=%s attempts=%d", rec.JobID, rec.OwnerKeyID, ev.EventName, rec.Spec.To, attempts)
		return
	}

	// Context canceled during gateway shutdown: leave as pending for recovery on next start (not a delivery failure).
	if ctx.Err() != nil {
		cleanupCtx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
		_ = d.cbStore.MarkAttemptFailed(cleanupCtx, rec.JobID, ev.EventKey, resultPath, "shutdown_interrupted", ev.IsTerminal, 0, false, finishNow)
		cancel()
		return
	}

	safeErr := security.SanitizeText(execErr.Error(), d.extraPaths...)
	if len(safeErr) > 400 {
		safeErr = safeErr[:400]
	}

	retryIdx := attempts - 1
	if retryIdx < len(d.retryBackoffs) {
		backoff := d.retryBackoffs[retryIdx]
		nextRetryTS := float64(finishNow.Add(backoff).UnixNano()) / 1e9
		_ = d.cbStore.MarkAttemptFailed(ctx, rec.JobID, ev.EventKey, resultPath, safeErr, ev.IsTerminal, nextRetryTS, false, finishNow)
		d.logAudit("callback_retry_scheduled job=%s event=%s attempt=%d backoff_ms=%d err=%s", rec.JobID, ev.EventName, attempts, backoff.Milliseconds(), safeErr)
		return
	}

	_ = d.cbStore.MarkAttemptFailed(ctx, rec.JobID, ev.EventKey, resultPath, safeErr, ev.IsTerminal, 0, true, finishNow)
	d.logAudit("callback_failed job=%s event=%s attempts=%d err=%s", rec.JobID, ev.EventName, attempts, safeErr)
}

func (d *Dispatcher) detectEvent(row *queue.JobRow, snap map[string]any, paused bool, nowTS float64) (EventContext, bool) {
	endTS := nowTS
	if !queue.IsBusyState(row.State) && row.Changed > 0 {
		endTS = row.Changed
	}
	elapsed := int(endTS - row.Created)
	if elapsed < 0 {
		elapsed = 0
	}

	if queue.IsTerminalState(row.State) {
		ans := ""
		if row.Answer != nil {
			ans = *row.Answer
		}
		return EventContext{
			EventName:  row.State,
			EventKey:   "terminal:" + row.State,
			IsTerminal: true,
			Job:        row,
			ElapsedSec: elapsed,
			AnswerText: ans,
		}, true
	}

	tel := queue.ExtractRuntimeTelemetry(row, snap, paused)
	if tel.AwaitingQuestion {
		qHash := tel.QuestionSHA256
		if qHash == "" {
			qHash = ShortHash(tel.Question + "|" + strings.Join(tel.QuestionOptions, "|"))
		}
		return EventContext{
			EventName:  "awaiting_question",
			EventKey:   "pause:awaiting_question:" + qHash,
			IsTerminal: false,
			Job:        row,
			Telemetry:  tel,
			ElapsedSec: elapsed,
		}, true
	}
	if tel.AwaitingApproval {
		pHash := ShortHash(tel.AwaitingInputKind + "|" + tel.ApprovalPrompt)
		return EventContext{
			EventName:  "awaiting_approval",
			EventKey:   "pause:awaiting_approval:" + pHash,
			IsTerminal: false,
			Job:        row,
			Telemetry:  tel,
			ElapsedSec: elapsed,
		}, true
	}
	if tel.BlockedReason != "" {
		return EventContext{
			EventName:  "blocked",
			EventKey:   "pause:blocked:" + tel.BlockedReason,
			IsTerminal: false,
			Job:        row,
			Telemetry:  tel,
			ElapsedSec: elapsed,
		}, true
	}
	return EventContext{}, false
}

func (d *Dispatcher) deliverViaOrca(ctx context.Context, spec Spec, ev EventContext) error {
	// Defense-in-depth re-validation before exec (guards against tampered DB rows).
	if _, err := ValidateAndNormalizeSpec(&spec); err != nil {
		return fmt.Errorf("invalid_callback_spec: %w", err)
	}

	orcaBin := config.ResolveOrcaBinPath(d.orcaBin)
	if orcaBin == "" {
		return errors.New("orca_cli_not_found")
	}

	body := BuildCallbackBody(ev)
	tmpFile, err := os.CreateTemp(d.dataDir, ".orca-callback-*.md")
	if err != nil {
		return fmt.Errorf("create temp callback body file: %w", err)
	}
	tmpPath := tmpFile.Name()
	defer func() {
		_ = os.Remove(tmpPath)
	}()

	if err := tmpFile.Chmod(0o600); err != nil {
		_ = tmpFile.Close()
		return fmt.Errorf("chmod temp callback body file: %w", err)
	}
	if _, err := tmpFile.WriteString(body); err != nil {
		_ = tmpFile.Close()
		return fmt.Errorf("write temp callback body file: %w", err)
	}
	if err := tmpFile.Sync(); err != nil {
		_ = tmpFile.Close()
		return fmt.Errorf("sync temp callback body file: %w", err)
	}
	if err := tmpFile.Close(); err != nil {
		return fmt.Errorf("close temp callback body file: %w", err)
	}

	subject := BuildCallbackSubject(spec, ev)
	args := []string{
		"orchestration", "send",
		"--from", FixedFromHandle,
		"--to", spec.To,
		"--type", spec.Type,
		"--subject", subject,
		"--body-file", tmpPath,
	}
	if spec.Chat != "" {
		args = append(args, "--chat", spec.Chat)
	} else if spec.Item > 0 {
		args = append(args, "--item", strconv.Itoa(spec.Item))
	}

	execCtx, cancel := context.WithTimeout(ctx, d.execTimeout)
	defer cancel()

	// Strictly fixed argv array via exec.CommandContext (NEVER sh -c).
	cmd := exec.CommandContext(execCtx, orcaBin, args...)
	var outBuf limitedBuffer
	outBuf.limit = 4096
	cmd.Stdout = &outBuf
	cmd.Stderr = &outBuf

	if err := cmd.Run(); err != nil {
		detail := strings.TrimSpace(outBuf.String())
		if detail != "" {
			return fmt.Errorf("orca send failed: %v (%s)", err, detail)
		}
		return fmt.Errorf("orca send failed: %v", err)
	}
	return nil
}

func (d *Dispatcher) logAudit(format string, args ...any) {
	if d.audit != nil {
		d.audit.Log(format, args...)
	}
}

type limitedBuffer struct {
	buf   bytes.Buffer
	limit int
}

func (b *limitedBuffer) Write(p []byte) (int, error) {
	if b.limit <= 0 {
		return len(p), nil
	}
	rem := b.limit - b.buf.Len()
	if rem > 0 {
		if len(p) > rem {
			_, _ = b.buf.Write(p[:rem])
		} else {
			_, _ = b.buf.Write(p)
		}
	}
	return len(p), nil
}

func (b *limitedBuffer) String() string {
	return b.buf.String()
}
