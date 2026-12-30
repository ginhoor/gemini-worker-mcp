package server

import (
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"net"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/ginhoor/gemini-worker-mcp/gateway/internal/config"
	"github.com/ginhoor/gemini-worker-mcp/gateway/internal/keystore"
	"github.com/ginhoor/gemini-worker-mcp/gateway/internal/media"
	"github.com/ginhoor/gemini-worker-mcp/gateway/internal/queue"
)

type mockFlowUDS struct {
	t        *testing.T
	homeDir  string
	sockPath string
	dlDir    string
	server   *http.Server
	ln       net.Listener

	mu                 sync.Mutex
	healthState        string
	blockedReason      string
	credits            int
	creditsResetText   string
	planTier           string
	submitErrStatus          int
	submitErrCode            string
	submitErrMsg             string
	submitErrDetails         map[string]any
	submitErrRetryable       *bool
	healthDelay              time.Duration
	healthEntered            chan struct{}
	submitDelay              time.Duration
	submitPersisted          chan struct{}
	submitPersistBeforeDelay bool
	submitDropConnection     bool
	customModelName          string
	cancelCooperative        bool
	completeDelay            time.Duration
	completeState      string // default "done"
	completeError      string
	completeErrorCode  string
	exportDelay        time.Duration
	exportErrStatus    int
	exportErrCode      string
	exportErrMsg       string
	lastSubmitEndpoint string
	lastSubmitBody     map[string]any
	lastExportBody     map[string]any
	canceledIDs        []string
	jobs               map[string]map[string]any
	exportIdem         map[string]string // request_id -> fingerprint
	exportIdemJob      map[string]string // request_id -> export_job_id
	seq                int
}

func newMockFlowUDS(t *testing.T) *mockFlowUDS {
	t.Helper()
	// Keep unix socket path short (<104 bytes on macOS).
	dir, err := os.MkdirTemp("/tmp", "gf-gw-mock-*")
	if err != nil {
		t.Fatalf("mkdirtemp: %v", err)
	}
	dlDir := filepath.Join(dir, "dl")
	_ = os.MkdirAll(dlDir, 0o700)
	sockPath := filepath.Join(dir, "w.sock")

	m := &mockFlowUDS{
		t:                t,
		homeDir:          dir,
		sockPath:         sockPath,
		dlDir:            dlDir,
		healthState:      "idle",
		credits:          2500,
		creditsResetText: "1月1日00:00",
		planTier:         "ULTRA",
		completeDelay:    40 * time.Millisecond,
		completeState:    "done",
		exportDelay:      35 * time.Millisecond,
		jobs:             make(map[string]map[string]any),
		exportIdem:       make(map[string]string),
		exportIdemJob:    make(map[string]string),
	}

	ln, err := net.Listen("unix", sockPath)
	if err != nil {
		t.Fatalf("listen unix: %v", err)
	}
	_ = os.Chmod(sockPath, 0o600)
	m.ln = ln
	m.server = &http.Server{Handler: http.HandlerFunc(m.handle)}
	go func() { _ = m.server.Serve(ln) }()

	t.Cleanup(func() {
		ctx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
		defer cancel()
		_ = m.server.Shutdown(ctx)
		_ = ln.Close()
		_ = os.RemoveAll(dir)
	})
	return m
}

func (m *mockFlowUDS) writeSampleMP4(name string, fill byte) (string, []byte) {
	p := filepath.Join(m.dlDir, name)
	buf := make([]byte, 128*1024)
	copy(buf[4:8], "ftyp")
	for i := 8; i < len(buf); i++ {
		buf[i] = byte((i + int(fill)) % 251)
	}
	_ = os.WriteFile(p, buf, 0o600)
	return p, buf
}

func (m *mockFlowUDS) writeSampleJPEG(name string, tag byte) (string, []byte) {
	p := filepath.Join(m.dlDir, name)
	buf := []byte{0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x10, 'J', 'F', 'I', 'F', 0x00, tag, 0x01, 0x02, 0xFF, 0xD9}
	_ = os.WriteFile(p, buf, 0o600)
	return p, buf
}

func (m *mockFlowUDS) writeSamplePNG(name string, tag byte) (string, []byte) {
	p := filepath.Join(m.dlDir, name)
	buf := []byte{0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x00, 0x00, 0x00, 0x0D, 'I', 'H', 'D', 'R', tag}
	_ = os.WriteFile(p, buf, 0o600)
	return p, buf
}

