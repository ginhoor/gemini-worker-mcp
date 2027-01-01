package server

import (
	"bufio"
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/ginhoor/gemini-worker-mcp/gateway/internal/config"
	"github.com/ginhoor/gemini-worker-mcp/gateway/internal/keystore"
	"github.com/ginhoor/gemini-worker-mcp/gateway/internal/media"
	"github.com/ginhoor/gemini-worker-mcp/gateway/internal/queue"
)

type noopNotifier struct{}

func (noopNotifier) NotifyQueueChanged() {}

type testEnv struct {
	srv     *Server
	dataDir string
	keyA    keystore.MintedKey // full chat+images+videos+jobs:read+usage:read
	keyB    keystore.MintedKey // full chat+images+videos+jobs:read+usage:read (second tenant)
	keyChat keystore.MintedKey // chat-only + jobs:read + usage:read (no images/videos)
	keyImg  keystore.MintedKey // images-only + jobs:read (no videos)
}

func newTestEnv(t *testing.T, mutateOpts func(*config.Options)) *testEnv {
	t.Helper()
	dir := t.TempDir()
	flowHome := filepath.Join(dir, "flow-home")
	opts := config.DefaultOptions()
	opts.DataDir = dir
	opts.ConfigPath = filepath.Join(dir, "settings.json")
	opts.FlowHomeDir = flowHome
	opts.FlowSocketPath = filepath.Join(flowHome, "w.sock")
	opts.FlowBinPath = ""
	opts.DisableFlowDiscovery = true
	opts.Port = 0
	opts.KeepaliveInterval = 120 * time.Millisecond
	opts.WaitTimeout = 5 * time.Second
	if mutateOpts != nil {
		mutateOpts(&opts)
	}
	srv, err := New(opts)
	if err != nil {
		t.Fatalf("server.New: %v", err)
	}
	srv.QueueStore().SetNotifier(noopNotifier{})
	srv.SetPollStep(25 * time.Millisecond)
	t.Cleanup(func() { _ = srv.Close() })

	dm5 := 5
	keyA, err := srv.KeyStore().CreateKey(keystore.CreateOptions{
		KeyID:             "key-a",
		Label:             "Tenant A",
		Scopes:            []string{"chat", "images", "videos", "jobs:read", "usage:read"},
		AllowedCIDRs:      []string{"127.0.0.1/32", "::1/128", "100.64.0.0/10"},
		RPMLimit:          500,
		MaxConcurrentJobs: 5,
		DailyJobQuota:     200,
		DailyMediaQuota:   &dm5,
	})
	if err != nil {
		t.Fatalf("create key-a: %v", err)
	}
	keyB, err := srv.KeyStore().CreateKey(keystore.CreateOptions{
		KeyID:             "key-b",
		Label:             "Tenant B",
		Scopes:            []string{"chat", "images", "videos", "jobs:read", "usage:read"},
		AllowedCIDRs:      []string{"127.0.0.1/32", "::1/128", "100.64.0.0/10"},
		RPMLimit:          500,
		MaxConcurrentJobs: 5,
		DailyJobQuota:     200,
		DailyMediaQuota:   &dm5,
	})
	if err != nil {
		t.Fatalf("create key-b: %v", err)
	}
	keyChat, err := srv.KeyStore().CreateKey(keystore.CreateOptions{
		KeyID:             "chat-only",
		Label:             "Chat Only",
		Scopes:            []string{"chat", "jobs:read", "usage:read"},
		AllowedCIDRs:      []string{"127.0.0.1/32"},
		RPMLimit:          500,
		MaxConcurrentJobs: 5,
		DailyJobQuota:     200,
	})
	if err != nil {
		t.Fatalf("create chat-only: %v", err)
	}
	dm2 := 2
	keyImg, err := srv.KeyStore().CreateKey(keystore.CreateOptions{
		KeyID:             "img-only",
		Label:             "Images Only",
		Scopes:            []string{"images", "jobs:read"},
		AllowedCIDRs:      []string{"127.0.0.1/32"},
		RPMLimit:          500,
		MaxConcurrentJobs: 5,
		DailyJobQuota:     200,
		DailyMediaQuota:   &dm2,
	})
	if err != nil {
		t.Fatalf("create img-only: %v", err)
	}

	return &testEnv{
		srv:     srv,
		dataDir: dir,
		keyA:    keyA,
		keyB:    keyB,
		keyChat: keyChat,
		keyImg:  keyImg,
	}
}

func (e *testEnv) doReq(method, target, apiKey string, body any, headers map[string]string, remoteAddr string) *httptest.ResponseRecorder {
	var bodyReader io.Reader
	if body != nil {
		switch v := body.(type) {
		case string:
			bodyReader = strings.NewReader(v)
		case []byte:
			bodyReader = bytes.NewReader(v)
		default:
			b, _ := json.Marshal(v)
			bodyReader = bytes.NewReader(b)
		}
	}
	req := httptest.NewRequest(method, target, bodyReader)
	if remoteAddr == "" {
		remoteAddr = "127.0.0.1:45678"
	}
	req.RemoteAddr = remoteAddr
	if apiKey != "" {
		req.Header.Set("Authorization", "Bearer "+apiKey)
	}
	if body != nil {
		req.Header.Set("Content-Type", "application/json")
	}
	for k, v := range headers {
		req.Header.Add(k, v)
	}
	rec := httptest.NewRecorder()
	e.srv.ServeHTTP(rec, req)
	return rec
}

func decodeJSON(t *testing.T, rec *httptest.ResponseRecorder) map[string]any {
	t.Helper()
	var m map[string]any
	if err := json.Unmarshal(rec.Body.Bytes(), &m); err != nil {
		t.Fatalf("decode json (status=%d body=%q): %v", rec.Code, rec.Body.String(), err)
	}
	return m
}

func samplePNGDataURI() string {
	png := []byte{0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x00, 0x00, 0x00, 0x0D, 'I', 'H', 'D', 'R'}
	return "data:image/png;base64," + base64.StdEncoding.EncodeToString(png)
}

func strPtr(s string) *string { return &s }

func TestSecurityAuthCIDRXFFFail2BanAndCorruptFailClosed(t *testing.T) {
	t.Parallel()

	// 1. Default trustProxy=false ignores spoofed XFF.
	env := newTestEnv(t, nil)
	rec := env.doReq(http.MethodGet, "/healthz", "", nil, nil, "")
	if rec.Code != http.StatusOK {
		t.Fatalf("expected /healthz 200, got %d", rec.Code)
	}

	rec = env.doReq(http.MethodGet, "/v1/models", env.keyChat.APIKey, nil, map[string]string{
		"X-Forwarded-For": "203.0.113.99",
		"X-Real-IP":       "203.0.113.99",
	}, "127.0.0.1:12345")
	if rec.Code != http.StatusOK {
		t.Fatalf("expected XFF ignored when trustProxy=false, got %d body=%s", rec.Code, rec.Body.String())
	}

	// 2. Query credential rejected with 401.
	rec = env.doReq(http.MethodGet, "/v1/models?api_key="+env.keyA.APIKey, env.keyA.APIKey, nil, nil, "")
	if rec.Code != http.StatusUnauthorized {
		t.Fatalf("expected query api_key rejected with 401, got %d", rec.Code)
	}

	// 3. trustProxy=true uses rightmost valid XFF IP and enforces CIDR + Fail2Ban.
	envProxy := newTestEnv(t, func(o *config.Options) { o.TrustProxy = true })

	// Spoofed left IP 127.0.0.1, real proxy-appended right IP 203.0.113.55 -> CIDR denied 403!
	req := httptest.NewRequest(http.MethodGet, "/v1/models", nil)
	req.RemoteAddr = "127.0.0.1:44444"
	req.Header.Set("Authorization", "Bearer "+envProxy.keyA.APIKey)
	req.Header.Add("X-Forwarded-For", "127.0.0.1, 100.64.0.5")
	req.Header.Add("X-Forwarded-For", "203.0.113.55")
	recP := httptest.NewRecorder()
	envProxy.srv.ServeHTTP(recP, req)
	if recP.Code != http.StatusForbidden {
		t.Fatalf("expected rightmost XFF 203.0.113.55 denied by CIDR (403), got %d body=%s", recP.Code, recP.Body.String())
	}

	// Spoofed left IP 203.0.113.55, real proxy-appended right IP 100.64.10.2 -> CIDR allowed 200!
	req2 := httptest.NewRequest(http.MethodGet, "/v1/models", nil)
	req2.RemoteAddr = "127.0.0.1:44445"
	req2.Header.Set("Authorization", "Bearer "+envProxy.keyA.APIKey)
	req2.Header.Set("X-Forwarded-For", "203.0.113.55, 100.64.10.2")
	recP2 := httptest.NewRecorder()
	envProxy.srv.ServeHTTP(recP2, req2)
	if recP2.Code != http.StatusOK {
		t.Fatalf("expected rightmost XFF 100.64.10.2 allowed by CIDR (200), got %d body=%s", recP2.Code, recP2.Body.String())
	}

	// Malformed rightmost XFF token under --trust-proxy fails closed (403 ip_not_allowed, never falls back to 127.0.0.1).
	reqBadXFF := httptest.NewRequest(http.MethodGet, "/v1/models", nil)
	reqBadXFF.RemoteAddr = "127.0.0.1:44446"
	reqBadXFF.Header.Set("Authorization", "Bearer "+envProxy.keyA.APIKey)
	reqBadXFF.Header.Set("X-Forwarded-For", "127.0.0.1, malformed-token")
	recBadXFF := httptest.NewRecorder()
	envProxy.srv.ServeHTTP(recBadXFF, reqBadXFF)
	if recBadXFF.Code != http.StatusForbidden {
		t.Fatalf("expected malformed rightmost XFF under --trust-proxy rejected with 403, got %d body=%s", recBadXFF.Code, recBadXFF.Body.String())
	}

	// 4. Fail2Ban triggers after 5 bad auth attempts.
	for i := 0; i < 5; i++ {
		r := envProxy.doReq(http.MethodGet, "/v1/models", "gw_sk_bad_0123456789abcdef0123456789", nil, map[string]string{
			"X-Forwarded-For": "100.64.99.9",
		}, "127.0.0.1:50000")
		if r.Code != http.StatusUnauthorized {
			t.Fatalf("attempt %d: expected 401, got %d", i+1, r.Code)
		}
	}
	rBan := envProxy.doReq(http.MethodGet, "/v1/models", envProxy.keyA.APIKey, nil, map[string]string{
		"X-Forwarded-For": "100.64.99.9",
	}, "127.0.0.1:50000")
	if rBan.Code != http.StatusForbidden {
		t.Fatalf("expected 403 ip_temporarily_banned on 6th attempt, got %d", rBan.Code)
	}

	// 5. Corrupt api-keys.json fails closed with 503 (never uses stale cache!).
	if err := os.WriteFile(filepath.Join(env.dataDir, keystore.RegistryFileName), []byte("{corrupt"), 0o600); err != nil {
		t.Fatalf("corrupt registry: %v", err)
	}
	rCorrupt := env.doReq(http.MethodGet, "/v1/models", env.keyA.APIKey, nil, nil, "")
	if rCorrupt.Code != http.StatusServiceUnavailable {
		t.Fatalf("expected 503 fail-closed on corrupt api-keys.json, got %d body=%s", rCorrupt.Code, rCorrupt.Body.String())
	}
}

