package queue

import (
	"encoding/json"
	"os"
	"path/filepath"
	"strings"
	"time"
	"unicode/utf16"
)

var (
	BusyStates = map[string]struct{}{
		"queued":   {},
		"starting": {},
		"sending":  {},
		"running":  {},
	}
	KnownStates = map[string]struct{}{
		"queued":      {},
		"starting":    {},
		"sending":     {},
		"running":     {},
		"done":        {},
		"error":       {},
		"canceled":    {},
		"unconfirmed": {},
	}
	NormalRunnerStates = map[string]struct{}{
		"ready":            {},
		"busy":             {},
		"starting":         {},
		"user_interacting": {},
	}
	ComposerWaitStates = map[string]struct{}{
		"draft_present":       {},
		"busy_or_draft":       {},
		"existing_attachment": {},
	}
	BuiltInModels = map[string]struct{}{
		"auto":     {},
		"hydrogen": {},
		"neon":     {},
		"carbon":   {},
	}
	builtInModelAliases = map[string]string{
		"helium":     "hydrogen",
		"argon":      "neon",
		"flash-lite": "auto",
		"flash_lite": "auto",
		"helium-low": "auto",
	}
)

// IsBusyState reports whether a job state is still active/non-terminal.
func IsBusyState(state string) bool {
	_, ok := BusyStates[state]
	return ok
}

// IsTerminalState reports whether a job state is terminal (done, error, canceled, unconfirmed).
func IsTerminalState(state string) bool {
	switch state {
	case "done", "error", "canceled", "unconfirmed":
		return true
	default:
		return false
	}
}

// UTF16Len returns the number of UTF-16 code units in s (matching Swift/JS string length bounds).
func UTF16Len(s string) int {
	return len(utf16.Encode([]rune(s)))
}

// WorkScope extracts the effective task work directory (project preferred over folder) from a job request map.
func WorkScope(req map[string]any) string {
	if p, ok := req["project"].(string); ok && strings.TrimSpace(p) != "" {
		return strings.TrimSpace(p)
	}
	if f, ok := req["folder"].(string); ok && strings.TrimSpace(f) != "" {
		return strings.TrimSpace(f)
	}
	return ""
}

// ScopesOverlap reports whether two local directory paths are identical or parent/child overlapping
// (case-insensitive to match macOS APFS and Swift WorkerClient.scopesOverlap).
func ScopesOverlap(a, b string) bool {
	aClean := strings.Trim(strings.TrimSpace(a), "/")
	bClean := strings.Trim(strings.TrimSpace(b), "/")
	if aClean == "" || bClean == "" {
		return false
	}
	left := strings.ToLower(aClean) + "/"
	right := strings.ToLower(bClean) + "/"
	return strings.HasPrefix(left, right) || strings.HasPrefix(right, left)
}

// RuntimeTelemetry captures live Swift runner status for an active/queued job from ready.json + paused.
type RuntimeTelemetry struct {
	WorkerState               string
	BlockedReason             string
	AwaitingApproval          bool
	AwaitingInputKind         string
	ApprovalPrompt            string
	AwaitingQuestion          bool
	Question                  string
	QuestionSHA256            string
	QuestionOptions           []string
	QuestionAllowsCustom      *bool
	IdleSeconds               *int
	LastActivityAt            *float64
}