func (m *mockFlowUDS) handle(w http.ResponseWriter, r *http.Request) {
	w.Header().Set("Content-Type", "application/json")
	m.mu.Lock()

	if r.Method == http.MethodGet && r.URL.Path == "/v1/health" {
		hDelay := m.healthDelay
		hCh := m.healthEntered
		if hDelay > 0 {
			m.mu.Unlock()
			if hCh != nil {
				select {
				case hCh <- struct{}{}:
				default:
				}
			}
			select {
			case <-time.After(hDelay):
			case <-r.Context().Done():
				return
			}
			m.mu.Lock()
		}
		var blocked any
		if m.blockedReason != "" {
			blocked = m.blockedReason
		}
		resp := map[string]any{
			"ok":                     true,
			"ipc_version":            "1",
			"worker_version":         "0.4.1",
			"pid":                    os.Getpid(),
			"state":                  m.healthState,
			"credits":                m.credits,
			"credits_reset_text":     m.creditsResetText,
			"credits_fetched_at_iso": "2026-12-30T12:00:00.000Z",
			"plan_tier":              m.planTier,
			"credits_exhausted":      m.credits <= 0,
			"blocked_reason":         blocked,
			"active_count":           0,
			"queued_count":           0,
			"max_running":            2,
		}
		m.mu.Unlock()
		_ = json.NewEncoder(w).Encode(resp)
		return
	}

	if r.Method == http.MethodGet && r.URL.Path == "/v1/jobs" {
		list := make([]map[string]any, 0, len(m.jobs))
		for _, j := range m.jobs {
			list = append(list, j)
		}
		b, _ := json.Marshal(map[string]any{"ok": true, "jobs": list})
		m.mu.Unlock()
		_, _ = w.Write(b)
		return
	}

	if r.Method == http.MethodPost && (r.URL.Path == "/v1/jobs/video" || r.URL.Path == "/v1/jobs/image" || r.URL.Path == "/v1/jobs/animate") {
		var body map[string]any
		_ = json.NewDecoder(r.Body).Decode(&body)
		m.lastSubmitEndpoint = r.URL.Path
		m.lastSubmitBody = body

		if m.submitErrStatus > 0 {
			st := m.submitErrStatus
			code := m.submitErrCode
			msg := m.submitErrMsg
			det := m.submitErrDetails
			retryable := false
			if m.submitErrRetryable != nil {
				retryable = *m.submitErrRetryable
			}
			m.mu.Unlock()
			w.WriteHeader(st)
			_ = json.NewEncoder(w).Encode(map[string]any{
				"ok": false,
				"error": map[string]any{
					"code":      code,
					"message":   msg,
					"retryable": retryable,
					"details":   det,
				},
			})
			return
		}

		if m.submitDropConnection && !m.submitPersistBeforeDelay {
			m.mu.Unlock()
			if hj, ok := w.(http.Hijacker); ok {
				if conn, _, hErr := hj.Hijack(); hErr == nil {
					_ = conn.Close()
					return
				}
			}
			return
		}

		if m.submitDelay > 0 && !m.submitPersistBeforeDelay {
			sd := m.submitDelay
			m.mu.Unlock()
			select {
			case <-time.After(sd):
			case <-r.Context().Done():
				return
			}
			m.mu.Lock()
		}

		kind := strings.TrimPrefix(r.URL.Path, "/v1/jobs/")
		m.seq++
		fid := fmt.Sprintf("flowjob%08d", m.seq)
		count := 1
		if n, ok := body["count"].(float64); ok && int(n) >= 1 {
			count = int(n)
		}
		est := 24 * count
		if kind == "image" {
			est = 0
		}
		modelName := "Omni 1.2 Flash"
		if kind == "image" {
			modelName = "Nano Banana 3"
		}
		if mv, ok := body["model"].(string); ok && mv != "" {
			modelName = mv
		}
		if m.customModelName != "" {
			modelName = m.customModelName
		}
		reqIDStr, _ := body["request_id"].(string)
		jobObj := map[string]any{
			"ok":                 true,
			"idempotent_replay":  false,
			"job_id":             fid,
			"request_id":         reqIDStr,
			"kind":               kind,
			"state":              "running",
			"progress":           "35%",
			"estimated_credits":  est,
			"credits_remaining":  m.credits,
			"credits_reset_text": m.creditsResetText,
			"provider_meta": map[string]any{
				"provider":         "google_flow",
				"kind":             kind,
				"model":            modelName,
				"model_input":      body["model"],
				"resolution":       body["resolution"],
				"download_quality": body["download_quality"],
				"clip_urls":        []string{},
			},
			"outputs":  []any{},
			"videos":   []any{},
			"images":   []any{},
			"previews": []any{},
			"exports":  []any{},
		}
		m.jobs[fid] = jobObj
		initBytes, _ := json.Marshal(jobObj)
		delay := m.completeDelay
		targetState := m.completeState
		targetErr := m.completeError
		targetErrCode := m.completeErrorCode
		dropAfterPersist := m.submitDropConnection && m.submitPersistBeforeDelay
		delayAfterPersist := time.Duration(0)
		var subCh chan struct{}
		if m.submitDelay > 0 && m.submitPersistBeforeDelay {
			delayAfterPersist = m.submitDelay
			subCh = m.submitPersisted
		}
		m.mu.Unlock()

		if delay >= 0 {
			go func() {
				time.Sleep(delay)
				m.mu.Lock()
				defer m.mu.Unlock()
				j, ok := m.jobs[fid]
				if !ok || j["state"] == "canceled" {
					return
				}
				j["state"] = targetState
				if targetState != "done" {
					j["error"] = targetErr
					j["error_code"] = targetErrCode
					return
				}
				j["progress"] = "100%"
				j["credits_after"] = m.credits - est
				j["credits_remaining"] = m.credits - est
				pm := j["provider_meta"].(map[string]any)
				var outputs, vids, imgs, prevs []any
				var clips []string
				for i := 0; i < count; i++ {
					clipURL := fmt.Sprintf("https://flow.google.com/project/p1/edit/clip-%s-%d", fid, i)
					clips = append(clips, clipURL)
					if kind == "image" {
						imgPath, imgBytes := m.writeSampleJPEG(fmt.Sprintf("%s_%d.jpg", fid, i), byte(i+1))
						h := sha256.Sum256(imgBytes)
						item := map[string]any{
							"index":     i,
							"kind":      "image",
							"path":      imgPath,
							"filename":  filepath.Base(imgPath),
							"mime_type": "image/jpeg",
							"bytes":     len(imgBytes),
							"sha256":    hex.EncodeToString(h[:]),
							"width":     2048,
							"height":    2048,
							"quality":   "original",
							"clip_url":  clipURL,
						}
						outputs = append(outputs, item)
						imgs = append(imgs, item)
					} else {
						mp4Path, mp4Bytes := m.writeSampleMP4(fmt.Sprintf("%s_%d.mp4", fid, i), byte(i+10))
						prevPath, _ := m.writeSamplePNG(fmt.Sprintf("%s_%d_prev.png", fid, i), byte(i+20))
						h := sha256.Sum256(mp4Bytes)
						item := map[string]any{
							"index":        i,
							"kind":         "video",
							"path":         mp4Path,
							"filename":     filepath.Base(mp4Path),
							"mime_type":    "video/mp4",
							"bytes":        len(mp4Bytes),
							"sha256":       hex.EncodeToString(h[:]),
							"width":        640,
							"height":       360,
							"duration_s":   6.0,
							"quality":      "360p",
							"clip_url":     clipURL,
							"preview_path": prevPath,
						}
						outputs = append(outputs, item)
						vids = append(vids, item)
						prevs = append(prevs, map[string]any{"index": i, "path": prevPath, "source_path": mp4Path})
					}
				}
				pm["clip_urls"] = clips
				j["outputs"] = outputs
				j["videos"] = vids
				j["images"] = imgs
				j["previews"] = prevs
			}()
		}

		if dropAfterPersist {
			if hj, ok := w.(http.Hijacker); ok {
				if conn, _, hErr := hj.Hijack(); hErr == nil {
					_ = conn.Close()
					return
				}
			}
			return
		}
		if delayAfterPersist > 0 {
			if subCh != nil {
				select {
				case subCh <- struct{}{}:
				default:
				}
			}
			select {
			case <-time.After(delayAfterPersist):
			case <-r.Context().Done():
				return
			}
		}

		w.WriteHeader(http.StatusAccepted)
		_, _ = w.Write(initBytes)
		return
	}

	if strings.HasPrefix(r.URL.Path, "/v1/jobs/") {
		rest := strings.TrimPrefix(r.URL.Path, "/v1/jobs/")
		parts := strings.Split(rest, "/")
		fid := parts[0]

		if len(parts) == 2 && parts[1] == "export" && r.Method == http.MethodPost {
			var body map[string]any
			_ = json.NewDecoder(r.Body).Decode(&body)
			m.lastExportBody = body
			if m.exportErrStatus > 0 {
				st, code, msg := m.exportErrStatus, m.exportErrCode, m.exportErrMsg
				m.mu.Unlock()
				w.WriteHeader(st)
				_ = json.NewEncoder(w).Encode(map[string]any{
					"ok":    false,
					"error": map[string]any{"code": code, "message": msg, "retryable": false, "details": map[string]any{}},
				})
				return
			}
			src, ok := m.jobs[fid]
			if !ok {
				m.mu.Unlock()
				w.WriteHeader(http.StatusNotFound)
				_ = json.NewEncoder(w).Encode(map[string]any{"ok": false, "error": map[string]any{"code": "job_not_found", "message": "not found"}})
				return
			}
			qual, _ := body["quality"].(string)
			if qual == "" {
				qual = "original"
			}
			clipIdx := 0
			if ci, ok := body["clip_index"].(float64); ok {
				clipIdx = int(ci)
			}
			reqID, _ := body["request_id"].(string)
			fp := fmt.Sprintf("%s:%d:%s", fid, clipIdx, qual)
			if reqID != "" {
				if prevFP, exists := m.exportIdem[reqID]; exists {
					if prevFP != fp {
						m.mu.Unlock()
						w.WriteHeader(http.StatusConflict)
						_ = json.NewEncoder(w).Encode(map[string]any{
							"ok":    false,
							"error": map[string]any{"code": "idempotency_conflict", "message": "request_id already used with different export parameters"},
						})
						return
					}
					eid := m.exportIdemJob[reqID]
					existing := m.jobs[eid]
					respCopy := map[string]any{}
					for k, v := range existing {
						respCopy[k] = v
					}
					respCopy["idempotent_replay"] = true
					rb, _ := json.Marshal(respCopy)
					m.mu.Unlock()
					w.WriteHeader(http.StatusAccepted)
					_, _ = w.Write(rb)
					return
				}
			}

			m.seq++
			eid := fmt.Sprintf("flowexp%08d", m.seq)
			srcKind, _ := src["kind"].(string)
			expObj := map[string]any{
				"ok":                true,
				"idempotent_replay": false,
				"job_id":            eid,
				"kind":              "export",
				"state":             "queued",
				"request_id":        reqID,
				"provider_meta": map[string]any{
					"provider":      "google_flow",
					"kind":          "export",
					"source_job_id": fid,
					"source_kind":   srcKind,
					"clip_index":    clipIdx,
					"quality":       qual,
				},
				"outputs":  []any{},
				"videos":   []any{},
				"images":   []any{},
				"previews": []any{},
			}
			m.jobs[eid] = expObj
			expInitBytes, _ := json.Marshal(expObj)
			if reqID != "" {
				m.exportIdem[reqID] = fp
				m.exportIdemJob[reqID] = eid
			}
			delay := m.exportDelay
			m.mu.Unlock()

			go func() {
				time.Sleep(delay)
				m.mu.Lock()
				defer m.mu.Unlock()
				ej := m.jobs[eid]
				ej["state"] = "done"
				if srcKind == "image" {
					p, b := m.writeSamplePNG(fmt.Sprintf("%s_%s.png", eid, qual), 0x88)
					h := sha256.Sum256(b)
					out := map[string]any{
						"index":           0,
						"kind":            "image",
						"path":            p,
						"filename":        filepath.Base(p),
						"mime_type":       "image/png",
						"bytes":           len(b),
						"sha256":          hex.EncodeToString(h[:]),
						"width":           8192,
						"height":          8192,
						"quality":         qual,
						"selected_option": "8K Ultra HD",
					}
					ej["outputs"] = []any{out}
					ej["images"] = []any{out}
				} else {
					p, b := m.writeSampleMP4(fmt.Sprintf("%s_%s.mp4", eid, qual), 0x99)
					prevP, _ := m.writeSamplePNG(fmt.Sprintf("%s_prev.png", eid), 0x77)
					h := sha256.Sum256(b)
					out := map[string]any{
						"index":           0,
						"kind":            "video",
						"path":            p,
						"filename":        filepath.Base(p),
						"mime_type":       "video/mp4",
						"bytes":           len(b),
						"sha256":          hex.EncodeToString(h[:]),
						"width":           3840,
						"height":          2160,
						"duration_s":      6.0,
						"quality":         qual,
						"selected_option": "4K Upscaled",
						"preview_path":    prevP,
					}
					ej["outputs"] = []any{out}
					ej["videos"] = []any{out}
				}
			}()

			w.WriteHeader(http.StatusAccepted)
			_, _ = w.Write(expInitBytes)
			return
		}

		if len(parts) == 2 && parts[1] == "cancel" && r.Method == http.MethodPost {
			m.canceledIDs = append(m.canceledIDs, fid)
			if j, ok := m.jobs[fid]; ok {
				if m.cancelCooperative {
					j["cancel_requested"] = true
				} else {
					j["state"] = "canceled"
					j["error"] = "canceled_by_user"
				}
				b, _ := json.Marshal(j)
				m.mu.Unlock()
				_, _ = w.Write(b)
				return
			}
			m.mu.Unlock()
			w.WriteHeader(http.StatusNotFound)
			return
		}

		if len(parts) == 1 && r.Method == http.MethodGet {
			j, ok := m.jobs[fid]
			if !ok {
				m.mu.Unlock()
				w.WriteHeader(http.StatusNotFound)
				_ = json.NewEncoder(w).Encode(map[string]any{"ok": false, "error": map[string]any{"code": "job_not_found", "message": "not found"}})
				return
			}
			// Brief poll wait if non-terminal and wait_seconds > 0
			state, _ := j["state"].(string)
			m.mu.Unlock()
			if state != "done" && state != "error" && state != "canceled" && state != "unconfirmed" && r.URL.Query().Get("wait_seconds") != "" {
				deadline := time.Now().Add(200 * time.Millisecond)
				for time.Now().Before(deadline) {
					m.mu.Lock()
					st, _ := m.jobs[fid]["state"].(string)
					m.mu.Unlock()
					if st == "done" || st == "error" || st == "canceled" || st == "unconfirmed" {
						break
					}
					time.Sleep(15 * time.Millisecond)
				}
			}
			m.mu.Lock()
			j = m.jobs[fid]
			b, _ := json.Marshal(j)
			m.mu.Unlock()
			_, _ = w.Write(b)
			return
		}
	}

	m.mu.Unlock()
	w.WriteHeader(http.StatusNotFound)
}

func sampleJPEGDataURI() string {
	jpg := []byte{0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x10, 'J', 'F', 'I', 'F', 0x00, 0x01, 0xFF, 0xD9}
	return "data:image/jpeg;base64," + base64.StdEncoding.EncodeToString(jpg)
}