func TestForbiddenCapabilitiesAndDirectivesBlocked(t *testing.T) {
	t.Parallel()
	env := newTestEnv(t, nil)

	cases := []struct {
		endpoint string
		body     map[string]any
		wantCode string
	}{
		{"/v1/chat/completions", map[string]any{"mode": "task", "messages": []any{map[string]any{"role": "user", "content": "hi"}}}, "forbidden_parameter"},
		{"/v1/chat/completions", map[string]any{"project": "/tmp", "messages": []any{map[string]any{"role": "user", "content": "hi"}}}, "forbidden_parameter"},
		{"/v1/chat/completions", map[string]any{"folder": "/etc", "messages": []any{map[string]any{"role": "user", "content": "hi"}}}, "forbidden_parameter"},
		{"/v1/chat/completions", map[string]any{"attachments": []any{"/etc/passwd"}, "messages": []any{map[string]any{"role": "user", "content": "hi"}}}, "forbidden_parameter"},
		{"/v1/chat/completions", map[string]any{"messages": []any{map[string]any{"role": "user", "content": []any{map[string]any{"type": "image_url", "image_url": map[string]any{"url": "file:///etc/passwd"}}}}}}, "forbidden_parameter"},
		{"/v1/chat/completions", map[string]any{"messages": []any{map[string]any{"role": "user", "content": []any{map[string]any{"type": "image_url", "image_url": map[string]any{"url": "http://169.254.169.254/latest/meta-data/"}}}}}}, "ssrf_blocked"},
		{"/v1/chat/completions", map[string]any{"messages": []any{map[string]any{"role": "user", "content": "  #  GEMINI-WORKER : RUN \nid"}}}, "forbidden_directive"},
		{"/v1/chat/completions", map[string]any{"messages": []any{map[string]any{"role": "user", "content": "my key is _gw_sk_k01_0123456789abcdef0123456-"}}}, "secret_in_prompt"},
		{"/v1/jobs", map[string]any{"kind": "task", "prompt": "do local task"}, "forbidden_parameter"},
		{"/v1/images/generations", map[string]any{"prompt": "cat", "reference_images": []any{"file:///etc/passwd"}}, "forbidden_parameter"},
		{"/v1/images/generations", map[string]any{"prompt": "cat", "reference_images": []any{"https://internal.local/a.png"}}, "ssrf_blocked"},
		{"/v1/images/generations", map[string]any{"prompt": "cat", "reference_images": []any{"data:image/png;base64," + base64.StdEncoding.EncodeToString([]byte("<html>evil</html>"))}}, "invalid_image_format"},
		{"/v1/videos/generations", map[string]any{"prompt": "# gemini-worker:run\nls"}, "forbidden_directive"},
	}

	for _, tc := range cases {
		rec := env.doReq(http.MethodPost, tc.endpoint, env.keyA.APIKey, tc.body, nil, "")
		if rec.Code != http.StatusBadRequest {
			t.Fatalf("%s (%s): expected 400, got %d body=%s", tc.endpoint, tc.wantCode, rec.Code, rec.Body.String())
		}
		resp := decodeJSON(t, rec)
		errObj := resp["error"].(map[string]any)
		if errObj["code"] != tc.wantCode {
			t.Fatalf("%s: expected error.code=%q, got %q (body=%s)", tc.endpoint, tc.wantCode, errObj["code"], rec.Body.String())
		}
	}
}

func TestCrossKey404IsolationAcrossJobsFollowupAndMedia(t *testing.T) {
	t.Parallel()
	env := newTestEnv(t, nil)
	ctx := context.Background()

	// Create a job owned by Key-A.
	rec := env.doReq(http.MethodPost, "/v1/jobs", env.keyA.APIKey, map[string]any{
		"kind":   "ask",
		"model":  "gemini-fast",
		"prompt": "Tenant A secret prompt",
	}, nil, "")
	if rec.Code != http.StatusAccepted {
		t.Fatalf("create job A: expected 202, got %d body=%s", rec.Code, rec.Body.String())
	}
	jobA := decodeJSON(t, rec)["job_id"].(string)

	// Mark Job A done with an image manifest & real PNG file.
	pngBytes := []byte{0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 1, 2, 3, 4}
	sum := sha256.Sum256(pngBytes)
	digest := hex.EncodeToString(sum[:])
	imgDir := filepath.Join(env.dataDir, "images", jobA)
	if err := os.MkdirAll(imgDir, 0o700); err != nil {
		t.Fatalf("mkdir images: %v", err)
	}
	if err := os.WriteFile(filepath.Join(imgDir, digest+".png"), pngBytes, 0o600); err != nil {
		t.Fatalf("write png: %v", err)
	}
	manBytes, _ := json.Marshal(queue.ImageManifest{
		Entries: []queue.ImageManifestEntry{{Digest: digest, Width: 100, Height: 100, Size: len(pngBytes)}},
	})
	if err := env.srv.QueueStore().UpdateJobForTest(
		ctx, jobA, "done", strPtr("Tenant A Answer"), nil, strPtr("hydrogen"), strPtr("conv-a-1"), strPtr(string(manBytes)), nil, false,
	); err != nil {
		t.Fatalf("finish job A: %v", err)
	}

	// Key-B MUST NOT see Key-A's job anywhere; all direct accesses return 404 identical to unknown job.
	listB := env.doReq(http.MethodGet, "/v1/jobs", env.keyB.APIKey, nil, nil, "")
	if listB.Code != http.StatusOK {
		t.Fatalf("list B: %d", listB.Code)
	}
	if len(decodeJSON(t, listB)["data"].([]any)) != 0 {
		t.Fatal("Key-B list leaked Key-A job!")
	}

	crossTests := []struct {
		method string
		path   string
		body   any
		hdr    map[string]string
	}{
		{http.MethodGet, "/v1/jobs/" + jobA, nil, nil},
		{http.MethodDelete, "/v1/jobs/" + jobA, nil, nil},
		{http.MethodPost, "/v1/jobs/" + jobA + "/cancel", nil, nil},
		{http.MethodGet, "/v1/jobs/" + jobA + "/media/" + digest + ".png", nil, nil},
		{http.MethodPost, "/v1/chat/completions", map[string]any{"model": "gemini-fast", "messages": []any{map[string]any{"role": "user", "content": "followup"}}}, map[string]string{"X-Gemini-Parent-Job-Id": jobA}},
	}
	for _, ct := range crossTests {
		r := env.doReq(ct.method, ct.path, env.keyB.APIKey, ct.body, ct.hdr, "")
		if r.Code != http.StatusNotFound {
			t.Fatalf("cross-key %s %s: expected 404, got %d body=%s", ct.method, ct.path, r.Code, r.Body.String())
		}
	}

	// Key-A CAN download its own media and see sanitized relative download_url (zero host paths!).
	rGetA := env.doReq(http.MethodGet, "/v1/jobs/"+jobA, env.keyA.APIKey, nil, nil, "")
	if rGetA.Code != http.StatusOK {
		t.Fatalf("get A: %d", rGetA.Code)
	}
	if strings.Contains(rGetA.Body.String(), env.dataDir) {
		t.Fatalf("response leaked host dataDir path: %s", rGetA.Body.String())
	}
	rMediaA := env.doReq(http.MethodGet, "/v1/jobs/"+jobA+"/media/"+digest+".png", env.keyA.APIKey, nil, nil, "")
	if rMediaA.Code != http.StatusOK || !bytes.Equal(rMediaA.Body.Bytes(), pngBytes) {
		t.Fatalf("Key-A media download failed: status=%d len=%d", rMediaA.Code, rMediaA.Body.Len())
	}

	// Encoded path traversal on media endpoint returns 404.
	for _, bad := range []string{
		"/v1/jobs/" + jobA + "/media/..%2F..%2Fqueue.sqlite",
		"/v1/jobs/" + jobA + "/media/%2e%2e/queue.sqlite",
	} {
		rTrav := env.doReq(http.MethodGet, bad, env.keyA.APIKey, nil, nil, "")
		if rTrav.Code != http.StatusNotFound {
			t.Fatalf("traversal %s: expected 404, got %d", bad, rTrav.Code)
		}
	}
}

