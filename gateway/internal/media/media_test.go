package media

import (
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"errors"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"golang.org/x/sys/unix"

	"github.com/ginhoor/gemini-worker-mcp/gateway/internal/queue"
)

func makeValidPNG(extraLen int) []byte {
	hdr := []byte{0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x00, 0x00, 0x00, 0x0D}
	if extraLen <= 0 {
		return hdr
	}
	out := make([]byte, len(hdr)+extraLen)
	copy(out, hdr)
	return out
}

func makeValidJPEG() []byte {
	return []byte{0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x10, 'J', 'F', 'I', 'F', 0x00}
}

func makeValidWebP() []byte {
	return []byte{'R', 'I', 'F', 'F', 0x10, 0x00, 0x00, 0x00, 'W', 'E', 'B', 'P', 'V', 'P', '8', ' '}
}

func TestInlineImageMagicBytesSSRFAndSizeCaps(t *testing.T) {
	t.Parallel()

	// Valid PNG, JPEG, WebP succeed.
	pngURI := "data:image/png;base64," + base64.StdEncoding.EncodeToString(makeValidPNG(16))
	img, err := DecodeInlineImage(pngURI, false)
	if err != nil || img.MimeType != "image/png" || img.Ext != "png" {
		t.Fatalf("expected valid PNG, got img=%+v err=%v", img, err)
	}
	jpgURI := "data:image/jpeg;base64," + base64.StdEncoding.EncodeToString(makeValidJPEG())
	if img, err := DecodeInlineImage(jpgURI, false); err != nil || img.MimeType != "image/jpeg" {
		t.Fatalf("expected valid JPEG, got img=%+v err=%v", img, err)
	}
	webpURI := "data:image/webp;base64," + base64.StdEncoding.EncodeToString(makeValidWebP())
	if img, err := DecodeInlineImage(webpURI, false); err != nil || img.MimeType != "image/webp" {
		t.Fatalf("expected valid WebP, got img=%+v err=%v", img, err)
	}

	// Spoofed magic bytes (HTML disguised as data:image/png) rejected.
	spoofed := "data:image/png;base64," + base64.StdEncoding.EncodeToString([]byte("<html><script>alert(1)</script></html>"))
	if _, err := DecodeInlineImage(spoofed, false); !errors.Is(err, ErrInvalidImageFormat) {
		t.Fatalf("expected ErrInvalidImageFormat for spoofed PNG, got %v", err)
	}

	// Mismatched declared MIME (PNG header with JPEG bytes) rejected.
	mismatched := "data:image/png;base64," + base64.StdEncoding.EncodeToString(makeValidJPEG())
	if _, err := DecodeInlineImage(mismatched, false); !errors.Is(err, ErrInvalidImageFormat) {
		t.Fatalf("expected ErrInvalidImageFormat for MIME mismatch, got %v", err)
	}

	// file://, absolute path, ~/path rejected with ErrForbiddenLocalPath.
	for _, bad := range []string{"file:///etc/passwd", "/etc/hosts", "~/secret.png"} {
		if _, err := DecodeInlineImage(bad, true); !errors.Is(err, ErrForbiddenLocalPath) {
			t.Fatalf("expected ErrForbiddenLocalPath for %q, got %v", bad, err)
		}
	}

	// http://, https://, internal metadata URLs rejected with ErrSSRFBlocked.
	for _, bad := range []string{"http://169.254.169.254/latest/meta-data/", "https://example.com/a.png", "http://127.0.0.1:8765/health"} {
		if _, err := DecodeInlineImage(bad, true); !errors.Is(err, ErrSSRFBlocked) {
			t.Fatalf("expected ErrSSRFBlocked for %q, got %v", bad, err)
		}
	}

	// Single image > 8 MiB rejected.
	over8 := "data:image/png;base64," + base64.StdEncoding.EncodeToString(makeValidPNG(MaxSingleRefImageBytes+1))
	if _, err := DecodeInlineImage(over8, false); !errors.Is(err, ErrImageTooLarge) {
		t.Fatalf("expected ErrImageTooLarge for >8MiB single image, got %v", err)
	}

	// Total across 3 images > 16 MiB rejected (each 6 MiB -> 18 MiB total).
	sixMiB := "data:image/png;base64," + base64.StdEncoding.EncodeToString(makeValidPNG(6*1024*1024))
	batch := []struct {
		Raw            string
		AllowRawBase64 bool
	}{
		{Raw: sixMiB}, {Raw: sixMiB}, {Raw: sixMiB},
	}
	if _, err := DecodeInlineImageBatch(batch); !errors.Is(err, ErrImageTooLarge) {
		t.Fatalf("expected ErrImageTooLarge for >16MiB total batch, got %v", err)
	}
}