// ExtractRuntimeTelemetry derives blocked_reason, awaiting_approval, and awaiting_question
// for a job from ready.json and the paused sentinel, matching Swift WorkerClient.swift semantics.
func ExtractRuntimeTelemetry(row *JobRow, snap map[string]any, paused bool) RuntimeTelemetry {
	var t RuntimeTelemetry
	if row == nil || !IsBusyState(row.State) {
		return t
	}
	isFlow := row.Conversation != nil && strings.HasPrefix(*row.Conversation, "google-flow:")
	if isFlow {
		if fm := ExtractFlowJobMetadata(row.Request); fm != nil && fm.BlockedReason != nil {
			t.BlockedReason = strings.TrimSpace(*fm.BlockedReason)
		}
		return t
	}

	ws, _ := snap["state"].(string)
	ws = strings.TrimSpace(ws)
	t.WorkerState = ws

	// Active job telemetry (idle_s, awaiting_approval, awaiting_question) from ready.json active_jobs[job_id].
	if row.State == "running" && snap != nil {
		if activeMap, ok := snap["active_jobs"].(map[string]any); ok {
			if entry, ok := activeMap[row.ID].(map[string]any); ok {
				if v, ok := entry["idle_s"].(float64); ok {
					iv := int(v)
					if iv < 0 {
						iv = 0
					}
					t.IdleSeconds = &iv
				}
				if v, ok := entry["last_activity_at"].(float64); ok {
					t.LastActivityAt = &v
				}
				if b, _ := entry["awaiting_approval"].(bool); b {
					t.AwaitingApproval = true
					if s, _ := entry["awaiting_input_kind"].(string); strings.TrimSpace(s) != "" {
						t.AwaitingInputKind = strings.TrimSpace(s)
					}
					if s, _ := entry["approval_prompt"].(string); strings.TrimSpace(s) != "" {
						t.ApprovalPrompt = strings.TrimSpace(s)
					}
				}
				if b, _ := entry["awaiting_question"].(bool); b {
					t.AwaitingQuestion = true
					if s, _ := entry["question"].(string); strings.TrimSpace(s) != "" {
						t.Question = strings.TrimSpace(s)
					}
					if s, _ := entry["question_sha256"].(string); strings.TrimSpace(s) != "" {
						t.QuestionSHA256 = strings.TrimSpace(s)
					}
					if rawOpts, ok := entry["question_options"].([]any); ok {
						for _, item := range rawOpts {
							if osStr, ok := item.(string); ok && strings.TrimSpace(osStr) != "" {
								t.QuestionOptions = append(t.QuestionOptions, osStr)
							}
						}
					}
					if allow, ok := entry["question_allows_custom_answer"].(bool); ok {
						t.QuestionAllowsCustom = &allow
					}
				}
			}
		}
	}

	// Blocker classification:
	// - Running jobs ignore paused (paused only stops dispatching new queued jobs).
	// - Non-normal runner states (including hard blockers and composer waits) surface as blocked_reason.
	if (paused || ws == "paused") && row.State != "running" {
		t.BlockedReason = "paused"
		return t
	}
	if ws != "" && ws != "paused" {
		_, isNormal := NormalRunnerStates[ws]
		if !isNormal {
			t.BlockedReason = ws
		}
	}
	return t
}

// JobRow mirrors the SQLite schema v2 `jobs` table row.
type JobRow struct {
	ID            string
	Created       float64
	Changed       float64
	State         string
	Request       string
	Conversation  *string
	Answer        *string
	ImageManifest *string
	VideoManifest *string
	Error         *string
	Parent        *string
	Restored      bool
	Dedup         *string
	ActualModel   *string
	Incomplete    bool
	OwnerKeyID    string
}

// ImageManifest matches Swift App/ReplyImages.swift Codable JSON.
type ImageManifest struct {
	Entries []ImageManifestEntry `json:"entries"`
	Error   *string              `json:"error,omitempty"`
}

type ImageManifestEntry struct {
	Digest        string  `json:"digest"`
	FileExtension string  `json:"fileExtension,omitempty"` // default "png"; allows "png", "jpg", "webp"
	MimeType      string  `json:"mimeType,omitempty"`      // default "image/png"
	Width         int     `json:"width"`
	Height        int     `json:"height"`
	Size          int     `json:"size"`
	Quality       string  `json:"quality,omitempty"`
	ClipIndex     *int    `json:"clipIndex,omitempty"`
	ExportJobID   string  `json:"exportJobId,omitempty"`
	ExportPath    *string `json:"exportPath,omitempty"`
}

// ResolvedExtension returns the lowercase normalized image extension ("png", "jpg", or "webp").
func (e ImageManifestEntry) ResolvedExtension() string {
	switch strings.ToLower(strings.TrimSpace(e.FileExtension)) {
	case "jpg", "jpeg":
		return "jpg"
	case "webp":
		return "webp"
	default:
		return "png"
	}
}

// ResolvedMimeType returns the strict whitelisted MIME type for this image manifest entry.
func (e ImageManifestEntry) ResolvedMimeType() string {
	switch e.ResolvedExtension() {
	case "jpg":
		return "image/jpeg"
	case "webp":
		return "image/webp"
	default:
		return "image/png"
	}
}

// VideoManifest matches Swift App/ReplyVideos.swift Codable JSON.
type VideoManifest struct {
	Entries []VideoManifestEntry `json:"entries"`
	Error   *string              `json:"error,omitempty"`
}