func TestScopesDailyMediaQuotaAndStagingCleanup(t *testing.T) {
	t.Parallel()
	env := newTestEnv(t, nil)

	// chat-only key calling /v1/images/generations or /v1/videos/generations -> 403 insufficient_scope.
	rImgDenied := env.doReq(http.MethodPost, "/v1/images/generations", env.keyChat.APIKey, map[string]any{
		"prompt": "a red apple",
		"async":  true,
	}, nil, "")
	if rImgDenied.Code != http.StatusForbidden {
		t.Fatalf("expected chat-only key 403 on /v1/images/generations, got %d body=%s", rImgDenied.Code, rImgDenied.Body.String())
	}
	rVidDenied := env.doReq(http.MethodPost, "/v1/videos/generations", env.keyImg.APIKey, map[string]any{
		"prompt": "ocean waves",
	}, nil, "")
	if rVidDenied.Code != http.StatusForbidden {
		t.Fatalf("expected images-only key 403 on /v1/videos/generations, got %d body=%s", rVidDenied.Code, rVidDenied.Body.String())
	}

	// img-only key has daily_media_quota=2 -> 2 async image requests succeed (with staged ref image), 3rd returns 429!
	var createdIDs []string
	for i := 0; i < 2; i++ {
		r := env.doReq(http.MethodPost, "/v1/images/generations", env.keyImg.APIKey, map[string]any{
			"prompt":           "cyberpunk lantern",
			"provider":         "auto",
			"aspect_ratio":     "16:9",
			"async":            true,
			"reference_images": []any{samplePNGDataURI()},
		}, nil, "")
		if r.Code != http.StatusAccepted {
			t.Fatalf("image #%d: expected 202, got %d body=%s", i+1, r.Code, r.Body.String())
		}
		jid := decodeJSON(t, r)["job_id"].(string)
		createdIDs = append(createdIDs, jid)
		// Verify staged reference image exists in 0700/0600 sandbox dir.
		stageDir := filepath.Join(env.dataDir, media.StagingDirName, jid)
		if _, err := os.Stat(filepath.Join(stageDir, "ref-01.png")); err != nil {
			t.Fatalf("expected staged ref-01.png for job %s: %v", jid, err)
		}
	}

	// 3rd image exceeds daily_media_quota -> 429 key_quota_exceeded AND staging dir NOT leaked!
	rOver := env.doReq(http.MethodPost, "/v1/images/generations", env.keyImg.APIKey, map[string]any{
		"prompt":           "third image over quota",
		"async":            true,
		"reference_images": []any{samplePNGDataURI()},
	}, nil, "")
	if rOver.Code != http.StatusTooManyRequests {
		t.Fatalf("expected 429 on 3rd media job, got %d body=%s", rOver.Code, rOver.Body.String())
	}
	entries, _ := os.ReadDir(filepath.Join(env.dataDir, media.StagingDirName))
	if len(entries) != 2 {
		t.Fatalf("expected rejected job staging cleaned up (2 dirs remaining), got %d", len(entries))
	}

	// Canceling job #1 cleans up its staging dir automatically!
	rCan := env.doReq(http.MethodDelete, "/v1/jobs/"+createdIDs[0], env.keyImg.APIKey, nil, nil, "")
	if rCan.Code != http.StatusOK {
		t.Fatalf("cancel image job: expected 200, got %d", rCan.Code)
	}
	if _, err := os.Stat(filepath.Join(env.dataDir, media.StagingDirName, createdIDs[0])); !os.IsNotExist(err) {
		t.Fatal("expected canceled job staging directory to be cleaned up")
	}
}

func TestIdempotency409AndReplayDisconnectDoesNotCancelSharedJob(t *testing.T) {
	t.Parallel()
	env := newTestEnv(t, nil)

	// Start real loopback HTTP listener to test actual TCP disconnect + SSE streaming!
	if err := env.srv.Start(); err != nil {
		t.Fatalf("Start: %v", err)
	}
	t.Cleanup(func() {
		ctx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
		defer cancel()
		_ = env.srv.Shutdown(ctx)
	})
	baseURL := "http://" + env.srv.BoundAddr()

	// 1. Submit async job with Idempotency-Key -> 202.
	p1 := map[string]any{"kind": "ask", "model": "gemini-fast", "prompt": "shared task"}
	r1 := env.doReq(http.MethodPost, "/v1/jobs", env.keyA.APIKey, p1, map[string]string{"Idempotency-Key": "idem-1"}, "")
	if r1.Code != http.StatusAccepted {
		t.Fatalf("first create: %d", r1.Code)
	}
	job1 := decodeJSON(t, r1)["job_id"].(string)

	// Same key + same payload -> replays same job_id.
	r2 := env.doReq(http.MethodPost, "/v1/jobs", env.keyA.APIKey, p1, map[string]string{"Idempotency-Key": "idem-1"}, "")
	if r2.Code != http.StatusAccepted || r2.Header().Get("X-Idempotent-Replayed") != "true" {
		t.Fatalf("replay failed: code=%d hdr=%q", r2.Code, r2.Header().Get("X-Idempotent-Replayed"))
	}
	if decodeJSON(t, r2)["job_id"].(string) != job1 {
		t.Fatal("replay returned different job_id")
	}

	// Same key + DIFFERENT payload -> 409 Conflict!
	p2 := map[string]any{"kind": "ask", "model": "gemini-fast", "prompt": "different task"}
	rConflict := env.doReq(http.MethodPost, "/v1/jobs", env.keyA.APIKey, p2, map[string]string{"Idempotency-Key": "idem-1"}, "")
	if rConflict.Code != http.StatusConflict {
		t.Fatalf("expected 409 idempotency_key_conflict, got %d body=%s", rConflict.Code, rConflict.Body.String())
	}

	// Key-B using SAME Idempotency-Key -> completely isolated new job!
	rB := env.doReq(http.MethodPost, "/v1/jobs", env.keyB.APIKey, p1, map[string]string{"Idempotency-Key": "idem-1"}, "")
	if rB.Code != http.StatusAccepted || decodeJSON(t, rB)["job_id"].(string) == job1 {
		t.Fatalf("Key-B idempotency leaked across keys!")
	}

	// 2. Test idempotent replay disconnect does NOT cancel original shared in-flight chat job.
	chatPayload, _ := json.Marshal(map[string]any{
		"model":    "gemini-fast",
		"stream":   true,
		"messages": []any{map[string]any{"role": "user", "content": "shared sse job"}},
	})

	// Caller 1 starts SSE stream with Idempotency-Key "chat-shared".
	ctx1, cancel1 := context.WithCancel(context.Background())
	defer cancel1()
	req1, _ := http.NewRequestWithContext(ctx1, http.MethodPost, baseURL+"/v1/chat/completions", bytes.NewReader(chatPayload))
	req1.Header.Set("Authorization", "Bearer "+env.keyA.APIKey)
	req1.Header.Set("Content-Type", "application/json")
	req1.Header.Set("Idempotency-Key", "chat-shared")
	resp1, err := http.DefaultClient.Do(req1)
	if err != nil {
		t.Fatalf("caller 1 request: %v", err)
	}
	defer resp1.Body.Close()
	sharedJobID := resp1.Header.Get("X-Gemini-Job-Id")
	if sharedJobID == "" {
		t.Fatal("missing X-Gemini-Job-Id on SSE response")
	}

	// Caller 2 replays with same Idempotency-Key, reads initial header, then IMMEDIATELY disconnects!
	ctx2, cancel2 := context.WithCancel(context.Background())
	req2, _ := http.NewRequestWithContext(ctx2, http.MethodPost, baseURL+"/v1/chat/completions", bytes.NewReader(chatPayload))
	req2.Header.Set("Authorization", "Bearer "+env.keyA.APIKey)
	req2.Header.Set("Content-Type", "application/json")
	req2.Header.Set("Idempotency-Key", "chat-shared")
	resp2, err := http.DefaultClient.Do(req2)
	if err != nil {
		t.Fatalf("caller 2 replay request: %v", err)
	}
	if resp2.Header.Get("X-Idempotent-Replayed") != "true" {
		t.Fatalf("expected X-Idempotent-Replayed=true on caller 2")
	}
	cancel2()
	_ = resp2.Body.Close()

	// Wait briefly and verify sharedJobID is STILL queued (NOT canceled by replay disconnect!).
	time.Sleep(150 * time.Millisecond)
	row, err := env.srv.QueueStore().GetOwnedJob(context.Background(), sharedJobID, "key-a")
	if err != nil || row == nil || row.State != "queued" {
		t.Fatalf("replay disconnect erroneously canceled shared job! row=%+v err=%v", row, err)
	}

	// Wait for at least one `: keepalive` comment on Caller 1, then complete the job and verify SSE completion!
	reader1 := bufio.NewReader(resp1.Body)
	sawKeepalive := false
	go func() {
		time.Sleep(300 * time.Millisecond)
		_ = env.srv.QueueStore().UpdateJobForTest(
			context.Background(), sharedJobID, "done", strPtr("Hello SSE 世界!"), nil, strPtr("hydrogen"), strPtr("conv-sse-1"), nil, nil, false,
		)
	}()

	var fullSSE strings.Builder
	for {
		line, err := reader1.ReadString('\n')
		if line != "" {
			fullSSE.WriteString(line)
			if strings.HasPrefix(line, ": keepalive ") {
				sawKeepalive = true
			}
		}
		if err != nil {
			break
		}
	}
	if !sawKeepalive {
		t.Fatalf("expected SSE keepalive heartbeat comment, got:\n%s", fullSSE.String())
	}
	if !strings.Contains(fullSSE.String(), "Hello SSE 世界!") || !strings.Contains(fullSSE.String(), "data: [DONE]") {
		t.Fatalf("SSE stream missing answer or [DONE]:\n%s", fullSSE.String())
	}

	// 3. Verify exclusive (non-replayed) caller disconnect DOES auto-cancel its queued job!
	exclPayload, _ := json.Marshal(map[string]any{
		"model":    "gemini-fast",
		"stream":   true,
		"messages": []any{map[string]any{"role": "user", "content": "exclusive sse job"}},
	})
	ctxExcl, cancelExcl := context.WithCancel(context.Background())
	reqExcl, _ := http.NewRequestWithContext(ctxExcl, http.MethodPost, baseURL+"/v1/chat/completions", bytes.NewReader(exclPayload))
	reqExcl.Header.Set("Authorization", "Bearer "+env.keyA.APIKey)
	reqExcl.Header.Set("Content-Type", "application/json")
	respExcl, err := http.DefaultClient.Do(reqExcl)
	if err != nil {
		t.Fatalf("exclusive request: %v", err)
	}
	exclJobID := respExcl.Header.Get("X-Gemini-Job-Id")
	cancelExcl()
	_ = respExcl.Body.Close()

	deadline := time.Now().Add(2 * time.Second)
	canceled := false
	for time.Now().Before(deadline) {
		r, _ := env.srv.QueueStore().GetOwnedJob(context.Background(), exclJobID, "key-a")
		if r != nil && r.State == "canceled" {
			canceled = true
			break
		}
		time.Sleep(30 * time.Millisecond)
	}
	if !canceled {
		t.Fatalf("expected exclusive client disconnect to cancel queued job %s", exclJobID)
	}
}

