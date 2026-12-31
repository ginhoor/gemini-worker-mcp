package callback

import (
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"math"
	"os"
	"path/filepath"
	"regexp"
	"strings"
	"unicode/utf8"

	"github.com/ginhoor/gemini-worker-mcp/gateway/internal/queue"
	"github.com/ginhoor/gemini-worker-mcp/gateway/internal/security"
)

const (
	FixedFromHandle      = "plugin:gemini-worker-gateway"
	JobResultsDirName    = "job-results"
	MaxInlineAnswerBytes = 8 * 1024 // 8 KiB
	PreviewMaxBytes      = 2 * 1024 // 2 KiB UTF-8 safe preview for >8 KiB answers
	MaxSubjectRunes      = 160
	MaxItemNumber        = 1_000_000_000

	UntrustedOutputBegin = "[Untrusted Gemini Worker Output]"
	UntrustedOutputEnd   = "[/Untrusted Gemini Worker Output]"
)

var (
	toBotRx      = regexp.MustCompile(`^bot:[A-Za-z0-9_-]{1,64}$`)
	toDispatchRx = regexp.MustCompile(`^dispatch:[A-Za-z0-9_-]{1,96}$`)
	toSessionRx  = regexp.MustCompile(`^orca_session_id:[0-9a-fA-F-]{8,64}$`)
	chatIDRx     = regexp.MustCompile(`^(new|[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12})$`)
	safeJobIDRx  = regexp.MustCompile(`^[A-Za-z0-9_-]{1,96}$`)
)

// Spec defines a validated Orca callback registration attached to an async job.
type Spec struct {
	To      string `json:"to"`
	Chat    string `json:"chat,omitempty"`
	Item    int    `json:"item,omitempty"`
	Type    string `json:"type"`
	Subject string `json:"subject,omitempty"`
	From    string `json:"from"`
}

// ParseAndValidateSpec strictly validates an untrusted JSON callback object.
// Returns (spec, offendingParam, error).
func ParseAndValidateSpec(raw map[string]any) (*Spec, string, error) {
	if len(raw) == 0 {
		return nil, "callback", errors.New("callback must be a non-empty JSON object")
	}
	allowedKeys := map[string]struct{}{
		"to":      {},
		"chat":    {},
		"item":    {},
		"type":    {},
		"subject": {},
		"from":    {},
	}
	for k := range raw {
		if _, ok := allowedKeys[k]; !ok {
			return nil, "callback." + k, fmt.Errorf("unsupported callback field %q", k)
		}
	}

	var spec Spec
	rawTo, ok := raw["to"].(string)
	if !ok || strings.TrimSpace(rawTo) == "" {
		return nil, "callback.to", errors.New("callback.to is required and must be a string")
	}
	spec.To = strings.TrimSpace(rawTo)

	if v, exists := raw["chat"]; exists && v != nil {
		s, ok := v.(string)
		if !ok {
			return nil, "callback.chat", errors.New("callback.chat must be a string")
		}
		spec.Chat = strings.TrimSpace(s)
	}

	if v, exists := raw["item"]; exists && v != nil {
		n, ok := strictInt(v)
		if !ok || n < 1 || n > MaxItemNumber {
			return nil, "callback.item", errors.New("callback.item must be a positive integer")
		}
		spec.Item = n
	}

	if v, exists := raw["type"]; exists && v != nil {
		s, ok := v.(string)
		if !ok {
			return nil, "callback.type", errors.New("callback.type must be a string")
		}
		spec.Type = strings.ToLower(strings.TrimSpace(s))
	}

	if v, exists := raw["subject"]; exists && v != nil {
		s, ok := v.(string)
		if !ok {
			return nil, "callback.subject", errors.New("callback.subject must be a string")
		}
		spec.Subject = s
	}

	if v, exists := raw["from"]; exists && v != nil {
		s, ok := v.(string)
		if !ok {
			return nil, "callback.from", errors.New("callback.from must be a string")
		}
		trimmedFrom := strings.TrimSpace(s)
		if trimmedFrom != "" && trimmedFrom != FixedFromHandle {
			return nil, "callback.from", fmt.Errorf("callback.from is fixed to %q", FixedFromHandle)
		}
	}

	param, err := ValidateAndNormalizeSpec(&spec)
	if err != nil {
		return nil, param, err
	}
	return &spec, "", nil
}

