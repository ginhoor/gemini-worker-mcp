package security

import (
	"regexp"
	"sort"
	"strings"
)

type secretRule struct {
	label               string
	rx                  *regexp.Regexp
	blockOutboundPrompt bool
}

var (
	secretRules = []secretRule{
		{
			label:               "private_key",
			rx:                  regexp.MustCompile(`(?s)-----BEGIN (?:[A-Z0-9 ]+ )?PRIVATE KEY-----.*?(?:-----END (?:[A-Z0-9 ]+ )?PRIVATE KEY-----|$)`),
			blockOutboundPrompt: true,
		},
		{
			// Match gw_sk_ even when preceded by '_' (e.g. _gw_sk_...) or ending with '-'!
			label:               "worker_api_key",
			rx:                  regexp.MustCompile(`_?gw_sk_[A-Za-z0-9][A-Za-z0-9-]{0,23}_[A-Za-z0-9_-]{12,}|_?gw_sk_[A-Za-z0-9_-]{16,}`),
			blockOutboundPrompt: true,
		},
		{
			label:               "worker_master_key",
			rx:                  regexp.MustCompile(`_?gwk_[A-Za-z0-9_-]{16,}`),
			blockOutboundPrompt: true,
		},
		{
			label:               "worker_token",
			rx:                  regexp.MustCompile(`gwt1\.[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]{16,}`),
			blockOutboundPrompt: true,
		},
		{
			label:               "bearer_header",
			rx:                  regexp.MustCompile(`(?i)authorization\s*:\s*(?:(?:bearer|basic|digest|token)\s+)?\S+`),
			blockOutboundPrompt: false,
		},
		{
			label:               "cookie_header",
			rx:                  regexp.MustCompile(`(?i)(?:set-)?cookie\s*:\s*[^\r\n]+`),
			blockOutboundPrompt: false,
		},
		{
			label:               "oauth_token",
			rx:                  regexp.MustCompile(`\bya29\.[0-9A-Za-z._-]{10,}\b`),
			blockOutboundPrompt: false,
		},
		{
			label:               "email",
			rx:                  regexp.MustCompile(`[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}`),
			blockOutboundPrompt: false,
		},
		{
			label:               "base64_image",
			rx:                  regexp.MustCompile(`(?i)data:image/[a-z0-9.+-]+;base64,[A-Za-z0-9+/=_-]{16,}`),
			blockOutboundPrompt: false,
		},
		{
			label:               "aws_access_key",
			rx:                  regexp.MustCompile(`\b(?:AKIA|ASIA)[0-9A-Z]{16}\b`),
			blockOutboundPrompt: false,
		},
		{
			label:               "github_pat",
			rx:                  regexp.MustCompile(`\b(?:ghp_[A-Za-z0-9]{20,}|github_pat_[A-Za-z0-9_]{20,}|gho_[A-Za-z0-9]{20,})\b`),
			blockOutboundPrompt: false,
		},
		{
			label:               "ai_api_key",
			rx:                  regexp.MustCompile(`(?:sk-ant-[A-Za-z0-9_-]{20,}|sk-proj-[A-Za-z0-9_-]{20,})`),
			blockOutboundPrompt: false,
		},
		{
			label:               "google_api_key",
			rx:                  regexp.MustCompile(`AIza[0-9A-Za-z_-]{35}`),
			blockOutboundPrompt: false,
		},
	}

	// Blocks # gemini-worker:run, # gemini-worker:end, # gemini-ax:run, # gemini-ax:end
	// across arbitrary whitespace, tabs, newlines around separators, and case variants.
	forbiddenDirectiveRx = regexp.MustCompile(`(?i)#\s*gemini\s*-\s*(?:worker|ax)\s*:\s*(?:run|end)\b`)

	// Redact macOS/Linux absolute paths containing spaces (e.g., /Users/alice/Library/Application Support/Gemini Worker/...)
	// as well as generic host filesystem paths, sensitive query params, and JS/Go internal stack traces.
	spacedAppSupportPathRx = regexp.MustCompile(`(?:~/|/(?:Users|home|Library|Applications|Volumes|private|var|tmp)/)[^\r\n"'` + "`" + `<>()\[\]{}:;,]*?Application Support/[^\r\n"'` + "`" + `<>()\[\]{}:;,]+`)
	spacedWorkerPathRx     = regexp.MustCompile(`(?:~/|/(?:Users|home|Library|Applications|Volumes|private|var|tmp)/)[^\r\n"'` + "`" + `<>()\[\]{}:;,]*?(?:(?:Gemini(?: Desktop)?|Google Flow) Worker(?:\.app)?)(?:/[^\s"'` + "`" + `<>()\[\]{}:;,]*)?`)
	knownSpacedSegmentRx   = regexp.MustCompile(`(?:Application Support/(?:Gemini(?: Desktop)?|Google Flow) Worker|Gemini Worker\.app)(?:/[^\s"'` + "`" + `<>()\[\]{}:;,]*)*`)
	hostPathRx             = regexp.MustCompile(`(?:~/|/(?:Users|home|private|var|tmp|Applications|Volumes|etc|opt|Library)/)[^\s"'` + "`" + `<>()\[\]{}]*`)
	sensitiveQueryParamRx  = regexp.MustCompile(`(?i)([?&](?:token|key|api_key|apikey|sig|signature|auth|cookie|session|secret|access_token|refresh_token|id_token|client_secret)=)[^&\s]+`)
	stackTraceTailRx       = regexp.MustCompile(`(?s)(?:\r?\n\s+at\s+.*|\r?\ngoroutine\s+\d+\s+\[.*)$`)
)