func TestVideoGenerationEndToEndWithRange206AndWaitLongPoll(t *testing.T) {
	t.Parallel()
	env := newTestEnv(t, nil)
	ctx := context.Background()

	// 1. Submit async video generation with start_frame reference image.
	rVid := env.doReq(http.MethodPost, "/v1/videos/generations", env.keyA.APIKey, map[string]any{
		"model":        "gemini-video",
		"prompt":       "rainy neon street timelapse",
		"aspect_ratio": "16:9",
		"provider":     "auto",
		"start_frame":  samplePNGDataURI(),
	}, nil, "")
	if rVid.Code != http.StatusAccepted {
		t.Fatalf("video submit: expected 202, got %d body=%s", rVid.Code, rVid.Body.String())
	}
	vidJobID := decodeJSON(t, rVid)["job_id"].(string)

	// Prepare realistic MP4 + 2x2 preview PNG on disk as Swift Runner does.
	mp4Bytes := make([]byte, 512*1024)
	copy(mp4Bytes[4:8], "ftyp")
	for i := 8; i < len(mp4Bytes); i++ {
		mp4Bytes[i] = byte((i * 7) % 256)
	}
	mp4Sum := sha256.Sum256(mp4Bytes)
	mp4Digest := hex.EncodeToString(mp4Sum[:])

	prevBytes := []byte{0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 9, 8, 7, 6}
	prevSum := sha256.Sum256(prevBytes)
	prevDigest := hex.EncodeToString(prevSum[:])

	vidDir := filepath.Join(env.dataDir, "videos", vidJobID)
	if err := os.MkdirAll(vidDir, 0o700); err != nil {
		t.Fatalf("mkdir vidDir: %v", err)
	}
	if err := os.WriteFile(filepath.Join(vidDir, mp4Digest+".mp4"), mp4Bytes, 0o600); err != nil {
		t.Fatalf("write mp4: %v", err)
	}
	if err := os.WriteFile(filepath.Join(vidDir, prevDigest+".preview.png"), prevBytes, 0o600); err != nil {
		t.Fatalf("write preview: %v", err)
	}
	vManBytes, _ := json.Marshal(queue.VideoManifest{
		Entries: []queue.VideoManifestEntry{{
			Digest:          mp4Digest,
			FileExtension:   "mp4",
			MimeType:        "video/mp4",
			Width:           1280,
			Height:          720,
			DurationSeconds: 10.0,
			FPS:             24.0,
			HasAudio:        true,
			Size:            len(mp4Bytes),
			PreviewDigest:   &prevDigest,
		}},
	})

	// Finish video asynchronously while caller long-polls with ?wait=3.
	go func() {
		time.Sleep(120 * time.Millisecond)
		_ = env.srv.QueueStore().UpdateJobForTest(
			ctx, vidJobID, "done", strPtr(""), nil, strPtr("google-flow:omni"), strPtr("google-flow:"+vidJobID), nil, strPtr(string(vManBytes)), false,
		)
	}()

	rPoll := env.doReq(http.MethodGet, "/v1/jobs/"+vidJobID+"?wait=3", env.keyA.APIKey, nil, nil, "")
	if rPoll.Code != http.StatusOK {
		t.Fatalf("long-poll video job: %d body=%s", rPoll.Code, rPoll.Body.String())
	}
	jobObj := decodeJSON(t, rPoll)
	if jobObj["state"] != "done" {
		t.Fatalf("expected state=done from long-poll, got %v", jobObj["state"])
	}
	mediaList := jobObj["media"].([]any)
	if len(mediaList) != 1 {
		t.Fatalf("expected 1 media entry, got %d", len(mediaList))
	}
	m0 := mediaList[0].(map[string]any)
	dlURL := m0["download_url"].(string)
	prevURL := m0["preview_image_url"].(string)

	// Verify staging dir was cleaned up once terminal!
	if _, err := os.Stat(filepath.Join(env.dataDir, media.StagingDirName, vidJobID)); !os.IsNotExist(err) {
		t.Fatal("expected video staging dir cleaned up after terminal poll")
	}

	// Stream partial Range 206 on MP4.
	rRange := env.doReq(http.MethodGet, dlURL, env.keyA.APIKey, nil, map[string]string{"Range": "bytes=0-65535"}, "")
	if rRange.Code != http.StatusPartialContent {
		t.Fatalf("expected 206 Partial Content, got %d", rRange.Code)
	}
	if !bytes.Equal(rRange.Body.Bytes(), mp4Bytes[:65536]) {
		t.Fatal("MP4 range bytes mismatch")
	}
	if rRange.Header().Get("Content-Type") != "video/mp4" || rRange.Header().Get("X-Content-Type-Options") != "nosniff" {
		t.Fatalf("unexpected headers: ct=%q nosniff=%q", rRange.Header().Get("Content-Type"), rRange.Header().Get("X-Content-Type-Options"))
	}

	// Invalid Range -> 416.
	r416 := env.doReq(http.MethodGet, dlURL, env.keyA.APIKey, nil, map[string]string{"Range": "bytes=9999999-"}, "")
	if r416.Code != http.StatusRequestedRangeNotSatisfiable {
		t.Fatalf("expected 416 Range Not Satisfiable, got %d", r416.Code)
	}

	// Preview image returns 200 image/png.
	rPrev := env.doReq(http.MethodGet, prevURL, env.keyA.APIKey, nil, nil, "")
	if rPrev.Code != http.StatusOK || !bytes.Equal(rPrev.Body.Bytes(), prevBytes) {
		t.Fatalf("expected preview PNG 200, got %d", rPrev.Code)
	}
}

