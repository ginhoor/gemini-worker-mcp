package media

import (
	"bytes"
	"context"
	"encoding/base64"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"regexp"
	"strings"
	"time"

	"golang.org/x/sys/unix"
)

const (
	MaxReferenceImages     = 4
	MaxSingleRefImageBytes = 8 * 1024 * 1024  // 8 MiB per reference image
	MaxTotalRefImageBytes  = 16 * 1024 * 1024 // 16 MiB total across all reference images
	StagingDirName         = "gateway-staging"
)

var (
	ErrForbiddenLocalPath = errors.New("forbidden_local_path")
	ErrSSRFBlocked        = errors.New("ssrf_blocked")
	ErrInvalidImageFormat = errors.New("invalid_image_format")
	ErrImageTooLarge      = errors.New("image_too_large")
	ErrTooManyRefImages   = errors.New("too_many_reference_images")

	schemePrefixRx = regexp.MustCompile(`^[a-zA-Z][a-zA-Z0-9+.-]*:`)
	jobIDHex32Rx   = regexp.MustCompile(`^[0-9a-f]{32}$`)
)

// DecodedImage holds validated raw reference image bytes and magic-verified MIME/extension.
type DecodedImage struct {
	Bytes    []byte
	MimeType string
	Ext      string
}

// DetectAllowedImageMagic inspects raw magic bytes strictly for PNG, JPEG, or WebP.
func DetectAllowedImageMagic(data []byte) (mimeType, ext string, ok bool) {
	if len(data) >= 8 && bytes.Equal(data[:8], []byte{0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A}) {
		return "image/png", "png", true
	}
	if len(data) >= 3 && data[0] == 0xFF && data[1] == 0xD8 && data[2] == 0xFF {
		return "image/jpeg", "jpg", true
	}
	if len(data) >= 12 && string(data[0:4]) == "RIFF" && string(data[8:12]) == "WEBP" {
		return "image/webp", "webp", true
	}
	return "", "", false
}

