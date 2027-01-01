package flow

import (
	"errors"
	"fmt"
	"strings"
)

const (
	ExpectedIPCVersion       = "1"
	DefaultCreditsMaxAgeSec  = 300
	DefaultVideoModel        = "omni"
	DefaultVideoResolution   = "720p"
	DefaultImageModel        = "nano-banana-3"
	DefaultImageResolution   = "2K"
	DefaultImageThinking     = "medium"
	DefaultDownloadQuality   = "original"
	DefaultMaxCredits        = 100
	DefaultAnimatePrompt     = "Smooth natural cinematic motion transitioning cleanly between frames."
)

var (
	ErrFlowUnavailable    = errors.New("flow_unavailable")
	ErrFlowUDSUnsupported = errors.New("flow_uds_unsupported")

	VideoModelAliases = map[string]string{
		"omni":            "omni",
		"omni-1.2-flash":  "omni",
		"omni-flash":      "omni",
		"veo-lite":        "veo-lite",
		"veo-3.1-lite":    "veo-lite",
		"veo-lite-lp":     "veo-lite-lp",
		"veo-3.1-lite-lp": "veo-lite-lp",
	}

	ImageModelAliases = map[string]string{
		"nano-banana-3":      "nano-banana-3",
		"nb3":                "nano-banana-3",
		"nano-banana-2.1":    "nano-banana-2.1",
		"nb2.1":              "nano-banana-2.1",
		"nano-banana-2-lite": "nano-banana-2-lite",
		"nb2-lite":           "nano-banana-2-lite",
	}

	ImageAspectRatios = map[string]struct{}{
		"1:1": {}, "16:9": {}, "9:16": {}, "4:3": {}, "3:4": {}, "3:2": {}, "2:3": {},
		"4:5": {}, "5:4": {}, "21:9": {}, "4:1": {}, "8:1": {}, "1:4": {}, "1:8": {},
	}

	VideoAspectRatios = map[string]struct{}{
		"16:9": {}, "9:16": {},
	}

	VideoResolutions = map[string]struct{}{
		"360p": {}, "720p": {},
	}

	ImageResolutions = map[string]string{
		"1k": "1K",
		"2k": "2K",
	}

	ImageThinkingLevels = map[string]string{
		"low":    "low",
		"medium": "medium",
		"high":   "high",
		"低":      "low",
		"中":      "medium",
		"高":      "high",
	}

	VideoDownloadQualities = map[string]struct{}{
		"original": {}, "gif": {}, "360p": {}, "720p": {}, "1080p": {}, "4k": {},
	}

	ImageDownloadQualities = map[string]struct{}{
		"original": {}, "1k": {}, "2k": {}, "4k": {}, "8k": {},
	}

	AllExportQualities = map[string]struct{}{
		"original": {}, "gif": {}, "360p": {}, "720p": {}, "1080p": {}, "4k": {}, "1k": {}, "2k": {}, "8k": {},
	}
)

// IsTerminalState reports whether a Google Flow job state is terminal.
func IsTerminalState(state string) bool {
	switch strings.ToLower(strings.TrimSpace(state)) {
	case "done", "error", "canceled", "unconfirmed":
		return true
	default:
		return false
	}
}

// IPCError represents a structured non-2xx error returned by Google Flow UDS HTTP IPC v1.
type IPCError struct {
	StatusCode int
	Code       string
	Message    string
	Retryable  bool
	Details    map[string]any
}

func (e *IPCError) Error() string {
	if e == nil {
		return ""
	}
	if e.Message != "" {
		return fmt.Sprintf("flow ipc %d (%s): %s", e.StatusCode, e.Code, e.Message)
	}
	return fmt.Sprintf("flow ipc %d (%s)", e.StatusCode, e.Code)
}

type ipcErrorEnvelope struct {
	OK    bool `json:"ok"`
	Error struct {
		Code      string         `json:"code"`
		Message   string         `json:"message"`
		Retryable bool           `json:"retryable"`
		Details   map[string]any `json:"details"`
	} `json:"error"`
}

// EnsureWorkerResponse matches `google-flow-mcp ensure-worker` stdout JSON.
type EnsureWorkerResponse struct {
	OK         bool   `json:"ok"`
	PID        *int   `json:"pid"`
	SocketPath string `json:"socket_path"`
	Ready      bool   `json:"ready"`
	Reused     bool   `json:"reused"`
	IPCVersion string `json:"ipc_version"`
	Error      string `json:"error,omitempty"`
}

// HealthResponse matches UDS `GET /v1/health`.
type HealthResponse struct {
	OK                     bool    `json:"ok"`
	IPCVersion             string  `json:"ipc_version"`
	WorkerVersion          string  `json:"worker_version"`
	PID                    int     `json:"pid"`
	SocketPath             string  `json:"socket_path"`
	State                  string  `json:"state"`
	ActiveCount            int     `json:"active_count"`
	QueuedCount            int     `json:"queued_count"`
	MaxRunning             int     `json:"max_running"`
	Credits                *int    `json:"credits"`
	CreditsResetText       *string `json:"credits_reset_text"`
	CreditsFetchedAt       *int64  `json:"credits_fetched_at"`
	CreditsFetchedAtISO    *string `json:"credits_fetched_at_iso"`
	PlanTier               *string `json:"plan_tier"`
	CreditsExhausted       bool    `json:"credits_exhausted"`
	CreditsExhaustedReason *string `json:"credits_exhausted_reason"`
	BlockedReason          *string `json:"blocked_reason"`
	UptimeMs               int64   `json:"uptime_ms"`
}