type VideoManifestEntry struct {
	Digest          string  `json:"digest"`
	FileExtension   string  `json:"fileExtension"`
	MimeType        string  `json:"mimeType"`
	Width           int     `json:"width"`
	Height          int     `json:"height"`
	DurationSeconds float64 `json:"durationSeconds"`
	FPS             float64 `json:"fps"`
	HasAudio        bool    `json:"hasAudio"`
	Size            int     `json:"size"`
	PreviewDigest   *string `json:"previewDigest,omitempty"`
	Quality         string  `json:"quality,omitempty"`
	ClipIndex       *int    `json:"clipIndex,omitempty"`
	ExportJobID     string  `json:"exportJobId,omitempty"`
	ExportPath      *string `json:"exportPath,omitempty"`
}

// FlowExportRecord stores sanitized metadata for a secondary Google Flow export on a job.
// Host filesystem paths are never stored here.
type FlowExportRecord struct {
	ExportJobID     string  `json:"export_job_id"`
	FlowExportJobID string  `json:"flow_export_job_id,omitempty"`
	RequestID       string  `json:"request_id,omitempty"`
	ClipIndex       int     `json:"clip_index"`
	Quality         string  `json:"quality"`
	State           string  `json:"state"`
	SelectedOption  *string `json:"selected_option,omitempty"`
	Filename        string  `json:"filename,omitempty"`
	DownloadURL     string  `json:"download_url,omitempty"`
	PreviewURL      string  `json:"preview_image_url,omitempty"`
	MimeType        string  `json:"mime_type,omitempty"`
	Width           int     `json:"width,omitempty"`
	Height          int     `json:"height,omitempty"`
	DurationSeconds float64 `json:"duration_seconds,omitempty"`
	Bytes           int64   `json:"bytes,omitempty"`
	SHA256          string  `json:"sha256,omitempty"`
	Error           *string `json:"error,omitempty"`
	ErrorCode       *string `json:"error_code,omitempty"`
	CreatedAt       int64   `json:"created_at"`
	CompletedAt     *int64  `json:"completed_at,omitempty"`
}

// FlowJobMetadata holds Google Flow execution & export telemetry persisted inside request["gateway_flow"].
type FlowJobMetadata struct {
	FlowJobID        string             `json:"flow_job_id,omitempty"`
	FlowKind         string             `json:"flow_kind,omitempty"`
	FlowState        string             `json:"flow_state,omitempty"`
	Progress         *string            `json:"progress,omitempty"`
	EstimatedCredits *int               `json:"estimated_credits,omitempty"`
	CreditsAfter     *int               `json:"credits_after,omitempty"`
	CreditsRemaining *int               `json:"credits_remaining,omitempty"`
	CreditsResetText *string            `json:"credits_reset_text,omitempty"`
	CancelRequested  bool               `json:"cancel_requested,omitempty"`
	BlockedReason    *string            `json:"blocked_reason,omitempty"`
	ErrorCode        *string            `json:"error_code,omitempty"`
	ClientAction     string             `json:"client_action,omitempty"`
	FlowModel        string             `json:"flow_model,omitempty"`
	Resolution       string             `json:"resolution,omitempty"`
	DownloadQuality  string             `json:"download_quality,omitempty"`
	ClipCount        int                `json:"clip_count,omitempty"`
	Exports          []FlowExportRecord `json:"exports,omitempty"`
}

// IsFlowTerminalState reports whether a Google Flow job or export state is terminal.
func IsFlowTerminalState(state string) bool {
	switch strings.ToLower(strings.TrimSpace(state)) {
	case "done", "error", "canceled", "unconfirmed":
		return true
	default:
		return false
	}
}

// ExtractFlowJobMetadata decodes gateway_flow metadata from a job's request JSON if present.
func ExtractFlowJobMetadata(rawRequest string) *FlowJobMetadata {
	var wrapper struct {
		GatewayFlow *FlowJobMetadata `json:"gateway_flow"`
	}
	if err := json.Unmarshal([]byte(rawRequest), &wrapper); err != nil {
		return nil
	}
	return wrapper.GatewayFlow
}

// UsageLimitItem matches Swift App/Desktop.swift UsageLimitItem.
type UsageLimitItem struct {
	Label            string  `json:"label"`
	Window           string  `json:"window"`
	PercentUsed      int     `json:"percent_used"`
	PercentRemaining int     `json:"percent_remaining"`
	ResetText        *string `json:"reset_text"`
}

