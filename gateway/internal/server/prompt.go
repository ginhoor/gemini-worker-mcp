package server

import (
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"math"
	"net/http"
	"os"
	"path/filepath"
	"regexp"
	"sort"
	"strings"
	"time"
	"unicode"

	"github.com/ginhoor/gemini-worker-mcp/gateway/internal/media"
	"github.com/ginhoor/gemini-worker-mcp/gateway/internal/queue"
	"github.com/ginhoor/gemini-worker-mcp/gateway/internal/security"
)

var (
	forbiddenTopLevelFields = map[string]struct{}{
		"mode":                   {},
		"project":                {},
		"folder":                 {},
		"output_dir":             {},
		"image_output_directory": {},
		"video_output_directory": {},
		"attachments":            {},
		"attach":                 {},
		"files":                  {},
		"file_path":              {},
		"file_url":               {},
		"path":                   {},
		"url":                    {},
		"image_url":              {},
		"video_url":              {},
		"source_url":             {},
		"work_scope":             {},
		"cancel_file":            {},
	}

	toleratedIgnoredChatFields = map[string]struct{}{
		"temperature":           {},
		"top_p":                 {},
		"max_tokens":            {},
		"max_completion_tokens": {},
		"presence_penalty":      {},
		"frequency_penalty":     {},
		"logit_bias":            {},
		"logprobs":              {},
		"top_logprobs":          {},
		"seed":                  {},
		"stop":                  {},
		"user":                  {},
		"stream_options":        {},
		"parallel_tool_calls":   {},
		"service_tier":          {},
		"store":                 {},
		"metadata":              {},
		"reasoning_effort":      {},
	}

	idemKeyRx     = regexp.MustCompile(`^[A-Za-z0-9._:-]{1,128}$`)
	aspectRatioRx = regexp.MustCompile(`^[1-9][0-9]{0,2}:[1-9][0-9]{0,2}$`)
	safeJobIDRx   = regexp.MustCompile(`^[A-Za-z0-9_-]{1,96}$`)
	anchorHashRx  = regexp.MustCompile(`^[A-Za-z0-9_-]{4,128}$`)
	validThinking = map[string]struct{}{"low": {}, "medium": {}, "high": {}}
)

func checkForbiddenTopLevelFields(body map[string]any) *apiError {
	keys := make([]string, 0, len(body))
	for k := range body {
		keys = append(keys, k)
	}
	sort.Strings(keys)
	for _, k := range keys {
		if _, bad := forbiddenTopLevelFields[k]; bad {
			return errBadRequest("forbidden_parameter", k, fmt.Sprintf("Parameter '%s' and mode 'task' are strictly disabled on the HTTP API Gateway.", k))
		}
	}
	return nil
}

// checkForbiddenJobTopLevelFields blocks dangerous local-filesystem/URL parameters on /v1/jobs
// while allowing 'mode' and 'project' to be gated separately by loopback + 'jobs' scope checks.
func checkForbiddenJobTopLevelFields(body map[string]any) *apiError {
	keys := make([]string, 0, len(body))
	for k := range body {
		keys = append(keys, k)
	}
	sort.Strings(keys)
	for _, k := range keys {
		if k == "mode" || k == "project" {
			continue
		}
		if _, bad := forbiddenTopLevelFields[k]; bad {
			return errBadRequest("forbidden_parameter", k, fmt.Sprintf("Parameter '%s' is strictly disabled on the HTTP API Gateway.", k))
		}
	}
	return nil
}

func extractIdempotencyOrRequestID(headers http.Header, body map[string]any) (string, *apiError) {
	headerIdem, apiErr := validateIdempotencyKey(headers.Get("Idempotency-Key"))
	if apiErr != nil {
		return "", apiErr
	}
	var bodyIdem, bodyReqID string
	if raw, ok := body["idempotency_key"]; ok && raw != nil {
		s, ok := raw.(string)
		if !ok {
			return "", errBadRequest("invalid_idempotency_key", "idempotency_key", "idempotency_key must be a string.")
		}
		bodyIdem, apiErr = validateIdempotencyKey(s)
		if apiErr != nil {
			return "", apiErr
		}
	}
	if raw, ok := body["request_id"]; ok && raw != nil {
		s, ok := raw.(string)
		if !ok {
			return "", errBadRequest("invalid_idempotency_key", "request_id", "request_id must be a string.")
		}
		bodyReqID, apiErr = validateIdempotencyKey(s)
		if apiErr != nil {
			return "", apiErr
		}
	}
	chosen := headerIdem
	for _, cand := range []string{bodyIdem, bodyReqID} {
		if cand == "" {
			continue
		}
		if chosen != "" && chosen != cand {
			return "", errBadRequest("invalid_idempotency_key", "request_id", "Idempotency-Key, idempotency_key, and request_id must match when multiple are provided.")
		}
		chosen = cand
	}
	return chosen, nil
}