// DecodeInlineImage validates and decodes a single inline base64 reference image.
//   - Hard-rejects file://, absolute paths (/..., ~/..., \\...) with ErrForbiddenLocalPath.
//   - Hard-rejects http://, https://, or any external/internal URL scheme with ErrSSRFBlocked.
//   - Enforces magic bytes strictly (PNG/JPEG/WebP) and single-image 8 MiB limit.
func DecodeInlineImage(raw string, allowRawBase64 bool) (DecodedImage, error) {
	trimmed := strings.TrimSpace(raw)
	if trimmed == "" {
		return DecodedImage{}, fmt.Errorf("%w: empty reference image", ErrInvalidImageFormat)
	}
	lower := strings.ToLower(trimmed)

	// Hard-block local filesystem paths and file:// URLs.
	if strings.HasPrefix(lower, "file:") ||
		strings.HasPrefix(trimmed, "/") ||
		strings.HasPrefix(trimmed, "~/") ||
		strings.HasPrefix(trimmed, "\\") {
		return DecodedImage{}, fmt.Errorf("%w: local filesystem paths and file:// URLs are forbidden", ErrForbiddenLocalPath)
	}

	// Hard-block all network URL schemes (SSRF protection).
	if strings.HasPrefix(lower, "http://") ||
		strings.HasPrefix(lower, "https://") ||
		strings.HasPrefix(lower, "ftp://") ||
		strings.HasPrefix(lower, "ws://") ||
		strings.HasPrefix(lower, "wss://") ||
		strings.HasPrefix(lower, "gopher://") {
		return DecodedImage{}, fmt.Errorf("%w: external or intranet image URLs are forbidden; pass inline base64 data URI instead", ErrSSRFBlocked)
	}

	declaredMIME := ""
	b64Payload := trimmed

	if strings.HasPrefix(lower, "data:") {
		comma := strings.IndexByte(trimmed, ',')
		if comma < 0 {
			return DecodedImage{}, fmt.Errorf("%w: malformed data URI", ErrInvalidImageFormat)
		}
		meta := strings.ToLower(strings.TrimSpace(trimmed[5:comma]))
		if !strings.HasSuffix(meta, ";base64") {
			return DecodedImage{}, fmt.Errorf("%w: data URI must be base64-encoded (data:image/<png|jpeg|webp>;base64,...)", ErrInvalidImageFormat)
		}
		declaredMIME = strings.TrimSpace(strings.TrimSuffix(meta, ";base64"))
		if declaredMIME == "image/jpg" {
			declaredMIME = "image/jpeg"
		}
		switch declaredMIME {
		case "image/png", "image/jpeg", "image/webp":
		default:
			return DecodedImage{}, fmt.Errorf("%w: unsupported image MIME %q (allowed: image/png, image/jpeg, image/webp)", ErrInvalidImageFormat, declaredMIME)
		}
		b64Payload = trimmed[comma+1:]
	} else if schemePrefixRx.MatchString(trimmed) {
		return DecodedImage{}, fmt.Errorf("%w: unsupported URL scheme; only inline base64 PNG/JPEG/WebP is allowed", ErrSSRFBlocked)
	} else if !allowRawBase64 {
		return DecodedImage{}, fmt.Errorf("%w: image must be an inline data:image/<png|jpeg|webp>;base64,... URI", ErrInvalidImageFormat)
	}

	// Strip whitespace inside base64 payload safely.
	cleanedB64 := strings.Map(func(r rune) rune {
		if r == '\r' || r == '\n' || r == ' ' || r == '\t' {
			return -1
		}
		return r
	}, b64Payload)
	if cleanedB64 == "" {
		return DecodedImage{}, fmt.Errorf("%w: empty base64 payload", ErrInvalidImageFormat)
	}

	// Fail fast before allocating memory if base64 length clearly exceeds 8 MiB decoded.
	maxEncodedLen := base64.StdEncoding.EncodedLen(MaxSingleRefImageBytes) + 8
	if len(cleanedB64) > maxEncodedLen {
		return DecodedImage{}, fmt.Errorf("%w: single reference image exceeds %d bytes (8 MiB)", ErrImageTooLarge, MaxSingleRefImageBytes)
	}

	decoded, err := base64.StdEncoding.DecodeString(cleanedB64)
	if err != nil {
		// Also accept unpadded standard base64 cleanly.
		decoded, err = base64.RawStdEncoding.DecodeString(cleanedB64)
		if err != nil {
			return DecodedImage{}, fmt.Errorf("%w: invalid base64 encoding", ErrInvalidImageFormat)
		}
	}
	if len(decoded) == 0 {
		return DecodedImage{}, fmt.Errorf("%w: decoded image is empty", ErrInvalidImageFormat)
	}
	if len(decoded) > MaxSingleRefImageBytes {
		return DecodedImage{}, fmt.Errorf("%w: single reference image (%d bytes) exceeds 8 MiB limit", ErrImageTooLarge, len(decoded))
	}

	detectedMIME, ext, ok := DetectAllowedImageMagic(decoded)
	if !ok {
		return DecodedImage{}, fmt.Errorf("%w: magic bytes do not match PNG, JPEG, or WebP", ErrInvalidImageFormat)
	}
	if declaredMIME != "" && declaredMIME != detectedMIME {
		return DecodedImage{}, fmt.Errorf("%w: declared MIME %q does not match detected magic bytes %q", ErrInvalidImageFormat, declaredMIME, detectedMIME)
	}
	return DecodedImage{
		Bytes:    decoded,
		MimeType: detectedMIME,
		Ext:      ext,
	}, nil
}

// DecodeInlineImageBatch validates count (<= 4), per-image 8 MiB, and cumulative 16 MiB caps.
func DecodeInlineImageBatch(items []struct {
	Raw            string
	AllowRawBase64 bool
}) ([]DecodedImage, error) {
	if len(items) > MaxReferenceImages {
		return nil, fmt.Errorf("%w: at most %d reference images are allowed", ErrTooManyRefImages, MaxReferenceImages)
	}
	total := 0
	out := make([]DecodedImage, 0, len(items))
	for _, it := range items {
		img, err := DecodeInlineImage(it.Raw, it.AllowRawBase64)
		if err != nil {
			return nil, err
		}
		total += len(img.Bytes)
		if total > MaxTotalRefImageBytes {
			return nil, fmt.Errorf("%w: total reference images exceed 16 MiB limit", ErrImageTooLarge)
		}
		out = append(out, img)
	}
	return out, nil
}