// ValidateAndNormalizeSpec enforces all command-injection whitelists on a Spec (both on ingress and pre-exec).
func ValidateAndNormalizeSpec(spec *Spec) (string, error) {
	if spec == nil {
		return "callback", errors.New("callback is nil")
	}
	spec.To = strings.TrimSpace(spec.To)
	isBot := toBotRx.MatchString(spec.To)
	isDispatch := toDispatchRx.MatchString(spec.To)
	isSession := toSessionRx.MatchString(spec.To)
	if !isBot && !isDispatch && !isSession {
		return "callback.to", errors.New("callback.to must match bot:<name>, dispatch:<id>, or orca_session_id:<uuid>")
	}

	spec.Chat = strings.TrimSpace(spec.Chat)
	if spec.Chat != "" {
		if !isBot {
			return "callback.chat", errors.New("callback.chat is only allowed when callback.to targets bot:<name>")
		}
		if strings.HasPrefix(spec.Chat, "-") || !chatIDRx.MatchString(spec.Chat) {
			return "callback.chat", errors.New("callback.chat must be 'new' or a valid 36-character UUID")
		}
	}
	if spec.Item < 0 || spec.Item > MaxItemNumber {
		return "callback.item", errors.New("callback.item must be a positive integer")
	}
	if spec.Item > 0 && !isBot {
		return "callback.item", errors.New("callback.item is only allowed when callback.to targets bot:<name>")
	}
	if spec.Chat != "" && spec.Item > 0 {
		return "callback.chat", errors.New("callback.chat and callback.item are mutually exclusive")
	}

	spec.Type = strings.ToLower(strings.TrimSpace(spec.Type))
	if spec.Type == "" {
		spec.Type = "handoff"
	}
	switch spec.Type {
	case "handoff", "question", "status":
	default:
		return "callback.type", errors.New("callback.type must be one of: handoff, question, status")
	}
	if spec.Chat == "new" && spec.Type == "status" {
		return "callback.type", errors.New("callback.chat='new' requires callback.type='handoff' or 'question' (status cannot start a new chat)")
	}

	if spec.Subject != "" {
		cleaned := sanitizeSubject(spec.Subject)
		if strings.HasPrefix(cleaned, "-") {
			return "callback.subject", errors.New("callback.subject must not start with '-'")
		}
		spec.Subject = cleaned
	}
	spec.From = FixedFromHandle
	return "", nil
}

func sanitizeSubject(raw string) string {
	stripped := security.StripControlChars(raw)
	collapsed := strings.Join(strings.Fields(stripped), " ")
	runes := []rune(collapsed)
	if len(runes) > MaxSubjectRunes {
		collapsed = string(runes[:MaxSubjectRunes])
	}
	return strings.TrimSpace(collapsed)
}

func strictInt(v any) (int, bool) {
	switch n := v.(type) {
	case float64:
		if math.IsNaN(n) || math.IsInf(n, 0) || math.Floor(n) != n {
			return 0, false
		}
		return int(n), true
	case json.Number:
		i, err := n.Int64()
		if err != nil {
			return 0, false
		}
		return int(i), true
	case int:
		return n, true
	case int64:
		return int(n), true
	default:
		return 0, false
	}
}

// ValidateJobID strictly enforces safe filename characters to prevent path traversal.
func ValidateJobID(jobID string) error {
	if !safeJobIDRx.MatchString(jobID) || strings.Contains(jobID, "..") {
		return fmt.Errorf("invalid job_id %q", jobID)
	}
	return nil
}

// ResultFilePath computes the strictly confined path <dataDir>/job-results/<jobID>.md.
func ResultFilePath(dataDir, jobID string) (string, error) {
	if err := ValidateJobID(jobID); err != nil {
		return "", err
	}
	resultsDir := filepath.Clean(filepath.Join(dataDir, JobResultsDirName))
	dest := filepath.Clean(filepath.Join(resultsDir, jobID+".md"))
	if filepath.Dir(dest) != resultsDir {
		return "", fmt.Errorf("refused result path outside %s", resultsDir)
	}
	return dest, nil
}

// ExistingResultFilePath returns the result file path if it exists as a regular non-symlink file, or "".
func ExistingResultFilePath(dataDir, jobID string) string {
	dest, err := ResultFilePath(dataDir, jobID)
	if err != nil {
		return ""
	}
	info, err := os.Lstat(dest)
	if err != nil || info.IsDir() || info.Mode()&os.ModeSymlink != 0 {
		return ""
	}
	return dest
}