const (
	defaultChatTimeoutSeconds = 600
	defaultTaskTimeoutSeconds = 900
)

func defaultTimeoutForMode(mode string) int {
	if strings.EqualFold(strings.TrimSpace(mode), "task") {
		return defaultTaskTimeoutSeconds
	}
	return defaultChatTimeoutSeconds
}

func parseOptionalTimeoutSeconds(body map[string]any) (int, bool, *apiError) {
	timeoutSec := 0
	hasTimeoutSec := false
	hasAny := false
	if rawTimeout, ok := body["timeout_seconds"]; ok && rawTimeout != nil {
		tVal, ok := asStrictInt(rawTimeout)
		if !ok || tVal < 30 || tVal > 3600 {
			return 0, false, errBadRequest("invalid_parameter", "timeout_seconds", "Parameter 'timeout_seconds' must be an integer between 30 and 3600.")
		}
		timeoutSec = tVal
		hasTimeoutSec = true
		hasAny = true
	}
	if rawTimeout, ok := body["timeout"]; ok && rawTimeout != nil {
		tVal, ok := asStrictInt(rawTimeout)
		if !ok || tVal < 30 || tVal > 3600 {
			return 0, false, errBadRequest("invalid_parameter", "timeout", "Parameter 'timeout' must be an integer between 30 and 3600.")
		}
		if hasTimeoutSec && tVal != timeoutSec {
			return 0, false, errBadRequest("invalid_parameter", "timeout", "Parameters 'timeout' and 'timeout_seconds' must match when both are provided.")
		}
		timeoutSec = tVal
		hasAny = true
	}
	return timeoutSec, hasAny, nil
}

func parseTimeoutSeconds(body map[string]any, defaultTimeout int) (int, *apiError) {
	if defaultTimeout <= 0 {
		defaultTimeout = defaultChatTimeoutSeconds
	}
	tVal, explicit, apiErr := parseOptionalTimeoutSeconds(body)
	if apiErr != nil {
		return 0, apiErr
	}
	if explicit {
		return tVal, nil
	}
	return defaultTimeout, nil
}

func isSubpath(child, parent string) bool {
	if child == parent {
		return true
	}
	prefix := parent
	if !strings.HasSuffix(prefix, "/") {
		prefix += "/"
	}
	return strings.HasPrefix(child, prefix)
}

func expandHomeDir(p, homeDir string) string {
	if p == "~" {
		if homeDir != "" {
			return homeDir
		}
		return p
	}
	if strings.HasPrefix(p, "~/") {
		if homeDir != "" {
			return filepath.Join(homeDir, p[2:])
		}
	}
	return p
}

// resolveLocalTaskProject validates a local absolute directory for mode='task' and computes
// (folder, project) compatible with Swift GeminiWorker.app's fixed_home / task.folder invariants.
func resolveLocalTaskProject(rawProject, configPath string) (folder string, project string, apiErr *apiError) {
	home, _ := os.UserHomeDir()
	return resolveLocalTaskProjectWithHome(rawProject, configPath, home)
}

