package media

import (
	"crypto/sha256"
	"crypto/subtle"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"os"
	"path/filepath"
	"regexp"
	"strings"
	"sync"
	"syscall"
	"time"

	"golang.org/x/sys/unix"

	"github.com/ginhoor/gemini-worker-mcp/gateway/internal/queue"
)

const (
	MaxImageFileBytes   = 64 * 1024 * 1024
	MaxVideoFileBytes   = 256 * 1024 * 1024
	MaxPreviewFileBytes = 4 * 1024 * 1024
	maxHashCacheEntries = 512
)

var (
	ErrMediaNotFound = errors.New("media_not_found")

	// Strict content-addressed filename whitelist:
	//   - <64-hex>.png / .jpg / .webp (generated or exported image)
	//   - <64-hex>.mp4 / <64-hex>.gif (generated or exported video)
	//   - <64-hex>.preview.png (2x2 video contact-sheet preview)
	mediaFilenameRx = regexp.MustCompile(`^([0-9a-f]{64})(\.preview)?\.(png|jpg|webp|mp4|gif)$`)
)

type verifiedHashKey struct {
	path        string
	dev         uint64
	ino         uint64
	size        int64
	modTimeNano int64
	digest      string
}

// Verifier caches verified SHA-256 content hashes keyed by inode fingerprint (dev, ino, size, mtime)
// so repeated Range 206 streaming requests over 256 MiB+ videos remain zero-copy and fast while still
// verifying every byte on first access or any inode modification.
type Verifier struct {
	mu    sync.Mutex
	cache map[verifiedHashKey]struct{}
}

func NewVerifier() *Verifier {
	return &Verifier{
		cache: make(map[verifiedHashKey]struct{}),
	}
}

func (v *Verifier) has(k verifiedHashKey) bool {
	if v == nil {
		return false
	}
	v.mu.Lock()
	defer v.mu.Unlock()
	_, ok := v.cache[k]
	return ok
}

func (v *Verifier) put(k verifiedHashKey) {
	if v == nil {
		return
	}
	v.mu.Lock()
	defer v.mu.Unlock()
	if len(v.cache) >= maxHashCacheEntries {
		clear(v.cache)
	}
	v.cache[k] = struct{}{}
}

// ResolvedAsset represents a verified, manifest-whitelisted media file ready for http.ServeContent.
type ResolvedAsset struct {
	File        *os.File
	Filename    string
	ContentType string
	Size        int64
	ModTime     time.Time
	SHA256      string
}

// Close releases the underlying file descriptor.
func (a *ResolvedAsset) Close() error {
	if a == nil || a.File == nil {
		return nil
	}
	return a.File.Close()
}

// IsSafeMediaFilename verifies raw filename syntax before any manifest/disk access.
func IsSafeMediaFilename(name string) bool {
	return mediaFilenameRx.MatchString(name)
}