func TestFlowUDSVideoAnimateImageAndExportEndToEnd(t *testing.T) {
	t.Parallel()
	mock := newMockFlowUDS(t)
	env := newTestEnv(t, func(o *config.Options) {
		o.FlowHomeDir = mock.homeDir
		o.FlowSocketPath = mock.sockPath
	})

	// 1. POST /v1/videos/generations with extended Flow parameters (n=2, flow_model=veo-lite, resolution=360p, download_quality=original, max_credits=100).
	rVid := env.doReq(http.MethodPost, "/v1/videos/generations", env.keyA.APIKey, map[string]any{
		"prompt":           "aerial drone shot over misty fjord",
		"provider":         "flow",
		"flow_model":       "veo-lite",
		"resolution":       "360p",
		"download_quality": "original",
		"duration":         6,
		"n":                2,
		"max_credits":      100,
		"aspect_ratio":     "16:9",
	}, nil, "")
	if rVid.Code != http.StatusAccepted {
		t.Fatalf("video flow submit: expected 202, got %d body=%s", rVid.Code, rVid.Body.String())
	}
	vidResp := decodeJSON(t, rVid)
	vidJobID := vidResp["job_id"].(string)

	mock.mu.Lock()
	if mock.lastSubmitEndpoint != "/v1/jobs/video" {
		t.Fatalf("expected UDS /v1/jobs/video, got %s", mock.lastSubmitEndpoint)
	}
	if mock.lastSubmitBody["model"] != "veo-lite" || mock.lastSubmitBody["resolution"] != "360p" || int(mock.lastSubmitBody["count"].(float64)) != 2 {
		t.Fatalf("unexpected UDS video body: %+v", mock.lastSubmitBody)
	}
	mock.mu.Unlock()

	// Poll until done via ?wait_seconds=5.
	rDone := env.doReq(http.MethodGet, "/v1/jobs/"+vidJobID+"?wait_seconds=5", env.keyA.APIKey, nil, nil, "")
	if rDone.Code != http.StatusOK {
		t.Fatalf("poll video job: %d body=%s", rDone.Code, rDone.Body.String())
	}
	jobObj := decodeJSON(t, rDone)
	if jobObj["state"] != "done" || jobObj["provider"] != "google_flow" || jobObj["progress"] != "100%" {
		t.Fatalf("unexpected completed Flow video job: %+v", jobObj)
	}
	if jobObj["estimated_credits"] == nil || jobObj["credits_after"] == nil {
		t.Fatalf("expected estimated_credits & credits_after on Flow job: %+v", jobObj)
	}
	if links := jobObj["links"].(map[string]any); links["export"] != "/v1/jobs/"+vidJobID+"/export" {
		t.Fatalf("expected export link on completed Flow job, got %+v", links)
	}
	mediaList := jobObj["media"].([]any)
	if len(mediaList) != 2 {
		t.Fatalf("expected 2 ingested video clips for n=2, got %d", len(mediaList))
	}

	// 2. POST /v1/jobs/{job_id}/export (secondary 4K upscale) + security & Range 206 streaming!
	// 2a. Cross-tenant Key-B MUST get 404 (zero existence leak).
	rCrossExp := env.doReq(http.MethodPost, "/v1/jobs/"+vidJobID+"/export", env.keyB.APIKey, map[string]any{
		"clip_index": 0,
		"quality":    "4k",
	}, nil, "")
	if rCrossExp.Code != http.StatusNotFound {
		t.Fatalf("cross-tenant export must return 404, got %d body=%s", rCrossExp.Code, rCrossExp.Body.String())
	}
	// 2b. Chat-only key MUST get 403 insufficient_scope.
	rChatExp := env.doReq(http.MethodPost, "/v1/jobs/"+vidJobID+"/export", env.keyChat.APIKey, map[string]any{"quality": "4k"}, nil, "")
	if rChatExp.Code != http.StatusForbidden {
		t.Fatalf("chat-only key export must return 403, got %d", rChatExp.Code)
	}
	// 2c. Forbidden local output_dir in export body -> 400 forbidden_parameter!
	rBadDir := env.doReq(http.MethodPost, "/v1/jobs/"+vidJobID+"/export", env.keyA.APIKey, map[string]any{
		"quality":    "4k",
		"output_dir": "/tmp/escape",
	}, nil, "")
	if rBadDir.Code != http.StatusBadRequest {
		t.Fatalf("forbidden output_dir on export must return 400, got %d body=%s", rBadDir.Code, rBadDir.Body.String())
	}
	// 2d. Incompatible quality ("8k" on video job) -> 422 unsupported_export!
	rBadQual := env.doReq(http.MethodPost, "/v1/jobs/"+vidJobID+"/export", env.keyA.APIKey, map[string]any{
		"clip_index": 0,
		"quality":    "8k",
	}, nil, "")
	if rBadQual.Code != http.StatusUnprocessableEntity {
		t.Fatalf("incompatible video export quality 8k must return 422, got %d body=%s", rBadQual.Code, rBadQual.Body.String())
	}

	// 2e. Valid 4K export with request_id + wait_seconds=5 -> 200 OK with download_url!
	rExp := env.doReq(http.MethodPost, "/v1/jobs/"+vidJobID+"/export?wait_seconds=5", env.keyA.APIKey, map[string]any{
		"clip_index": 0,
		"quality":    "4k",
		"request_id": "exp-4k-clip0",
	}, nil, "")
	if rExp.Code != http.StatusOK {
		t.Fatalf("valid 4K export failed: %d body=%s", rExp.Code, rExp.Body.String())
	}
	expObj := decodeJSON(t, rExp)
	if expObj["state"] != "done" || expObj["quality"] != "4k" {
		t.Fatalf("unexpected export response: %+v", expObj)
	}
	expDL, _ := expObj["download_url"].(string)
	if !strings.HasPrefix(expDL, "/v1/jobs/"+vidJobID+"/media/") || !strings.HasSuffix(expDL, ".mp4") {
		t.Fatalf("unexpected export download_url: %q", expDL)
	}
	if strings.Contains(rExp.Body.String(), mock.dlDir) || strings.Contains(rExp.Body.String(), "/tmp/") {
		t.Fatalf("export response leaked host path: %s", rExp.Body.String())
	}

	// 2f. Same request_id with DIFFERENT quality -> 409 idempotency_conflict!
	rExpConflict := env.doReq(http.MethodPost, "/v1/jobs/"+vidJobID+"/export", env.keyA.APIKey, map[string]any{
		"clip_index": 0,
		"quality":    "1080p",
		"request_id": "exp-4k-clip0",
	}, nil, "")
	if rExpConflict.Code != http.StatusConflict {
		t.Fatalf("expected 409 idempotency_conflict on conflicting export request_id, got %d body=%s", rExpConflict.Code, rExpConflict.Body.String())
	}

	// 2g. Stream exported 4K MP4 with HTTP Range 206 as Key-A, and verify Key-B is blocked with 404!
	rRange := env.doReq(http.MethodGet, expDL, env.keyA.APIKey, nil, map[string]string{"Range": "bytes=0-1023"}, "")
	if rRange.Code != http.StatusPartialContent || rRange.Body.Len() != 1024 {
		t.Fatalf("expected Range 206 (1024 bytes) for exported 4K MP4, got status=%d len=%d", rRange.Code, rRange.Body.Len())
	}
	rCrossMedia := env.doReq(http.MethodGet, expDL, env.keyB.APIKey, nil, nil, "")
	if rCrossMedia.Code != http.StatusNotFound {
		t.Fatalf("cross-tenant download of exported media must return 404, got %d", rCrossMedia.Code)
	}

	// Verify GET /v1/jobs/{vidJobID} includes the completed export in exports[] AND in media[]!
	rAfterExp := env.doReq(http.MethodGet, "/v1/jobs/"+vidJobID, env.keyA.APIKey, nil, nil, "")
	afterObj := decodeJSON(t, rAfterExp)
	exps := afterObj["exports"].([]any)
	if len(exps) != 1 || exps[0].(map[string]any)["download_url"] != expDL {
		t.Fatalf("expected export in GET /v1/jobs exports[], got %+v", exps)
	}
	if len(afterObj["media"].([]any)) != 3 {
		t.Fatalf("expected 3 media entries (2 original + 1 4k export), got %d", len(afterObj["media"].([]any)))
	}

	// 3. Dual-frame /animate via POST /v1/videos/generations with start_frame + end_frame + staging GC!
	rAnim := env.doReq(http.MethodPost, "/v1/videos/generations", env.keyA.APIKey, map[string]any{
		"provider":     "flow",
		"start_frame":  samplePNGDataURI(),
		"end_frame":    sampleJPEGDataURI(),
		"aspect_ratio": "9:16",
		"resolution":   "720p",
		"duration":     5,
	}, nil, "")
	if rAnim.Code != http.StatusAccepted {
		t.Fatalf("animate submit failed: %d body=%s", rAnim.Code, rAnim.Body.String())
	}
	animJobID := decodeJSON(t, rAnim)["job_id"].(string)
	mock.mu.Lock()
	if mock.lastSubmitEndpoint != "/v1/jobs/animate" {
		t.Fatalf("expected UDS /v1/jobs/animate for start_frame+end_frame, got %s", mock.lastSubmitEndpoint)
	}
	sfPath, _ := mock.lastSubmitBody["start_frame"].(string)
	efPath, _ := mock.lastSubmitBody["end_frame"].(string)
	mock.mu.Unlock()
	if !strings.Contains(sfPath, media.StagingDirName) || !strings.HasSuffix(sfPath, ".png") ||
		!strings.Contains(efPath, media.StagingDirName) || !strings.HasSuffix(efPath, ".jpg") {
		t.Fatalf("expected staged sandbox frame paths, got start=%q end=%q", sfPath, efPath)
	}
	// Wait for completion and confirm staging sandbox was automatically GC'd!
	rAnimDone := env.doReq(http.MethodGet, "/v1/jobs/"+animJobID+"?wait_seconds=5", env.keyA.APIKey, nil, nil, "")
	if decodeJSON(t, rAnimDone)["state"] != "done" {
		t.Fatalf("animate job did not complete: %s", rAnimDone.Body.String())
	}
	if _, err := os.Stat(filepath.Join(env.dataDir, media.StagingDirName, animJobID)); !os.IsNotExist(err) {
		t.Fatal("expected animate staging sandbox directory to be cleaned up on terminal state")
	}

	// 4. POST /v1/images/generations with Flow extensions (n=2, flow_model=nano-banana-2.1, resolution=1K, thinking=high, download_quality=2k) -> sync 200 OK with JPEG ingestion!
	rImg := env.doReq(http.MethodPost, "/v1/images/generations", env.keyA.APIKey, map[string]any{
		"prompt":           "ceramic teapot in morning sunlight",
		"provider":         "flow",
		"flow_model":       "nano-banana-2.1",
		"resolution":       "1K",
		"thinking":         "high",
		"download_quality": "2k",
		"n":                2,
		"max_credits":      0,
		"response_format":  "b64_json",
	}, nil, "")
	if rImg.Code != http.StatusOK {
		t.Fatalf("sync Flow image failed: %d body=%s", rImg.Code, rImg.Body.String())
	}
	imgResp := decodeJSON(t, rImg)
	dataArr := imgResp["data"].([]any)
	if len(dataArr) != 2 {
		t.Fatalf("expected 2 images for n=2, got %d", len(dataArr))
	}
	item0 := dataArr[0].(map[string]any)
	if item0["mime_type"] != "image/jpeg" || !strings.HasSuffix(item0["url"].(string), ".jpg") || item0["b64_json"] == "" {
		t.Fatalf("unexpected JPEG Flow image entry: %+v", item0)
	}
	// Download the JPEG via /v1/jobs/{id}/media/{sha256}.jpg
	rImgDL := env.doReq(http.MethodGet, item0["url"].(string), env.keyA.APIKey, nil, nil, "")
	if rImgDL.Code != http.StatusOK || rImgDL.Header().Get("Content-Type") != "image/jpeg" {
		t.Fatalf("JPEG media download failed: status=%d ct=%q", rImgDL.Code, rImgDL.Header().Get("Content-Type"))
	}

	// Secondary 8K image export via POST /v1/jobs/{imgJobID}/export!
	imgJobID := rImg.Header().Get("X-Gemini-Job-Id")
	rImgExp := env.doReq(http.MethodPost, "/v1/jobs/"+imgJobID+"/export?wait_seconds=5", env.keyA.APIKey, map[string]any{
		"clip_index": 0,
		"quality":    "8k",
	}, nil, "")
	if rImgExp.Code != http.StatusOK || decodeJSON(t, rImgExp)["state"] != "done" {
		t.Fatalf("image 8K export failed: %d body=%s", rImgExp.Code, rImgExp.Body.String())
	}
}