func TestStagingSandboxPermissionsAndCleanup(t *testing.T) {
	t.Parallel()

	dir := t.TempDir()
	jobID := "0123456789abcdef0123456789abcdef"
	img := DecodedImage{Bytes: makeValidPNG(32), MimeType: "image/png", Ext: "png"}

	paths, cleanup, err := StageReferenceImages(dir, jobID, []DecodedImage{img})
	if err != nil {
		t.Fatalf("StageReferenceImages: %v", err)
	}
	if len(paths) != 1 {
		t.Fatalf("expected 1 staged path, got %d", len(paths))
	}

	fileInfo, err := os.Stat(paths[0])
	if err != nil {
		t.Fatalf("stat staged file: %v", err)
	}
	if perm := fileInfo.Mode().Perm(); perm != 0o600 {
		t.Fatalf("expected staged file perm 0600, got %04o", perm)
	}
	dirInfo, err := os.Stat(filepath.Dir(paths[0]))
	if err != nil {
		t.Fatalf("stat staging dir: %v", err)
	}
	if perm := dirInfo.Mode().Perm(); perm != 0o700 {
		t.Fatalf("expected staging dir perm 0700, got %04o", perm)
	}

	cleanup()
	if _, err := os.Stat(filepath.Dir(paths[0])); !os.IsNotExist(err) {
		t.Fatalf("expected staging dir removed on cleanup, stat err=%v", err)
	}

	// Verify SweepStaleStaging TOCTOU grace-period semantics:
	//   1) Missing from DB & freshly staged (< orphanGrace) -> MUST NOT be deleted.
	//   2) Missing from DB & older than orphanGrace -> deleted as orphan.
	//   3) Present in DB & terminal -> immediately deleted even if freshly staged.
	//   4) Present in DB & busy -> kept intact.
	freshMissingID := "11111111111111111111111111111111"
	oldOrphanID := "22222222222222222222222222222222"
	terminalID := "33333333333333333333333333333333"
	busyID := "44444444444444444444444444444444"

	freshPaths, _, err := StageReferenceImages(dir, freshMissingID, []DecodedImage{img})
	if err != nil {
		t.Fatalf("stage freshMissing: %v", err)
	}
	oldPaths, _, err := StageReferenceImages(dir, oldOrphanID, []DecodedImage{img})
	if err != nil {
		t.Fatalf("stage oldOrphan: %v", err)
	}
	oldTime := time.Now().Add(-2 * time.Minute)
	if err := os.Chtimes(filepath.Dir(oldPaths[0]), oldTime, oldTime); err != nil {
		t.Fatalf("chtimes oldOrphan: %v", err)
	}
	termPaths, _, err := StageReferenceImages(dir, terminalID, []DecodedImage{img})
	if err != nil {
		t.Fatalf("stage terminal: %v", err)
	}
	busyPaths, _, err := StageReferenceImages(dir, busyID, []DecodedImage{img})
	if err != nil {
		t.Fatalf("stage busy: %v", err)
	}

	removed := SweepStaleStaging(context.Background(), dir, func(_ context.Context, id string) (StagingJobStatus, error) {
		switch id {
		case terminalID:
			return StagingJobTerminal, nil
		case busyID:
			return StagingJobBusy, nil
		default:
			return StagingJobMissing, nil
		}
	}, time.Hour, 60*time.Second)

	if removed != 2 {
		t.Fatalf("expected sweep to remove 2 dirs (oldOrphan + terminal), got %d", removed)
	}
	if _, err := os.Stat(freshPaths[0]); err != nil {
		t.Fatalf("TOCTOU regression: freshly staged un-inserted dir was deleted: %v", err)
	}
	if _, err := os.Stat(busyPaths[0]); err != nil {
		t.Fatalf("busy job staging dir was unexpectedly deleted: %v", err)
	}
	if _, err := os.Stat(oldPaths[0]); !os.IsNotExist(err) {
		t.Fatalf("expected orphan dir past grace period to be removed")
	}
	if _, err := os.Stat(termPaths[0]); !os.IsNotExist(err) {
		t.Fatalf("expected terminal job dir to be removed immediately")
	}
}