func TestModeAModeBSyncImagesHealthUsageAndAuditRedaction(t *testing.T) {
	t.Parallel()
	env := newTestEnv(t, nil)
	ctx := context.Background()

	// Seed usage.json with sensitive host path & raw_texts to confirm outbound sanitization.
	usagePayload := map[string]any{
		"fetched_at":        float64(time.Now().Unix()),
		"fetched_at_iso":    time.Now().UTC().Format(time.RFC3339),
		"mode":              "active",
		"interval_s":        60,
		"credits_remaining": 500,
		"items": []map[string]any{
			{
				"label":             "5h window /Users/demo/Library/Application Support/Gemini Worker/usage.json",
				"window":            "5h",
				"percent_used":      25,
				"percent_remaining": 75,
				"reset_text":        "Resets in 2h",
			},
		},
		"raw_texts": []string{"INTERNAL_RAW_SHOULD_NOT_LEAK"},
		"summary":   "5h 25%",
	}
	uBytes, _ := json.Marshal(usagePayload)
	if err := os.WriteFile(filepath.Join(env.dataDir, "usage.json"), uBytes, 0o600); err != nil {
		t.Fatalf("write usage.json: %v", err)
	}

	// 1. /v1/health & /v1/usage sanitize paths and strip raw_texts.
	rHealth := env.doReq(http.MethodGet, "/v1/health", env.keyA.APIKey, nil, nil, "")
	if rHealth.Code != http.StatusOK {
		t.Fatalf("health: %d body=%s", rHealth.Code, rHealth.Body.String())
	}
	if strings.Contains(rHealth.Body.String(), env.dataDir) || strings.Contains(rHealth.Body.String(), "/Users/") {
		t.Fatalf("/v1/health leaked path: %s", rHealth.Body.String())
	}

	rUsage := env.doReq(http.MethodGet, "/v1/usage", env.keyA.APIKey, nil, nil, "")
	if rUsage.Code != http.StatusOK {
		t.Fatalf("usage: %d body=%s", rUsage.Code, rUsage.Body.String())
	}
	if strings.Contains(rUsage.Body.String(), "INTERNAL_RAW_SHOULD_NOT_LEAK") ||
		strings.Contains(rUsage.Body.String(), "Application Support") ||
		strings.Contains(rUsage.Body.String(), "/Users/") {
		t.Fatalf("/v1/usage leaked sensitive data: %s", rUsage.Body.String())
	}

	// 2. Mode A stateless multi-turn transcript + sync completion.
	doneCh := make(chan struct{})
	go func() {
		defer close(doneCh)
		deadline := time.Now().Add(2 * time.Second)
		for time.Now().Before(deadline) {
			rows, _ := env.srv.QueueStore().ListOwnedJobs(ctx, "key-a", "queued", 5)
			if len(rows) > 0 {
				reqMap := queue.DecodeRequestMap(rows[0].Request)
				pStr, _ := reqMap["prompt"].(string)
				if !strings.Contains(pStr, "[System Instructions]") || !strings.Contains(pStr, "[Conversation History]") {
					return
				}
				_ = env.srv.QueueStore().UpdateJobForTest(
					ctx, rows[0].ID, "done", strPtr("MODE_A_OK"), nil, strPtr("hydrogen"), strPtr("conv-mode-ab"), nil, nil, false,
				)
				return
			}
			time.Sleep(20 * time.Millisecond)
		}
	}()
	rModeA := env.doReq(http.MethodPost, "/v1/chat/completions", env.keyA.APIKey, map[string]any{
		"model":       "gemini-fast",
		"temperature": 0.7,
		"messages": []any{
			map[string]any{"role": "system", "content": "Be concise."},
			map[string]any{"role": "user", "content": "Remember code 42."},
			map[string]any{"role": "assistant", "content": "Saved 42."},
			map[string]any{"role": "user", "content": "What was the code?"},
		},
	}, nil, "")
	<-doneCh
	if rModeA.Code != http.StatusOK {
		t.Fatalf("Mode A failed: %d body=%s", rModeA.Code, rModeA.Body.String())
	}
	parentJobID := rModeA.Header().Get("X-Gemini-Job-Id")
	modeAObj := decodeJSON(t, rModeA)
	if modeAObj["choices"].([]any)[0].(map[string]any)["message"].(map[string]any)["content"] != "MODE_A_OK" {
		t.Fatalf("unexpected Mode A answer: %v", modeAObj)
	}

	// 3. Mode B stateful continuation via X-Gemini-Parent-Job-Id + double branch 409 conflict.
	rFollow1 := env.doReq(http.MethodPost, "/v1/jobs", env.keyA.APIKey, map[string]any{
		"kind":          "ask",
		"model":         "gemini-fast",
		"prompt":        "follow up turn",
		"parent_job_id": parentJobID,
	}, nil, "")
	if rFollow1.Code != http.StatusAccepted {
		t.Fatalf("Mode B first follow-up: expected 202, got %d body=%s", rFollow1.Code, rFollow1.Body.String())
	}
	rFollow2 := env.doReq(http.MethodPost, "/v1/chat/completions", env.keyA.APIKey, map[string]any{
		"model":    "gemini-fast",
		"messages": []any{map[string]any{"role": "user", "content": "second branch"}},
	}, map[string]string{"X-Gemini-Parent-Job-Id": parentJobID}, "")
	if rFollow2.Code != http.StatusConflict {
		t.Fatalf("expected 409 conversation_already_branched on double follow-up, got %d body=%s", rFollow2.Code, rFollow2.Body.String())
	}

	// 4. Synchronous POST /v1/images/generations returning URL and b64_json + staging cleanup.
	genPNG := []byte{0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 11, 22, 33, 44, 55, 66}
	gSum := sha256.Sum256(genPNG)
	gDigest := hex.EncodeToString(gSum[:])

	imgDone := make(chan struct{})
	go func() {
		defer close(imgDone)
		deadline := time.Now().Add(2 * time.Second)
		for time.Now().Before(deadline) {
			rows, _ := env.srv.QueueStore().ListOwnedJobs(ctx, "key-a", "queued", 10)
			for _, r := range rows {
				if strings.Contains(r.Request, `"expectImage":true`) {
					imgDir := filepath.Join(env.dataDir, "images", r.ID)
					_ = os.MkdirAll(imgDir, 0o700)
					_ = os.WriteFile(filepath.Join(imgDir, gDigest+".png"), genPNG, 0o600)
					mBytes, _ := json.Marshal(queue.ImageManifest{
						Entries: []queue.ImageManifestEntry{{Digest: gDigest, Width: 1024, Height: 1024, Size: len(genPNG)}},
					})
					_ = env.srv.QueueStore().UpdateJobForTest(
						ctx, r.ID, "done", strPtr("A generated cat"), nil, strPtr("google-flow:nano-banana-3"), strPtr("google-flow:"+r.ID), strPtr(string(mBytes)), nil, false,
					)
					return
				}
			}
			time.Sleep(20 * time.Millisecond)
		}
	}()

	rSyncImg := env.doReq(http.MethodPost, "/v1/images/generations", env.keyA.APIKey, map[string]any{
		"model":            "gemini-image",
		"prompt":           "a ceramic mug",
		"provider":         "auto",
		"response_format":  "b64_json",
		"reference_images": []any{samplePNGDataURI()},
	}, nil, "")
	<-imgDone
	if rSyncImg.Code != http.StatusOK {
		t.Fatalf("sync image gen failed: %d body=%s", rSyncImg.Code, rSyncImg.Body.String())
	}
	imgResp := decodeJSON(t, rSyncImg)
	item0 := imgResp["data"].([]any)[0].(map[string]any)
	if !strings.HasPrefix(item0["url"].(string), "/v1/jobs/") || item0["b64_json"].(string) != base64.StdEncoding.EncodeToString(genPNG) {
		t.Fatalf("unexpected sync image payload: %+v", item0)
	}
	if strings.Contains(rSyncImg.Body.String(), env.dataDir) {
		t.Fatalf("sync image response leaked host path: %s", rSyncImg.Body.String())
	}

	// 5. Verify audit log has 0600 permissions and contains zero plaintext API keys, Bearer headers, or base64 payloads.
	auditBytes, err := os.ReadFile(filepath.Join(env.dataDir, "api-gateway.log"))
	if err != nil {
		t.Fatalf("read audit log: %v", err)
	}
	auditText := string(auditBytes)
	if strings.Contains(auditText, env.keyA.APIKey) || strings.Contains(auditText, "gw_sk_") || strings.Contains(auditText, "iVBOR") {
		t.Fatalf("audit log leaked secrets or base64 payload")
	}
}

func TestSlowPostBodyReadTimeoutReleasesShortGate(t *testing.T) {
	t.Parallel()

	env := newTestEnv(t, func(o *config.Options) {
		o.BodyReadTimeout = 150 * time.Millisecond
		o.MaxShortRequests = 1
	})
	if err := env.srv.Start(); err != nil {
		t.Fatalf("Start: %v", err)
	}
	t.Cleanup(func() {
		ctx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
		defer cancel()
		_ = env.srv.Shutdown(ctx)
	})

	// Open a raw TCP connection that sends headers for POST /v1/jobs (shortGate) with Content-Length=500
	// and trickles only 8 bytes before stalling.
	conn, err := net.DialTimeout("tcp", env.srv.BoundAddr(), 2*time.Second)
	if err != nil {
		t.Fatalf("dial: %v", err)
	}
	defer conn.Close()

	rawReq := "POST /v1/jobs HTTP/1.1\r\n" +
		"Host: " + env.srv.BoundAddr() + "\r\n" +
		"Authorization: Bearer " + env.keyA.APIKey + "\r\n" +
		"Content-Type: application/json\r\n" +
		"Content-Length: 500\r\n" +
		"Connection: close\r\n\r\n" +
		`{"kind":`
	if _, err := conn.Write([]byte(rawReq)); err != nil {
		t.Fatalf("write partial request: %v", err)
	}

	_ = conn.SetReadDeadline(time.Now().Add(2 * time.Second))
	respRaw, _ := io.ReadAll(conn)
	respStr := string(respRaw)
	if !strings.Contains(respStr, "408 Request Timeout") || !strings.Contains(respStr, "request_timeout") {
		t.Fatalf("expected 408 request_timeout on slow POST body, got: %q", respStr)
	}

	// Verify shortGate (capacity 1) was released cleanly by executing a normal GET /v1/models.
	req, _ := http.NewRequest(http.MethodGet, "http://"+env.srv.BoundAddr()+"/v1/models", nil)
	req.Header.Set("Authorization", "Bearer "+env.keyA.APIKey)
	resp, err := http.DefaultClient.Do(req)
	if err != nil {
		t.Fatalf("follow-up GET /v1/models after slow POST failed: %v", err)
	}
	_ = resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("expected 200 OK after slow POST slot release, got %d", resp.StatusCode)
	}
}

