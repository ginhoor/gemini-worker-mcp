package main

import (
	"bytes"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"time"
)

const (
	defaultJobGatewayURL = "http://127.0.0.1:18489"
	defaultJobKeyRelPath = ".config/gemini-worker/local-gateway.key"
	maxCallbackItemNum   = 1_000_000_000
)

type jobCommonFlags struct {
	baseURL     string
	keyFile     string
	pretty      bool
	httpTimeout time.Duration
}

type jobCallbackFlags struct {
	to         string
	bot        string
	chat       string
	item       int
	msgType    string
	subject    string
	noCallback bool
}

func bindCommonJobFlags(fs *flag.FlagSet, c *jobCommonFlags) {
	defaultURL := strings.TrimSpace(os.Getenv("GEMINI_WORKER_GATEWAY_URL"))
	if defaultURL == "" {
		defaultURL = defaultJobGatewayURL
	}
	fs.StringVar(&c.baseURL, "base-url", defaultURL, "Gateway base URL (default http://127.0.0.1:18489)")
	fs.StringVar(&c.keyFile, "key-file", "", "Path to API key file (default $GEMINI_WORKER_GATEWAY_KEY_FILE or ~/.config/gemini-worker/local-gateway.key)")
	fs.BoolVar(&c.pretty, "pretty", false, "Pretty-print JSON output instead of compact single-line JSON")
	fs.DurationVar(&c.httpTimeout, "http-timeout", 75*time.Second, "HTTP request timeout")
}

func bindCallbackJobFlags(fs *flag.FlagSet, cb *jobCallbackFlags) {
	fs.StringVar(&cb.to, "callback-to", "", "Orca callback recipient (bot:<name>, dispatch:<id>, or orca_session_id:<uuid>)")
	fs.StringVar(&cb.bot, "callback-bot", "", "Shorthand for --callback-to bot:<name>")
	fs.StringVar(&cb.chat, "callback-chat", "", "Orca bot chat ID or 'new'")
	fs.IntVar(&cb.item, "callback-item", 0, "Orca bot item number (positive integer; mutually exclusive with --callback-chat)")
	fs.StringVar(&cb.msgType, "callback-type", "", "Orca message type (handoff, question, status; default handoff)")
	fs.StringVar(&cb.subject, "callback-subject", "", "Optional callback subject line")
	fs.BoolVar(&cb.noCallback, "no-callback", false, "Explicitly disable callback registration (and skip parent callback inheritance on followup)")
}

func parseJobFlags(fs *flag.FlagSet, args []string, common *jobCommonFlags, stdout, stderr io.Writer) (map[string]bool, int, bool) {
	fs.SetOutput(io.Discard)
	if err := fs.Parse(args); err != nil {
		if errors.Is(err, flag.ErrHelp) {
			var helpBuf bytes.Buffer
			fs.SetOutput(&helpBuf)
			fs.Usage()
			_, _ = io.WriteString(stdout, helpBuf.String())
			return nil, 0, false
		}
		writeCLIErrorJSON(stderr, err.Error())
		return nil, 2, false
	}
	visited := make(map[string]bool)
	fs.Visit(func(f *flag.Flag) {
		visited[f.Name] = true
	})
	if common != nil && visited["http-timeout"] && common.httpTimeout <= 0 {
		writeCLIErrorJSON(stderr, "--http-timeout must be a positive duration")
		return nil, 2, false
	}
	return visited, 0, true
}

