package media

import (
	"bytes"
	"crypto/sha256"
	"encoding/hex"
	"errors"
	"fmt"
	"image"
	_ "image/jpeg"
	_ "image/png"
	"io"
	"os"
	"path/filepath"
	"strings"

	"golang.org/x/sys/unix"

	"github.com/ginhoor/gemini-worker-mcp/gateway/internal/queue"
)

// DetectAllowedVideoMagic inspects raw magic bytes strictly for MP4 (ftyp box) or GIF (GIF87a/GIF89a).
func DetectAllowedVideoMagic(data []byte) (mimeType, ext string, ok bool) {
	if len(data) >= 12 && string(data[4:8]) == "ftyp" {
		return "video/mp4", "mp4", true
	}
	if len(data) >= 6 && (string(data[:6]) == "GIF87a" || string(data[:6]) == "GIF89a") {
		return "image/gif", "gif", true
	}
	return "", "", false
}

// IngestImageMeta supplies optional Flow-reported image metadata during ingestion.
type IngestImageMeta struct {
	Width       int
	Height      int
	Quality     string
	ClipIndex   *int
	ExportJobID string
	AllowedRoot string // Optional defense-in-depth root containment directory (e.g., FlowHomeDir)
}

// IngestVideoMeta supplies optional Flow-reported video metadata during ingestion.
type IngestVideoMeta struct {
	Width           int
	Height          int
	DurationSeconds float64
	FPS             float64
	HasAudio        bool
	Quality         string
	ClipIndex       *int
	ExportJobID     string
	PreviewPath     string
	AllowedRoot     string // Optional defense-in-depth root containment directory (e.g., FlowHomeDir)
}

func isPathWithinRoot(targetPath, rootDir string) bool {
	if strings.TrimSpace(rootDir) == "" {
		return true
	}
	absRoot, err := filepath.Abs(rootDir)
	if err != nil {
		return false
	}
	if resolvedRoot, err := filepath.EvalSymlinks(absRoot); err == nil && resolvedRoot != "" {
		absRoot = resolvedRoot
	}
	absTarget, err := filepath.Abs(targetPath)
	if err != nil {
		return false
	}
	// Resolve parent directory symlinks (leaf is already opened with O_NOFOLLOW).
	parentDir := filepath.Dir(absTarget)
	if resolvedParent, err := filepath.EvalSymlinks(parentDir); err == nil && resolvedParent != "" {
		absTarget = filepath.Join(resolvedParent, filepath.Base(absTarget))
	}
	rel, err := filepath.Rel(absRoot, absTarget)
	if err != nil {
		return false
	}
	return rel != ".." && !strings.HasPrefix(rel, ".."+string(filepath.Separator))
}

func openRegularLocalReadOnly(srcPath string, maxBytes int64, allowedRoot string) (*os.File, int64, error) {
	cleaned := strings.TrimSpace(srcPath)
	if cleaned == "" || strings.ContainsRune(cleaned, '\x00') || !filepath.IsAbs(cleaned) {
		return nil, 0, errors.New("invalid source media path: absolute path required")
	}
	if !isPathWithinRoot(cleaned, allowedRoot) {
		return nil, 0, errors.New("source media path outside allowed Flow runtime root")
	}
	fd, err := unix.Open(cleaned, unix.O_RDONLY|unix.O_NOFOLLOW|unix.O_NONBLOCK|unix.O_CLOEXEC, 0)
	if err != nil {
		return nil, 0, fmt.Errorf("open source media: %w", err)
	}
	f := os.NewFile(uintptr(fd), cleaned)
	info, err := f.Stat()
	if err != nil || !info.Mode().IsRegular() {
		_ = f.Close()
		return nil, 0, errors.New("source media is not a regular file")
	}
	if flags, fErr := unix.FcntlInt(uintptr(fd), unix.F_GETFL, 0); fErr == nil {
		_, _ = unix.FcntlInt(uintptr(fd), unix.F_SETFL, flags&^unix.O_NONBLOCK)
	}
	size := info.Size()
	if size <= 0 || size > maxBytes {
		_ = f.Close()
		return nil, 0, fmt.Errorf("source media size %d out of bounds (1..%d)", size, maxBytes)
	}
	return f, size, nil
}