func TestFlowErrorMappingsFallbackSanitizationAndCancel(t *testing.T) {
	t.Parallel()
	mock := newMockFlowUDS(t)
	env := newTestEnv(t, func(o *config.Options) {
		o.FlowHomeDir = mock.homeDir
		o.FlowSocketPath = mock.sockPath
	})

	// 1. 429 credits_exhausted with reset text & secret/path/email/stack sanitization (and does NOT burn daily_media_quota!).
	mock.mu.Lock()
	mock.submitErrStatus = http.StatusTooManyRequests
	mock.submitErrCode = "credits_exhausted"
	mock.submitErrMsg = "credits_exhausted for user@example.com at /Users/alice/Library/Application Support/Google Flow Worker/credits.json Cookie: sid=secret123 ya29.abc1234567890\n    at Object.submit (/Users/alice/src/ipc.mjs:42:10)"
	mock.submitErrDetails = map[string]any{
		"required_credits":   24,
		"available_credits":  0,
		"credits_reset_text": "1月1日00:00",
	}
	mock.mu.Unlock()

	r429 := env.doReq(http.MethodPost, "/v1/videos/generations", env.keyA.APIKey, map[string]any{
		"prompt":   "sunset ocean",
		"provider": "flow",
	}, nil, "")
	if r429.Code != http.StatusTooManyRequests {
		t.Fatalf("expected 429 credits_exhausted, got %d body=%s", r429.Code, r429.Body.String())
	}
	body429 := r429.Body.String()
	for _, leak := range []string{"/Users/alice", "user@example.com", "sid=secret123", "ya29.abc", "ipc.mjs:42"} {
		if strings.Contains(body429, leak) {
			t.Fatalf("429 response leaked sensitive token %q: %s", leak, body429)
		}
	}
	err429 := decodeJSON(t, r429)["error"].(map[string]any)
	if err429["code"] != "credits_exhausted" || err429["credits_reset_text"] != "1月1日00:00" {
		t.Fatalf("unexpected 429 error envelope: %+v", err429)
	}

	// Verify failed Flow pre-enqueue did NOT burn keyA's daily_media_quota (0 used)!
	rUsage := env.doReq(http.MethodGet, "/v1/usage", env.keyA.APIKey, nil, nil, "")
	usageObj := decodeJSON(t, rUsage)
	if int(usageObj["key_usage"].(map[string]any)["media_jobs_used_today"].(float64)) != 0 {
		t.Fatalf("rejected Flow pre-enqueue must not burn daily_media_quota: %+v", usageObj["key_usage"])
	}

	// 2. With provider=auto on credits_exhausted -> single-shot fallback to Gemini App queue (state=queued, flowAttempted=true)!
	rAutoFallback := env.doReq(http.MethodPost, "/v1/videos/generations", env.keyA.APIKey, map[string]any{
		"prompt":   "sunset ocean auto",
		"provider": "auto",
		"duration": 8,
	}, nil, "")
	if rAutoFallback.Code != http.StatusAccepted {
		t.Fatalf("expected provider=auto to fall back to Gemini App queue (202), got %d body=%s", rAutoFallback.Code, rAutoFallback.Body.String())
	}
	fbJobID := decodeJSON(t, rAutoFallback)["job_id"].(string)
	fbRow, _ := env.srv.QueueStore().GetOwnedJob(context.Background(), fbJobID, "key-a")
	fbReqMap := queue.DecodeRequestMap(fbRow.Request)
	if fbRow.State != "queued" || fbReqMap["flowAttempted"] != true || int(fbReqMap["videoDuration"].(float64)) != 10 {
		t.Fatalf("expected clean Gemini App fallback row (state=queued, flowAttempted=true, duration=10), got state=%s req=%+v", fbRow.State, fbReqMap)
	}

	// 3. 422 credit_cap_exceeded!
	mock.mu.Lock()
	mock.submitErrStatus = http.StatusUnprocessableEntity
	mock.submitErrCode = "credit_cap_exceeded"
	mock.submitErrMsg = "Estimated 24 credits exceeds max_credits 10"
	mock.submitErrDetails = map[string]any{"estimated_credits": 24, "max_credits": 10}
	mock.mu.Unlock()

	r422 := env.doReq(http.MethodPost, "/v1/videos/generations", env.keyA.APIKey, map[string]any{
		"prompt":      "expensive clip",
		"provider":    "flow",
		"max_credits": 10,
	}, nil, "")
	if r422.Code != http.StatusUnprocessableEntity || decodeJSON(t, r422)["error"].(map[string]any)["code"] != "credit_cap_exceeded" {
		t.Fatalf("expected 422 credit_cap_exceeded, got %d body=%s", r422.Code, r422.Body.String())
	}

	// 4. 503 flow_blocked (from UDS /v1/health state=blocked) + sanitized upstream_flow in /v1/health and /v1/usage!
	mock.mu.Lock()
	mock.submitErrStatus = 0
	mock.healthState = "blocked"
	mock.blockedReason = "human_verification required for alice@example.com in /Users/alice/Library/Application Support/Google Flow Worker"
	mock.mu.Unlock()

	r503 := env.doReq(http.MethodPost, "/v1/videos/generations", env.keyA.APIKey, map[string]any{
		"prompt":   "blocked clip",
		"provider": "flow",
	}, nil, "")
	if r503.Code != http.StatusServiceUnavailable {
		t.Fatalf("expected 503 flow_blocked, got %d body=%s", r503.Code, r503.Body.String())
	}
	if strings.Contains(r503.Body.String(), "alice@example.com") || strings.Contains(r503.Body.String(), "/Users/alice") {
		t.Fatalf("503 flow_blocked leaked sensitive info: %s", r503.Body.String())
	}

	rHealth := env.doReq(http.MethodGet, "/v1/health", env.keyA.APIKey, nil, nil, "")
	hObj := decodeJSON(t, rHealth)
	uf := hObj["upstream_flow"].(map[string]any)
	if uf["source"] != "uds" || uf["state"] != "blocked" {
		t.Fatalf("unexpected /v1/health upstream_flow: %+v", uf)
	}
	if strings.Contains(rHealth.Body.String(), "alice@example.com") || strings.Contains(rHealth.Body.String(), "/Users/alice") {
		t.Fatalf("/v1/health leaked sensitive blocked_reason: %s", rHealth.Body.String())
	}

	// 5. Cancel an in-flight Flow UDS job forwards POST /v1/jobs/:flow_id/cancel and cleans staging!
	mock.mu.Lock()
	mock.healthState = "idle"
	mock.blockedReason = ""
	mock.completeDelay = 10 * time.Second
	mock.mu.Unlock()

	rRun := env.doReq(http.MethodPost, "/v1/videos/generations", env.keyA.APIKey, map[string]any{
		"prompt":      "long job to cancel",
		"provider":    "flow",
		"start_frame": samplePNGDataURI(),
	}, nil, "")
	if rRun.Code != http.StatusAccepted {
		t.Fatalf("submit cancel target: %d body=%s", rRun.Code, rRun.Body.String())
	}
	cancelJobID := decodeJSON(t, rRun)["job_id"].(string)
	rCan := env.doReq(http.MethodDelete, "/v1/jobs/"+cancelJobID, env.keyA.APIKey, nil, nil, "")
	if rCan.Code != http.StatusOK || decodeJSON(t, rCan)["state"] != "canceled" {
		t.Fatalf("cancel Flow job failed: %d body=%s", rCan.Code, rCan.Body.String())
	}
	mock.mu.Lock()
	canceledCount := len(mock.canceledIDs)
	mock.mu.Unlock()
	if canceledCount == 0 {
		t.Fatal("expected cancel forwarded to Flow UDS /v1/jobs/:id/cancel")
	}
	if _, err := os.Stat(filepath.Join(env.dataDir, media.StagingDirName, cancelJobID)); !os.IsNotExist(err) {
		t.Fatal("expected canceled Flow job staging dir cleaned up")
	}

	// 6. Flow unconfirmed terminal state MUST NOT fall back to Gemini App even when provider=auto!
	mock.mu.Lock()
	mock.completeDelay = 20 * time.Millisecond
	mock.completeState = "unconfirmed"
	mock.completeError = "chat_bind_unconfirmed"
	mock.mu.Unlock()

	rUnc := env.doReq(http.MethodPost, "/v1/videos/generations", env.keyA.APIKey, map[string]any{
		"prompt":   "unconfirmed must not double charge",
		"provider": "auto",
	}, nil, "")
	if rUnc.Code != http.StatusAccepted {
		t.Fatalf("submit unconfirmed test: %d body=%s", rUnc.Code, rUnc.Body.String())
	}
	uncID := decodeJSON(t, rUnc)["job_id"].(string)
	rUncDone := env.doReq(http.MethodGet, "/v1/jobs/"+uncID+"?wait_seconds=5", env.keyA.APIKey, nil, nil, "")
	if decodeJSON(t, rUncDone)["state"] != "unconfirmed" {
		t.Fatalf("expected unconfirmed job NOT to fall back to Gemini App, got: %s", rUncDone.Body.String())
	}
}

func TestFlowReadOnlyUsageSnapshotAndInvalidExportErrors(t *testing.T) {
	t.Parallel()
	// No UDS socket running -> /v1/usage and /v1/health read credits.json + ready.json strictly read-only.
	env := newTestEnv(t, nil)
	flowHome := filepath.Join(env.dataDir, "flow-home")
	_ = os.MkdirAll(flowHome, 0o700)
	creditsJSON, _ := json.Marshal(map[string]any{
		"credits":        420,
		"reset_text":     "Resets Jan 1 (owner@example.com)",
		"plan_tier":      "ULTRA",
		"source":         "live",
		"fetched_at":     time.Now().UnixMilli(),
		"fetched_at_iso": "2026-12-30T11:00:00.000Z",
	})
	_ = os.WriteFile(filepath.Join(flowHome, "credits.json"), creditsJSON, 0o600)

	rUsage := env.doReq(http.MethodGet, "/v1/usage", env.keyA.APIKey, nil, nil, "")
	if rUsage.Code != http.StatusOK {
		t.Fatalf("/v1/usage failed: %d body=%s", rUsage.Code, rUsage.Body.String())
	}
	uObj := decodeJSON(t, rUsage)
	uf := uObj["upstream_flow"].(map[string]any)
	if uf["source"] != "snapshot" || int(uf["credits"].(float64)) != 420 || uf["plan_tier"] != "ULTRA" {
		t.Fatalf("unexpected read-only snapshot upstream_flow: %+v", uf)
	}
	if strings.Contains(rUsage.Body.String(), "owner@example.com") {
		t.Fatalf("/v1/usage leaked email from credits.json: %s", rUsage.Body.String())
	}

	// Verify explicit provider=flow when Flow UDS is unavailable returns clear 503 (never hangs).
	rUnavail := env.doReq(http.MethodPost, "/v1/videos/generations", env.keyA.APIKey, map[string]any{
		"prompt":   "no flow daemon",
		"provider": "flow",
	}, nil, "")
	if rUnavail.Code != http.StatusServiceUnavailable || decodeJSON(t, rUnavail)["error"].(map[string]any)["code"] != "flow_unavailable" {
		t.Fatalf("expected 503 flow_unavailable when UDS unavailable, got %d body=%s", rUnavail.Code, rUnavail.Body.String())
	}

	// Verify export on a non-Flow (Gemini App) completed video job returns 422 unsupported_export.
	rGem := env.doReq(http.MethodPost, "/v1/videos/generations", env.keyA.APIKey, map[string]any{
		"prompt":   "gemini video",
		"provider": "gemini",
	}, nil, "")
	gemID := decodeJSON(t, rGem)["job_id"].(string)
	_ = env.srv.QueueStore().UpdateJobForTest(context.Background(), gemID, "done", strPtr("ok"), nil, strPtr("neon"), strPtr("conv-gem-1"), nil, nil, false)
	rGemExp := env.doReq(http.MethodPost, "/v1/jobs/"+gemID+"/export", env.keyA.APIKey, map[string]any{"quality": "4k"}, nil, "")
	if rGemExp.Code != http.StatusUnprocessableEntity || decodeJSON(t, rGemExp)["error"].(map[string]any)["code"] != "unsupported_export" {
		t.Fatalf("expected 422 unsupported_export on Gemini App job, got %d body=%s", rGemExp.Code, rGemExp.Body.String())
	}

	// Verify legacy pre-UDS binary returns 503 flow_uds_unavailable on provider=flow (no hang).
	legacyBin := filepath.Join(env.dataDir, "legacy-flow.sh")
	_ = os.WriteFile(legacyBin, []byte("#!/bin/sh\necho 'usage: google-flow-mcp mcp' >&2\nexit 1\n"), 0o755)
	envLegacy := newTestEnv(t, func(o *config.Options) {
		o.FlowBinPath = legacyBin
	})
	rLeg := envLegacy.doReq(http.MethodPost, "/v1/images/generations", envLegacy.keyA.APIKey, map[string]any{
		"prompt":   "legacy test",
		"provider": "flow",
		"async":    true,
	}, nil, "")
	if rLeg.Code != http.StatusServiceUnavailable || decodeJSON(t, rLeg)["error"].(map[string]any)["code"] != "flow_uds_unavailable" {
		t.Fatalf("expected 503 flow_uds_unavailable for legacy binary, got %d body=%s", rLeg.Code, rLeg.Body.String())
	}
	_ = bytes.NewReader(nil)
}