// StageReferenceImages writes validated reference images into an isolated 0700/0600 sandbox directory
// `<resolvedDataDir>/gateway-staging/<jobID>/ref-XX.<ext>` and returns their canonical paths + cleanup func.
func StageReferenceImages(dataDir, jobID string, images []DecodedImage) ([]string, func(), error) {
	if len(images) == 0 {
		return nil, func() {}, nil
	}
	if !jobIDHex32Rx.MatchString(jobID) {
		return nil, func() {}, errors.New("invalid staging job_id")
	}

	absDataDir, err := filepath.Abs(dataDir)
	if err != nil {
		return nil, func() {}, fmt.Errorf("resolve absolute data dir: %w", err)
	}
	if err := os.MkdirAll(absDataDir, 0o700); err != nil {
		return nil, func() {}, fmt.Errorf("create data dir: %w", err)
	}
	resolvedDataDir, err := filepath.EvalSymlinks(absDataDir)
	if err != nil || !filepath.IsAbs(resolvedDataDir) {
		resolvedDataDir = absDataDir
	}

	stagingRoot := filepath.Join(resolvedDataDir, StagingDirName)
	if err := os.MkdirAll(stagingRoot, 0o700); err != nil {
		return nil, func() {}, fmt.Errorf("create staging root: %w", err)
	}
	_ = os.Chmod(stagingRoot, 0o700)

	jobDir := filepath.Join(stagingRoot, jobID)
	if err := os.MkdirAll(jobDir, 0o700); err != nil {
		return nil, func() {}, fmt.Errorf("create job staging dir: %w", err)
	}
	_ = os.Chmod(jobDir, 0o700)

	cleanup := func() {
		_ = os.RemoveAll(jobDir)
	}

	paths := make([]string, 0, len(images))
	for i, img := range images {
		name := fmt.Sprintf("ref-%02d.%s", i+1, img.Ext)
		dest := filepath.Join(jobDir, name)
		fd, err := unix.Open(dest, unix.O_WRONLY|unix.O_CREAT|unix.O_EXCL|unix.O_NOFOLLOW|unix.O_CLOEXEC, 0o600)
		if err != nil {
			cleanup()
			return nil, func() {}, fmt.Errorf("create staged image %s: %w", name, err)
		}
		f := os.NewFile(uintptr(fd), dest)
		_, wErr := f.Write(img.Bytes)
		cErr := f.Close()
		if wErr != nil || cErr != nil {
			cleanup()
			return nil, func() {}, fmt.Errorf("write staged image %s: %v", name, wErr)
		}
		_ = os.Chmod(dest, 0o600)
		paths = append(paths, dest)
	}

	return paths, cleanup, nil
}

// CleanupJobStaging safely removes the isolated staging directory for jobID if present.
func CleanupJobStaging(dataDir, jobID string) {
	if !jobIDHex32Rx.MatchString(jobID) {
		return
	}
	resolved, err := filepath.EvalSymlinks(dataDir)
	if err != nil {
		resolved = dataDir
	}
	_ = os.RemoveAll(filepath.Join(resolved, StagingDirName, jobID))
}

// StagingJobStatus classifies a staged job_id lookup in queue.sqlite for TOCTOU-safe GC.
type StagingJobStatus int

const (
	StagingJobBusy StagingJobStatus = iota
	StagingJobTerminal
	StagingJobMissing
)

// DefaultOrphanStagingGrace is the minimum age a staging directory whose job_id is absent from
// queue.sqlite must reach before GC treats it as an orphan (strictly > SQLite busy_timeout=8s).
const DefaultOrphanStagingGrace = 60 * time.Second

// SweepStaleStaging removes staging subdirectories safely without racing in-flight job insertion:
//   - Non-directories or invalid job_id directory names are removed immediately.
//   - Directories older than maxAge (default 24h) are removed unconditionally.
//   - Jobs present in DB in a terminal state (StagingJobTerminal) are removed immediately.
//   - Directories absent from DB (StagingJobMissing) are removed ONLY once their ModTime exceeds
//     orphanGrace (default 60s), preventing TOCTOU deletion between staging write and DB commit.
func SweepStaleStaging(
	ctx context.Context,
	dataDir string,
	lookupFn func(ctx context.Context, jobID string) (StagingJobStatus, error),
	maxAge time.Duration,
	orphanGrace time.Duration,
) int {
	if maxAge <= 0 {
		maxAge = 24 * time.Hour
	}
	if orphanGrace <= 0 {
		orphanGrace = DefaultOrphanStagingGrace
	}
	resolved, err := filepath.EvalSymlinks(dataDir)
	if err != nil {
		resolved = dataDir
	}
	root := filepath.Join(resolved, StagingDirName)
	entries, err := os.ReadDir(root)
	if err != nil {
		return 0
	}
	removed := 0
	now := time.Now()
	for _, entry := range entries {
		name := entry.Name()
		full := filepath.Join(root, name)
		if !entry.IsDir() || !jobIDHex32Rx.MatchString(name) {
			_ = os.RemoveAll(full)
			removed++
			continue
		}
		info, infoErr := entry.Info()
		if infoErr == nil && now.Sub(info.ModTime()) > maxAge {
			_ = os.RemoveAll(full)
			removed++
			continue
		}
		if lookupFn != nil {
			status, err := lookupFn(ctx, name)
			if err != nil {
				continue // Fail safe on DB error.
			}
			switch status {
			case StagingJobTerminal:
				_ = os.RemoveAll(full)
				removed++
			case StagingJobMissing:
				if infoErr == nil && now.Sub(info.ModTime()) >= orphanGrace {
					_ = os.RemoveAll(full)
					removed++
				}
			case StagingJobBusy:
				// Keep active job staging intact.
			}
		}
	}
	return removed
}