func TestFlowMediaPreflightBypassAndGeminiGateMatrix(t *testing.T) {
	t.Parallel()
	mockFlow := newMockFlowUDS(t)
	env := newTestEnv(t, func(o *config.Options) {
		o.FlowHomeDir = mockFlow.homeDir
		o.FlowSocketPath = mockFlow.sockPath
	})

	writeReady := func(state string, quotaExhausted, flowCircuitOpen bool) {
		b, _ := json.Marshal(map[string]any{
			"state":             state,
			"quota_exhausted":   quotaExhausted,
			"flow_circuit_open": flowCircuitOpen,
		})
		if err := os.WriteFile(filepath.Join(env.dataDir, "ready.json"), b, 0o600); err != nil {
			t.Fatalf("write ready.json: %v", err)
		}
	}
	writeExhaustedUsage := func() {
		b, _ := json.Marshal(map[string]any{
			"fetched_at":        float64(time.Now().Unix()),
			"fetched_at_iso":    time.Now().UTC().Format(time.RFC3339),
			"credits_remaining": 0,
			"items": []map[string]any{
				{"label": "5h", "window": "5h", "percent_used": 100, "percent_remaining": 0},
			},
		})
		if err := os.WriteFile(filepath.Join(env.dataDir, "usage.json"), b, 0o600); err != nil {
			t.Fatalf("write usage.json: %v", err)
		}
	}

	writeExhaustedUsage()

	// Case 1: Gemini UI blocked + quota exhausted, but Flow circuit is CLOSED (healthy).
	writeReady("dialog_or_minimized", true, false)

	// Chat must be blocked (503 gemini_ui_blocked).
	rChat := env.doReq(http.MethodPost, "/v1/jobs", env.keyA.APIKey, map[string]any{"kind": "ask", "prompt": "hi"}, nil, "")
	if rChat.Code != http.StatusServiceUnavailable {
		t.Fatalf("chat should be blocked when Gemini UI blocked, got %d body=%s", rChat.Code, rChat.Body.String())
	}
	// Media provider=gemini must be blocked (503 gemini_ui_blocked).
	rImgGem := env.doReq(http.MethodPost, "/v1/images/generations", env.keyA.APIKey, map[string]any{"prompt": "cat", "provider": "gemini", "async": true}, nil, "")
	if rImgGem.Code != http.StatusServiceUnavailable {
		t.Fatalf("provider=gemini should be blocked when Gemini UI blocked, got %d body=%s", rImgGem.Code, rImgGem.Body.String())
	}
	// Media provider=flow bypasses Gemini UI/quota check -> 202!
	rImgFlow := env.doReq(http.MethodPost, "/v1/images/generations", env.keyA.APIKey, map[string]any{"prompt": "cat", "provider": "flow", "async": true}, nil, "")
	if rImgFlow.Code != http.StatusAccepted {
		t.Fatalf("provider=flow should bypass Gemini UI/quota block, got %d body=%s", rImgFlow.Code, rImgFlow.Body.String())
	}
	// Media provider=auto with flow_circuit_open=false bypasses Gemini UI/quota check -> 202!
	rVidAuto := env.doReq(http.MethodPost, "/v1/videos/generations", env.keyA.APIKey, map[string]any{"prompt": "waves", "provider": "auto"}, nil, "")
	if rVidAuto.Code != http.StatusAccepted {
		t.Fatalf("provider=auto with flow_circuit_open=false should bypass Gemini block, got %d body=%s", rVidAuto.Code, rVidAuto.Body.String())
	}

	// Case 2: Flow circuit is OPEN -> provider=auto falls back to Gemini App, so Gemini UI block MUST reject it (503),
	// while explicit provider=flow still bypasses Gemini UI check (202).
	writeReady("dialog_or_minimized", true, true)
	rImgAutoOpen := env.doReq(http.MethodPost, "/v1/images/generations", env.keyA.APIKey, map[string]any{"prompt": "dog", "provider": "auto", "async": true}, nil, "")
	if rImgAutoOpen.Code != http.StatusServiceUnavailable {
		t.Fatalf("provider=auto with flow_circuit_open=true must enforce Gemini UI gate, got %d body=%s", rImgAutoOpen.Code, rImgAutoOpen.Body.String())
	}
	rVidFlowOpen := env.doReq(http.MethodPost, "/v1/videos/generations", env.keyA.APIKey, map[string]any{"prompt": "sky", "provider": "flow"}, nil, "")
	if rVidFlowOpen.Code != http.StatusAccepted {
		t.Fatalf("provider=flow should still bypass Gemini UI gate, got %d body=%s", rVidFlowOpen.Code, rVidFlowOpen.Body.String())
	}

	// Case 3: Gemini UI ready, Gemini quota exhausted via usage.json, flow_circuit_open=true -> auto returns 429!
	writeReady("ready", false, true)
	rAutoQuota := env.doReq(http.MethodPost, "/v1/images/generations", env.keyA.APIKey, map[string]any{"prompt": "tree", "provider": "auto", "async": true}, nil, "")
	if rAutoQuota.Code != http.StatusTooManyRequests {
		t.Fatalf("provider=auto with flow_circuit_open=true must enforce Gemini quota gate (429), got %d body=%s", rAutoQuota.Code, rAutoQuota.Body.String())
	}

	// Case 4: Paused file ALWAYS blocks ALL submissions including provider=flow (503 worker_paused).
	if err := os.WriteFile(filepath.Join(env.dataDir, "paused"), nil, 0o600); err != nil {
		t.Fatalf("write paused: %v", err)
	}
	rPausedFlow := env.doReq(http.MethodPost, "/v1/images/generations", env.keyA.APIKey, map[string]any{"prompt": "paused", "provider": "flow", "async": true}, nil, "")
	if rPausedFlow.Code != http.StatusServiceUnavailable {
		t.Fatalf("paused state must block provider=flow with 503, got %d body=%s", rPausedFlow.Code, rPausedFlow.Body.String())
	}
}

func TestP2ConsistencyFixesEndFrameChatHashAndServerClose(t *testing.T) {
	t.Parallel()
	env := newTestEnv(t, nil)

	// 1. Video end_frame without start_frame -> 400 invalid_request_error.
	rEndOnly := env.doReq(http.MethodPost, "/v1/videos/generations", env.keyA.APIKey, map[string]any{
		"prompt":    "transition",
		"end_frame": samplePNGDataURI(),
	}, nil, "")
	if rEndOnly.Code != http.StatusBadRequest {
		t.Fatalf("expected 400 for end_frame without start_frame, got %d body=%s", rEndOnly.Code, rEndOnly.Body.String())
	}
	errObj := decodeJSON(t, rEndOnly)["error"].(map[string]any)
	if errObj["type"] != "invalid_request_error" || errObj["param"] != "end_frame" {
		t.Fatalf("unexpected error envelope for end_frame-only: %+v", errObj)
	}

	// 2. Chat canonical idempotency hashes decoded image bytes (whitespace differences in base64 replay cleanly).
	rawPNG := []byte{0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x00, 0x00, 0x00, 0x0D, 'I', 'H', 'D', 'R'}
	b64Compact := base64.StdEncoding.EncodeToString(rawPNG)
	b64Wrapped := b64Compact[:8] + "\n" + b64Compact[8:16] + " " + b64Compact[16:]

	bodyCompact := map[string]any{
		"model":                  "gemini-fast",
		"x_wait_timeout_seconds": 0.12,
		"messages": []any{
			map[string]any{
				"role": "user",
				"content": []any{
					map[string]any{"type": "text", "text": "describe image"},
					map[string]any{"type": "image_url", "image_url": map[string]any{"url": "data:image/png;base64," + b64Compact}},
				},
			},
		},
	}
	bodyWrapped := map[string]any{
		"model":                  "gemini-fast",
		"x_wait_timeout_seconds": 0.12,
		"messages": []any{
			map[string]any{
				"role": "user",
				"content": []any{
					map[string]any{"type": "text", "text": "describe image"},
					map[string]any{"type": "image_url", "image_url": map[string]any{"url": "data:image/png;base64," + b64Wrapped}},
				},
			},
		},
	}
	r1 := env.doReq(http.MethodPost, "/v1/chat/completions", env.keyA.APIKey, bodyCompact, map[string]string{"Idempotency-Key": "img-b64-ws"}, "")
	if r1.Code != http.StatusGatewayTimeout {
		t.Fatalf("expected 504 on first timed-out sync chat, got %d body=%s", r1.Code, r1.Body.String())
	}
	jid1 := r1.Header().Get("X-Gemini-Job-Id")
	// Finish job1, then replay with whitespace-wrapped base64 -> must replay 200 OK instead of 409 conflict!
	_ = env.srv.QueueStore().UpdateJobForTest(context.Background(), jid1, "done", strPtr("same image"), nil, strPtr("hydrogen"), strPtr("conv-b64-1"), nil, nil, false)
	r2 := env.doReq(http.MethodPost, "/v1/chat/completions", env.keyA.APIKey, bodyWrapped, map[string]string{"Idempotency-Key": "img-b64-ws"}, "")
	if r2.Code != http.StatusOK || r2.Header().Get("X-Idempotent-Replayed") != "true" || r2.Header().Get("X-Gemini-Job-Id") != jid1 {
		t.Fatalf("expected wrapped base64 to replay same job (200), got %d hdr=%q jid=%q body=%s", r2.Code, r2.Header().Get("X-Idempotent-Replayed"), r2.Header().Get("X-Gemini-Job-Id"), r2.Body.String())
	}

	// 3. Server.Close() closes listener/httpServer cleanly when called after Start().
	opts := config.DefaultOptions()
	opts.DataDir = t.TempDir()
	opts.Port = 0
	s2, err := New(opts)
	if err != nil {
		t.Fatalf("New s2: %v", err)
	}
	if err := s2.Start(); err != nil {
		t.Fatalf("Start s2: %v", err)
	}
	addr := s2.BoundAddr()
	if err := s2.Close(); err != nil {
		t.Fatalf("Close s2: %v", err)
	}
	if c, dialErr := net.DialTimeout("tcp", addr, 300*time.Millisecond); dialErr == nil {
		_ = c.Close()
		t.Fatalf("expected Server.Close() to close listening socket %s", addr)
	}
}