func TestMediaWhitelistTraversalSymlinkAndRange206Streaming(t *testing.T) {
	t.Parallel()

	dir := t.TempDir()
	jobID := "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
	videoDir := filepath.Join(dir, "videos", jobID)
	if err := os.MkdirAll(videoDir, 0o700); err != nil {
		t.Fatalf("mkdir video dir: %v", err)
	}

	// Create a 2 MiB deterministic pseudo-MP4 payload.
	payload := make([]byte, 2*1024*1024)
	copy(payload[4:8], "ftyp")
	for i := 8; i < len(payload); i++ {
		payload[i] = byte(i % 251)
	}
	sum := sha256.Sum256(payload)
	vidDigest := hex.EncodeToString(sum[:])
	vidName := vidDigest + ".mp4"
	if err := os.WriteFile(filepath.Join(videoDir, vidName), payload, 0o600); err != nil {
		t.Fatalf("write video: %v", err)
	}

	// Create a preview PNG and an unlisted rogue file with a valid 64-hex name.
	previewBytes := makeValidPNG(64)
	pSum := sha256.Sum256(previewBytes)
	pDigest := hex.EncodeToString(pSum[:])
	pName := pDigest + ".preview.png"
	if err := os.WriteFile(filepath.Join(videoDir, pName), previewBytes, 0o600); err != nil {
		t.Fatalf("write preview: %v", err)
	}

	unlistedBytes := []byte("secret unlisted content")
	uSum := sha256.Sum256(unlistedBytes)
	uName := hex.EncodeToString(uSum[:]) + ".mp4"
	if err := os.WriteFile(filepath.Join(videoDir, uName), unlistedBytes, 0o600); err != nil {
		t.Fatalf("write unlisted: %v", err)
	}

	// Create a symlink escape target pointing outside videoDir.
	outsideFile := filepath.Join(dir, "outside-secret.txt")
	if err := os.WriteFile(outsideFile, []byte("OUTSIDE_SECRET"), 0o600); err != nil {
		t.Fatalf("write outside file: %v", err)
	}
	sSum := sha256.Sum256([]byte("OUTSIDE_SECRET"))
	symDigest := hex.EncodeToString(sSum[:])
	symName := symDigest + ".mp4"
	if err := os.Symlink(outsideFile, filepath.Join(videoDir, symName)); err != nil {
		t.Fatalf("symlink: %v", err)
	}

	manifestObj := queue.VideoManifest{
		Entries: []queue.VideoManifestEntry{
			{
				Digest:          vidDigest,
				FileExtension:   "mp4",
				MimeType:        "video/mp4",
				Width:           1280,
				Height:          720,
				DurationSeconds: 8.0,
				FPS:             24.0,
				HasAudio:        true,
				Size:            len(payload),
				PreviewDigest:   &pDigest,
			},
			// Even if somehow registered in manifest, symlink leaf MUST be blocked by O_NOFOLLOW!
			{
				Digest:        symDigest,
				FileExtension: "mp4",
				MimeType:      "video/mp4",
				Size:          len("OUTSIDE_SECRET"),
			},
		},
	}
	manBytes, _ := json.Marshal(manifestObj)
	manStr := string(manBytes)
	verifier := NewVerifier()

	// 1. Path traversal / bad names rejected.
	for _, bad := range []string{"../queue.sqlite", "..%2Fqueue.sqlite", "foo.mp4", uName, symName} {
		if _, err := OpenWhitelistedAsset(dir, jobID, bad, nil, &manStr, verifier); !errors.Is(err, ErrMediaNotFound) {
			t.Fatalf("expected ErrMediaNotFound for %q, got %v", bad, err)
		}
	}

	// 2. Valid Range 206 single range (bytes=0-65535).
	asset, err := OpenWhitelistedAsset(dir, jobID, vidName, nil, &manStr, verifier)
	if err != nil {
		t.Fatalf("OpenWhitelistedAsset video: %v", err)
	}
	req := httptest.NewRequest(http.MethodGet, "/v1/jobs/"+jobID+"/media/"+vidName, nil)
	req.Header.Set("Range", "bytes=0-65535")
	rec := httptest.NewRecorder()
	ServeAsset(rec, req, jobID, asset)
	_ = asset.Close()

	if rec.Code != http.StatusPartialContent {
		t.Fatalf("expected 206 Partial Content, got %d", rec.Code)
	}
	if rec.Header().Get("Content-Type") != "video/mp4" {
		t.Fatalf("unexpected Content-Type: %q", rec.Header().Get("Content-Type"))
	}
	if rec.Header().Get("X-Content-Type-Options") != "nosniff" {
		t.Fatalf("missing nosniff header")
	}
	if !strings.HasPrefix(rec.Header().Get("Content-Range"), "bytes 0-65535/2097152") {
		t.Fatalf("unexpected Content-Range: %q", rec.Header().Get("Content-Range"))
	}
	if !bytes.Equal(rec.Body.Bytes(), payload[:65536]) {
		t.Fatal("range body bytes mismatch")
	}

	// 3. Suffix range (bytes=-1024).
	asset2, err := OpenWhitelistedAsset(dir, jobID, vidName, nil, &manStr, verifier)
	if err != nil {
		t.Fatalf("OpenWhitelistedAsset suffix: %v", err)
	}
	req2 := httptest.NewRequest(http.MethodGet, "/v1/jobs/"+jobID+"/media/"+vidName, nil)
	req2.Header.Set("Range", "bytes=-1024")
	rec2 := httptest.NewRecorder()
	ServeAsset(rec2, req2, jobID, asset2)
	_ = asset2.Close()

	if rec2.Code != http.StatusPartialContent {
		t.Fatalf("expected 206 for suffix range, got %d", rec2.Code)
	}
	if !bytes.Equal(rec2.Body.Bytes(), payload[len(payload)-1024:]) {
		t.Fatal("suffix range body bytes mismatch")
	}

	// 4. Out-of-bounds range -> 416 Range Not Satisfiable.
	asset3, err := OpenWhitelistedAsset(dir, jobID, vidName, nil, &manStr, verifier)
	if err != nil {
		t.Fatalf("OpenWhitelistedAsset 416: %v", err)
	}
	req3 := httptest.NewRequest(http.MethodGet, "/v1/jobs/"+jobID+"/media/"+vidName, nil)
	req3.Header.Set("Range", "bytes=99999999-")
	rec3 := httptest.NewRecorder()
	ServeAsset(rec3, req3, jobID, asset3)
	_ = asset3.Close()

	if rec3.Code != http.StatusRequestedRangeNotSatisfiable {
		t.Fatalf("expected 416 Range Not Satisfiable, got %d", rec3.Code)
	}

	// 5. Preview PNG works with image/png.
	pAsset, err := OpenWhitelistedAsset(dir, jobID, pName, nil, &manStr, verifier)
	if err != nil {
		t.Fatalf("OpenWhitelistedAsset preview: %v", err)
	}
	req4 := httptest.NewRequest(http.MethodGet, "/v1/jobs/"+jobID+"/media/"+pName, nil)
	rec4 := httptest.NewRecorder()
	ServeAsset(rec4, req4, jobID, pAsset)
	_ = pAsset.Close()
	if rec4.Code != http.StatusOK || rec4.Header().Get("Content-Type") != "image/png" {
		t.Fatalf("expected 200 image/png for preview, got %d %q", rec4.Code, rec4.Header().Get("Content-Type"))
	}
}