func TestFlowExportTenantRequestIDIsolationScopeAndParamValidation(t *testing.T) {
	t.Parallel()
	mock := newMockFlowUDS(t)
	env := newTestEnv(t, func(o *config.Options) {
		o.FlowHomeDir = mock.homeDir
		o.FlowSocketPath = mock.sockPath
	})

	// 1. Both Tenant A and Tenant B create completed Flow video jobs and export using the SAME caller request_id -> zero cross-tenant collision!
	rA := env.doReq(http.MethodPost, "/v1/videos/generations", env.keyA.APIKey, map[string]any{"prompt": "tenant a vid", "provider": "flow"}, nil, "")
	rB := env.doReq(http.MethodPost, "/v1/videos/generations", env.keyB.APIKey, map[string]any{"prompt": "tenant b vid", "provider": "flow"}, nil, "")
	if rA.Code != http.StatusAccepted || rB.Code != http.StatusAccepted {
		t.Fatalf("create tenant vids failed: A=%d B=%d", rA.Code, rB.Code)
	}
	idA := decodeJSON(t, rA)["job_id"].(string)
	idB := decodeJSON(t, rB)["job_id"].(string)
	if decodeJSON(t, env.doReq(http.MethodGet, "/v1/jobs/"+idA+"?wait_seconds=5", env.keyA.APIKey, nil, nil, ""))["state"] != "done" {
		t.Fatal("tenant A job did not complete")
	}
	if decodeJSON(t, env.doReq(http.MethodGet, "/v1/jobs/"+idB+"?wait_seconds=5", env.keyB.APIKey, nil, nil, ""))["state"] != "done" {
		t.Fatal("tenant B job did not complete")
	}

	expA := env.doReq(http.MethodPost, "/v1/jobs/"+idA+"/export?wait_seconds=5", env.keyA.APIKey, map[string]any{"quality": "720p", "request_id": "shared-req-id"}, nil, "")
	expB := env.doReq(http.MethodPost, "/v1/jobs/"+idB+"/export?wait_seconds=5", env.keyB.APIKey, map[string]any{"quality": "1080p", "request_id": "shared-req-id"}, nil, "")
	if expA.Code != http.StatusOK || expB.Code != http.StatusOK {
		t.Fatalf("expected isolated per-tenant export request_id, got A=%d (%s) B=%d (%s)", expA.Code, expA.Body.String(), expB.Code, expB.Body.String())
	}

	// 2. Images-only key attempting to export an owned video job -> 403 insufficient_scope!
	ownedVidByImgKey, err := env.srv.QueueStore().EnqueueJob(context.Background(), queue.EnqueueParams{
		OwnerKeyID:        "img-only",
		RequestPayload:    map[string]any{"op": "submit", "expectVideo": true, "mediaProvider": "flow", "gateway_flow": map[string]any{"flow_job_id": "flowjob00000001"}},
		IsMedia:           true,
		MaxConcurrentJobs: 5,
		DailyJobQuota:     200,
		DailyMediaQuota:   5,
	})
	if err != nil {
		t.Fatalf("seed owned video job: %v", err)
	}
	_ = env.srv.QueueStore().UpdateJobForTest(context.Background(), ownedVidByImgKey.Row.ID, "done", strPtr("ok"), nil, strPtr("google-flow:omni"), strPtr("google-flow:gw:flowjob00000001"), nil, nil, false)
	rScopeDeny := env.doReq(http.MethodPost, "/v1/jobs/"+ownedVidByImgKey.Row.ID+"/export", env.keyImg.APIKey, map[string]any{"quality": "720p"}, nil, "")
	if rScopeDeny.Code != http.StatusForbidden {
		t.Fatalf("expected 403 insufficient_scope for images-only key exporting video job, got %d body=%s", rScopeDeny.Code, rScopeDeny.Body.String())
	}

	// 3. Invalid Flow parameter validations -> 422 / 400!
	badCases := []struct {
		endpoint string
		body     map[string]any
		wantCode int
	}{
		{"/v1/videos/generations", map[string]any{"prompt": "x", "provider": "flow", "flow_model": "unknown-model"}, http.StatusUnprocessableEntity},
		{"/v1/videos/generations", map[string]any{"prompt": "x", "provider": "flow", "resolution": "4k"}, http.StatusUnprocessableEntity},
		{"/v1/videos/generations", map[string]any{"prompt": "x", "provider": "flow", "n": 5}, http.StatusUnprocessableEntity},
		{"/v1/videos/generations", map[string]any{"prompt": "x", "provider": "flow", "max_credits": -1}, http.StatusUnprocessableEntity},
		{"/v1/videos/generations", map[string]any{"prompt": "x", "provider": "flow", "start_frame": "file:///etc/passwd"}, http.StatusBadRequest},
		{"/v1/videos/generations", map[string]any{"prompt": "x", "provider": "flow", "start_frame": "data:image/png;base64," + base64.StdEncoding.EncodeToString([]byte("not-a-png"))}, http.StatusBadRequest},
		{"/v1/images/generations", map[string]any{"prompt": "x", "provider": "flow", "flow_model": "bad-img"}, http.StatusUnprocessableEntity},
		{"/v1/images/generations", map[string]any{"prompt": "x", "provider": "flow", "thinking": "ultra"}, http.StatusUnprocessableEntity},
		{"/v1/images/generations", map[string]any{"prompt": "x", "provider": "gemini", "n": 2}, http.StatusUnprocessableEntity},
	}
	for _, bc := range badCases {
		rec := env.doReq(http.MethodPost, bc.endpoint, env.keyA.APIKey, bc.body, nil, "")
		if rec.Code != bc.wantCode {
			t.Fatalf("%s (%+v): expected %d, got %d body=%s", bc.endpoint, bc.body, bc.wantCode, rec.Code, rec.Body.String())
		}
	}

	// 4. 409 busy error mapping from Flow UDS!
	mock.mu.Lock()
	mock.submitErrStatus = http.StatusConflict
	mock.submitErrCode = "busy"
	mock.submitErrMsg = "Worker busy"
	mock.mu.Unlock()
	rBusy := env.doReq(http.MethodPost, "/v1/videos/generations", env.keyA.APIKey, map[string]any{"prompt": "busy check", "provider": "flow"}, nil, "")
	if rBusy.Code != http.StatusConflict || decodeJSON(t, rBusy)["error"].(map[string]any)["code"] != "busy" {
		t.Fatalf("expected 409 busy, got %d body=%s", rBusy.Code, rBusy.Body.String())
	}
}