func ensureMediaJobDir(dataDir, subDir, jobID string) (string, error) {
	if !jobIDHex32Rx.MatchString(jobID) {
		return "", errors.New("invalid media job_id")
	}
	if err := os.MkdirAll(dataDir, 0o700); err != nil {
		return "", err
	}
	resolved, err := filepath.EvalSymlinks(dataDir)
	if err != nil || resolved == "" {
		resolved = dataDir
	}
	kindDir := filepath.Join(resolved, subDir)
	if err := os.MkdirAll(kindDir, 0o700); err != nil {
		return "", err
	}
	_ = os.Chmod(kindDir, 0o700)
	jobDir := filepath.Join(kindDir, jobID)
	if err := os.MkdirAll(jobDir, 0o700); err != nil {
		return "", err
	}
	_ = os.Chmod(jobDir, 0o700)
	return jobDir, nil
}

func copyStreamToContentAddressed(src *os.File, destDir, suffix string, maxBytes int64, prefixBytes []byte) (digest string, written int64, err error) {
	tmp, err := os.CreateTemp(destDir, ".ingest-*.tmp")
	if err != nil {
		return "", 0, err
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
		return "", 0, err
	}

	hasher := sha256.New()
	mw := io.MultiWriter(tmp, hasher)

	if len(prefixBytes) > 0 {
		n, wErr := mw.Write(prefixBytes)
		written += int64(n)
		if wErr != nil {
			_ = tmp.Close()
			return "", 0, wErr
		}
	}
	buf := make([]byte, 64*1024)
	n, cErr := io.CopyBuffer(mw, io.LimitReader(src, maxBytes-written+1), buf)
	written += n
	if cErr != nil {
		_ = tmp.Close()
		return "", 0, cErr
	}
	if written <= 0 || written > maxBytes {
		_ = tmp.Close()
		return "", 0, fmt.Errorf("ingested file size %d exceeds %d limit", written, maxBytes)
	}
	if err := tmp.Close(); err != nil {
		return "", 0, err
	}

	digest = hex.EncodeToString(hasher.Sum(nil))
	destPath := filepath.Join(destDir, digest+suffix)
	if err := os.Rename(tmpPath, destPath); err != nil {
		return "", 0, err
	}
	_ = os.Chmod(destPath, 0o600)
	success = true
	return digest, written, nil
}

// IngestImageFile validates magic bytes (PNG/JPEG/WebP), copies srcPath content-addressed into
// `<dataDir>/images/<jobID>/<sha256>.<ext>` (0600), and returns a manifest entry.
func IngestImageFile(dataDir, jobID, srcPath string, meta IngestImageMeta) (queue.ImageManifestEntry, string, error) {
	src, _, err := openRegularLocalReadOnly(srcPath, MaxImageFileBytes, meta.AllowedRoot)
	if err != nil {
		return queue.ImageManifestEntry{}, "", err
	}
	defer src.Close()

	hdr := make([]byte, 64)
	n, rErr := io.ReadFull(src, hdr)
	if rErr != nil && !errors.Is(rErr, io.ErrUnexpectedEOF) && !errors.Is(rErr, io.EOF) {
		return queue.ImageManifestEntry{}, "", rErr
	}
	hdr = hdr[:n]
	mimeType, ext, ok := DetectAllowedImageMagic(hdr)
	if !ok {
		return queue.ImageManifestEntry{}, "", ErrInvalidImageFormat
	}

	width, height := meta.Width, meta.Height
	if width <= 0 || height <= 0 {
		// Rewind via Seek(0) or inspect header+tail if PNG/JPEG.
		if _, sErr := src.Seek(0, io.SeekStart); sErr == nil {
			if cfg, _, dErr := image.DecodeConfig(src); dErr == nil {
				width, height = cfg.Width, cfg.Height
			}
			_, _ = src.Seek(int64(len(hdr)), io.SeekStart)
		}
	}

	destDir, err := ensureMediaJobDir(dataDir, "images", jobID)
	if err != nil {
		return queue.ImageManifestEntry{}, "", err
	}
	digest, written, err := copyStreamToContentAddressed(src, destDir, "."+ext, MaxImageFileBytes, hdr)
	if err != nil {
		return queue.ImageManifestEntry{}, "", err
	}
	fname := digest + "." + ext
	return queue.ImageManifestEntry{
		Digest:        digest,
		FileExtension: ext,
		MimeType:      mimeType,
		Width:         width,
		Height:        height,
		Size:          int(written),
		Quality:       meta.Quality,
		ClipIndex:     meta.ClipIndex,
		ExportJobID:   meta.ExportJobID,
	}, fname, nil
}