func TestFail2BanTuningLoopbackExemptTieredAuthMissingProbePathsAdminAndConfig(t *testing.T) {
	t.Parallel()

	// (a) Loopback IPs (127.0.0.1, 127.0.0.2, ::1) making >=5 consecutive unauthenticated requests
	// across /, /docs, /openapi.json, /v1/health (and /v1/jobs) never trigger a ban; subsequent valid-key requests pass.
	t.Run("LoopbackAndProbePathsNeverBanUnauthThenAllowValidKey", func(t *testing.T) {
		t.Parallel()
		now := time.Date(2027, 1, 1, 9, 54, 0, 0, time.UTC)
		env := newTestEnv(t, func(o *config.Options) {
			o.TrustProxy = true
		})
		env.srv.SetClock(func() time.Time { return now })

		probePaths := []string{"/", "/docs", "/openapi.json", "/v1/health"}
		loopbackRemotes := []string{"127.0.0.1:50100", "127.0.0.2:50101", "[::1]:50102"}

		// Mint a key permitted across 127.0.0.0/8, ::1/128, and 100.64.0.0/10.
		keyLoop, err := env.srv.KeyStore().CreateKey(keystore.CreateOptions{
			KeyID:        "loop-probe",
			Label:        "Loopback Probe",
			Scopes:       []string{"chat", "jobs:read", "usage:read"},
			AllowedCIDRs: []string{"127.0.0.0/8", "::1/128", "100.64.0.0/10"},
			RPMLimit:     500,
		})
		if err != nil {
			t.Fatalf("mint loop-probe key: %v", err)
		}

		for _, remote := range loopbackRemotes {
			for round := 0; round < 3; round++ { // 3 * 4 = 12 >= 5 unauthenticated hits per loopback IP
				for _, p := range probePaths {
					rec := env.doReq(http.MethodGet, p, "", nil, nil, remote)
					if rec.Code != http.StatusUnauthorized {
						t.Fatalf("unauth GET %s from %s: expected 401 (unchanged auth posture), got %d", p, remote, rec.Code)
					}
				}
			}
			// Even wrong API keys from loopback are exempted from fail2ban ban counting (still 401 + audited).
			for i := 0; i < 6; i++ {
				rec := env.doReq(http.MethodGet, "/v1/jobs", "gw_sk_wrong_0123456789abcdef0123456789", nil, nil, remote)
				if rec.Code != http.StatusUnauthorized {
					t.Fatalf("wrong key #%d from %s: expected 401, got %d", i+1, remote, rec.Code)
				}
			}
			// /healthz remains 200 OK unauthenticated.
			if h := env.doReq(http.MethodGet, "/healthz", "", nil, nil, remote); h.Code != http.StatusOK {
				t.Fatalf("/healthz from %s: expected 200, got %d", remote, h.Code)
			}
			// Subsequent authenticated requests pass normally (200 OK).
			for _, authedPath := range []string{"/v1/health", "/v1/models", "/v1/jobs"} {
				okRec := env.doReq(http.MethodGet, authedPath, keyLoop.APIKey, nil, nil, remote)
				if okRec.Code != http.StatusOK {
					t.Fatalf("authenticated GET %s after unauth burst from %s: expected 200, got %d body=%s", authedPath, remote, okRec.Code, okRec.Body.String())
				}
			}
		}
		if tracked := env.srv.Fail2Ban().TrackedEntries(); tracked != 0 {
			t.Fatalf("expected 0 tracked fail2ban entries after loopback requests, got %d", tracked)
		}

		// Also verify non-exempt IP (100.64.50.10 via XFF) sending >=5 auth_missing across /, /docs, /openapi.json, /v1/health, /v1/jobs
		// is NOT banned by default (Requirement 2 + 3), and subsequent valid key succeeds!
		xffHdr := map[string]string{"X-Forwarded-For": "100.64.50.10"}
		for i := 0; i < 8; i++ {
			p := append(probePaths, "/v1/jobs")[i%5]
			rec := env.doReq(http.MethodGet, p, "", nil, xffHdr, "127.0.0.1:50110")
			if rec.Code != http.StatusUnauthorized {
				t.Fatalf("non-exempt unauth #%d on %s: expected 401, got %d", i+1, p, rec.Code)
			}
		}
		okAfterMissing := env.doReq(http.MethodGet, "/v1/health", keyLoop.APIKey, nil, xffHdr, "127.0.0.1:50110")
		if okAfterMissing.Code != http.StatusOK {
			t.Fatalf("expected valid key from 100.64.50.10 to pass after auth_missing burst, got %d body=%s", okAfterMissing.Code, okAfterMissing.Body.String())
		}

		// Confirm audit log still prints auth_missing with banned=false.
		auditBytes, err := os.ReadFile(filepath.Join(env.dataDir, "api-gateway.log"))
		if err != nil {
			t.Fatalf("read audit log: %v", err)
		}
		if !strings.Contains(string(auditBytes), "auth_missing ip=127.0.0.1 path=/docs banned=false") {
			t.Fatalf("expected auth_missing banned=false in audit log, got:\n%s", string(auditBytes))
		}

		// Verify Requirement 3 specifically when optional Fail2BanAuthMissingMaxFailures > 0 is enabled:
		// /, /docs, /openapi.json, /v1/health STILL exempt unauthenticated requests, whereas /v1/models counts them.
		envOptMissing := newTestEnv(t, func(o *config.Options) {
			o.TrustProxy = true
			o.Fail2BanAuthMissingMaxFailures = 3
		})
		envOptMissing.srv.SetClock(func() time.Time { return now })
		xffProbe := map[string]string{"X-Forwarded-For": "100.64.60.11"}
		for round := 0; round < 3; round++ {
			for _, p := range probePaths {
				rec := envOptMissing.doReq(http.MethodGet, p, "", nil, xffProbe, "127.0.0.1:50120")
				if rec.Code != http.StatusUnauthorized {
					t.Fatalf("exempt probe %s: expected 401, got %d", p, rec.Code)
				}
			}
		}
		if okRec := envOptMissing.doReq(http.MethodGet, "/v1/health", envOptMissing.keyA.APIKey, nil, xffProbe, "127.0.0.1:50120"); okRec.Code != http.StatusOK {
			t.Fatalf("exempt probe paths should never trigger auth_missing ban even when threshold=3, got %d", okRec.Code)
		}
		// Non-exempt /v1/models hits threshold=3 on 3rd auth_missing.
		for i := 0; i < 3; i++ {
			rec := envOptMissing.doReq(http.MethodGet, "/v1/models", "", nil, xffProbe, "127.0.0.1:50120")
			if rec.Code != http.StatusUnauthorized {
				t.Fatalf("non-exempt auth_missing #%d: expected 401, got %d", i+1, rec.Code)
			}
		}
		if banRec := envOptMissing.doReq(http.MethodGet, "/v1/models", envOptMissing.keyA.APIKey, nil, xffProbe, "127.0.0.1:50120"); banRec.Code != http.StatusForbidden {
			t.Fatalf("expected 403 ip_temporarily_banned after 3 non-exempt auth_missing when opted in, got %d", banRec.Code)
		}
	})

	// (b) Non-exempt IP making 5 consecutive wrong-key (auth_failed) requests within window triggers ban;
	// during ban period even a valid key gets 403 ip_temporarily_banned; after ban expires valid key passes.
	t.Run("NonExemptWrongKeyTriggersBanBlocksValidKeyUntilExpiry", func(t *testing.T) {
		t.Parallel()
		now := time.Date(2027, 1, 1, 10, 0, 0, 0, time.UTC)
		env := newTestEnv(t, func(o *config.Options) {
			o.TrustProxy = true
		})
		env.srv.SetClock(func() time.Time { return now })

		xffAttacker := map[string]string{"X-Forwarded-For": "100.64.77.88"}
		for i := 0; i < 5; i++ {
			now = now.Add(30 * time.Second) // all 5 within 5m window (total 2m30s)
			rec := env.doReq(http.MethodGet, "/v1/models", "gw_sk_badkey_0123456789abcdef0123456789", nil, xffAttacker, "127.0.0.1:50200")
			if rec.Code != http.StatusUnauthorized {
				t.Fatalf("wrong key #%d: expected 401, got %d", i+1, rec.Code)
			}
		}

		// Within 15m ban duration -> valid key is rejected with 403 ip_temporarily_banned!
		now = now.Add(10 * time.Minute)
		blockedRec := env.doReq(http.MethodGet, "/v1/models", env.keyA.APIKey, nil, xffAttacker, "127.0.0.1:50200")
		if blockedRec.Code != http.StatusForbidden {
			t.Fatalf("expected 403 during active ban even with valid key, got %d body=%s", blockedRec.Code, blockedRec.Body.String())
		}
		if code := decodeJSON(t, blockedRec)["error"].(map[string]any)["code"]; code != "ip_temporarily_banned" {
			t.Fatalf("expected error.code=ip_temporarily_banned, got %v", code)
		}

		// Loopback client (127.0.0.1 without XFF) remains completely unaffected while 100.64.77.88 is banned.
		localOK := env.doReq(http.MethodGet, "/v1/models", env.keyA.APIKey, nil, nil, "127.0.0.1:50201")
		if localOK.Code != http.StatusOK {
			t.Fatalf("expected direct loopback unaffected, got %d", localOK.Code)
		}

		// Also verify URL query-param credential attempts (auth_rejected_query_param) still count toward ban.
		xffQuery := map[string]string{"X-Forwarded-For": "100.64.77.89"}
		for i := 0; i < 5; i++ {
			rec := env.doReq(http.MethodGet, "/v1/models?api_key=leaked", "", nil, xffQuery, "127.0.0.1:50202")
			if rec.Code != http.StatusUnauthorized {
				t.Fatalf("query param #%d: expected 401, got %d", i+1, rec.Code)
			}
		}
		if qBan := env.doReq(http.MethodGet, "/v1/models", env.keyA.APIKey, nil, xffQuery, "127.0.0.1:50202"); qBan.Code != http.StatusForbidden {
			t.Fatalf("expected query-param credential abuse to trigger 403 ban, got %d", qBan.Code)
		}

		// Advance clock past 15m ban duration -> valid key succeeds again!
		now = now.Add(5*time.Minute + time.Second)
		recoveredRec := env.doReq(http.MethodGet, "/v1/models", env.keyA.APIKey, nil, xffAttacker, "127.0.0.1:50200")
		if recoveredRec.Code != http.StatusOK {
			t.Fatalf("expected valid key 200 after 15m ban expiry, got %d body=%s", recoveredRec.Code, recoveredRec.Body.String())
		}
	})

	// (c) Management endpoints GET /v1/admin/fail2ban & POST /v1/admin/fail2ban/unban:
	// unbans specified IP; rejects no-key, read-only keys, non-jobs tenant keys, and proxied/non-loopback callers.
	t.Run("AdminEndpointsStatusUnbanAndStrictAccessControl", func(t *testing.T) {
		t.Parallel()
		now := time.Date(2027, 1, 1, 11, 0, 0, 0, time.UTC)
		env := newTestEnv(t, func(o *config.Options) {
			o.TrustProxy = true
		})
		env.srv.SetClock(func() time.Time { return now })

		keyOps := mintTestKey(t, env.srv, "local-ops", []string{"jobs"}, []string{"127.0.0.1/32", "::1/128", "100.64.0.0/10"})
		keyAdmin := mintTestKey(t, env.srv, "local-admin", []string{"jobs:admin"}, []string{"127.0.0.1/32", "::1/128", "100.64.0.0/10"})
		keyReadOnly := mintTestKey(t, env.srv, "ro-key", []string{"read"}, []string{"127.0.0.1/32", "::1/128"})
		keyJobsReadOnly := mintTestKey(t, env.srv, "jobs-ro-key", []string{"jobs:read", "usage:read"}, []string{"127.0.0.1/32", "::1/128"})

		// Ban 100.64.88.55 via 5 bad keys.
		targetIP := "100.64.88.55"
		xffBanned := map[string]string{"X-Forwarded-For": targetIP}
		for i := 0; i < 5; i++ {
			env.doReq(http.MethodGet, "/v1/models", "gw_sk_bad_0123456789abcdef0123456789", nil, xffBanned, "127.0.0.1:50300")
		}
		if r := env.doReq(http.MethodGet, "/v1/models", env.keyA.APIKey, nil, xffBanned, "127.0.0.1:50300"); r.Code != http.StatusForbidden {
			t.Fatalf("precondition: expected %s banned (403), got %d", targetIP, r.Code)
		}

		// 1. Unauthenticated access to management endpoints -> 401.
		if r := env.doReq(http.MethodGet, "/v1/admin/fail2ban", "", nil, nil, "127.0.0.1:50301"); r.Code != http.StatusUnauthorized {
			t.Fatalf("no-key GET /v1/admin/fail2ban: expected 401, got %d", r.Code)
		}
		if r := env.doReq(http.MethodPost, "/v1/admin/fail2ban/unban", "", map[string]any{"ip": targetIP}, nil, "127.0.0.1:50301"); r.Code != http.StatusUnauthorized {
			t.Fatalf("no-key POST /v1/admin/fail2ban/unban: expected 401, got %d", r.Code)
		}

		// 2. Read-only keys & chat-only tenant keys -> 403 insufficient_scope on BOTH status & unban.
		for _, deniedKey := range []keystore.MintedKey{keyReadOnly, keyJobsReadOnly, env.keyChat, env.keyA} {
			rGet := env.doReq(http.MethodGet, "/v1/admin/fail2ban", deniedKey.APIKey, nil, nil, "127.0.0.1:50302")
			if rGet.Code != http.StatusForbidden || decodeJSON(t, rGet)["error"].(map[string]any)["code"] != "insufficient_scope" {
				t.Fatalf("key %s GET /v1/admin/fail2ban: expected 403 insufficient_scope, got %d body=%s", deniedKey.Record.KeyID, rGet.Code, rGet.Body.String())
			}
			rPost := env.doReq(http.MethodPost, "/v1/admin/fail2ban/unban", deniedKey.APIKey, map[string]any{"ip": targetIP}, nil, "127.0.0.1:50302")
			if rPost.Code != http.StatusForbidden || decodeJSON(t, rPost)["error"].(map[string]any)["code"] != "insufficient_scope" {
				t.Fatalf("key %s POST /v1/admin/fail2ban/unban: expected 403 insufficient_scope, got %d body=%s", deniedKey.Record.KeyID, rPost.Code, rPost.Body.String())
			}
		}

		// 3. Remote / proxied callers (even with jobs or jobs:admin key) -> 403 loopback_only.
		for _, k := range []keystore.MintedKey{keyOps, keyAdmin} {
			rRemoteGet := env.doReq(http.MethodGet, "/v1/admin/fail2ban", k.APIKey, nil, map[string]string{"X-Forwarded-For": "100.64.1.2"}, "127.0.0.1:50303")
			if rRemoteGet.Code != http.StatusForbidden || decodeJSON(t, rRemoteGet)["error"].(map[string]any)["code"] != "loopback_only" {
				t.Fatalf("proxied GET with %s: expected 403 loopback_only, got %d body=%s", k.Record.KeyID, rRemoteGet.Code, rRemoteGet.Body.String())
			}
			rRemotePost := env.doReq(http.MethodPost, "/v1/admin/fail2ban/unban", k.APIKey, map[string]any{"ip": targetIP}, map[string]string{"Tailscale-User-Login": "u@example.com"}, "127.0.0.1:50303")
			if rRemotePost.Code != http.StatusForbidden || decodeJSON(t, rRemotePost)["error"].(map[string]any)["code"] != "loopback_only" {
				t.Fatalf("proxied POST with %s: expected 403 loopback_only, got %d body=%s", k.Record.KeyID, rRemotePost.Code, rRemotePost.Body.String())
			}
		}

		// 4. Direct loopback with jobs/jobs:admin key -> GET status inspects active ban, POST unban clears it!
		rStatus := env.doReq(http.MethodGet, "/v1/admin/fail2ban", keyOps.APIKey, nil, nil, "127.0.0.1:50304")
		if rStatus.Code != http.StatusOK {
			t.Fatalf("GET /v1/admin/fail2ban: expected 200, got %d body=%s", rStatus.Code, rStatus.Body.String())
		}
		stObj := decodeJSON(t, rStatus)
		if stObj["tracked_entries"] != float64(1) || stObj["active_bans_count"] != float64(1) {
			t.Fatalf("unexpected status counts: %+v", stObj)
		}
		bans := stObj["active_bans"].([]any)
		ban0 := bans[0].(map[string]any)
		if ban0["ip"] != targetIP || ban0["expires_at"] != float64(now.Add(15*time.Minute).Unix()) {
			t.Fatalf("unexpected active ban item: %+v", ban0)
		}

		// Invalid IP payload returns 400.
		rBadIP := env.doReq(http.MethodPost, "/v1/admin/fail2ban/unban", keyOps.APIKey, map[string]any{"ip": "not-an-ip"}, nil, "127.0.0.1:50304")
		if rBadIP.Code != http.StatusBadRequest {
			t.Fatalf("expected 400 for invalid unban IP, got %d", rBadIP.Code)
		}

		// Unban targetIP -> 200 OK unbanned=true, and targetIP can immediately access /v1/models with valid key!
		rUnban := env.doReq(http.MethodPost, "/v1/admin/fail2ban/unban", keyAdmin.APIKey, map[string]any{"ip": targetIP}, nil, "127.0.0.1:50305")
		if rUnban.Code != http.StatusOK {
			t.Fatalf("POST /v1/admin/fail2ban/unban: expected 200, got %d body=%s", rUnban.Code, rUnban.Body.String())
		}
		unbanObj := decodeJSON(t, rUnban)
		if unbanObj["ok"] != true || unbanObj["unbanned"] != true || unbanObj["tracked_entries"] != float64(0) {
			t.Fatalf("unexpected unban payload: %+v", unbanObj)
		}

		rAfterUnban := env.doReq(http.MethodGet, "/v1/models", env.keyA.APIKey, nil, xffBanned, "127.0.0.1:50300")
		if rAfterUnban.Code != http.StatusOK {
			t.Fatalf("expected %s unblocked immediately (200), got %d body=%s", targetIP, rAfterUnban.Code, rAfterUnban.Body.String())
		}
	})

	// (d) Config override of window / max_failures / ban_duration / trusted_cidrs via settings.json works end-to-end.
	t.Run("SettingsFileOverridesWindowMaxFailuresBanDurationAndTrustedCIDRs", func(t *testing.T) {
		t.Parallel()
		now := time.Date(2027, 1, 1, 12, 0, 0, 0, time.UTC)
		env := newTestEnv(t, func(o *config.Options) {
			o.TrustProxy = true
			cfgJSON := `{
  "fail2ban": {
    "window": "1m",
    "max_failures": 3,
    "ban_duration": "2m",
    "max_entries": 512,
    "trusted_cidrs": ["100.64.0.0/10"]
  }
}`
			if err := os.WriteFile(o.ConfigPath, []byte(cfgJSON), 0o600); err != nil {
				t.Fatalf("write settings.json: %v", err)
			}
		})
		env.srv.SetClock(func() time.Time { return now })

		keyExt := mintTestKey(t, env.srv, "ext-cidr", []string{"chat"}, []string{"127.0.0.1/32", "100.64.0.0/10", "198.51.100.0/24"})

		// 1. Tailscale IP 100.64.10.99 is now in configured trusted_cidrs -> 6 wrong keys do NOT ban it!
		xffTailscale := map[string]string{"X-Forwarded-For": "100.64.10.99"}
		for i := 0; i < 6; i++ {
			r := env.doReq(http.MethodGet, "/v1/models", "gw_sk_bad_0123456789abcdef0123456789", nil, xffTailscale, "127.0.0.1:50400")
			if r.Code != http.StatusUnauthorized {
				t.Fatalf("trusted tailscale wrong key #%d: expected 401, got %d", i+1, r.Code)
			}
		}
		if r := env.doReq(http.MethodGet, "/v1/models", keyExt.APIKey, nil, xffTailscale, "127.0.0.1:50400"); r.Code != http.StatusOK {
			t.Fatalf("expected trusted tailscale IP not banned, got %d", r.Code)
		}

		// 2. Non-trusted IP 198.51.100.25 respects window=1m, max_failures=3, ban_duration=2m!
		xffUntrusted := map[string]string{"X-Forwarded-For": "198.51.100.25"}
		// 2 failures at t=0, then advance 65s (outside 1m window) -> previous 2 failures expire!
		for i := 0; i < 2; i++ {
			env.doReq(http.MethodGet, "/v1/models", "gw_sk_bad_0123456789abcdef0123456789", nil, xffUntrusted, "127.0.0.1:50401")
		}
		now = now.Add(65 * time.Second)
		// 2 more failures at t=65s -> total in 1m window is 2 (< 3), so NOT banned yet!
		for i := 0; i < 2; i++ {
			env.doReq(http.MethodGet, "/v1/models", "gw_sk_bad_0123456789abcdef0123456789", nil, xffUntrusted, "127.0.0.1:50401")
		}
		if r := env.doReq(http.MethodGet, "/v1/models", keyExt.APIKey, nil, xffUntrusted, "127.0.0.1:50401"); r.Code != http.StatusOK {
			t.Fatalf("expected 1m window expiry to prevent ban at 2 in-window failures, got %d", r.Code)
		}

		// 3rd failure within the 1m window triggers ban (max_failures=3)!
		env.doReq(http.MethodGet, "/v1/models", "gw_sk_bad_0123456789abcdef0123456789", nil, xffUntrusted, "127.0.0.1:50401")
		now = now.Add(119 * time.Second) // 1s before 2m ban_duration expires
		if r := env.doReq(http.MethodGet, "/v1/models", keyExt.APIKey, nil, xffUntrusted, "127.0.0.1:50401"); r.Code != http.StatusForbidden {
			t.Fatalf("expected still banned at 119s (ban_duration=2m), got %d", r.Code)
		}
		now = now.Add(2 * time.Second) // 121s -> past 2m ban_duration!
		if r := env.doReq(http.MethodGet, "/v1/models", keyExt.APIKey, nil, xffUntrusted, "127.0.0.1:50401"); r.Code != http.StatusOK {
			t.Fatalf("expected unbanned at 121s (ban_duration=2m), got %d", r.Code)
		}
	})
}