func TestFlowP1_1ExportQuotasTerminalNonRegressionAndReplayPreservation(t *testing.T) {
	t.Parallel()
	mock := newMockFlowUDS(t)
	env := newTestEnv(t, func(o *config.Options) {
		o.FlowHomeDir = mock.homeDir
		o.FlowSocketPath = mock.sockPath
	})

	// Mint a constrained key: max_concurrent_jobs=1, daily_media_quota=2.
	dm2 := 2
	keyTight, err := env.srv.KeyStore().CreateKey(keystore.CreateOptions{
		KeyID:             "tight-key",
		Label:             "Tight Quota Tenant",
		Scopes:            []string{"chat", "images", "videos", "jobs:read", "usage:read"},
		AllowedCIDRs:      []string{"127.0.0.1/32"},
		RPMLimit:          500,
		MaxConcurrentJobs: 1,
		DailyJobQuota:     100,
		DailyMediaQuota:   &dm2,
	})
	if err != nil {
		t.Fatalf("create tight-key: %v", err)
	}

	// Mint a zero-media-quota key: daily_media_quota=0.
	dm0 := 0
	keyZeroMedia, err := env.srv.KeyStore().CreateKey(keystore.CreateOptions{
		KeyID:             "zero-media-key",
		Label:             "Zero Media Quota",
		Scopes:            []string{"videos", "jobs:read"},
		AllowedCIDRs:      []string{"127.0.0.1/32"},
		RPMLimit:          500,
		MaxConcurrentJobs: 5,
		DailyJobQuota:     100,
		DailyMediaQuota:   &dm0,
	})
	if err != nil {
		t.Fatalf("create zero-media-key: %v", err)
	}

	// 1. Video #1 succeeds -> media_jobs_used_today = 1.
	rVid := env.doReq(http.MethodPost, "/v1/videos/generations", keyTight.APIKey, map[string]any{
		"prompt":   "quota video",
		"provider": "flow",
	}, nil, "")
	if rVid.Code != http.StatusAccepted {
		t.Fatalf("video submit failed: %d body=%s", rVid.Code, rVid.Body.String())
	}
	vidID := decodeJSON(t, rVid)["job_id"].(string)
	if decodeJSON(t, env.doReq(http.MethodGet, "/v1/jobs/"+vidID+"?wait_seconds=5", keyTight.APIKey, nil, nil, ""))["state"] != "done" {
		t.Fatal("video job did not complete")
	}

	// 2. Failed upstream export (422) rolls back reservation and does NOT burn daily_media_quota.
	mock.mu.Lock()
	mock.exportErrStatus = http.StatusUnprocessableEntity
	mock.exportErrCode = "unsupported_export"
	mock.exportErrMsg = "clip unavailable"
	mock.mu.Unlock()
	rExpFail := env.doReq(http.MethodPost, "/v1/jobs/"+vidID+"/export", keyTight.APIKey, map[string]any{
		"quality":    "720p",
		"request_id": "exp-failed-rollback",
	}, nil, "")
	if rExpFail.Code != http.StatusUnprocessableEntity {
		t.Fatalf("expected 422 on mock export failure, got %d body=%s", rExpFail.Code, rExpFail.Body.String())
	}
	mock.mu.Lock()
	mock.exportErrStatus = 0
	mock.exportDelay = 250 * time.Millisecond
	mock.mu.Unlock()

	// 3. In-flight export consumes max_concurrent_jobs=1 (concurrent export & new video rejected with 429 concurrency_limit_exceeded).
	rExp1 := env.doReq(http.MethodPost, "/v1/jobs/"+vidID+"/export", keyTight.APIKey, map[string]any{
		"quality":    "720p",
		"request_id": "exp-quota-1",
	}, nil, "")
	if rExp1.Code != http.StatusAccepted {
		t.Fatalf("expected 202 async export #1, got %d body=%s", rExp1.Code, rExp1.Body.String())
	}
	rExpConcurrent := env.doReq(http.MethodPost, "/v1/jobs/"+vidID+"/export", keyTight.APIKey, map[string]any{
		"quality":    "1080p",
		"request_id": "exp-concurrent-blocked",
	}, nil, "")
	if rExpConcurrent.Code != http.StatusTooManyRequests || decodeJSON(t, rExpConcurrent)["error"].(map[string]any)["x_limit_kind"] != "max_concurrent_jobs" {
		t.Fatalf("expected 429 max_concurrent_jobs while export in-flight, got %d body=%s", rExpConcurrent.Code, rExpConcurrent.Body.String())
	}

	// Wait for export #1 to finish via idempotent replay with wait_seconds=5 (does NOT consume extra quota).
	rExp1Done := env.doReq(http.MethodPost, "/v1/jobs/"+vidID+"/export?wait_seconds=5", keyTight.APIKey, map[string]any{
		"quality":    "720p",
		"request_id": "exp-quota-1",
	}, nil, "")
	if rExp1Done.Code != http.StatusOK {
		t.Fatalf("export #1 replay wait failed: %d body=%s", rExp1Done.Code, rExp1Done.Body.String())
	}
	exp1Obj := decodeJSON(t, rExp1Done)
	if exp1Obj["state"] != "done" || exp1Obj["idempotent_replay"] != true {
		t.Fatalf("expected completed replayed export #1, got %+v", exp1Obj)
	}
	exp1DL := exp1Obj["download_url"].(string)
	exp1SHA := exp1Obj["sha256"].(string)
	exp1ID := exp1Obj["export_job_id"].(string)

	// 4. daily_media_quota=2 is now saturated (1 video + 1 export = 2) -> new export MUST fail 429 daily_media_quota!
	rExpQuota := env.doReq(http.MethodPost, "/v1/jobs/"+vidID+"/export", keyTight.APIKey, map[string]any{
		"quality":    "1080p",
		"request_id": "exp-quota-2-over-limit",
	}, nil, "")
	if rExpQuota.Code != http.StatusTooManyRequests || decodeJSON(t, rExpQuota)["error"].(map[string]any)["x_limit_kind"] != "daily_media_quota" {
		t.Fatalf("expected 429 daily_media_quota on 2nd export, got %d body=%s", rExpQuota.Code, rExpQuota.Body.String())
	}

	// 5. Delete Flow's source download directory, then replay exp-quota-1 -> MUST preserve local done asset (200 OK, NOT overwrite to error!).
	if err := os.RemoveAll(mock.dlDir); err != nil {
		t.Fatalf("remove mock dlDir: %v", err)
	}
	rExpReplayAfterDelete := env.doReq(http.MethodPost, "/v1/jobs/"+vidID+"/export", keyTight.APIKey, map[string]any{
		"quality":    "720p",
		"request_id": "exp-quota-1",
	}, nil, "")
	if rExpReplayAfterDelete.Code != http.StatusOK {
		t.Fatalf("replay after Flow downloads cleanup must still return 200 OK, got %d body=%s", rExpReplayAfterDelete.Code, rExpReplayAfterDelete.Body.String())
	}
	replayedObj := decodeJSON(t, rExpReplayAfterDelete)
	if replayedObj["state"] != "done" || replayedObj["download_url"] != exp1DL || replayedObj["sha256"] != exp1SHA {
		t.Fatalf("replay clobbered completed export record: %+v", replayedObj)
	}
	rServeAfterDelete := env.doReq(http.MethodGet, exp1DL, keyTight.APIKey, nil, nil, "")
	if rServeAfterDelete.Code != http.StatusOK {
		t.Fatalf("local whitelisted export media should still stream 200 OK, got %d", rServeAfterDelete.Code)
	}

	// 6. Direct UpsertFlowExport terminal non-regression guard: stale 'queued' or failed replay 'error' CANNOT overwrite 'done'.
	_, keptQueued, err := env.srv.QueueStore().UpsertFlowExport(context.Background(), vidID, "tight-key", queue.FlowExportRecord{
		ExportJobID:     exp1ID,
		FlowExportJobID: exp1ID,
		RequestID:       "exp-quota-1",
		ClipIndex:       0,
		Quality:         "720p",
		State:           "queued",
	}, "", nil, nil)
	if err != nil || keptQueued.State != "done" || keptQueued.DownloadURL != exp1DL {
		t.Fatalf("UpsertFlowExport regressed terminal done->queued: rec=%+v err=%v", keptQueued, err)
	}
	badErr := "export_ingest_failed"
	_, keptErr, err := env.srv.QueueStore().UpsertFlowExport(context.Background(), vidID, "tight-key", queue.FlowExportRecord{
		ExportJobID:     exp1ID,
		FlowExportJobID: exp1ID,
		RequestID:       "exp-quota-1",
		ClipIndex:       0,
		Quality:         "720p",
		State:           "error",
		Error:           &badErr,
	}, "", nil, nil)
	if err != nil || keptErr.State != "done" || keptErr.DownloadURL != exp1DL || keptErr.SHA256 != exp1SHA {
		t.Fatalf("UpsertFlowExport clobbered completed export with error: rec=%+v err=%v", keptErr, err)
	}

	// 7. Zero daily_media_quota key attempting export on a seeded owned Flow job -> 429 daily_media_quota_exceeded.
	seededZero, err := env.srv.QueueStore().ReserveFlowJob(context.Background(), queue.EnqueueParams{
		OwnerKeyID:        "zero-media-key",
		RequestPayload:    map[string]any{"op": "submit", "expectVideo": true, "mediaProvider": "flow", "gateway_flow": map[string]any{"flow_job_id": "flowjob00000001"}},
		IsMedia:           false, // bypass initial creation quota to test export gate directly
		MaxConcurrentJobs: 5,
		DailyJobQuota:     100,
		DailyMediaQuota:   0,
	})
	if err != nil {
		t.Fatalf("seed zero-media job: %v", err)
	}
	_ = env.srv.QueueStore().UpdateJobForTest(context.Background(), seededZero.Row.ID, "done", strPtr("ok"), nil, strPtr("google-flow:omni"), strPtr("google-flow:gw:flowjob00000001"), nil, nil, false)
	rZeroExp := env.doReq(http.MethodPost, "/v1/jobs/"+seededZero.Row.ID+"/export", keyZeroMedia.APIKey, map[string]any{"quality": "720p"}, nil, "")
	if rZeroExp.Code != http.StatusTooManyRequests || decodeJSON(t, rZeroExp)["error"].(map[string]any)["x_limit_kind"] != "daily_media_quota" {
		t.Fatalf("expected 429 daily_media_quota for zero-media key, got %d body=%s", rZeroExp.Code, rZeroExp.Body.String())
	}

	// 8. MaxExportsPerJob (16) cap returns 429 key_quota_exceeded (x_limit_kind: max_exports_per_job).
	dm50 := 50
	keyBig, err := env.srv.KeyStore().CreateKey(keystore.CreateOptions{
		KeyID:             "big-quota-key",
		Label:             "High Quota",
		Scopes:            []string{"videos", "jobs:read"},
		AllowedCIDRs:      []string{"127.0.0.1/32"},
		RPMLimit:          500,
		MaxConcurrentJobs: 15,
		DailyJobQuota:     500,
		DailyMediaQuota:   &dm50,
	})
	if err != nil {
		t.Fatalf("create big-quota-key: %v", err)
	}
	existingExps := make([]queue.FlowExportRecord, 0, queue.MaxExportsPerJob)
	for i := 0; i < queue.MaxExportsPerJob; i++ {
		existingExps = append(existingExps, queue.FlowExportRecord{
			ExportJobID: fmt.Sprintf("done-exp-%02d", i),
			ClipIndex:   0,
			Quality:     "720p",
			State:       "done",
			CreatedAt:   time.Now().Unix(),
		})
	}
	seededCap, err := env.srv.QueueStore().ReserveFlowJob(context.Background(), queue.EnqueueParams{
		OwnerKeyID: "big-quota-key",
		RequestPayload: map[string]any{
			"op":            "submit",
			"expectVideo":   true,
			"mediaProvider": "flow",
			"gateway_flow": map[string]any{
				"flow_job_id": "flowjob00000001",
				"exports":     existingExps,
			},
		},
		IsMedia:           true,
		MaxConcurrentJobs: 15,
		DailyJobQuota:     500,
		DailyMediaQuota:   50,
	})
	if err != nil {
		t.Fatalf("seed max-exports job: %v", err)
	}
	_ = env.srv.QueueStore().UpdateJobForTest(context.Background(), seededCap.Row.ID, "done", strPtr("ok"), nil, strPtr("google-flow:omni"), strPtr("google-flow:gw:flowjob00000001"), nil, nil, false)
	rCapExp := env.doReq(http.MethodPost, "/v1/jobs/"+seededCap.Row.ID+"/export", keyBig.APIKey, map[string]any{"quality": "4k"}, nil, "")
	if rCapExp.Code != http.StatusTooManyRequests {
		t.Fatalf("expected 429 on MaxExportsPerJob cap, got %d body=%s", rCapExp.Code, rCapExp.Body.String())
	}
	capErr := decodeJSON(t, rCapExp)["error"].(map[string]any)
	if capErr["x_limit_kind"] != "max_exports_per_job" {
		t.Fatalf("expected x_limit_kind=max_exports_per_job, got %+v", capErr)
	}
}

func TestFlowP1_2AutoFallbackDisconnectAndAmbiguousSubmitSafety(t *testing.T) {
	t.Parallel()
	mock := newMockFlowUDS(t)
	env := newTestEnv(t, func(o *config.Options) {
		o.FlowHomeDir = mock.homeDir
		o.FlowSocketPath = mock.sockPath
	})

	doCtxReq := func(ctx context.Context, body map[string]any) *httptest.ResponseRecorder {
		raw, _ := json.Marshal(body)
		req := httptest.NewRequest(http.MethodPost, "/v1/videos/generations", bytes.NewReader(raw)).WithContext(ctx)
		req.RemoteAddr = "127.0.0.1:45678"
		req.Header.Set("Authorization", "Bearer "+env.keyA.APIKey)
		req.Header.Set("Content-Type", "application/json")
		rec := httptest.NewRecorder()
		env.srv.ServeHTTP(rec, req)
		return rec
	}

	// 1. Client disconnects during Flow Health under provider=auto -> MUST NOT fall back to Gemini App queue!
	healthCh := make(chan struct{}, 1)
	mock.mu.Lock()
	mock.healthDelay = 2 * time.Second
	mock.healthEntered = healthCh
	mock.mu.Unlock()
	ctx1, cancel1 := context.WithCancel(context.Background())
	go func() {
		<-healthCh
		cancel1()
	}()
	rec1 := doCtxReq(ctx1, map[string]any{"prompt": "cancel during health", "provider": "auto"})
	if rec1.Code == http.StatusAccepted {
		t.Fatalf("client cancel during Flow health must not enqueue fallback job: %d body=%s", rec1.Code, rec1.Body.String())
	}
	jobsAfter1, _ := env.srv.QueueStore().ListOwnedJobs(context.Background(), "key-a", "", 50)
	if len(jobsAfter1) != 0 {
		t.Fatalf("expected 0 jobs after client disconnect during Flow health, got %d (%+v)", len(jobsAfter1), jobsAfter1)
	}

	// 2. Client disconnects during Flow Submit AFTER Flow persisted the job -> reconciles via FindJobByRequestID,
	//    cancels upstream on Flow, and creates ZERO Gemini App fallback jobs!
	subCh := make(chan struct{}, 1)
	mock.mu.Lock()
	mock.healthDelay = 0
	mock.healthEntered = nil
	mock.submitDelay = 2 * time.Second
	mock.submitPersisted = subCh
	mock.submitPersistBeforeDelay = true
	mock.completeDelay = 10 * time.Second
	mock.mu.Unlock()
	ctx2, cancel2 := context.WithCancel(context.Background())
	go func() {
		<-subCh
		cancel2()
	}()
	rec2 := doCtxReq(ctx2, map[string]any{"prompt": "cancel after flow persist", "provider": "auto"})
	if rec2.Code == http.StatusAccepted {
		t.Fatalf("client cancel during submit should not return 202: %d body=%s", rec2.Code, rec2.Body.String())
	}
	jobsAfter2, _ := env.srv.QueueStore().ListOwnedJobs(context.Background(), "key-a", "", 50)
	for _, j := range jobsAfter2 {
		if j.State == "queued" {
			t.Fatalf("client disconnect during Flow submit must NEVER fall back to Gemini App queue: %+v", j)
		}
	}
	mock.mu.Lock()
	canceledLen := len(mock.canceledIDs)
	mock.mu.Unlock()
	if canceledLen == 0 {
		t.Fatal("expected reconciled cancel forwarded to Flow UDS after client disconnect")
	}

	// 3. Post-dial EOF after Flow persisted the job under provider=auto -> reconciles & binds Flow job (ZERO Gemini fallback)!
	mock.mu.Lock()
	mock.submitDelay = 0
	mock.submitDropConnection = true
	mock.submitPersistBeforeDelay = true
	mock.completeDelay = 30 * time.Millisecond
	mock.mu.Unlock()
	rec3 := env.doReq(http.MethodPost, "/v1/videos/generations", env.keyA.APIKey, map[string]any{
		"prompt":   "eof after flow persist",
		"provider": "auto",
	}, nil, "")
	if rec3.Code != http.StatusAccepted {
		t.Fatalf("expected reconciled 202 when Flow persisted job before EOF, got %d body=%s", rec3.Code, rec3.Body.String())
	}
	rec3ID := decodeJSON(t, rec3)["job_id"].(string)
	r3Done := env.doReq(http.MethodGet, "/v1/jobs/"+rec3ID+"?wait_seconds=5", env.keyA.APIKey, nil, nil, "")
	r3Obj := decodeJSON(t, r3Done)
	if r3Obj["state"] != "done" || r3Obj["provider"] != "google_flow" {
		t.Fatalf("expected reconciled job to finish on google_flow (no Gemini double-execution), got %+v", r3Obj)
	}

	// 4. Post-dial EOF when Flow UDS dies immediately after POST (probe also fails) -> marks unconfirmed, NEVER falls back to Gemini!
	mockDead := newMockFlowUDS(t)
	envDead := newTestEnv(t, func(o *config.Options) {
		o.FlowHomeDir = mockDead.homeDir
		o.FlowSocketPath = mockDead.sockPath
	})
	mockDead.mu.Lock()
	mockDead.submitDropConnection = true
	mockDead.submitPersistBeforeDelay = false
	mockDead.mu.Unlock()
	// Wrap mockDead server to close listener synchronously on first POST before dropping conn so probe also fails.
	origHandler := mockDead.server.Handler
	mockDead.server.Handler = http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Method == http.MethodPost && r.URL.Path == "/v1/jobs/video" {
			_ = mockDead.ln.Close()
			_ = os.Remove(mockDead.sockPath)
		}
		origHandler.ServeHTTP(w, r)
	})
	rec4 := envDead.doReq(http.MethodPost, "/v1/videos/generations", envDead.keyA.APIKey, map[string]any{
		"prompt":   "uds died mid submit",
		"provider": "auto",
	}, nil, "")
	if rec4.Code != http.StatusBadGateway {
		t.Fatalf("expected 502 unconfirmed_send when Flow UDS dies mid-submit, got %d body=%s", rec4.Code, rec4.Body.String())
	}
	deadJobs, _ := envDead.srv.QueueStore().ListOwnedJobs(context.Background(), "key-a", "", 10)
	if len(deadJobs) != 1 || deadJobs[0].State != "unconfirmed" {
		t.Fatalf("expected single unconfirmed job (no blind delete, no Gemini fallback), got %+v", deadJobs)
	}
}