// UsageSnapshot matches Swift App/Desktop.swift UsageSnapshot (usage.json).
type UsageSnapshot struct {
	FetchedAt        float64          `json:"fetched_at"`
	FetchedAtISO     string           `json:"fetched_at_iso"`
	Mode             string           `json:"mode"`
	IntervalS        int              `json:"interval_s"`
	UpdatedText      *string          `json:"updated_text"`
	CreditsRemaining *int             `json:"credits_remaining"`
	Items            []UsageLimitItem `json:"items"`
	RawTexts         []string         `json:"raw_texts"`
	Summary          string           `json:"summary"`
}

// QuotaExhaustionInfo describes an active upstream Gemini quota exhaustion window.
type QuotaExhaustionInfo struct {
	Window    string
	Summary   string
	ResetText *string
}

// EvaluateQuotaExhaustion mirrors Swift quotaExhaustionInfo(from:nowTimestamp:maxAgeSeconds:).
func EvaluateQuotaExhaustion(usage *UsageSnapshot, now time.Time, maxAge time.Duration) *QuotaExhaustionInfo {
	if usage == nil {
		return nil
	}
	if maxAge > 0 {
		nowTS := float64(now.UnixNano()) / 1e9
		if nowTS-usage.FetchedAt > maxAge.Seconds() {
			return nil
		}
	}
	if usage.CreditsRemaining != nil && *usage.CreditsRemaining > 0 {
		return nil
	}
	var exhausted *UsageLimitItem
	for i := range usage.Items {
		it := &usage.Items[i]
		if it.Window == "weekly" && (it.PercentUsed >= 100 || it.PercentRemaining <= 0) {
			exhausted = it
			break
		}
	}
	if exhausted == nil {
		for i := range usage.Items {
			it := &usage.Items[i]
			if it.PercentUsed >= 100 || it.PercentRemaining <= 0 {
				exhausted = it
				break
			}
		}
	}
	if exhausted == nil {
		return nil
	}
	winName := exhausted.Label
	switch exhausted.Window {
	case "5h":
		winName = "Current(5h)"
	case "weekly":
		winName = "Weekly limit"
	}
	return &QuotaExhaustionInfo{
		Window:    exhausted.Window,
		Summary:   winName + " " + intToString(exhausted.PercentUsed) + "%",
		ResetText: exhausted.ResetText,
	}
}

func intToString(v int) string {
	b, _ := json.Marshal(v)
	return string(b)
}

// ModelSpec maps an OpenAI model ID to Gemini desktop internal model slug.
type ModelSpec struct {
	OpenAIID        string
	InternalModel   string
	DefaultThinking string
	TierKey         string
	IsMedia         bool
	MediaKind       string // "image" or "video"
}

// NormalizeModelSlug mirrors Swift Desktop.swift normalizeModelSlug.
func NormalizeModelSlug(raw string) string {
	v := strings.ToLower(strings.TrimSpace(raw))
	stripped := true
	for stripped {
		stripped = false
		for _, prefix := range []string{"gemini-", "gemini ", "4 ", "3 "} {
			if strings.HasPrefix(v, prefix) {
				v = strings.TrimSpace(strings.TrimPrefix(v, prefix))
				stripped = true
			}
		}
	}
	if alias, ok := builtInModelAliases[v]; ok {
		return alias
	}
	return v
}

// ReadJSONFileMap safely reads a JSON object file (settings.json / ready.json).
func ReadJSONFileMap(path string) map[string]any {
	data, err := os.ReadFile(path)
	if err != nil {
		return nil
	}
	var m map[string]any
	if err := json.Unmarshal(data, &m); err != nil {
		return nil
	}
	return m
}

// LoadUsageSnapshot reads and parses <dataDir>/usage.json if present.
func LoadUsageSnapshot(dataDir string) *UsageSnapshot {
	data, err := os.ReadFile(filepath.Join(dataDir, "usage.json"))
	if err != nil {
		return nil
	}
	var snap UsageSnapshot
	if err := json.Unmarshal(data, &snap); err != nil {
		return nil
	}
	return &snap
}