func TestOpenWhitelistedAssetBlocksSymlinkDirectoriesAndFIFO(t *testing.T) {
	t.Parallel()

	verifier := NewVerifier()
	pngBytes := makeValidPNG(16)
	sum := sha256.Sum256(pngBytes)
	digest := hex.EncodeToString(sum[:])
	fname := digest + ".png"
	manBytes, _ := json.Marshal(queue.ImageManifest{
		Entries: []queue.ImageManifestEntry{{Digest: digest, Width: 10, Height: 10, Size: len(pngBytes)}},
	})
	manStr := string(manBytes)
	jobID := "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"

	// 1. Symlinked job directory (<dataDir>/images/<jobID> -> outside) MUST fail Openat O_NOFOLLOW.
	dir1 := t.TempDir()
	outsideDir := filepath.Join(dir1, "outside")
	if err := os.MkdirAll(outsideDir, 0o700); err != nil {
		t.Fatalf("mkdir outside: %v", err)
	}
	if err := os.WriteFile(filepath.Join(outsideDir, fname), pngBytes, 0o600); err != nil {
		t.Fatalf("write outside png: %v", err)
	}
	if err := os.MkdirAll(filepath.Join(dir1, "images"), 0o700); err != nil {
		t.Fatalf("mkdir images: %v", err)
	}
	if err := os.Symlink(outsideDir, filepath.Join(dir1, "images", jobID)); err != nil {
		t.Fatalf("symlink job dir: %v", err)
	}
	if _, err := OpenWhitelistedAsset(dir1, jobID, fname, &manStr, nil, verifier); !errors.Is(err, ErrMediaNotFound) {
		t.Fatalf("expected ErrMediaNotFound for symlinked job directory, got %v", err)
	}

	// 2. Symlinked kind directory (<dataDir>/images -> outside) MUST fail Openat O_NOFOLLOW.
	dir2 := t.TempDir()
	outsideKind := filepath.Join(dir2, "outside-kind")
	if err := os.MkdirAll(filepath.Join(outsideKind, jobID), 0o700); err != nil {
		t.Fatalf("mkdir outsideKind: %v", err)
	}
	if err := os.WriteFile(filepath.Join(outsideKind, jobID, fname), pngBytes, 0o600); err != nil {
		t.Fatalf("write outsideKind png: %v", err)
	}
	if err := os.Symlink(outsideKind, filepath.Join(dir2, "images")); err != nil {
		t.Fatalf("symlink images dir: %v", err)
	}
	if _, err := OpenWhitelistedAsset(dir2, jobID, fname, &manStr, nil, verifier); !errors.Is(err, ErrMediaNotFound) {
		t.Fatalf("expected ErrMediaNotFound for symlinked images directory, got %v", err)
	}

	// 3. Named FIFO placed at whitelisted filename MUST return immediately (O_NONBLOCK) with ErrMediaNotFound.
	dir3 := t.TempDir()
	fifoDir := filepath.Join(dir3, "images", jobID)
	if err := os.MkdirAll(fifoDir, 0o700); err != nil {
		t.Fatalf("mkdir fifoDir: %v", err)
	}
	fifoPath := filepath.Join(fifoDir, fname)
	if err := unix.Mkfifo(fifoPath, 0o600); err != nil {
		t.Fatalf("mkfifo: %v", err)
	}
	done := make(chan error, 1)
	go func() {
		_, err := OpenWhitelistedAsset(dir3, jobID, fname, &manStr, nil, verifier)
		done <- err
	}()
	select {
	case err := <-done:
		if !errors.Is(err, ErrMediaNotFound) {
			t.Fatalf("expected ErrMediaNotFound for FIFO file, got %v", err)
		}
	case <-time.After(2 * time.Second):
		t.Fatal("OpenWhitelistedAsset blocked on FIFO (missing O_NONBLOCK!)")
	}
}