// IngestVideoFile validates magic bytes (MP4/GIF), copies srcPath content-addressed into
// `<dataDir>/videos/<jobID>/<sha256>.<ext>` (0600), ingests optional PNG preview into
// `<previewDigest>.preview.png`, and returns a manifest entry.
func IngestVideoFile(dataDir, jobID, srcPath string, meta IngestVideoMeta) (queue.VideoManifestEntry, string, error) {
	src, _, err := openRegularLocalReadOnly(srcPath, MaxVideoFileBytes, meta.AllowedRoot)
	if err != nil {
		return queue.VideoManifestEntry{}, "", err
	}
	defer src.Close()

	hdr := make([]byte, 32)
	n, rErr := io.ReadFull(src, hdr)
	if rErr != nil && !errors.Is(rErr, io.ErrUnexpectedEOF) && !errors.Is(rErr, io.EOF) {
		return queue.VideoManifestEntry{}, "", rErr
	}
	hdr = hdr[:n]
	mimeType, ext, ok := DetectAllowedVideoMagic(hdr)
	if !ok {
		return queue.VideoManifestEntry{}, "", errors.New("invalid_video_magic")
	}

	destDir, err := ensureMediaJobDir(dataDir, "videos", jobID)
	if err != nil {
		return queue.VideoManifestEntry{}, "", err
	}
	digest, written, err := copyStreamToContentAddressed(src, destDir, "."+ext, MaxVideoFileBytes, hdr)
	if err != nil {
		return queue.VideoManifestEntry{}, "", err
	}

	var previewDigest *string
	if strings.TrimSpace(meta.PreviewPath) != "" {
		if pd, pErr := ingestVideoPreviewPNG(destDir, meta.PreviewPath, meta.AllowedRoot); pErr == nil && pd != "" {
			previewDigest = &pd
		}
	}

	fname := digest + "." + ext
	return queue.VideoManifestEntry{
		Digest:          digest,
		FileExtension:   ext,
		MimeType:        mimeType,
		Width:           meta.Width,
		Height:          meta.Height,
		DurationSeconds: meta.DurationSeconds,
		FPS:             meta.FPS,
		HasAudio:        meta.HasAudio,
		Size:            int(written),
		PreviewDigest:   previewDigest,
		Quality:         meta.Quality,
		ClipIndex:       meta.ClipIndex,
		ExportJobID:     meta.ExportJobID,
	}, fname, nil
}

func ingestVideoPreviewPNG(videoJobDir, srcPath, allowedRoot string) (string, error) {
	src, _, err := openRegularLocalReadOnly(srcPath, MaxPreviewFileBytes, allowedRoot)
	if err != nil {
		return "", err
	}
	defer src.Close()

	hdr := make([]byte, 16)
	n, rErr := io.ReadFull(src, hdr)
	if rErr != nil && !errors.Is(rErr, io.ErrUnexpectedEOF) && !errors.Is(rErr, io.EOF) {
		return "", rErr
	}
	hdr = hdr[:n]
	if len(hdr) < 8 || !bytes.Equal(hdr[:8], []byte{0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A}) {
		return "", ErrInvalidImageFormat
	}
	digest, _, err := copyStreamToContentAddressed(src, videoJobDir, ".preview.png", MaxPreviewFileBytes, hdr)
	return digest, err
}