func (cb jobCallbackFlags) toPayload(visited map[string]bool) (map[string]any, error) {
	hasAnyCallbackFlag := visited["callback-to"] ||
		visited["callback-bot"] ||
		visited["callback-chat"] ||
		visited["callback-item"] ||
		visited["callback-type"] ||
		visited["callback-subject"] ||
		strings.TrimSpace(cb.to) != "" ||
		strings.TrimSpace(cb.bot) != "" ||
		strings.TrimSpace(cb.chat) != "" ||
		cb.item != 0 ||
		strings.TrimSpace(cb.msgType) != "" ||
		strings.TrimSpace(cb.subject) != ""

	if cb.noCallback {
		if hasAnyCallbackFlag {
			return nil, errors.New("--no-callback cannot be combined with any --callback-* flags")
		}
		return nil, nil
	}

	if visited["callback-item"] && (cb.item < 1 || cb.item > maxCallbackItemNum) {
		return nil, fmt.Errorf("--callback-item must be an integer between 1 and %d", maxCallbackItemNum)
	}

	to := strings.TrimSpace(cb.to)
	bot := strings.TrimSpace(cb.bot)
	if bot != "" {
		if !strings.HasPrefix(bot, "bot:") {
			bot = "bot:" + bot
		}
		if to != "" && to != bot {
			return nil, errors.New("--callback-to and --callback-bot cannot conflict")
		}
		to = bot
	}
	chat := strings.TrimSpace(cb.chat)
	msgType := strings.TrimSpace(cb.msgType)
	subject := strings.TrimSpace(cb.subject)

	if to == "" {
		if chat != "" || visited["callback-item"] || cb.item > 0 || msgType != "" || subject != "" {
			return nil, errors.New("callback options require --callback-bot or --callback-to")
		}
		return nil, nil
	}
	out := map[string]any{"to": to}
	if chat != "" {
		out["chat"] = chat
	}
	if visited["callback-item"] || cb.item > 0 {
		out["item"] = cb.item
	}
	if msgType != "" {
		out["type"] = msgType
	}
	if subject != "" {
		out["subject"] = subject
	}
	return out, nil
}

func resolveJobAPIKey(explicitKeyFile string) (string, error) {
	keyPath := strings.TrimSpace(explicitKeyFile)
	explicit := keyPath != ""
	if !explicit {
		if envPath := strings.TrimSpace(os.Getenv("GEMINI_WORKER_GATEWAY_KEY_FILE")); envPath != "" {
			keyPath = envPath
			explicit = true
		}
	}
	if keyPath == "" {
		home, err := os.UserHomeDir()
		if err == nil && home != "" {
			keyPath = filepath.Join(home, defaultJobKeyRelPath)
		}
	} else {
		keyPath = expandUserHome(keyPath)
	}

	if keyPath != "" {
		info, statErr := os.Stat(keyPath)
		if statErr == nil {
			if !info.Mode().IsRegular() {
				return "", fmt.Errorf("API key file %q must be a regular file", keyPath)
			}
			if perm := info.Mode().Perm(); perm&0o077 != 0 {
				return "", fmt.Errorf("API key file %q has insecure permissions %04o; restrict permissions to 0600 (chmod 600)", keyPath, perm)
			}
			data, err := os.ReadFile(keyPath)
			if err != nil {
				return "", fmt.Errorf("read API key file %q: %w", keyPath, err)
			}
			key := strings.TrimSpace(string(data))
			if key == "" {
				return "", fmt.Errorf("API key file %q is empty", keyPath)
			}
			// Take first non-empty line to tolerate trailing comments/newlines.
			if idx := strings.IndexAny(key, "\r\n"); idx >= 0 {
				key = strings.TrimSpace(key[:idx])
			}
			return key, nil
		}
		if explicit {
			return "", fmt.Errorf("read API key file %q: %w", keyPath, statErr)
		}
	}

	if envKey := strings.TrimSpace(os.Getenv("GEMINI_WORKER_GATEWAY_API_KEY")); envKey != "" {
		return envKey, nil
	}
	return "", fmt.Errorf("missing gateway API key: create %s (chmod 600), pass --key-file, or set GEMINI_WORKER_GATEWAY_KEY_FILE", filepath.Join("~", defaultJobKeyRelPath))
}

func expandUserHome(p string) string {
	if p == "~" {
		if h, err := os.UserHomeDir(); err == nil && h != "" {
			return h
		}
		return p
	}
	if strings.HasPrefix(p, "~/") {
		if h, err := os.UserHomeDir(); err == nil && h != "" {
			return filepath.Join(h, p[2:])
		}
	}
	return p
}

func resolvePromptInput(prompt, promptFile string) (string, error) {
	if prompt != "" && promptFile != "" {
		return "", errors.New("specify only one of --prompt or --prompt-file")
	}
	if promptFile != "" {
		var (
			raw []byte
			err error
		)
		if promptFile == "-" {
			raw, err = io.ReadAll(os.Stdin)
		} else {
			raw, err = os.ReadFile(expandUserHome(promptFile))
		}
		if err != nil {
			return "", fmt.Errorf("read prompt file: %w", err)
		}
		return string(raw), nil
	}
	return prompt, nil
}