func resolveLocalTaskProjectWithHome(rawProject, configPath, rawHome string) (folder string, project string, apiErr *apiError) {
	trimmed := strings.TrimSpace(rawProject)
	if trimmed == "" {
		return "", "", errBadRequest("invalid_parameter", "project", "Parameter 'project' is required when mode='task'.")
	}
	for _, r := range trimmed {
		if r < 0x20 || r == 0x7F {
			return "", "", errBadRequest("invalid_parameter", "project", "Parameter 'project' must not contain control characters.")
		}
	}
	if !strings.HasPrefix(trimmed, "/") {
		return "", "", errBadRequest("invalid_parameter", "project", "Parameter 'project' must be an existing absolute local directory path.")
	}
	info, err := os.Stat(trimmed)
	if err != nil || !info.IsDir() {
		return "", "", errBadRequest("invalid_parameter", "project", "Parameter 'project' must be an existing absolute local directory.")
	}
	resolved, err := filepath.EvalSymlinks(trimmed)
	if err != nil || strings.TrimSpace(resolved) == "" {
		resolved = filepath.Clean(trimmed)
	} else {
		resolved = filepath.Clean(resolved)
	}
	if resolved == "/" {
		return "", "", errBadRequest("invalid_parameter", "project", "Parameter 'project' cannot be the filesystem root '/'.")
	}
	for _, r := range resolved {
		if r < 0x20 || r == 0x7F {
			return "", "", errBadRequest("invalid_parameter", "project", "Resolved project path contains invalid control characters.")
		}
	}

	homeResolved := ""
	if trimmedHome := strings.TrimSpace(rawHome); trimmedHome != "" {
		if rHome, err := filepath.EvalSymlinks(trimmedHome); err == nil && rHome != "" && rHome != "/" {
			homeResolved = filepath.Clean(rHome)
		} else if trimmedHome != "/" {
			homeResolved = filepath.Clean(trimmedHome)
		}
	}

	cfg := queue.ReadJSONFileMap(configPath)
	var taskCfg map[string]any
	var aliases map[string]any
	if cfg != nil {
		taskCfg, _ = cfg["task"].(map[string]any)
		aliases, _ = cfg["folders"].(map[string]any)
	}

	if taskCfg != nil {
		if fixedHome, hasFixed := taskCfg["fixed_home"].(bool); hasFixed && fixedHome {
			if homeResolved == "" {
				return "", "", errBadRequest("invalid_parameter", "project", "Unable to resolve service user home directory.")
			}
			if !isSubpath(resolved, homeResolved) {
				return "", "", errBadRequest("invalid_parameter", "project", "Project directory is outside the configured Gemini Task root directory.")
			}
			return homeResolved, resolved, nil
		}
		if rawRoot, ok := taskCfg["folder"].(string); ok && strings.TrimSpace(rawRoot) != "" {
			rootSpec := strings.TrimSpace(rawRoot)
			// Mirror Swift WorkerClient.resolveDirectory: look up settings.json `folders` alias first, then expand `~`.
			if aliases != nil {
				if aliasTarget, ok := aliases[rootSpec].(string); ok && strings.TrimSpace(aliasTarget) != "" {
					rootSpec = strings.TrimSpace(aliasTarget)
				}
			}
			rootExpanded := expandHomeDir(rootSpec, homeResolved)
			if !strings.HasPrefix(rootExpanded, "/") {
				return "", "", errBadRequest("invalid_parameter", "project", "Configured Gemini Task folder must resolve to an existing absolute directory.")
			}
			rootInfo, statErr := os.Stat(rootExpanded)
			if statErr != nil || !rootInfo.IsDir() {
				return "", "", errBadRequest("invalid_parameter", "project", "Configured Gemini Task folder does not exist or is not a directory.")
			}
			rootClean := filepath.Clean(rootExpanded)
			if rRoot, err := filepath.EvalSymlinks(rootExpanded); err == nil && strings.TrimSpace(rRoot) != "" {
				rootClean = filepath.Clean(rRoot)
			}
			if rootClean == "/" {
				return "", "", errBadRequest("invalid_parameter", "project", "Configured Gemini Task folder cannot be the filesystem root '/'.")
			}
			if !isSubpath(resolved, rootClean) {
				return "", "", errBadRequest("invalid_parameter", "project", "Project directory is outside the configured Gemini Task folder.")
			}
			return rootClean, resolved, nil
		}
		return resolved, resolved, nil
	}

	// No settings.json present (e.g., isolated test data-dir): mirror fixed_home when project is under $HOME,
	// otherwise attach project itself as folder so Swift Queue.swift's project-inside-folder invariant holds.
	if homeResolved != "" && isSubpath(resolved, homeResolved) {
		return homeResolved, resolved, nil
	}
	return resolved, resolved, nil
}

func containsCJK(s string) bool {
	for _, r := range s {
		if unicode.In(r, unicode.Han) {
			return true
		}
	}
	return false
}

// formatProjectPrompt mirrors Swift WorkerClient.projectPrompt so Gemini Desktop tasks receive
// the exact project directory anchor and respect the 24000-unit length bound.
func formatProjectPrompt(prompt, project, configPath string) (string, error) {
	if strings.TrimSpace(project) == "" {
		return prompt, nil
	}
	quotedBytes, err := json.Marshal(project)
	if err != nil {
		return "", err
	}
	quotedProject := string(quotedBytes)
	useZH := containsCJK(prompt)
	if cfg := queue.ReadJSONFileMap(configPath); cfg != nil {
		if lang, ok := cfg["language"].(string); ok {
			l := strings.ToLower(strings.TrimSpace(lang))
			if strings.HasPrefix(l, "zh") {
				useZH = true
			} else if strings.HasPrefix(l, "en") {
				useZH = false
			}
		}
	}
	var prefix string
	if useZH {
		prefix = fmt.Sprintf(
			"当前项目目录：%s。以此为工作起点，按项目目录解析相对路径，先遵循适用的 AGENTS.md。"+
				"关联目录是服务用户主目录或指定父目录，项目目录不缩小关联范围。"+
				"按本次派单范围访问相关项目，访问其他项目时遵循其适用规则。"+
				"如需额外系统权限，或遇到路径/分支/范围需要确认，请勿弹出交互式提问卡片，直接以纯文本说明现状与可选方案并交回派单方。\n\n",
			quotedProject,
		)
	} else {
		prefix = fmt.Sprintf(
			"Current project directory: %s. "+
				"Use this as your working starting point, resolve relative paths from it, and follow any applicable AGENTS.md first. "+
				"The attached folder is the user's home or specified parent directory and is not narrowed by the project directory. "+
				"Access related projects as needed for this task while following their rules. "+
				"If additional macOS permissions are required or path/branch/scope choices need confirmation, do not open an interactive question card; reply in plain text with the status and options for the caller.\n\n",
			quotedProject,
		)
	}
	combined := prefix + prompt
	if queue.UTF16Len(combined) > queue.MaxPromptChars {
		return "", queue.ErrContextLengthExceeded
	}
	return combined, nil
}