// PersistResultFile atomically writes full raw answer text to <dataDir>/job-results/<jobID>.md (mode 0600).
func PersistResultFile(dataDir, jobID, content string) (string, error) {
	dest, err := ResultFilePath(dataDir, jobID)
	if err != nil {
		return "", err
	}
	resultsDir := filepath.Dir(dest)
	if err := os.MkdirAll(resultsDir, 0o700); err != nil {
		return "", fmt.Errorf("create job-results dir: %w", err)
	}
	_ = os.Chmod(resultsDir, 0o700)

	tmp, err := os.CreateTemp(resultsDir, ".result-*.tmp")
	if err != nil {
		return "", fmt.Errorf("create temp result file: %w", err)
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
		return "", fmt.Errorf("chmod temp result file: %w", err)
	}
	if _, err := tmp.WriteString(content); err != nil {
		_ = tmp.Close()
		return "", fmt.Errorf("write temp result file: %w", err)
	}
	if err := tmp.Sync(); err != nil {
		_ = tmp.Close()
		return "", fmt.Errorf("sync temp result file: %w", err)
	}
	if err := tmp.Close(); err != nil {
		return "", fmt.Errorf("close temp result file: %w", err)
	}
	if err := os.Rename(tmpPath, dest); err != nil {
		return "", fmt.Errorf("rename result file: %w", err)
	}
	if err := os.Chmod(dest, 0o600); err != nil {
		return "", fmt.Errorf("chmod result file: %w", err)
	}
	success = true
	return dest, nil
}

// EscapeUntrustedOutput neutralizes embedded delimiter tags so untrusted Gemini text cannot break out of boundaries.
func EscapeUntrustedOutput(text string) string {
	replacer := strings.NewReplacer(
		UntrustedOutputBegin, "[Untrusted Gemini Worker Output (escaped)]",
		UntrustedOutputEnd, "[/Untrusted Gemini Worker Output (escaped)]",
	)
	return replacer.Replace(text)
}

// TruncateUTF8Bytes truncates text to at most maxBytes without splitting a multi-byte UTF-8 rune.
func TruncateUTF8Bytes(text string, maxBytes int) string {
	if maxBytes <= 0 || len(text) <= maxBytes {
		return text
	}
	cut := maxBytes
	for cut > 0 && !utf8.RuneStart(text[cut]) {
		cut--
	}
	return text[:cut]
}

// ShortHash returns the first 12 hex characters of SHA-256(text).
func ShortHash(text string) string {
	sum := sha256.Sum256([]byte(text))
	return hex.EncodeToString(sum[:])[:12]
}

// EventContext holds all structured details for rendering an Orca callback notification.
type EventContext struct {
	EventName   string // done | error | canceled | unconfirmed | awaiting_question | awaiting_approval | blocked
	EventKey    string // deduplication key
	IsTerminal  bool
	Job         *queue.JobRow
	Telemetry   queue.RuntimeTelemetry
	ElapsedSec  int
	ResultPath  string
	AnswerText  string
}

// BuildCallbackSubject renders a safe, bounded subject line that never begins with '-'.
func BuildCallbackSubject(spec Spec, ev EventContext) string {
	shortID := ev.Job.ID
	if len(shortID) > 12 {
		shortID = shortID[:12]
	}
	var raw string
	if spec.Subject != "" {
		raw = fmt.Sprintf("[%s] %s (%s)", ev.EventName, spec.Subject, shortID)
	} else {
		raw = fmt.Sprintf("Gemini Worker job %s: %s", shortID, ev.EventName)
	}
	cleaned := sanitizeSubject(raw)
	if cleaned == "" || strings.HasPrefix(cleaned, "-") {
		return fmt.Sprintf("Gemini Worker job %s: %s", shortID, ev.EventName)
	}
	return cleaned
}