// OpenWhitelistedAsset validates jobID, filename syntax, manifest SHA-256 whitelist membership,
// directory/leaf symlink refusal (O_NOFOLLOW), regular file type/size bounds, and streaming SHA-256 digest.
func OpenWhitelistedAsset(
	dataDir string,
	jobID string,
	filename string,
	imageManifestJSON *string,
	videoManifestJSON *string,
	verifier *Verifier,
) (*ResolvedAsset, error) {
	if !jobIDHex32Rx.MatchString(jobID) {
		return nil, ErrMediaNotFound
	}
	m := mediaFilenameRx.FindStringSubmatch(filename)
	if m == nil {
		return nil, ErrMediaNotFound
	}
	digest := m[1]
	isPreview := m[2] == ".preview"
	ext := m[3]

	var (
		subDir       string
		contentType  string
		expectedSize int64 // 0 means check upper cap only (preview PNG)
		maxSize      int64
		matched      bool
	)

	if !isPreview && (ext == "png" || ext == "jpg" || ext == "webp") {
		if imageManifestJSON != nil && strings.TrimSpace(*imageManifestJSON) != "" {
			var man queue.ImageManifest
			if err := json.Unmarshal([]byte(*imageManifestJSON), &man); err == nil {
				for _, entry := range man.Entries {
					if strings.EqualFold(entry.Digest, digest) &&
						entry.ResolvedExtension() == ext &&
						entry.Size > 0 && entry.Size <= MaxImageFileBytes {
						subDir = "images"
						contentType = entry.ResolvedMimeType()
						expectedSize = int64(entry.Size)
						maxSize = MaxImageFileBytes
						matched = true
						break
					}
				}
			}
		}
	} else if isPreview && ext == "png" {
		if videoManifestJSON != nil && strings.TrimSpace(*videoManifestJSON) != "" {
			var man queue.VideoManifest
			if err := json.Unmarshal([]byte(*videoManifestJSON), &man); err == nil {
				for _, entry := range man.Entries {
					if entry.PreviewDigest != nil && strings.EqualFold(*entry.PreviewDigest, digest) {
						subDir = "videos"
						contentType = "image/png"
						expectedSize = 0
						maxSize = MaxPreviewFileBytes
						matched = true
						break
					}
				}
			}
		}
	} else if !isPreview && (ext == "mp4" || ext == "gif") {
		if videoManifestJSON != nil && strings.TrimSpace(*videoManifestJSON) != "" {
			var man queue.VideoManifest
			if err := json.Unmarshal([]byte(*videoManifestJSON), &man); err == nil {
				for _, entry := range man.Entries {
					if strings.EqualFold(entry.Digest, digest) &&
						strings.EqualFold(entry.FileExtension, ext) &&
						entry.Size > 0 && entry.Size <= MaxVideoFileBytes {
						subDir = "videos"
						if ext == "mp4" {
							contentType = "video/mp4"
						} else {
							contentType = "image/gif"
						}
						expectedSize = int64(entry.Size)
						maxSize = MaxVideoFileBytes
						matched = true
						break
					}
				}
			}
		}
	}

	if !matched {
		return nil, ErrMediaNotFound
	}

	// Open directories step-by-step via Openat with O_DIRECTORY|O_NOFOLLOW|O_CLOEXEC
	// and open leaf file with O_NOFOLLOW|O_NONBLOCK|O_CLOEXEC to eliminate TOCTOU symlink swaps
	// and FIFO/special-file blocking.
	baseDir := dataDir
	if resolved, err := filepath.EvalSymlinks(dataDir); err == nil && resolved != "" {
		baseDir = resolved
	}
	baseFD, err := unix.Open(baseDir, unix.O_RDONLY|unix.O_DIRECTORY|unix.O_CLOEXEC, 0)
	if err != nil {
		return nil, ErrMediaNotFound
	}
	defer unix.Close(baseFD)

	kindFD, err := unix.Openat(baseFD, subDir, unix.O_RDONLY|unix.O_DIRECTORY|unix.O_NOFOLLOW|unix.O_CLOEXEC, 0)
	if err != nil {
		return nil, ErrMediaNotFound
	}
	defer unix.Close(kindFD)

	jobFD, err := unix.Openat(kindFD, jobID, unix.O_RDONLY|unix.O_DIRECTORY|unix.O_NOFOLLOW|unix.O_CLOEXEC, 0)
	if err != nil {
		return nil, ErrMediaNotFound
	}
	defer unix.Close(jobFD)

	targetPath := filepath.Join(baseDir, subDir, jobID, filename)
	fd, err := unix.Openat(jobFD, filename, unix.O_RDONLY|unix.O_NOFOLLOW|unix.O_NONBLOCK|unix.O_CLOEXEC, 0)
	if err != nil {
		return nil, ErrMediaNotFound
	}
	f := os.NewFile(uintptr(fd), targetPath)
	closeOnErr := true
	defer func() {
		if closeOnErr {
			_ = f.Close()
		}
	}()

	info, err := f.Stat()
	if err != nil || !info.Mode().IsRegular() {
		return nil, ErrMediaNotFound
	}
	// Clear O_NONBLOCK now that fd is verified to be a regular file.
	if flags, fErr := unix.FcntlInt(uintptr(fd), unix.F_GETFL, 0); fErr == nil {
		_, _ = unix.FcntlInt(uintptr(fd), unix.F_SETFL, flags&^unix.O_NONBLOCK)
	}
	size := info.Size()
	if size <= 0 || size > maxSize {
		return nil, ErrMediaNotFound
	}
	if expectedSize > 0 && size != expectedSize {
		return nil, ErrMediaNotFound
	}

	// Verify content SHA-256 via streaming 64 KiB buffer (or cached inode fingerprint).
	var cacheKey verifiedHashKey
	hasStatT := false
	if st, ok := info.Sys().(*syscall.Stat_t); ok {
		hasStatT = true
		cacheKey = verifiedHashKey{
			path:        targetPath,
			dev:         uint64(st.Dev),
			ino:         st.Ino,
			size:        size,
			modTimeNano: info.ModTime().UnixNano(),
			digest:      strings.ToLower(digest),
		}
	}

	if !hasStatT || !verifier.has(cacheKey) {
		hasher := sha256.New()
		buf := make([]byte, 64*1024)
		if _, err := io.CopyBuffer(hasher, io.LimitReader(f, maxSize+1), buf); err != nil {
			return nil, ErrMediaNotFound
		}
		actualHex := hex.EncodeToString(hasher.Sum(nil))
		if subtle.ConstantTimeCompare([]byte(actualHex), []byte(strings.ToLower(digest))) != 1 {
			return nil, ErrMediaNotFound
		}
		if _, err := f.Seek(0, io.SeekStart); err != nil {
			return nil, ErrMediaNotFound
		}
		if hasStatT {
			verifier.put(cacheKey)
		}
	}

	closeOnErr = false
	return &ResolvedAsset{
		File:        f,
		Filename:    filename,
		ContentType: contentType,
		Size:        size,
		ModTime:     info.ModTime(),
		SHA256:      strings.ToLower(digest),
	}, nil
}