func TestFlowP1_3StartupRecoveryAndZombieSubmittingCancellation(t *testing.T) {
	t.Parallel()
	mock := newMockFlowUDS(t)
	env := newTestEnv(t, func(o *config.Options) {
		o.FlowHomeDir = mock.homeDir
		o.FlowSocketPath = mock.sockPath
	})

	// Seed 1: Interrupted google-flow:gw:submitting zombie with staged file (absent from Flow UDS).
	subRes, err := env.srv.QueueStore().ReserveFlowJob(context.Background(), queue.EnqueueParams{
		OwnerKeyID:        "key-a",
		RequestPayload:    map[string]any{"op": "submit", "expectVideo": true, "mediaProvider": "flow"},
		IsMedia:           true,
		MaxConcurrentJobs: 5,
		DailyJobQuota:     200,
		DailyMediaQuota:   5,
	})
	if err != nil {
		t.Fatalf("seed submitting row: %v", err)
	}
	subID := subRes.Row.ID
	_, _, err = media.StageReferenceImages(env.dataDir, subID, []media.DecodedImage{{Bytes: []byte{0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A}, MimeType: "image/png", Ext: "png"}})
	if err != nil {
		t.Fatalf("stage for submitting row: %v", err)
	}

	// Seed 2: Bound running google-flow:gw:<flowJobID> row whose upstream job already completed on mock Flow UDS.
	mp4Path, mp4Bytes := mock.writeSampleMP4("recover_0.mp4", 0x33)
	mp4Sum := sha256.Sum256(mp4Bytes)
	mock.mu.Lock()
	mock.jobs["flowrecover01"] = map[string]any{
		"ok":                true,
		"job_id":            "flowrecover01",
		"kind":              "video",
		"state":             "done",
		"progress":          "100%",
		"estimated_credits": 24,
		"credits_after":     2476,
		"provider_meta":     map[string]any{"model": "Omni 1.2 Flash"},
		"outputs": []any{map[string]any{
			"index": 0, "kind": "video", "path": mp4Path, "filename": filepath.Base(mp4Path),
			"mime_type": "video/mp4", "bytes": len(mp4Bytes), "sha256": hex.EncodeToString(mp4Sum[:]),
			"width": 640, "height": 360, "duration_s": 6.0, "quality": "360p",
		}},
		"videos": []any{map[string]any{
			"index": 0, "kind": "video", "path": mp4Path, "filename": filepath.Base(mp4Path),
			"mime_type": "video/mp4", "bytes": len(mp4Bytes), "sha256": hex.EncodeToString(mp4Sum[:]),
			"width": 640, "height": 360, "duration_s": 6.0, "quality": "360p",
		}},
	}
	mock.jobs["flowexp_rec01"] = map[string]any{
		"ok":     true,
		"job_id": "flowexp_rec01",
		"kind":   "export",
		"state":  "done",
		"outputs": []any{map[string]any{
			"index": 0, "kind": "video", "path": mp4Path, "filename": filepath.Base(mp4Path),
			"mime_type": "video/mp4", "bytes": len(mp4Bytes), "sha256": hex.EncodeToString(mp4Sum[:]),
			"width": 3840, "height": 2160, "duration_s": 6.0, "quality": "4k",
		}},
	}
	mock.mu.Unlock()

	runRes, err := env.srv.QueueStore().ReserveFlowJob(context.Background(), queue.EnqueueParams{
		OwnerKeyID:        "key-a",
		RequestPayload:    map[string]any{"op": "submit", "expectVideo": true, "mediaProvider": "flow"},
		IsMedia:           true,
		MaxConcurrentJobs: 5,
		DailyJobQuota:     200,
		DailyMediaQuota:   5,
	})
	if err != nil {
		t.Fatalf("seed running row: %v", err)
	}
	runID := runRes.Row.ID
	_, err = env.srv.QueueStore().BindFlowJob(context.Background(), runID, "flowrecover01", "google-flow:Omni 1.2 Flash", queue.FlowJobMetadata{
		FlowJobID: "flowrecover01",
		FlowKind:  "video",
		FlowState: "running",
	})
	if err != nil {
		t.Fatalf("bind running row: %v", err)
	}

	// Seed 3: Completed Flow job with BOTH a 'submitting' export placeholder AND a bound 'running' export.
	expSrcRes, err := env.srv.QueueStore().ReserveFlowJob(context.Background(), queue.EnqueueParams{
		OwnerKeyID: "key-a",
		RequestPayload: map[string]any{
			"op":            "submit",
			"expectVideo":   true,
			"mediaProvider": "flow",
			"gateway_flow": map[string]any{
				"flow_job_id": "flowrecover01",
				"exports": []queue.FlowExportRecord{
					{ExportJobID: "pending-dead1111", ClipIndex: 0, Quality: "720p", State: "submitting", CreatedAt: time.Now().Unix()},
					{ExportJobID: "flowexp_rec01", FlowExportJobID: "flowexp_rec01", ClipIndex: 0, Quality: "4k", State: "running", CreatedAt: time.Now().Unix()},
				},
			},
		},
		IsMedia:           true,
		MaxConcurrentJobs: 5,
		DailyJobQuota:     200,
		DailyMediaQuota:   5,
	})
	if err != nil {
		t.Fatalf("seed export recovery row: %v", err)
	}
	expSrcID := expSrcRes.Row.ID
	_ = env.srv.QueueStore().UpdateJobForTest(context.Background(), expSrcID, "done", strPtr("ok"), nil, strPtr("google-flow:omni"), strPtr("google-flow:gw:flowrecover01"), nil, nil, false)

	// Trigger startup recovery WITHOUT any client GET /v1/jobs/{id} calls!
	env.srv.RecoverInflightFlowJobs(context.Background())

	// Verify Seed 1 ('submitting') immediately became 'unconfirmed' and staging cleaned up.
	subAfter, _ := env.srv.QueueStore().GetOwnedJob(context.Background(), subID, "key-a")
	if subAfter == nil || subAfter.State != "unconfirmed" {
		t.Fatalf("expected interrupted submitting job to recover to unconfirmed, got %+v", subAfter)
	}
	if _, err := os.Stat(filepath.Join(env.dataDir, media.StagingDirName, subID)); !os.IsNotExist(err) {
		t.Fatal("expected submitting zombie staging directory cleaned up on startup recovery")
	}

	// Verify Seed 2 (bound running job) and Seed 3 (pending exports) drain automatically via resumed syncers!
	deadline := time.Now().Add(3 * time.Second)
	for time.Now().Before(deadline) {
		rRow, _ := env.srv.QueueStore().GetOwnedJob(context.Background(), runID, "key-a")
		eRow, _ := env.srv.QueueStore().GetOwnedJob(context.Background(), expSrcID, "key-a")
		if rRow != nil && rRow.State == "done" && eRow != nil {
			meta := queue.ExtractFlowJobMetadata(eRow.Request)
			if meta != nil && len(meta.Exports) == 2 && meta.Exports[0].State == "unconfirmed" && meta.Exports[1].State == "done" {
				break
			}
		}
		time.Sleep(25 * time.Millisecond)
	}
	rRow, _ := env.srv.QueueStore().GetOwnedJob(context.Background(), runID, "key-a")
	if rRow == nil || rRow.State != "done" {
		t.Fatalf("expected bound Flow job to auto-complete via startup recovery without GET polling, got %+v", rRow)
	}
	eRow, _ := env.srv.QueueStore().GetOwnedJob(context.Background(), expSrcID, "key-a")
	eMeta := queue.ExtractFlowJobMetadata(eRow.Request)
	if eMeta == nil || len(eMeta.Exports) != 2 || eMeta.Exports[0].State != "unconfirmed" || eMeta.Exports[1].State != "done" {
		t.Fatalf("expected submitting export=unconfirmed & bound export=done, got %+v", eMeta)
	}
	activeCount, _ := env.srv.QueueStore().CountActiveOwnedJobs(context.Background(), "key-a")
	if activeCount != 0 {
		t.Fatalf("expected 0 leaked active concurrency slots after recovery, got %d", activeCount)
	}

	// 2. DELETE /v1/jobs/{id} on a stuck google-flow:gw:submitting row cancels cleanly (200, state=canceled, cleans staging, no .cancel file).
	zombieRes, err := env.srv.QueueStore().ReserveFlowJob(context.Background(), queue.EnqueueParams{
		OwnerKeyID:        "key-b",
		RequestPayload:    map[string]any{"op": "submit", "expectVideo": true, "mediaProvider": "flow"},
		IsMedia:           true,
		MaxConcurrentJobs: 5,
		DailyJobQuota:     200,
		DailyMediaQuota:   5,
	})
	if err != nil {
		t.Fatalf("seed zombie row: %v", err)
	}
	zombieID := zombieRes.Row.ID
	_, _, _ = media.StageReferenceImages(env.dataDir, zombieID, []media.DecodedImage{{Bytes: []byte{0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A}, MimeType: "image/png", Ext: "png"}})
	rCanZombie := env.doReq(http.MethodDelete, "/v1/jobs/"+zombieID, env.keyB.APIKey, nil, nil, "")
	if rCanZombie.Code != http.StatusOK || decodeJSON(t, rCanZombie)["state"] != "canceled" {
		t.Fatalf("expected 200 canceled on submitting zombie DELETE, got %d body=%s", rCanZombie.Code, rCanZombie.Body.String())
	}
	if _, err := os.Stat(filepath.Join(env.dataDir, media.StagingDirName, zombieID)); !os.IsNotExist(err) {
		t.Fatal("expected canceled zombie staging dir removed")
	}
	if _, err := os.Stat(filepath.Join(env.dataDir, zombieID+".cancel")); !os.IsNotExist(err) {
		t.Fatal("must NOT write orphan .cancel file for gateway Flow job")
	}

	// 3. Cooperative cancel sets cancel_requested=true and preserves it in GET /v1/jobs/{id}.
	mock.mu.Lock()
	mock.completeDelay = 10 * time.Second
	mock.cancelCooperative = true
	mock.mu.Unlock()
	rCoop := env.doReq(http.MethodPost, "/v1/videos/generations", env.keyB.APIKey, map[string]any{"prompt": "coop cancel", "provider": "flow"}, nil, "")
	if rCoop.Code != http.StatusAccepted {
		t.Fatalf("submit coop job: %d body=%s", rCoop.Code, rCoop.Body.String())
	}
	coopID := decodeJSON(t, rCoop)["job_id"].(string)
	rCoopDel := env.doReq(http.MethodDelete, "/v1/jobs/"+coopID, env.keyB.APIKey, nil, nil, "")
	if rCoopDel.Code != http.StatusOK {
		t.Fatalf("cooperative cancel failed: %d body=%s", rCoopDel.Code, rCoopDel.Body.String())
	}
	coopDelObj := decodeJSON(t, rCoopDel)
	if coopDelObj["state"] != "running" || coopDelObj["cancel_requested"] != true {
		t.Fatalf("expected state=running, cancel_requested=true on cooperative cancel, got %+v", coopDelObj)
	}
	rCoopGet := env.doReq(http.MethodGet, "/v1/jobs/"+coopID, env.keyB.APIKey, nil, nil, "")
	if decodeJSON(t, rCoopGet)["cancel_requested"] != true {
		t.Fatalf("expected GET /v1/jobs to preserve cancel_requested=true, got %s", rCoopGet.Body.String())
	}

	// 4. DELETE /v1/jobs/{id} on bound Flow job when UDS is unreachable returns 503 flow_unavailable (NEVER writes .cancel file!).
	envDown := newTestEnv(t, nil) // UDS disabled/unreachable
	downRes, err := envDown.srv.QueueStore().ReserveFlowJob(context.Background(), queue.EnqueueParams{
		OwnerKeyID:        "key-a",
		RequestPayload:    map[string]any{"op": "submit", "expectVideo": true, "mediaProvider": "flow"},
		IsMedia:           true,
		MaxConcurrentJobs: 5,
		DailyJobQuota:     200,
		DailyMediaQuota:   5,
	})
	if err != nil {
		t.Fatalf("seed down row: %v", err)
	}
	_, _ = envDown.srv.QueueStore().BindFlowJob(context.Background(), downRes.Row.ID, "flowbound999", "google-flow:omni", queue.FlowJobMetadata{FlowJobID: "flowbound999", FlowState: "running"})
	rCanDown := envDown.doReq(http.MethodDelete, "/v1/jobs/"+downRes.Row.ID, envDown.keyA.APIKey, nil, nil, "")
	if rCanDown.Code != http.StatusServiceUnavailable || decodeJSON(t, rCanDown)["error"].(map[string]any)["code"] != "flow_unavailable" {
		t.Fatalf("expected 503 flow_unavailable when UDS unreachable on cancel, got %d body=%s", rCanDown.Code, rCanDown.Body.String())
	}
	if _, err := os.Stat(filepath.Join(envDown.dataDir, downRes.Row.ID+".cancel")); !os.IsNotExist(err) {
		t.Fatal("must NOT fall back to writing .cancel file when Flow UDS is unreachable")
	}
}