// ConfiguredExtraModels reads custom_models from settings.json and available_models from ready.json.
func ConfiguredExtraModels(dataDir, configPath string) []string {
	var extras []string
	seen := make(map[string]struct{})
	addList := func(raw any) {
		arr, ok := raw.([]any)
		if !ok {
			return
		}
		for _, item := range arr {
			s, ok := item.(string)
			if !ok {
				continue
			}
			slug := NormalizeModelSlug(s)
			if slug == "" || len(slug) > 64 {
				continue
			}
			if _, builtin := BuiltInModels[slug]; builtin {
				continue
			}
			if _, dup := seen[slug]; !dup {
				seen[slug] = struct{}{}
				extras = append(extras, slug)
			}
		}
	}
	if cfg := ReadJSONFileMap(configPath); cfg != nil {
		addList(cfg["custom_models"])
	}
	if snap := ReadJSONFileMap(filepath.Join(dataDir, "ready.json")); snap != nil {
		addList(snap["available_models"])
	}
	return extras
}

// ListModels returns the P1 + P2 OpenAI /v1/models catalog.
func ListModels(dataDir, configPath string) []map[string]any {
	const createdTS int64 = 1767225600
	chatCaps := map[string]any{
		"chat":                true,
		"vision_input":        true,
		"streaming_keepalive": true,
		"pseudo_streaming":    true,
		"max_prompt_chars":    24000,
	}
	items := []map[string]any{
		{
			"id":             "gemini-thinking",
			"object":         "model",
			"created":        createdTS,
			"owned_by":       "gemini-worker-mcp",
			"x_capabilities": chatCaps,
		},
		{
			"id":             "gemini-pro",
			"object":         "model",
			"created":        createdTS,
			"owned_by":       "gemini-worker-mcp",
			"x_capabilities": chatCaps,
		},
		{
			"id":             "gemini-fast",
			"object":         "model",
			"created":        createdTS,
			"owned_by":       "gemini-worker-mcp",
			"x_capabilities": chatCaps,
		},
		{
			"id":             "gemini-auto",
			"object":         "model",
			"created":        createdTS,
			"owned_by":       "gemini-worker-mcp",
			"x_capabilities": chatCaps,
		},
		{
			"id":       "gemini-image",
			"object":   "model",
			"created":  createdTS,
			"owned_by": "gemini-worker-mcp",
			"x_capabilities": map[string]any{
				"image_generation": true,
				"providers":        []string{"auto", "flow", "gemini"},
			},
		},
		{
			"id":       "gemini-video",
			"object":   "model",
			"created":  createdTS,
			"owned_by": "gemini-worker-mcp",
			"x_capabilities": map[string]any{
				"video_generation": true,
				"providers":        []string{"auto", "flow", "gemini"},
			},
		},
	}

	reserved := map[string]struct{}{
		"gemini-thinking": {}, "gemini-pro": {}, "gemini-fast": {}, "gemini-auto": {},
		"gemini-image": {}, "gemini-video": {}, "thinking": {}, "pro": {}, "fast": {},
	}
	for _, extra := range ConfiguredExtraModels(dataDir, configPath) {
		id := extra
		if !strings.HasPrefix(id, "gemini-") {
			id = "gemini-" + id
		}
		if _, skip := reserved[id]; skip {
			continue
		}
		if _, skip := reserved[extra]; skip {
			continue
		}
		items = append(items, map[string]any{
			"id":             id,
			"object":         "model",
			"created":        createdTS,
			"owned_by":       "gemini-worker-mcp",
			"x_capabilities": chatCaps,
		})
	}
	return items
}

