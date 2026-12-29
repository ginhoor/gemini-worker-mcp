package security

import (
	"fmt"
	"os"
	"path/filepath"
	"sync"
	"time"
)

const DefaultMaxAuditLogBytes = 5 * 1024 * 1024

// AuditLogger appends sanitized, control-char-free audit lines to api-gateway.log (0600)
// with size-based single-backup rotation (api-gateway.log.1, 0600).
type AuditLogger struct {
	mu         sync.Mutex
	dataDir    string
	logPath    string
	backupPath string
	maxBytes   int64
	extraPaths []string
	nowFn      func() time.Time
}

// NewAuditLogger creates a rotating 0600 audit logger under dataDir.
func NewAuditLogger(dataDir string, maxBytes int64, extraPaths ...string) *AuditLogger {
	if maxBytes <= 0 {
		maxBytes = DefaultMaxAuditLogBytes
	}
	paths := make([]string, 0, len(extraPaths)+2)
	paths = append(paths, dataDir)
	if resolved, err := filepath.EvalSymlinks(dataDir); err == nil && resolved != "" && resolved != dataDir {
		paths = append(paths, resolved)
	}
	paths = append(paths, extraPaths...)
	return &AuditLogger{
		dataDir:    dataDir,
		logPath:    filepath.Join(dataDir, "api-gateway.log"),
		backupPath: filepath.Join(dataDir, "api-gateway.log.1"),
		maxBytes:   maxBytes,
		extraPaths: paths,
		nowFn:      time.Now,
	}
}

// Log sanitizes and writes a single audit log line.
func (a *AuditLogger) Log(format string, args ...any) {
	if a == nil {
		return
	}
	raw := format
	if len(args) > 0 {
		raw = fmt.Sprintf(format, args...)
	}
	safe := StripControlChars(SanitizeText(raw, a.extraPaths...))
	stamp := a.nowFn().UTC().Format(time.RFC3339)
	entry := []byte("[" + stamp + "] " + safe + "\n")

	a.mu.Lock()
	defer a.mu.Unlock()

	_ = os.MkdirAll(a.dataDir, 0o700)

	if st, err := os.Stat(a.logPath); err == nil {
		if st.Size()+int64(len(entry)) > a.maxBytes && st.Size() > 0 {
			// Rely on POSIX rename(2) to atomically replace any existing backup file.
			if err := os.Rename(a.logPath, a.backupPath); err == nil {
				_ = os.Chmod(a.backupPath, 0o600)
			}
		}
	}

	f, err := os.OpenFile(a.logPath, os.O_CREATE|os.O_WRONLY|os.O_APPEND, 0o600)
	if err != nil {
		return
	}
	defer f.Close()
	_, _ = f.Write(entry)
	_ = f.Chmod(0o600)
}