// extractLeadingPositional splits `<job_id> [flags...]` so callers can put job_id before or after flags.
func extractLeadingPositional(args []string) (pos string, rest []string) {
	if len(args) > 0 && !strings.HasPrefix(args[0], "-") {
		return args[0], args[1:]
	}
	return "", args
}

func runJobCLI(args []string) int {
	return runJobCLIWithWriters(args, os.Stdout, os.Stderr)
}

func runJobCLIWithWriters(args []string, stdout, stderr io.Writer) int {
	if len(args) == 0 || args[0] == "-h" || args[0] == "--help" || args[0] == "help" {
		fmt.Fprintln(stdout, `Usage: gemini-worker-gateway job <submit|status|list|followup|cancel|answer|recover> [flags]`)
		return 0
	}

	sub := args[0]
	subArgs := args[1:]

	switch sub {
	case "submit":
		return runJobSubmit(subArgs, stdout, stderr)
	case "status":
		return runJobStatus(subArgs, stdout, stderr)
	case "list":
		return runJobList(subArgs, stdout, stderr)
	case "followup":
		return runJobFollowup(subArgs, stdout, stderr)
	case "cancel":
		return runJobCancel(subArgs, stdout, stderr)
	case "answer":
		return runJobAnswer(subArgs, stdout, stderr)
	case "recover":
		return runJobRecover(subArgs, stdout, stderr)
	default:
		writeCLIErrorJSON(stderr, fmt.Sprintf("unknown job subcommand %q (expected submit, status, list, followup, cancel, answer, or recover)", sub))
		return 2
	}
}

func runJobSubmit(args []string, stdout, stderr io.Writer) int {
	fs := flag.NewFlagSet("job submit", flag.ContinueOnError)

	var (
		common     jobCommonFlags
		cbFlags    jobCallbackFlags
		mode       string
		prompt     string
		promptFile string
		project    string
		model      string
		thinking   string
		requestID  string
		timeoutSec int
		dryRun     bool
	)
	bindCommonJobFlags(fs, &common)
	bindCallbackJobFlags(fs, &cbFlags)
	fs.StringVar(&mode, "mode", "", "Job mode: task or chat (defaults to task if --project is set, else chat)")
	fs.StringVar(&prompt, "prompt", "", "Prompt text")
	fs.StringVar(&promptFile, "prompt-file", "", "Read prompt text from file path (or '-' for stdin)")
	fs.StringVar(&project, "project", "", "Existing absolute local project directory (required for mode=task)")
	fs.StringVar(&model, "model", "", "Optional model name (e.g. carbon, neon, hydrogen, auto)")
	fs.StringVar(&thinking, "thinking", "", "Optional thinking level (low, medium, high; chat mode only)")
	fs.StringVar(&requestID, "request-id", "", "Optional idempotency request_id")
	fs.IntVar(&timeoutSec, "timeout", 0, "Optional job timeout in seconds (30..3600)")
	fs.BoolVar(&dryRun, "dry-run", false, "Zero-side-effect preflight check")

	visited, code, ok := parseJobFlags(fs, args, &common, stdout, stderr)
	if !ok {
		return code
	}
	if fs.NArg() > 0 {
		writeCLIErrorJSON(stderr, fmt.Sprintf("unexpected positional arguments: %v", fs.Args()))
		return 2
	}
	if visited["timeout"] && (timeoutSec < 30 || timeoutSec > 3600) {
		writeCLIErrorJSON(stderr, "--timeout must be an integer between 30 and 3600")
		return 2
	}

	resolvedPrompt, err := resolvePromptInput(prompt, promptFile)
	if err != nil {
		writeCLIErrorJSON(stderr, err.Error())
		return 2
	}
	if strings.TrimSpace(resolvedPrompt) == "" {
		writeCLIErrorJSON(stderr, "--prompt or --prompt-file is required")
		return 2
	}

	cbPayload, err := cbFlags.toPayload(visited)
	if err != nil {
		writeCLIErrorJSON(stderr, err.Error())
		return 2
	}

	effectiveMode := strings.ToLower(strings.TrimSpace(mode))
	if effectiveMode == "" {
		if strings.TrimSpace(project) != "" {
			effectiveMode = "task"
		} else {
			effectiveMode = "chat"
		}
	}

	payload := map[string]any{
		"mode":   effectiveMode,
		"prompt": resolvedPrompt,
	}
	if strings.TrimSpace(project) != "" {
		payload["project"] = strings.TrimSpace(project)
	}
	if strings.TrimSpace(model) != "" {
		payload["model"] = strings.TrimSpace(model)
	}
	if strings.TrimSpace(thinking) != "" {
		payload["thinking"] = strings.TrimSpace(thinking)
	}
	if strings.TrimSpace(requestID) != "" {
		payload["request_id"] = strings.TrimSpace(requestID)
	}
	if visited["timeout"] {
		payload["timeout"] = timeoutSec
	}
	if dryRun {
		payload["dry_run"] = true
	}
	if cbPayload != nil {
		payload["callback"] = cbPayload
	}
	if cbFlags.noCallback {
		payload["no_callback"] = true
	}

	return doJobHTTP(common, http.MethodPost, "/v1/jobs", payload, stdout, stderr)
}