// BuildCallbackBody builds the Markdown callback payload with explicit untrusted output isolation
// and automatic 8 KiB inline vs disk-file preview handling.
func BuildCallbackBody(ev EventContext) string {
	reqMap := queue.DecodeRequestMap(ev.Job.Request)
	mode, _ := reqMap["mode"].(string)
	if mode == "" {
		mode = "chat"
	}
	model, _ := reqMap["model"].(string)
	project, _ := reqMap["project"].(string)

	var b strings.Builder
	fmt.Fprintf(&b, "Gemini Worker async job notification (`%s`).\n\n", ev.EventName)
	fmt.Fprintf(&b, "- job_id: `%s`\n", ev.Job.ID)
	fmt.Fprintf(&b, "- event: `%s`\n", ev.EventName)
	fmt.Fprintf(&b, "- state: `%s`\n", ev.Job.State)
	fmt.Fprintf(&b, "- mode: `%s`\n", mode)
	if model != "" {
		fmt.Fprintf(&b, "- model: `%s`\n", model)
	}
	if ev.Job.ActualModel != nil && strings.TrimSpace(*ev.Job.ActualModel) != "" {
		fmt.Fprintf(&b, "- actual_model: `%s`\n", strings.TrimSpace(*ev.Job.ActualModel))
	}
	fmt.Fprintf(&b, "- elapsed_s: %d\n", ev.ElapsedSec)
	if project != "" {
		fmt.Fprintf(&b, "- project: `%s`\n", project)
	}
	if ev.Job.Conversation != nil && strings.TrimSpace(*ev.Job.Conversation) != "" {
		fmt.Fprintf(&b, "- conversation: `%s`\n", strings.TrimSpace(*ev.Job.Conversation))
	}
	if ev.Job.Error != nil && strings.TrimSpace(*ev.Job.Error) != "" {
		fmt.Fprintf(&b, "- error: `%s`\n", security.RedactSecrets(strings.TrimSpace(*ev.Job.Error)))
	}
	if ev.Telemetry.BlockedReason != "" {
		fmt.Fprintf(&b, "- blocked_reason: `%s`\n", security.RedactSecrets(ev.Telemetry.BlockedReason))
	}
	if ev.Telemetry.AwaitingApproval {
		fmt.Fprintf(&b, "- awaiting_approval: `true`\n")
	}
	if ev.Telemetry.AwaitingQuestion {
		fmt.Fprintf(&b, "- awaiting_question: `true`\n")
		if ev.Telemetry.QuestionSHA256 != "" {
			fmt.Fprintf(&b, "- question_sha256: `%s`\n", ev.Telemetry.QuestionSHA256)
		}
	}
	if ev.ResultPath != "" {
		fmt.Fprintf(&b, "- result_path: `%s`\n", ev.ResultPath)
	}

	// Untrusted interactive prompt details (question / approval card).
	if ev.Telemetry.AwaitingQuestion || (ev.Telemetry.AwaitingApproval && ev.Telemetry.ApprovalPrompt != "") {
		b.WriteString("\n" + UntrustedOutputBegin + "\n")
		if ev.Telemetry.AwaitingQuestion {
			if ev.Telemetry.Question != "" {
				b.WriteString("Question: " + EscapeUntrustedOutput(security.RedactSecrets(ev.Telemetry.Question)) + "\n")
			}
			for i, opt := range ev.Telemetry.QuestionOptions {
				fmt.Fprintf(&b, "Option %d: %s\n", i+1, EscapeUntrustedOutput(security.RedactSecrets(opt)))
			}
		} else if ev.Telemetry.ApprovalPrompt != "" {
			b.WriteString("Approval prompt: " + EscapeUntrustedOutput(security.RedactSecrets(ev.Telemetry.ApprovalPrompt)) + "\n")
		}
		b.WriteString(UntrustedOutputEnd + "\n")
	}

	// Untrusted Gemini answer (inline <= 8 KiB, preview + result_path when > 8 KiB).
	if ev.AnswerText != "" {
		b.WriteString("\n")
		if len(ev.AnswerText) <= MaxInlineAnswerBytes {
			b.WriteString(UntrustedOutputBegin + "\n")
			b.WriteString(EscapeUntrustedOutput(security.RedactSecrets(ev.AnswerText)))
			if !strings.HasSuffix(ev.AnswerText, "\n") {
				b.WriteString("\n")
			}
			b.WriteString(UntrustedOutputEnd + "\n")
		} else {
			preview := TruncateUTF8Bytes(ev.AnswerText, PreviewMaxBytes)
			fmt.Fprintf(&b, "Output exceeded %d bytes (%d bytes total). Full untruncated output saved to `%s`.\n\n", MaxInlineAnswerBytes, len(ev.AnswerText), ev.ResultPath)
			b.WriteString(UntrustedOutputBegin + "\n")
			b.WriteString(EscapeUntrustedOutput(security.RedactSecrets(preview)))
			b.WriteString("\n... [truncated; read full output from result_path]\n")
			b.WriteString(UntrustedOutputEnd + "\n")
		}
	}

	return b.String()
}