func TestFlowP2HardeningExportGateContractsAndModelSanitization(t *testing.T) {
	t.Parallel()
	mock := newMockFlowUDS(t)
	env := newTestEnv(t, func(o *config.Options) {
		o.FlowHomeDir = mock.homeDir
		o.FlowSocketPath = mock.sockPath
	})

	// P2-1: POST /v1/jobs/{id}/export is ALWAYS routed to longGate (even without query wait_seconds),
	// so body wait_seconds cannot starve shortGate!
	reqNoQuery := httptest.NewRequest(http.MethodPost, "/v1/jobs/0123456789abcdef0123456789abcdef/export", strings.NewReader(`{"quality":"4k","wait_seconds":30}`))
	if !isLongRunningRoute(reqNoQuery) {
		t.Fatal("expected POST /v1/jobs/{id}/export without query params to use longGate")
	}
	// Verify shortGate remains free during an in-flight body wait_seconds export even with shortGate capacity = 1.
	envGate := newTestEnv(t, func(o *config.Options) {
		o.FlowHomeDir = mock.homeDir
		o.FlowSocketPath = mock.sockPath
		o.MaxShortRequests = 1
		o.MaxLongConns = 4
	})
	mock.mu.Lock()
	mock.completeDelay = 10 * time.Millisecond
	mock.exportDelay = 300 * time.Millisecond
	mock.mu.Unlock()
	rSrc := envGate.doReq(http.MethodPost, "/v1/videos/generations", envGate.keyA.APIKey, map[string]any{"prompt": "gate test", "provider": "flow"}, nil, "")
	srcID := decodeJSON(t, rSrc)["job_id"].(string)
	if decodeJSON(t, envGate.doReq(http.MethodGet, "/v1/jobs/"+srcID+"?wait_seconds=5", envGate.keyA.APIKey, nil, nil, ""))["state"] != "done" {
		t.Fatal("gate source job failed to complete")
	}
	exportDone := make(chan int, 1)
	go func() {
		rec := envGate.doReq(http.MethodPost, "/v1/jobs/"+srcID+"/export", envGate.keyA.APIKey, map[string]any{
			"quality":      "720p",
			"wait_seconds": 3,
		}, nil, "")
		exportDone <- rec.Code
	}()
	time.Sleep(50 * time.Millisecond)
	rHealthWhileExport := envGate.doReq(http.MethodGet, "/v1/health", envGate.keyA.APIKey, nil, nil, "")
	if rHealthWhileExport.Code != http.StatusOK {
		t.Fatalf("shortGate starved by body wait_seconds export: /v1/health got %d", rHealthWhileExport.Code)
	}
	if code := <-exportDone; code != http.StatusOK {
		t.Fatalf("body wait_seconds export failed: %d", code)
	}

	// P2-3.1: 409 busy exposes retryable=true + sanitized worker_state/active_count/queued_count;
	// 409 idempotency_conflict exposes retryable=false.
	retryTrue := true
	mock.mu.Lock()
	mock.submitErrStatus = http.StatusConflict
	mock.submitErrCode = "busy"
	mock.submitErrMsg = "Worker busy"
	mock.submitErrRetryable = &retryTrue
	mock.submitErrDetails = map[string]any{
		"worker_state": "busy",
		"active_count": 2,
		"queued_count": 1,
	}
	mock.mu.Unlock()
	rBusy := env.doReq(http.MethodPost, "/v1/videos/generations", env.keyA.APIKey, map[string]any{"prompt": "busy details", "provider": "flow"}, nil, "")
	if rBusy.Code != http.StatusConflict {
		t.Fatalf("expected 409 busy, got %d", rBusy.Code)
	}
	busyErr := decodeJSON(t, rBusy)["error"].(map[string]any)
	if busyErr["retryable"] != true || busyErr["worker_state"] != "busy" || int(busyErr["active_count"].(float64)) != 2 {
		t.Fatalf("409 busy missing retryable/details: %+v", busyErr)
	}

	retryFalse := false
	mock.mu.Lock()
	mock.submitErrStatus = http.StatusConflict
	mock.submitErrCode = "idempotency_conflict"
	mock.submitErrMsg = "conflict"
	mock.submitErrRetryable = &retryFalse
	mock.submitErrDetails = nil
	mock.mu.Unlock()
	rIdem := env.doReq(http.MethodPost, "/v1/videos/generations", env.keyA.APIKey, map[string]any{"prompt": "idem conflict", "provider": "flow"}, nil, "")
	if rIdem.Code != http.StatusConflict || decodeJSON(t, rIdem)["error"].(map[string]any)["retryable"] != false {
		t.Fatalf("expected 409 idempotency_conflict with retryable=false, got %d body=%s", rIdem.Code, rIdem.Body.String())
	}

	// Reset mock errors + inject sensitive upstream model string to verify P2-4 resolveFlowActualModel sanitization.
	mock.mu.Lock()
	mock.submitErrStatus = 0
	mock.submitErrRetryable = nil
	mock.completeDelay = 10 * time.Millisecond
	mock.customModelName = "Omni /Users/alice/secret.key alice@example.com"
	mock.mu.Unlock()

	// P2-3.2: POST /v1/jobs (kind=generate_video) with start_frame and OMITTED prompt succeeds and routes to /v1/jobs/animate!
	rAnimViaJobs := env.doReq(http.MethodPost, "/v1/jobs", env.keyA.APIKey, map[string]any{
		"kind":        "generate_video",
		"provider":    "flow",
		"start_frame": samplePNGDataURI(),
	}, nil, "")
	if rAnimViaJobs.Code != http.StatusAccepted {
		t.Fatalf("POST /v1/jobs generate_video with start_frame and omitted prompt failed: %d body=%s", rAnimViaJobs.Code, rAnimViaJobs.Body.String())
	}
	animJobsID := decodeJSON(t, rAnimViaJobs)["job_id"].(string)
	rAnimJobsDone := env.doReq(http.MethodGet, "/v1/jobs/"+animJobsID+"?wait_seconds=5", env.keyA.APIKey, nil, nil, "")
	if strings.Contains(rAnimJobsDone.Body.String(), "/Users/alice") || strings.Contains(rAnimJobsDone.Body.String(), "alice@example.com") {
		t.Fatalf("actual_model leaked sensitive path/email from upstream Flow model name: %s", rAnimJobsDone.Body.String())
	}

	mock.mu.Lock()
	mock.customModelName = ""
	mock.mu.Unlock()

	// P2-3.3: POST /v1/images/generations with provider=auto + non-Flow aspect_ratio ("5:7") falls back to Gemini App queue cleanly!
	rImgAutoRatio := env.doReq(http.MethodPost, "/v1/images/generations", env.keyA.APIKey, map[string]any{
		"prompt":       "custom aspect ratio",
		"provider":     "auto",
		"aspect_ratio": "5:7",
		"async":        true,
	}, nil, "")
	if rImgAutoRatio.Code != http.StatusAccepted {
		t.Fatalf("expected provider=auto non-Flow aspect_ratio 5:7 to route to Gemini App (202), got %d body=%s", rImgAutoRatio.Code, rImgAutoRatio.Body.String())
	}
	imgAutoID := decodeJSON(t, rImgAutoRatio)["job_id"].(string)
	imgAutoRow, _ := env.srv.QueueStore().GetOwnedJob(context.Background(), imgAutoID, "key-a")
	if imgAutoRow == nil || imgAutoRow.State != "queued" || (imgAutoRow.Conversation != nil && strings.HasPrefix(*imgAutoRow.Conversation, "google-flow:")) {
		t.Fatalf("expected non-Flow image aspect_ratio under provider=auto to queue for Gemini App, got %+v", imgAutoRow)
	}

	// P2-3.4: POST /v1/videos/generations with provider=auto + start_frame AND reference_images routes to Gemini App preserving all attachments!
	rVidBoth := env.doReq(http.MethodPost, "/v1/videos/generations", env.keyA.APIKey, map[string]any{
		"prompt":           "animate with style ref",
		"provider":         "auto",
		"start_frame":      samplePNGDataURI(),
		"reference_images": []string{sampleJPEGDataURI()},
	}, nil, "")
	if rVidBoth.Code != http.StatusAccepted {
		t.Fatalf("expected provider=auto start_frame+reference_images to queue for Gemini App (202), got %d body=%s", rVidBoth.Code, rVidBoth.Body.String())
	}
	vidBothID := decodeJSON(t, rVidBoth)["job_id"].(string)
	vidBothRow, _ := env.srv.QueueStore().GetOwnedJob(context.Background(), vidBothID, "key-a")
	if vidBothRow == nil || vidBothRow.State != "queued" {
		t.Fatalf("expected start_frame+reference_images under provider=auto to queue for Gemini App, got %+v", vidBothRow)
	}
	vidBothReq := queue.DecodeRequestMap(vidBothRow.Request)
	atts, _ := vidBothReq["attachments"].([]any)
	if len(atts) != 2 {
		t.Fatalf("expected BOTH start_frame and reference_image preserved as attachments (2), got %d (%+v)", len(atts), atts)
	}
}