func runJobStatus(args []string, stdout, stderr io.Writer) int {
	posID, flagArgs := extractLeadingPositional(args)
	fs := flag.NewFlagSet("job status", flag.ContinueOnError)

	var (
		common      jobCommonFlags
		jobID       string
		waitSeconds int
	)
	bindCommonJobFlags(fs, &common)
	fs.StringVar(&jobID, "job-id", posID, "Job ID to inspect")
	fs.IntVar(&waitSeconds, "wait", 0, "Bounded long-poll seconds (0..45)")
	fs.IntVar(&waitSeconds, "wait-seconds", 0, "Alias for --wait")

	visited, code, ok := parseJobFlags(fs, flagArgs, &common, stdout, stderr)
	if !ok {
		return code
	}
	if (visited["wait"] || visited["wait-seconds"]) && (waitSeconds < 0 || waitSeconds > 45) {
		writeCLIErrorJSON(stderr, "--wait must be an integer between 0 and 45")
		return 2
	}
	if jobID == "" && fs.NArg() == 1 {
		jobID = fs.Arg(0)
	} else if fs.NArg() > 0 && (jobID != "" || fs.NArg() > 1) {
		writeCLIErrorJSON(stderr, "Usage: gemini-worker-gateway job status <job_id> [--wait N]")
		return 2
	}
	jobID = strings.TrimSpace(jobID)
	if jobID == "" {
		writeCLIErrorJSON(stderr, "Usage: gemini-worker-gateway job status <job_id> [--wait N]")
		return 2
	}

	path := "/v1/jobs/" + url.PathEscape(jobID)
	if waitSeconds > 0 {
		path += "?wait_seconds=" + strconv.Itoa(waitSeconds)
	}
	return doJobHTTP(common, http.MethodGet, path, nil, stdout, stderr)
}

func runJobList(args []string, stdout, stderr io.Writer) int {
	fs := flag.NewFlagSet("job list", flag.ContinueOnError)

	var (
		common jobCommonFlags
		state  string
		limit  int
		all    bool
	)
	bindCommonJobFlags(fs, &common)
	fs.StringVar(&state, "state", "", "Optional state filter (queued, running, done, error, canceled, unconfirmed)")
	fs.IntVar(&limit, "limit", 20, "Max jobs to return (1..100)")
	fs.BoolVar(&all, "all", false, "List jobs across all keys (requires loopback + jobs:admin scope)")

	visited, code, ok := parseJobFlags(fs, args, &common, stdout, stderr)
	if !ok {
		return code
	}
	if fs.NArg() > 0 {
		writeCLIErrorJSON(stderr, fmt.Sprintf("unexpected positional arguments: %v", fs.Args()))
		return 2
	}
	if visited["limit"] && (limit < 1 || limit > 100) {
		writeCLIErrorJSON(stderr, "--limit must be an integer between 1 and 100")
		return 2
	}

	q := url.Values{}
	q.Set("limit", strconv.Itoa(limit))
	if strings.TrimSpace(state) != "" {
		q.Set("state", strings.TrimSpace(state))
	}
	if all {
		q.Set("all", "true")
	}
	path := "/v1/jobs"
	if encoded := q.Encode(); encoded != "" {
		path += "?" + encoded
	}
	return doJobHTTP(common, http.MethodGet, path, nil, stdout, stderr)
}