// ServeAsset streams a verified media file with native HTTP Range 206 support via http.ServeContent,
// strict Content-Type whitelist, and X-Content-Type-Options: nosniff.
func ServeAsset(w http.ResponseWriter, r *http.Request, jobID string, asset *ResolvedAsset) {
	w.Header().Set("Content-Type", asset.ContentType)
	w.Header().Set("X-Content-Type-Options", "nosniff")
	w.Header().Set("Content-Disposition", fmt.Sprintf(`inline; filename="%s"`, asset.Filename))
	w.Header().Set("Cache-Control", "private, no-store")
	w.Header().Set("X-Gemini-Job-Id", jobID)
	http.ServeContent(w, r, asset.Filename, asset.ModTime, asset.File)
}

// BuildSanitizedMediaList constructs gateway-safe relative media metadata for GET /v1/jobs/{job_id}.
// Never exposes host filesystem paths or exportPath.
func BuildSanitizedMediaList(dataDir, jobID string, imageManifestJSON, videoManifestJSON *string) []map[string]any {
	out := make([]map[string]any, 0)
	if !jobIDHex32Rx.MatchString(jobID) {
		return out
	}

	if imageManifestJSON != nil && strings.TrimSpace(*imageManifestJSON) != "" {
		var man queue.ImageManifest
		if err := json.Unmarshal([]byte(*imageManifestJSON), &man); err == nil {
			for idx, entry := range man.Entries {
				digest := strings.ToLower(entry.Digest)
				ext := entry.ResolvedExtension()
				fname := digest + "." + ext
				if !mediaFilenameRx.MatchString(fname) {
					continue
				}
				p := filepath.Join(dataDir, "images", jobID, fname)
				st, err := os.Lstat(p)
				if err != nil || !st.Mode().IsRegular() || st.Size() != int64(entry.Size) {
					continue
				}
				item := map[string]any{
					"id":           fmt.Sprintf("img_%d", idx+1),
					"type":         "image",
					"mime_type":    entry.ResolvedMimeType(),
					"width":        entry.Width,
					"height":       entry.Height,
					"bytes":        entry.Size,
					"sha256":       digest,
					"download_url": fmt.Sprintf("/v1/jobs/%s/media/%s", jobID, fname),
				}
				if entry.Quality != "" {
					item["quality"] = entry.Quality
				}
				if entry.ClipIndex != nil {
					item["clip_index"] = *entry.ClipIndex
				}
				if entry.ExportJobID != "" {
					item["export_job_id"] = entry.ExportJobID
				}
				out = append(out, item)
			}
		}
	}

	if videoManifestJSON != nil && strings.TrimSpace(*videoManifestJSON) != "" {
		var man queue.VideoManifest
		if err := json.Unmarshal([]byte(*videoManifestJSON), &man); err == nil {
			for idx, entry := range man.Entries {
				digest := strings.ToLower(entry.Digest)
				ext := strings.ToLower(entry.FileExtension)
				fname := digest + "." + ext
				if !mediaFilenameRx.MatchString(fname) {
					continue
				}
				p := filepath.Join(dataDir, "videos", jobID, fname)
				st, err := os.Lstat(p)
				if err != nil || !st.Mode().IsRegular() || st.Size() != int64(entry.Size) {
					continue
				}
				mimeType := "video/mp4"
				if ext == "gif" {
					mimeType = "image/gif"
				}
				item := map[string]any{
					"id":               fmt.Sprintf("vid_%d", idx+1),
					"type":             "video",
					"mime_type":        mimeType,
					"width":            entry.Width,
					"height":           entry.Height,
					"duration_seconds": entry.DurationSeconds,
					"fps":              entry.FPS,
					"has_audio":        entry.HasAudio,
					"bytes":            entry.Size,
					"sha256":           digest,
					"download_url":     fmt.Sprintf("/v1/jobs/%s/media/%s", jobID, fname),
				}
				if entry.Quality != "" {
					item["quality"] = entry.Quality
				}
				if entry.ClipIndex != nil {
					item["clip_index"] = *entry.ClipIndex
				}
				if entry.ExportJobID != "" {
					item["export_job_id"] = entry.ExportJobID
				}
				if entry.PreviewDigest != nil {
					pDigest := strings.ToLower(*entry.PreviewDigest)
					pName := pDigest + ".preview.png"
					if mediaFilenameRx.MatchString(pName) {
						pp := filepath.Join(dataDir, "videos", jobID, pName)
						if pst, err := os.Lstat(pp); err == nil && pst.Mode().IsRegular() && pst.Size() > 0 && pst.Size() <= MaxPreviewFileBytes {
							item["preview_sha256"] = pDigest
							item["preview_image_url"] = fmt.Sprintf("/v1/jobs/%s/media/%s", jobID, pName)
						}
					}
				}
				out = append(out, item)
			}
		}
	}

	return out
}