// CreditsDiskSnapshot matches `<GOOGLE_FLOW_WORKER_HOME>/credits.json`.
type CreditsDiskSnapshot struct {
	Credits      *int    `json:"credits"`
	ResetText    *string `json:"reset_text"`
	PlanTier     *string `json:"plan_tier"`
	Source       string  `json:"source"`
	FetchedAt    *int64  `json:"fetched_at"`
	FetchedAtISO *string `json:"fetched_at_iso"`
}

// ReadyDiskSnapshot matches `<GOOGLE_FLOW_WORKER_HOME>/ready.json`.
type ReadyDiskSnapshot struct {
	PID                    int     `json:"pid"`
	Version                string  `json:"version"`
	IPCVersion             string  `json:"ipc_version"`
	SocketPath             string  `json:"socket_path"`
	State                  string  `json:"state"`
	MaxRunning             int     `json:"max_running"`
	ActiveCount            int     `json:"active_count"`
	QueuedCount            int     `json:"queued_count"`
	BlockedReason          *string `json:"blocked_reason"`
	Credits                *int    `json:"credits"`
	CreditsResetText       *string `json:"credits_reset_text"`
	CreditsFetchedAt       *int64  `json:"credits_fetched_at"`
	PlanTier               *string `json:"plan_tier"`
	CreditsExhausted       bool    `json:"credits_exhausted"`
	CreditsExhaustedReason *string `json:"credits_exhausted_reason"`
	UpdatedAt              *int64  `json:"updated_at"`
}

// UpstreamFlowSummary is the read-only summary returned inside `/v1/health` and `/v1/usage`.
type UpstreamFlowSummary struct {
	Available              bool    `json:"available"`
	Source                 string  `json:"source"` // "uds" | "snapshot" | "unavailable"
	State                  string  `json:"state"`  // "idle" | "busy" | "blocked" | "offline" | "unavailable"
	Credits                *int    `json:"credits"`
	CreditsResetText       *string `json:"credits_reset_text"`
	PlanTier               *string `json:"plan_tier"`
	CreditsExhausted       bool    `json:"credits_exhausted"`
	CreditsExhaustedReason *string `json:"credits_exhausted_reason"`
	BlockedReason          *string `json:"blocked_reason"`
	ActiveCount            int     `json:"active_count"`
	QueuedCount            int     `json:"queued_count"`
	MaxRunning             int     `json:"max_running"`
	FetchedAtISO           *string `json:"fetched_at_iso"`
}

// VideoRequest matches UDS `POST /v1/jobs/video`.
type VideoRequest struct {
	Prompt            string   `json:"prompt"`
	Model             string   `json:"model,omitempty"`
	AspectRatio       string   `json:"aspect_ratio,omitempty"`
	Resolution        string   `json:"resolution,omitempty"`
	Duration          int      `json:"duration,omitempty"`
	Count             int      `json:"count,omitempty"`
	Attachments       []string `json:"attachments,omitempty"`
	DownloadQuality   string   `json:"download_quality,omitempty"`
	MaxCredits        *int     `json:"max_credits,omitempty"`
	RequestID         string   `json:"request_id,omitempty"`
	OutputDir         string   `json:"output_dir,omitempty"`
	TimeoutS          int      `json:"timeout_s,omitempty"`
	AcceptUploadTerms *bool    `json:"accept_upload_terms,omitempty"`
}

// ImageRequest matches UDS `POST /v1/jobs/image`.
type ImageRequest struct {
	Prompt            string   `json:"prompt"`
	Model             string   `json:"model,omitempty"`
	AspectRatio       string   `json:"aspect_ratio,omitempty"`
	Resolution        string   `json:"resolution,omitempty"`
	Thinking          string   `json:"thinking,omitempty"`
	Count             int      `json:"count,omitempty"`
	Attachments       []string `json:"attachments,omitempty"`
	DownloadQuality   string   `json:"download_quality,omitempty"`
	MaxCredits        *int     `json:"max_credits,omitempty"`
	RequestID         string   `json:"request_id,omitempty"`
	OutputDir         string   `json:"output_dir,omitempty"`
	TimeoutS          int      `json:"timeout_s,omitempty"`
	AcceptUploadTerms *bool    `json:"accept_upload_terms,omitempty"`
}