func runJobFollowup(args []string, stdout, stderr io.Writer) int {
	posID, flagArgs := extractLeadingPositional(args)
	fs := flag.NewFlagSet("job followup", flag.ContinueOnError)

	var (
		common     jobCommonFlags
		cbFlags    jobCallbackFlags
		jobID      string
		prompt     string
		promptFile string
		requestID  string
		timeoutSec int
		dryRun     bool
	)
	bindCommonJobFlags(fs, &common)
	bindCallbackJobFlags(fs, &cbFlags)
	fs.StringVar(&jobID, "job-id", posID, "Completed parent job ID")
	fs.StringVar(&prompt, "prompt", "", "Follow-up prompt text")
	fs.StringVar(&promptFile, "prompt-file", "", "Read prompt text from file path (or '-' for stdin)")
	fs.StringVar(&requestID, "request-id", "", "Optional idempotency request_id")
	fs.IntVar(&timeoutSec, "timeout", 0, "Optional job timeout in seconds (30..3600)")
	fs.BoolVar(&dryRun, "dry-run", false, "Zero-side-effect preflight check")

	visited, code, ok := parseJobFlags(fs, flagArgs, &common, stdout, stderr)
	if !ok {
		return code
	}
	if visited["timeout"] && (timeoutSec < 30 || timeoutSec > 3600) {
		writeCLIErrorJSON(stderr, "--timeout must be an integer between 30 and 3600")
		return 2
	}
	if jobID == "" && fs.NArg() == 1 {
		jobID = fs.Arg(0)
	} else if fs.NArg() > 0 && (jobID != "" || fs.NArg() > 1) {
		writeCLIErrorJSON(stderr, "Usage: gemini-worker-gateway job followup <job_id> --prompt TEXT [flags]")
		return 2
	}
	jobID = strings.TrimSpace(jobID)
	if jobID == "" {
		writeCLIErrorJSON(stderr, "Usage: gemini-worker-gateway job followup <job_id> --prompt TEXT [flags]")
		return 2
	}

	resolvedPrompt, err := resolvePromptInput(prompt, promptFile)
	if err != nil {
		writeCLIErrorJSON(stderr, err.Error())
		return 2
	}
	if strings.TrimSpace(resolvedPrompt) == "" {
		writeCLIErrorJSON(stderr, "--prompt or --prompt-file is required")
		return 2
	}
	cbPayload, err := cbFlags.toPayload(visited)
	if err != nil {
		writeCLIErrorJSON(stderr, err.Error())
		return 2
	}

	payload := map[string]any{"prompt": resolvedPrompt}
	if strings.TrimSpace(requestID) != "" {
		payload["request_id"] = strings.TrimSpace(requestID)
	}
	if visited["timeout"] {
		payload["timeout"] = timeoutSec
	}
	if dryRun {
		payload["dry_run"] = true
	}
	if cbPayload != nil {
		payload["callback"] = cbPayload
	}
	if cbFlags.noCallback {
		payload["no_callback"] = true
	}

	return doJobHTTP(common, http.MethodPost, "/v1/jobs/"+url.PathEscape(jobID)+"/followup", payload, stdout, stderr)
}

func runJobCancel(args []string, stdout, stderr io.Writer) int {
	posID, flagArgs := extractLeadingPositional(args)
	fs := flag.NewFlagSet("job cancel", flag.ContinueOnError)

	var (
		common jobCommonFlags
		jobID  string
		force  bool
	)
	bindCommonJobFlags(fs, &common)
	fs.StringVar(&jobID, "job-id", posID, "Job ID to cancel")
	fs.BoolVar(&force, "force", false, "Force-cancel an in-flight job immediately (loopback + jobs scope)")

	_, code, ok := parseJobFlags(fs, flagArgs, &common, stdout, stderr)
	if !ok {
		return code
	}
	if jobID == "" && fs.NArg() == 1 {
		jobID = fs.Arg(0)
	} else if fs.NArg() > 0 && (jobID != "" || fs.NArg() > 1) {
		writeCLIErrorJSON(stderr, "Usage: gemini-worker-gateway job cancel <job_id> [--force]")
		return 2
	}
	jobID = strings.TrimSpace(jobID)
	if jobID == "" {
		writeCLIErrorJSON(stderr, "Usage: gemini-worker-gateway job cancel <job_id> [--force]")
		return 2
	}

	payload := map[string]any{}
	if force {
		payload["force"] = true
	}
	return doJobHTTP(common, http.MethodPost, "/v1/jobs/"+url.PathEscape(jobID)+"/cancel", payload, stdout, stderr)
}