// ResolveModel resolves an OpenAI or alias model name to ModelSpec.
func ResolveModel(raw, dataDir, configPath string) (ModelSpec, bool) {
	trimmed := strings.TrimSpace(raw)
	if trimmed == "" {
		trimmed = "gemini-thinking"
	}
	lower := strings.ToLower(trimmed)

	extrasList := ConfiguredExtraModels(dataDir, configPath)
	extras := make(map[string]struct{}, len(extrasList))
	for _, e := range extrasList {
		extras[e] = struct{}{}
	}

	switch lower {
	case "gemini-image", "image":
		return ModelSpec{
			OpenAIID:      "gemini-image",
			InternalModel: "neon",
			TierKey:       "image",
			IsMedia:       true,
			MediaKind:     "image",
		}, true
	case "gemini-video", "video":
		return ModelSpec{
			OpenAIID:      "gemini-video",
			InternalModel: "neon",
			TierKey:       "video",
			IsMedia:       true,
			MediaKind:     "video",
		}, true
	case "gemini-thinking", "thinking", "neon", "gemini-neon", "argon", "gemini-argon", "4 neon", "4 argon":
		internal := "neon"
		if _, ok := extras["thinking"]; ok {
			internal = "thinking"
		}
		return ModelSpec{OpenAIID: "gemini-thinking", InternalModel: internal, TierKey: "thinking"}, true
	case "gemini-pro", "pro", "carbon", "gemini-carbon", "4 carbon":
		internal := "carbon"
		if _, ok := extras["pro"]; ok {
			internal = "pro"
		}
		return ModelSpec{OpenAIID: "gemini-pro", InternalModel: internal, TierKey: "pro"}, true
	case "gemini-fast", "fast", "hydrogen", "gemini-hydrogen", "helium", "gemini-helium", "4 hydrogen", "4 helium":
		internal := "hydrogen"
		if _, ok := extras["fast"]; ok {
			internal = "fast"
		}
		return ModelSpec{OpenAIID: "gemini-fast", InternalModel: internal, TierKey: "fast"}, true
	case "gemini-auto", "auto", "flash-lite", "flash_lite", "gemini-flash-lite", "helium-low":
		return ModelSpec{OpenAIID: "gemini-auto", InternalModel: "auto", TierKey: "auto"}, true
	default:
		slug := NormalizeModelSlug(lower)
		if _, ok := extras[slug]; ok {
			openAIID := slug
			if !strings.HasPrefix(openAIID, "gemini-") {
				openAIID = "gemini-" + slug
			}
			return ModelSpec{OpenAIID: openAIID, InternalModel: slug, TierKey: slug}, true
		}
		return ModelSpec{}, false
	}
}

// ClassifyActualModel determines the reported OpenAI model name and silent-downgrade status.
func ClassifyActualModel(requestedOpenAI, internalRequested string, actualRaw *string) (actualOpenAI string, downgraded bool) {
	reqLower := strings.ToLower(strings.TrimSpace(requestedOpenAI))
	reqTier := canonicalTier(reqLower)
	if reqTier == "" {
		reqTier = canonicalTier(internalRequested)
	}
	if reqTier == "" {
		reqTier = reqLower
	}

	if actualRaw == nil {
		return requestedOpenAI, false
	}
	rawAct := strings.TrimSpace(*actualRaw)
	if rawAct == "" || strings.EqualFold(rawAct, "unknown") {
		return requestedOpenAI, false
	}
	if strings.HasPrefix(strings.ToLower(rawAct), "google-flow:") {
		return rawAct, false
	}

	actTier := canonicalTier(rawAct)
	if actTier == "" {
		actTier = NormalizeModelSlug(rawAct)
	}
	actOpenAI := openAINameForTier(actTier, rawAct)
	if reqTier == "auto" || reqTier == "image" || reqTier == "video" {
		return actOpenAI, false
	}
	if actTier == reqTier {
		return requestedOpenAI, false
	}
	return actOpenAI, true
}

func canonicalTier(raw string) string {
	lower := strings.ToLower(strings.TrimSpace(raw))
	if lower == "" {
		return ""
	}
	switch lower {
	case "gemini-thinking", "thinking", "neon", "gemini-neon", "argon", "gemini-argon":
		return "thinking"
	case "gemini-pro", "pro", "carbon", "gemini-carbon":
		return "pro"
	case "gemini-fast", "fast", "hydrogen", "gemini-hydrogen", "helium", "gemini-helium":
		return "fast"
	case "gemini-auto", "auto", "flash-lite", "flash_lite", "gemini-flash-lite", "helium-low":
		return "auto"
	case "gemini-image", "image":
		return "image"
	case "gemini-video", "video":
		return "video"
	default:
		slug := NormalizeModelSlug(lower)
		switch slug {
		case "neon", "thinking":
			return "thinking"
		case "carbon", "pro":
			return "pro"
		case "hydrogen", "fast":
			return "fast"
		case "auto":
			return "auto"
		default:
			return slug
		}
	}
}

func openAINameForTier(tier, fallbackRaw string) string {
	switch tier {
	case "thinking":
		return "gemini-thinking"
	case "pro":
		return "gemini-pro"
	case "fast":
		return "gemini-fast"
	case "auto":
		return "gemini-auto"
	default:
		clean := NormalizeModelSlug(fallbackRaw)
		if clean == "" {
			return fallbackRaw
		}
		if strings.HasPrefix(clean, "gemini-") {
			return clean
		}
		return "gemini-" + clean
	}
}