// AnimateRequest matches UDS `POST /v1/jobs/animate`.
type AnimateRequest struct {
	StartFrame        string `json:"start_frame"`
	EndFrame          string `json:"end_frame,omitempty"`
	Prompt            string `json:"prompt,omitempty"`
	Model             string `json:"model,omitempty"`
	AspectRatio       string `json:"aspect_ratio,omitempty"`
	Resolution        string `json:"resolution,omitempty"`
	Duration          int    `json:"duration,omitempty"`
	Count             int    `json:"count,omitempty"`
	DownloadQuality   string `json:"download_quality,omitempty"`
	MaxCredits        *int   `json:"max_credits,omitempty"`
	RequestID         string `json:"request_id,omitempty"`
	OutputDir         string `json:"output_dir,omitempty"`
	TimeoutS          int    `json:"timeout_s,omitempty"`
	AcceptUploadTerms *bool  `json:"accept_upload_terms,omitempty"`
}

// ExportRequest matches UDS `POST /v1/jobs/:id/export`.
type ExportRequest struct {
	ClipIndex int    `json:"clip_index"`
	Quality   string `json:"quality"`
	RequestID string `json:"request_id,omitempty"`
	OutputDir string `json:"output_dir,omitempty"`
}

// CancelRequest matches UDS `POST /v1/jobs/:id/cancel`.
type CancelRequest struct {
	Force bool `json:"force"`
}

// ProviderMeta matches FlowJob.provider_meta in IPC v1.
type ProviderMeta struct {
	Provider        string   `json:"provider"`
	Kind            string   `json:"kind"`
	Model           *string  `json:"model"`
	ModelInput      *string  `json:"model_input"`
	AspectRatio     *string  `json:"aspect_ratio"`
	Resolution      *string  `json:"resolution"`
	DurationS       *int     `json:"duration_s"`
	Thinking        *string  `json:"thinking"`
	Count           *int     `json:"count"`
	DownloadQuality string   `json:"download_quality"`
	ChatURL         *string  `json:"chat_url"`
	ClipURLs        []string `json:"clip_urls"`
	SourceJobID     *string  `json:"source_job_id"`
	SourceKind      *string  `json:"source_kind"`
	ClipIndex       *int     `json:"clip_index"`
	Quality         *string  `json:"quality"`
}

// OutputItem matches FlowJob.outputs[] / videos[] / images[] in IPC v1.
type OutputItem struct {
	Index          int      `json:"index"`
	Kind           string   `json:"kind"`
	Path           string   `json:"path"`
	Filename       string   `json:"filename"`
	MimeType       string   `json:"mime_type"`
	Bytes          *int64   `json:"bytes"`
	SHA256         *string  `json:"sha256"`
	Width          *int     `json:"width"`
	Height         *int     `json:"height"`
	Codec          *string  `json:"codec"`
	DurationS      *float64 `json:"duration_s"`
	Quality        string   `json:"quality"`
	SelectedOption *string  `json:"selected_option"`
	ClipURL        *string  `json:"clip_url"`
	PreviewPath    *string  `json:"preview_path"`
}

// PreviewItem matches FlowJob.previews[] in IPC v1.
type PreviewItem struct {
	Index      int      `json:"index"`
	Path       string   `json:"path"`
	SourcePath string   `json:"source_path"`
	Width      *int     `json:"width"`
	Height     *int     `json:"height"`
	Codec      *string  `json:"codec"`
	DurationS  *float64 `json:"duration_s"`
}

// JobTimestamps matches FlowJob.timestamps in IPC v1.
type JobTimestamps struct {
	CreatedAt         *int64  `json:"created_at"`
	CreatedAtISO      *string `json:"created_at_iso"`
	UpdatedAt         *int64  `json:"updated_at"`
	UpdatedAtISO      *string `json:"updated_at_iso"`
	LastActivityAt    *int64  `json:"last_activity_at"`
	LastActivityAtISO *string `json:"last_activity_at_iso"`
}

// JobResponse matches FlowJob returned by POST /v1/jobs/*, GET /v1/jobs/:id, POST /v1/jobs/:id/cancel.
type JobResponse struct {
	OK               bool           `json:"ok"`
	IdempotentReplay bool           `json:"idempotent_replay"`
	JobID            string         `json:"job_id"`
	Kind             string         `json:"kind"`
	State            string         `json:"state"`
	Progress         *string        `json:"progress"`
	QueuePosition    *int           `json:"queue_position"`
	RequestID        *string        `json:"request_id"`
	EstimatedCredits *int           `json:"estimated_credits"`
	CreditsAfter     *int           `json:"credits_after"`
	CreditsRemaining *int           `json:"credits_remaining"`
	CreditsResetText *string        `json:"credits_reset_text"`
	CancelRequested  bool           `json:"cancel_requested"`
	ProviderMeta     ProviderMeta   `json:"provider_meta"`
	Outputs          []OutputItem   `json:"outputs"`
	Videos           []OutputItem   `json:"videos"`
	Images           []OutputItem   `json:"images"`
	Previews         []PreviewItem  `json:"previews"`
	Exports          []any          `json:"exports"`
	Error            *string        `json:"error"`
	ErrorCode        *string        `json:"error_code"`
	BlockedReason    *string        `json:"blocked_reason"`
	ClientAction     string         `json:"client_action"`
	Timestamps       JobTimestamps  `json:"timestamps"`
}