func runJobAnswer(args []string, stdout, stderr io.Writer) int {
	posID, flagArgs := extractLeadingPositional(args)
	fs := flag.NewFlagSet("job answer", flag.ContinueOnError)

	var (
		common         jobCommonFlags
		jobID          string
		choice         int
		text           string
		dismiss        bool
		expectedSHA256 string
		waitSeconds    int
	)
	bindCommonJobFlags(fs, &common)
	fs.StringVar(&jobID, "job-id", posID, "Running job ID awaiting a question card answer")
	fs.IntVar(&choice, "choice", 0, "1-based option choice (1..20)")
	fs.StringVar(&text, "text", "", "Custom answer text")
	fs.BoolVar(&dismiss, "dismiss", false, "Dismiss the question card")
	fs.StringVar(&expectedSHA256, "expected-question-sha256", "", "Expected question_sha256 observation anchor")
	fs.IntVar(&waitSeconds, "wait", 18, "Seconds to wait for answer delivery (1..45)")
	fs.IntVar(&waitSeconds, "wait-seconds", 18, "Alias for --wait")

	visited, code, ok := parseJobFlags(fs, flagArgs, &common, stdout, stderr)
	if !ok {
		return code
	}
	if visited["choice"] && (choice < 1 || choice > 20) {
		writeCLIErrorJSON(stderr, "--choice must be an integer between 1 and 20")
		return 2
	}
	if (visited["wait"] || visited["wait-seconds"]) && (waitSeconds < 1 || waitSeconds > 45) {
		writeCLIErrorJSON(stderr, "--wait must be an integer between 1 and 45")
		return 2
	}
	if jobID == "" && fs.NArg() == 1 {
		jobID = fs.Arg(0)
	} else if fs.NArg() > 0 && (jobID != "" || fs.NArg() > 1) {
		writeCLIErrorJSON(stderr, "Usage: gemini-worker-gateway job answer <job_id> (--choice N | --text TEXT | --dismiss) [flags]")
		return 2
	}
	jobID = strings.TrimSpace(jobID)
	if jobID == "" {
		writeCLIErrorJSON(stderr, "Usage: gemini-worker-gateway job answer <job_id> (--choice N | --text TEXT | --dismiss) [flags]")
		return 2
	}

	payload := map[string]any{}
	if visited["choice"] {
		payload["choice"] = choice
	}
	if strings.TrimSpace(text) != "" {
		payload["text"] = strings.TrimSpace(text)
	}
	if dismiss {
		payload["dismiss"] = true
	}
	if strings.TrimSpace(expectedSHA256) != "" {
		payload["expected_question_sha256"] = strings.TrimSpace(expectedSHA256)
	}
	payload["wait_seconds"] = waitSeconds
	return doJobHTTP(common, http.MethodPost, "/v1/jobs/"+url.PathEscape(jobID)+"/answer", payload, stdout, stderr)
}

func runJobRecover(args []string, stdout, stderr io.Writer) int {
	posID, flagArgs := extractLeadingPositional(args)
	fs := flag.NewFlagSet("job recover", flag.ContinueOnError)

	var (
		common      jobCommonFlags
		jobID       string
		currentOnly bool
		waitSeconds int
	)
	bindCommonJobFlags(fs, &common)
	fs.StringVar(&jobID, "job-id", posID, "Unconfirmed or completed job ID to recover read-only")
	fs.BoolVar(&currentOnly, "current-only", false, "Only inspect currently selected conversation (allow_switch=false)")
	fs.IntVar(&waitSeconds, "wait", 25, "Seconds to wait for read-only recovery (0..45)")
	fs.IntVar(&waitSeconds, "wait-seconds", 25, "Alias for --wait")

	visited, code, ok := parseJobFlags(fs, flagArgs, &common, stdout, stderr)
	if !ok {
		return code
	}
	if (visited["wait"] || visited["wait-seconds"]) && (waitSeconds < 0 || waitSeconds > 45) {
		writeCLIErrorJSON(stderr, "--wait must be an integer between 0 and 45")
		return 2
	}
	if jobID == "" && fs.NArg() == 1 {
		jobID = fs.Arg(0)
	} else if fs.NArg() > 0 && (jobID != "" || fs.NArg() > 1) {
		writeCLIErrorJSON(stderr, "Usage: gemini-worker-gateway job recover <job_id> [--current-only] [--wait N]")
		return 2
	}
	jobID = strings.TrimSpace(jobID)
	if jobID == "" {
		writeCLIErrorJSON(stderr, "Usage: gemini-worker-gateway job recover <job_id> [--current-only] [--wait N]")
		return 2
	}

	payload := map[string]any{
		"allow_switch": !currentOnly,
		"wait_seconds": waitSeconds,
	}
	return doJobHTTP(common, http.MethodPost, "/v1/jobs/"+url.PathEscape(jobID)+"/recover", payload, stdout, stderr)
}