func validatePromptSafety(text, param string) *apiError {
	if strings.ContainsRune(text, '\x00') {
		return errBadRequest("invalid_prompt", param, "Prompt text must not contain NUL bytes.")
	}
	if label, blocked := security.DetectBlockedOutboundSecret(text); blocked {
		return errBadRequest("secret_in_prompt", param, fmt.Sprintf("Outbound prompt contains a blocked credential (%s). Remove private keys or Gemini Worker keys before sending.", label))
	}
	if directive, forbidden := security.DetectForbiddenDirective(text); forbidden {
		return errBadRequest("forbidden_directive", param, fmt.Sprintf("Protocol execution directive '%s' is strictly forbidden on the HTTP API Gateway.", directive))
	}
	return nil
}

func validateIdempotencyKey(raw string) (string, *apiError) {
	trimmed := strings.TrimSpace(raw)
	if trimmed == "" {
		return "", nil
	}
	if !idemKeyRx.MatchString(trimmed) {
		return "", errBadRequest("invalid_idempotency_key", "Idempotency-Key", "Idempotency-Key must be 1-128 characters matching [A-Za-z0-9._:-].")
	}
	return trimmed, nil
}

func extractIdempotencyKey(headers http.Header, body map[string]any) (string, *apiError) {
	headerIdem, apiErr := validateIdempotencyKey(headers.Get("Idempotency-Key"))
	if apiErr != nil {
		return "", apiErr
	}
	var bodyIdem string
	if raw, ok := body["idempotency_key"]; ok && raw != nil {
		s, ok := raw.(string)
		if !ok {
			return "", errBadRequest("invalid_idempotency_key", "idempotency_key", "idempotency_key must be a string.")
		}
		bodyIdem, apiErr = validateIdempotencyKey(s)
		if apiErr != nil {
			return "", apiErr
		}
	}
	if headerIdem != "" && bodyIdem != "" && headerIdem != bodyIdem {
		return "", errBadRequest("invalid_idempotency_key", "idempotency_key", "Idempotency-Key header and body idempotency_key must match when both are provided.")
	}
	if headerIdem != "" {
		return headerIdem, nil
	}
	return bodyIdem, nil
}

func scopedDedupKey(ownerKeyID, endpointScope, idempotencyKey string) string {
	if idempotencyKey == "" {
		return ""
	}
	sum := sha256.Sum256([]byte(endpointScope + ":" + idempotencyKey))
	return ownerKeyID + ":" + hex.EncodeToString(sum[:])
}

func canonicalSHA256(obj any) (string, error) {
	// Go's encoding/json deterministically sorts all map keys lexicographically.
	b, err := json.Marshal(obj)
	if err != nil {
		return "", err
	}
	sum := sha256.Sum256(b)
	return hex.EncodeToString(sum[:]), nil
}

func estimateTokens(text string) int {
	if text == "" {
		return 0
	}
	var est float64
	for _, r := range text {
		if r <= 0x7F {
			est += 0.25
		} else {
			est += 0.6
		}
	}
	n := int(math.Ceil(est))
	if n < 1 {
		return 1
	}
	return n
}

func splitUTF8Chunks(text string, targetRunes int) []string {
	if text == "" {
		return nil
	}
	if targetRunes < 1 {
		targetRunes = 1024
	}
	runes := []rune(text)
	chunks := make([]string, 0, (len(runes)+targetRunes-1)/targetRunes)
	for start := 0; start < len(runes); start += targetRunes {
		end := start + targetRunes
		if end > len(runes) {
			end = len(runes)
		}
		chunks = append(chunks, string(runes[start:end]))
	}
	return chunks
}