func TestStagingRelativeDataDirAndIngestRootContainment(t *testing.T) {
	t.Parallel()

	// 1. StageReferenceImages must ALWAYS return absolute paths even if dataDir is relative.
	wd, err := os.Getwd()
	if err != nil {
		t.Fatalf("getwd: %v", err)
	}
	tmpAbs := t.TempDir()
	relDataDir, err := filepath.Rel(wd, tmpAbs)
	if err != nil || filepath.IsAbs(relDataDir) {
		t.Fatalf("expected relative path from wd, got %q err=%v", relDataDir, err)
	}
	img := DecodedImage{Bytes: makeValidPNG(16), MimeType: "image/png", Ext: "png"}
	stagedPaths, cleanup, err := StageReferenceImages(relDataDir, "cccccccccccccccccccccccccccccccc", []DecodedImage{img})
	if err != nil {
		t.Fatalf("StageReferenceImages relative dataDir: %v", err)
	}
	defer cleanup()
	if len(stagedPaths) != 1 || !filepath.IsAbs(stagedPaths[0]) {
		t.Fatalf("expected absolute staged path for relative dataDir, got %v", stagedPaths)
	}

	// 2. IngestImageFile / IngestVideoFile must reject relative paths, outside-root paths, and symlinks.
	dataDir := t.TempDir()
	flowRoot := t.TempDir()
	outsideRoot := t.TempDir()
	jobID := "dddddddddddddddddddddddddddddddd"

	insidePNG := filepath.Join(flowRoot, "dl", "ok.png")
	_ = os.MkdirAll(filepath.Dir(insidePNG), 0o700)
	_ = os.WriteFile(insidePNG, makeValidPNG(32), 0o600)

	outsidePNG := filepath.Join(outsideRoot, "escape.png")
	_ = os.WriteFile(outsidePNG, makeValidPNG(32), 0o600)

	symInsidePNG := filepath.Join(flowRoot, "dl", "sym.png")
	_ = os.Symlink(outsidePNG, symInsidePNG)

	relInsidePNG, _ := filepath.Rel(wd, insidePNG)
	if _, _, err := IngestImageFile(dataDir, jobID, relInsidePNG, IngestImageMeta{AllowedRoot: flowRoot}); err == nil {
		t.Fatal("expected relative source path to be rejected by IngestImageFile")
	}
	if _, _, err := IngestImageFile(dataDir, jobID, outsidePNG, IngestImageMeta{AllowedRoot: flowRoot}); err == nil {
		t.Fatal("expected source path outside AllowedRoot to be rejected by IngestImageFile")
	}
	if _, _, err := IngestImageFile(dataDir, jobID, symInsidePNG, IngestImageMeta{AllowedRoot: flowRoot}); err == nil {
		t.Fatal("expected symlink source inside AllowedRoot to be rejected by IngestImageFile")
	}
	if entry, fname, err := IngestImageFile(dataDir, jobID, insidePNG, IngestImageMeta{AllowedRoot: flowRoot}); err != nil || entry.Digest == "" || !strings.HasSuffix(fname, ".png") {
		t.Fatalf("expected valid regular file inside AllowedRoot to ingest cleanly, got entry=%+v fname=%q err=%v", entry, fname, err)
	}

	// Same containment check for video ingest.
	outsideMP4 := filepath.Join(outsideRoot, "escape.mp4")
	mp4Buf := make([]byte, 64)
	copy(mp4Buf[4:8], "ftyp")
	_ = os.WriteFile(outsideMP4, mp4Buf, 0o600)
	if _, _, err := IngestVideoFile(dataDir, jobID, outsideMP4, IngestVideoMeta{AllowedRoot: flowRoot}); err == nil {
		t.Fatal("expected outside-root video source to be rejected by IngestVideoFile")
	}
}