func doJobHTTP(common jobCommonFlags, method, relPath string, payload map[string]any, stdout, stderr io.Writer) int {
	parsedURL, err := url.Parse(strings.TrimSpace(common.baseURL))
	if err != nil || (parsedURL.Scheme != "http" && parsedURL.Scheme != "https") || parsedURL.Host == "" {
		writeCLIErrorJSON(stderr, fmt.Sprintf("invalid --base-url %q (must be http:// or https://)", common.baseURL))
		return 2
	}

	apiKey, err := resolveJobAPIKey(common.keyFile)
	if err != nil {
		writeCLIErrorJSON(stderr, err.Error())
		return 1
	}

	var bodyReader io.Reader
	if payload != nil {
		b, mErr := json.Marshal(payload)
		if mErr != nil {
			writeCLIErrorJSON(stderr, "failed to encode request payload: "+mErr.Error())
			return 1
		}
		bodyReader = bytes.NewReader(b)
	}

	fullURL := strings.TrimRight(parsedURL.String(), "/") + relPath
	req, err := http.NewRequest(method, fullURL, bodyReader)
	if err != nil {
		writeCLIErrorJSON(stderr, "failed to build HTTP request: "+err.Error())
		return 1
	}
	req.Header.Set("Authorization", "Bearer "+apiKey)
	if payload != nil {
		req.Header.Set("Content-Type", "application/json")
	}

	timeout := common.httpTimeout
	if timeout <= 0 {
		timeout = 75 * time.Second
	}
	client := &http.Client{
		Timeout: timeout,
		CheckRedirect: func(_ *http.Request, _ []*http.Request) error {
			return errors.New("HTTP redirects are disabled to prevent Authorization header leakage")
		},
	}
	resp, err := client.Do(req)
	if err != nil {
		writeCLIErrorJSON(stderr, "gateway HTTP request failed: "+err.Error())
		return 1
	}
	defer resp.Body.Close()

	rawResp, err := io.ReadAll(io.LimitReader(resp.Body, 32*1024*1024))
	if err != nil {
		writeCLIErrorJSON(stderr, "failed to read gateway response: "+err.Error())
		return 1
	}

	target := stdout
	exitCode := 0
	if resp.StatusCode < 200 || resp.StatusCode >= 300 {
		target = stderr
		exitCode = 1
	}
	writeFormattedJSONOrRaw(target, rawResp, common.pretty)
	return exitCode
}

func writeFormattedJSONOrRaw(w io.Writer, raw []byte, pretty bool) {
	trimmed := bytes.TrimSpace(raw)
	if len(trimmed) == 0 {
		_, _ = fmt.Fprintln(w, "{}")
		return
	}
	var buf bytes.Buffer
	if pretty {
		if err := json.Indent(&buf, trimmed, "", "  "); err == nil {
			buf.WriteByte('\n')
			_, _ = w.Write(buf.Bytes())
			return
		}
	} else {
		if err := json.Compact(&buf, trimmed); err == nil {
			buf.WriteByte('\n')
			_, _ = w.Write(buf.Bytes())
			return
		}
	}
	_, _ = fmt.Fprintf(w, "%s\n", string(trimmed))
}

func writeCLIErrorJSON(w io.Writer, msg string) {
	b, _ := json.Marshal(map[string]any{
		"error": map[string]any{
			"type":    "cli_error",
			"message": msg,
		},
	})
	_, _ = fmt.Fprintf(w, "%s\n", string(b))
}