func asStrictInt(v any) (int, bool) {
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

func asStrictFloat(v any) (float64, bool) {
	switch n := v.(type) {
	case float64:
		if math.IsNaN(n) || math.IsInf(n, 0) {
			return 0, false
		}
		return n, true
	case json.Number:
		f, err := n.Float64()
		if err != nil || math.IsNaN(f) || math.IsInf(f, 0) {
			return 0, false
		}
		return f, true
	case int:
		return float64(n), true
	default:
		return 0, false
	}
}

func parseCancelOnDisconnectHeader(h http.Header) bool {
	raw := strings.ToLower(strings.TrimSpace(h.Get("X-Cancel-On-Disconnect")))
	if raw == "" {
		return true
	}
	return !(raw == "false" || raw == "0" || raw == "no")
}

func mapInlineImageError(err error, param string) *apiError {
	switch {
	case err == nil:
		return nil
	case strings.Contains(err.Error(), media.ErrForbiddenLocalPath.Error()):
		return errBadRequest("forbidden_parameter", param, err.Error())
	case strings.Contains(err.Error(), media.ErrSSRFBlocked.Error()):
		return errBadRequest("ssrf_blocked", param, err.Error())
	case strings.Contains(err.Error(), media.ErrImageTooLarge.Error()):
		return errBadRequest("image_too_large", param, err.Error())
	case strings.Contains(err.Error(), media.ErrTooManyRefImages.Error()):
		return errBadRequest("too_many_reference_images", param, err.Error())
	default:
		return errBadRequest("invalid_image_format", param, err.Error())
	}
}

// extractInlineImageEntries parses reference_images / start_frame / end_frame / image fields strictly.
func extractInlineImageEntries(raw any, param string) ([]struct {
	Raw            string
	AllowRawBase64 bool
}, *apiError) {
	if raw == nil {
		return nil, nil
	}
	var rawItems []any
	switch v := raw.(type) {
	case []any:
		rawItems = v
	case string, map[string]any:
		rawItems = []any{v}
	default:
		return nil, errBadRequest("invalid_parameter", param, fmt.Sprintf("Parameter '%s' must be an array of inline base64 data URIs or objects.", param))
	}

	out := make([]struct {
		Raw            string
		AllowRawBase64 bool
	}, 0, len(rawItems))

	for idx, item := range rawItems {
		itemParam := fmt.Sprintf("%s[%d]", param, idx)
		switch val := item.(type) {
		case string:
			out = append(out, struct {
				Raw            string
				AllowRawBase64 bool
			}{Raw: val, AllowRawBase64: false})
		case map[string]any:
			if val["path"] != nil || val["file_path"] != nil || val["local_path"] != nil {
				return nil, errBadRequest("forbidden_parameter", itemParam, "Local file paths are strictly forbidden on the HTTP API Gateway.")
			}
			if b64, ok := val["b64_json"].(string); ok {
				out = append(out, struct {
					Raw            string
					AllowRawBase64 bool
				}{Raw: b64, AllowRawBase64: true})
				continue
			}
			if u, ok := val["url"].(string); ok {
				out = append(out, struct {
					Raw            string
					AllowRawBase64 bool
				}{Raw: u, AllowRawBase64: false})
				continue
			}
			if dataURI, ok := val["data"].(string); ok {
				out = append(out, struct {
					Raw            string
					AllowRawBase64 bool
				}{Raw: dataURI, AllowRawBase64: true})
				continue
			}
			return nil, errBadRequest("invalid_parameter", itemParam, "Reference image object must provide 'url' (data:image/...;base64,...) or 'b64_json'.")
		default:
			return nil, errBadRequest("invalid_parameter", itemParam, "Reference image entry must be a string or object.")
		}
	}
	return out, nil
}

type assembledChatRequest struct {
	Prompt               string
	ParentJobID          string
	ModelSpec            queue.ModelSpec
	Stream               bool
	IgnoredParameters    []string
	IdempotencyKey       string
	WaitTimeoutOverride  *time.Duration
	CanonicalPayloadHash string
	ReferenceImages      []media.DecodedImage
}

func parseChatCompletionRequest(body map[string]any, headers http.Header, dataDir, configPath string) (*assembledChatRequest, *apiError) {
	if apiErr := checkForbiddenTopLevelFields(body); apiErr != nil {
		return nil, apiErr
	}

	// Reject tools / functions / tool_choice / function_call.
	if raw, ok := body["tools"]; ok && raw != nil {
		if arr, ok := raw.([]any); !ok || len(arr) > 0 {
			return nil, errBadRequest("tools_not_supported", "tools", "Structured function/tool calling ('tools') is not supported by Gemini desktop GUI automation.")
		}
	}
	if raw, ok := body["functions"]; ok && raw != nil {
		if arr, ok := raw.([]any); !ok || len(arr) > 0 {
			return nil, errBadRequest("tools_not_supported", "functions", "Function calling ('functions') is not supported by Gemini desktop GUI automation.")
		}
	}
	if raw, ok := body["tool_choice"]; ok && raw != nil {
		if s, ok := raw.(string); !ok || strings.ToLower(s) != "none" {
			return nil, errBadRequest("tools_not_supported", "tool_choice", "Structured 'tool_choice' is not supported by Gemini desktop GUI automation.")
		}
	}
	if raw, ok := body["function_call"]; ok && raw != nil {
		if s, ok := raw.(string); !ok || strings.ToLower(s) != "none" {
			return nil, errBadRequest("tools_not_supported", "function_call", "Structured 'function_call' is not supported by Gemini desktop GUI automation.")
		}
	}

	if rawN, ok := body["n"]; ok && rawN != nil {
		n, ok := asStrictInt(rawN)
		if !ok || n != 1 {
			return nil, errBadRequest("unsupported_parameter", "n", "Only 'n = 1' is supported.")
		}
	}
	if rawMods, ok := body["modalities"]; ok && rawMods != nil {
		arr, ok := rawMods.([]any)
		if !ok || len(arr) == 0 {
			return nil, errBadRequest("unsupported_parameter", "modalities", "Only text modality ([\"text\"]) is supported.")
		}
		for _, item := range arr {
			s, ok := item.(string)
			if !ok || strings.ToLower(s) != "text" {
				return nil, errBadRequest("unsupported_parameter", "modalities", "Only text modality ([\"text\"]) is supported.")
			}
		}
	}
	if rawAudio, ok := body["audio"]; ok && rawAudio != nil {
		return nil, errBadRequest("unsupported_parameter", "audio", "Audio output ('audio') is not supported.")
	}
	if rawRF, ok := body["response_format"]; ok && rawRF != nil {
		rf, ok := rawRF.(map[string]any)
		if !ok {
			return nil, errBadRequest("unsupported_parameter", "response_format", `Only response_format {"type": "text"} is supported.`)
		}
		t, _ := rf["type"].(string)
		if strings.ToLower(t) != "text" {
			return nil, errBadRequest("unsupported_parameter", "response_format", `Only response_format {"type": "text"} is supported.`)
		}
	}

	stream := false
	if rawStream, ok := body["stream"]; ok && rawStream != nil {
		b, ok := rawStream.(bool)
		if !ok {
			return nil, errBadRequest("invalid_parameter", "stream", "Parameter 'stream' must be a boolean.")
		}
		stream = b
	}

	rawModel := "gemini-thinking"
	if rawM, ok := body["model"]; ok {
		s, ok := rawM.(string)
		if !ok || strings.TrimSpace(s) == "" {
			return nil, errBadRequest("invalid_parameter", "model", "Parameter 'model' must be a non-empty string.")
		}
		rawModel = s
	}
	spec, ok := queue.ResolveModel(rawModel, dataDir, configPath)
	if !ok {
		return nil, errBadRequest("model_not_found", "model", fmt.Sprintf("Unknown model '%s'. Call GET /v1/models for supported model IDs.", rawModel))
	}
	if spec.IsMedia {
		return nil, errBadRequest("unsupported_parameter", "model", fmt.Sprintf("Media model '%s' must be invoked via /v1/images/generations or /v1/videos/generations.", rawModel))
	}

	idemKey, apiErr := extractIdempotencyKey(headers, body)
	if apiErr != nil {
		return nil, apiErr
	}

	headerParent := strings.TrimSpace(headers.Get("X-Gemini-Parent-Job-Id"))
	var bodyParent string
	if rawParent, ok := body["x_gemini_parent_job_id"]; ok && rawParent != nil {
		s, ok := rawParent.(string)
		if !ok {
			return nil, errBadRequest("invalid_parameter", "x_gemini_parent_job_id", "x_gemini_parent_job_id must be a string.")
		}
		bodyParent = strings.TrimSpace(s)
	}
	if headerParent != "" && bodyParent != "" && headerParent != bodyParent {
		return nil, errBadRequest("invalid_parameter", "x_gemini_parent_job_id", "X-Gemini-Parent-Job-Id header and body x_gemini_parent_job_id must match.")
	}
	parentJobID := headerParent
	if parentJobID == "" {
		parentJobID = bodyParent
	}

	var waitOverride *time.Duration
	if rawWait, ok := body["x_wait_timeout_seconds"]; ok && rawWait != nil {
		sec, ok := asStrictFloat(rawWait)
		if !ok || sec <= 0 {
			return nil, errBadRequest("invalid_parameter", "x_wait_timeout_seconds", "x_wait_timeout_seconds must be a positive number.")
		}
		d := time.Duration(sec * float64(time.Second))
		waitOverride = &d
	}

	var ignored []string
	for k, v := range body {
		if _, ok := toleratedIgnoredChatFields[k]; ok && v != nil {
			ignored = append(ignored, k)
		}
	}
	sort.Strings(ignored)

	rawMessages, ok := body["messages"].([]any)
	if !ok || len(rawMessages) == 0 {
		return nil, errBadRequest("invalid_parameter", "messages", "Parameter 'messages' must be a non-empty array.")
	}

	type turnItem struct {
		role string
		text string
	}
	var (
		systemBlocks      []string
		turns             []turnItem
		canonicalMessages []map[string]any
		msgImageCounts    []int
		inlineImagesRaw   []struct {
			Raw            string
			AllowRawBase64 bool
		}
	)

	for idx, rawMsg := range rawMessages {
		msg, ok := rawMsg.(map[string]any)
		if !ok {
			return nil, errBadRequest("invalid_parameter", fmt.Sprintf("messages[%d]", idx), "Each message must be an object with a string 'role'.")
		}
		rawRole, ok := msg["role"].(string)
		if !ok {
			return nil, errBadRequest("invalid_parameter", fmt.Sprintf("messages[%d]", idx), "Each message must be an object with a string 'role'.")
		}
		role := strings.ToLower(strings.TrimSpace(rawRole))
		if role == "tool" || role == "function" {
			return nil, errBadRequest("tools_not_supported", fmt.Sprintf("messages[%d].role", idx), "Tool/function role messages are not supported.")
		}
		if role != "system" && role != "developer" && role != "user" && role != "assistant" {
			return nil, errBadRequest("invalid_parameter", fmt.Sprintf("messages[%d].role", idx), fmt.Sprintf("Unsupported message role '%s'. Expected system, developer, user, or assistant.", rawRole))
		}
		if tc, exists := msg["tool_calls"]; exists && tc != nil {
			return nil, errBadRequest("tools_not_supported", fmt.Sprintf("messages[%d].tool_calls", idx), "Assistant tool_calls history is not supported.")
		}

		param := fmt.Sprintf("messages[%d].content", idx)
		contentText, msgImgs, apiErr := extractChatMessageContent(msg["content"], param)
		if apiErr != nil {
			return nil, apiErr
		}
		if len(msgImgs) > 0 {
			inlineImagesRaw = append(inlineImagesRaw, msgImgs...)
		}
		trimmed := strings.TrimSpace(contentText)
		canonicalEntry := map[string]any{"role": role, "content": trimmed}
		canonicalMessages = append(canonicalMessages, canonicalEntry)
		msgImageCounts = append(msgImageCounts, len(msgImgs))

		if role == "system" || role == "developer" {
			if trimmed != "" {
				systemBlocks = append(systemBlocks, trimmed)
			}
		} else {
			turns = append(turns, turnItem{role: role, text: trimmed})
		}
	}

	var decodedRefs []media.DecodedImage
	if len(inlineImagesRaw) > 0 {
		var err error
		decodedRefs, err = media.DecodeInlineImageBatch(inlineImagesRaw)
		if err != nil {
			return nil, mapInlineImageError(err, "messages")
		}
		// Hash decoded image bytes (consistent with /v1/jobs and /v1/{images,videos}/generations)
		// so harmless base64 formatting/whitespace differences do not trigger false 409 conflicts.
		offset := 0
		for i, count := range msgImageCounts {
			if count == 0 {
				continue
			}
			hashes := make([]string, 0, count)
			for j := 0; j < count; j++ {
				h := sha256.Sum256(decodedRefs[offset+j].Bytes)
				hashes = append(hashes, hex.EncodeToString(h[:]))
			}
			offset += count
			canonicalMessages[i]["image_hashes"] = hashes
		}
	}

	if len(turns) == 0 || turns[len(turns)-1].role != "user" || turns[len(turns)-1].text == "" {
		return nil, errBadRequest("invalid_parameter", "messages", "The final conversation message must be a non-empty 'user' message.")
	}

	lastTurn := turns[len(turns)-1]
	var assembled string
	if parentJobID != "" {
		assembled = lastTurn.text
	} else {
		priorTurns := turns[:len(turns)-1]
		sysCombined := strings.Join(systemBlocks, "\n\n")
		if len(priorTurns) == 0 {
			if sysCombined == "" {
				assembled = lastTurn.text
			} else {
				assembled = "[System Instructions]\n" + sysCombined + "\n\n[User Request]\n" + lastTurn.text
			}
		} else {
			var sections []string
			if sysCombined != "" {
				sections = append(sections, "[System Instructions]\n"+sysCombined)
			}
			var hist []string
			hist = append(hist, "[Conversation History]")
			for _, t := range priorTurns {
				if t.text != "" {
					hist = append(hist, fmt.Sprintf(`<turn role="%s">`+"\n%s\n</turn>", t.role, t.text))
				}
			}
			sections = append(sections, strings.Join(hist, "\n"))
			sections = append(sections, "[Current User Turn]\n"+lastTurn.text)
			assembled = strings.Join(sections, "\n\n")
		}
	}

	if assembled == "" {
		return nil, errBadRequest("invalid_prompt", "messages", "Prompt content cannot be empty.")
	}
	if len([]rune(assembled)) > queue.MaxPromptChars {
		return nil, errBadRequest("context_length_exceeded", "messages", fmt.Sprintf("Assembled prompt length (%d characters) exceeds the %d-character limit.", len([]rune(assembled)), queue.MaxPromptChars))
	}

	canonicalPayload := map[string]any{
		"endpoint":      "chat.completions",
		"model":         spec.OpenAIID,
		"parent_job_id": parentJobID,
		"messages":      canonicalMessages,
	}
	payloadHash, err := canonicalSHA256(canonicalPayload)
	if err != nil {
		return nil, errInternal("Failed to hash canonical request payload.")
	}

	return &assembledChatRequest{
		Prompt:               assembled,
		ParentJobID:          parentJobID,
		ModelSpec:            spec,
		Stream:               stream,
		IgnoredParameters:    ignored,
		IdempotencyKey:       idemKey,
		WaitTimeoutOverride:  waitOverride,
		CanonicalPayloadHash: payloadHash,
		ReferenceImages:      decodedRefs,
	}, nil
}

func extractChatMessageContent(raw any, param string) (string, []struct {
	Raw            string
	AllowRawBase64 bool
}, *apiError) {
	if s, ok := raw.(string); ok {
		if apiErr := validatePromptSafety(s, param); apiErr != nil {
			return "", nil, apiErr
		}
		return strings.ReplaceAll(s, "\r\n", "\n"), nil, nil
	}
	parts, ok := raw.([]any)
	if !ok {
		return "", nil, errBadRequest("invalid_message_content", param, "Message 'content' must be a string or an array of content parts.")
	}

	var (
		segments []string
		images   []struct {
			Raw            string
			AllowRawBase64 bool
		}
	)
	for _, item := range parts {
		part, ok := item.(map[string]any)
		if !ok {
			return "", nil, errBadRequest("invalid_message_content", param, "Each content block must be an object with a string 'type'.")
		}
		rawType, ok := part["type"].(string)
		if !ok {
			return "", nil, errBadRequest("invalid_message_content", param, "Each content block must be an object with a string 'type'.")
		}
		pType := strings.ToLower(strings.TrimSpace(rawType))
		switch pType {
		case "text":
			txt, ok := part["text"].(string)
			if !ok {
				return "", nil, errBadRequest("invalid_message_content", param, "Text content part requires a string 'text' field.")
			}
			if apiErr := validatePromptSafety(txt, param); apiErr != nil {
				return "", nil, apiErr
			}
			segments = append(segments, strings.ReplaceAll(txt, "\r\n", "\n"))
		case "file", "local_file":
			return "", nil, errBadRequest("forbidden_parameter", param, "Local file attachments and paths are strictly forbidden on the HTTP API Gateway.")
		case "image_url", "input_image":
			if part["path"] != nil || part["file_path"] != nil {
				return "", nil, errBadRequest("forbidden_parameter", param, "Local file paths are strictly forbidden on the HTTP API Gateway.")
			}
			var urlStr string
			if imgObj, ok := part["image_url"].(map[string]any); ok {
				urlStr, _ = imgObj["url"].(string)
			} else if s, ok := part["image_url"].(string); ok {
				urlStr = s
			} else if s, ok := part["url"].(string); ok {
				urlStr = s
			}
			if strings.TrimSpace(urlStr) == "" {
				return "", nil, errBadRequest("invalid_message_content", param, "image_url block requires a non-empty inline data URI.")
			}
			images = append(images, struct {
				Raw            string
				AllowRawBase64 bool
			}{Raw: urlStr, AllowRawBase64: false})
		default:
			if part["path"] != nil || part["file_path"] != nil {
				return "", nil, errBadRequest("forbidden_parameter", param, "Local file paths are strictly forbidden on the HTTP API Gateway.")
			}
			return "", nil, errBadRequest("unsupported_parameter", param, fmt.Sprintf("Content block type '%s' is not supported.", pType))
		}
	}
	return strings.Join(segments, "\n"), images, nil
}