// DetectBlockedOutboundSecret detects credentials (PEM private keys and Gemini Worker keys)
// that must never be transmitted in outbound prompts.
func DetectBlockedOutboundSecret(text string) (string, bool) {
	if text == "" {
		return "", false
	}
	for _, rule := range secretRules {
		if rule.blockOutboundPrompt && rule.rx.MatchString(text) {
			return rule.label, true
		}
	}
	return "", false
}

// DetectForbiddenDirective detects local script execution markers (# gemini-worker:run, etc.)
// across case and whitespace variants.
func DetectForbiddenDirective(text string) (string, bool) {
	if text == "" {
		return "", false
	}
	match := forbiddenDirectiveRx.FindString(text)
	if match == "" {
		return "", false
	}
	cleaned := strings.TrimSpace(strings.NewReplacer("\r", " ", "\n", " ", "\t", " ").Replace(match))
	return cleaned, true
}

// RedactSecrets masks high-confidence secrets, Bearer headers, and base64 image payloads.
func RedactSecrets(text string) string {
	if text == "" {
		return text
	}
	out := text
	for _, rule := range secretRules {
		if rule.rx.MatchString(out) {
			out = rule.rx.ReplaceAllString(out, "[REDACTED:"+rule.label+"]")
		}
	}
	return out
}

// SanitizeText redacts secrets, cookies, emails, stack traces, and host filesystem paths
// (including macOS paths with spaces and any caller-provided extraPaths such as dataDir).
func SanitizeText(text string, extraPaths ...string) string {
	if text == "" {
		return text
	}
	out := stackTraceTailRx.ReplaceAllString(text, "")
	out = sensitiveQueryParamRx.ReplaceAllString(out, "${1}[REDACTED]")
	out = RedactSecrets(out)

	if len(extraPaths) > 0 {
		cleaned := make([]string, 0, len(extraPaths))
		for _, p := range extraPaths {
			trimmed := strings.TrimRight(strings.TrimSpace(p), "/")
			if trimmed != "" {
				cleaned = append(cleaned, trimmed)
			}
		}
		sort.Slice(cleaned, func(i, j int) bool {
			return len(cleaned[i]) > len(cleaned[j])
		})
		for _, p := range cleaned {
			if strings.Contains(out, p) {
				out = strings.ReplaceAll(out, p, "[REDACTED:path]")
			}
		}
	}

	for _, rx := range []*regexp.Regexp{
		spacedAppSupportPathRx,
		spacedWorkerPathRx,
		knownSpacedSegmentRx,
		hostPathRx,
	} {
		if rx.MatchString(out) {
			out = rx.ReplaceAllString(out, "[REDACTED:path]")
		}
	}
	return out
}

// StripControlChars replaces all ASCII control characters, C1 controls, and Unicode line separators
// with plain spaces to prevent log injection.
func StripControlChars(text string) string {
	if text == "" {
		return text
	}
	var b strings.Builder
	b.Grow(len(text))
	for _, r := range text {
		if r < 0x20 || r == 0x7F || (r >= 0x80 && r <= 0x9F) || r == '\u2028' || r == '\u2029' {
			b.WriteByte(' ')
		} else {
			b.WriteRune(r)
		}
	}
	return b.String()
}
