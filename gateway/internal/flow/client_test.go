package flow

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"net"
	"net/http"
	"os"
	"path/filepath"
	"strings"
	"sync/atomic"
	"testing"
	"time"
)

func shortTempSocketPath(t *testing.T) (string, string) {
	t.Helper()
	dir, err := os.MkdirTemp("/tmp", "gf-flow-*")
	if err != nil {
		t.Fatalf("mkdirtemp: %v", err)
	}
	t.Cleanup(func() { _ = os.RemoveAll(dir) })
	return dir, filepath.Join(dir, "w.sock")
}

func startMockUDSServer(t *testing.T, sockPath string, handler http.Handler) {
	t.Helper()
	ln, err := net.Listen("unix", sockPath)
	if err != nil {
		t.Fatalf("listen unix %s: %v", sockPath, err)
	}
	_ = os.Chmod(sockPath, 0o600)
	srv := &http.Server{Handler: handler}
	go func() { _ = srv.Serve(ln) }()
	t.Cleanup(func() {
		ctx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
		defer cancel()
		_ = srv.Shutdown(ctx)
		_ = ln.Close()
		_ = os.Remove(sockPath)
	})
}

func TestUDSClientEndpointsAndErrorDecoding(t *testing.T) {
	t.Parallel()
	homeDir, sockPath := shortTempSocketPath(t)

	var gotAnimateStart, gotAnimateEnd string
	mux := http.NewServeMux()
	mux.HandleFunc("/v1/health", func(w http.ResponseWriter, r *http.Request) {
		_ = json.NewEncoder(w).Encode(map[string]any{
			"ok":                     true,
			"ipc_version":            "1",
			"worker_version":         "0.4.1",
			"pid":                    os.Getpid(),
			"state":                  "idle",
			"credits":                1234,
			"credits_reset_text":     "Jan 1 00:00",
			"credits_fetched_at_iso": "2026-12-30T12:00:00Z",
			"plan_tier":              "ULTRA",
			"credits_exhausted":      false,
			"max_running":            2,
		})
	})
	mux.HandleFunc("/v1/jobs/animate", func(w http.ResponseWriter, r *http.Request) {
		var req AnimateRequest
		_ = json.NewDecoder(r.Body).Decode(&req)
		gotAnimateStart = req.StartFrame
		gotAnimateEnd = req.EndFrame
		w.WriteHeader(http.StatusAccepted)
		_ = json.NewEncoder(w).Encode(map[string]any{
			"ok":                true,
			"job_id":            "flowanim001",
			"kind":              "animate",
			"state":             "queued",
			"estimated_credits": 24,
			"provider_meta":     map[string]any{"provider": "google_flow", "kind": "animate", "model": "Omni 1.2 Flash"},
		})
	})
	mux.HandleFunc("/v1/jobs/video", func(w http.ResponseWriter, r *http.Request) {
		w.WriteHeader(http.StatusTooManyRequests)
		_ = json.NewEncoder(w).Encode(map[string]any{
			"ok": false,
			"error": map[string]any{
				"code":      "credits_exhausted",
				"message":   "credits_exhausted: need 24 Flow credits, only 0 remaining",
				"retryable": false,
				"details": map[string]any{
					"required_credits":   24,
					"available_credits":  0,
					"credits_reset_text": "Jan 1 00:00",
				},
			},
		})
	})
	mux.HandleFunc("/v1/jobs/flowanim001", func(w http.ResponseWriter, r *http.Request) {
		_ = json.NewEncoder(w).Encode(map[string]any{
			"ok":       true,
			"job_id":   "flowanim001",
			"kind":     "animate",
			"state":    "done",
			"progress": "100%",
		})
	})
	mux.HandleFunc("/v1/jobs/flowanim001/cancel", func(w http.ResponseWriter, r *http.Request) {
		_ = json.NewEncoder(w).Encode(map[string]any{
			"ok":     true,
			"job_id": "flowanim001",
			"state":  "canceled",
		})
	})

	startMockUDSServer(t, sockPath, mux)

	client := NewClient(ClientConfig{
		HomeDir:              homeDir,
		SocketPath:           sockPath,
		DisableAutoDiscovery: true,
	})
	defer client.Close()

	ctx := context.Background()
	h, err := client.Health(ctx, false)
	if err != nil {
		t.Fatalf("Health: %v", err)
	}
	if h.IPCVersion != "1" || h.Credits == nil || *h.Credits != 1234 {
		t.Fatalf("unexpected health: %+v", h)
	}

	anim, err := client.SubmitAnimate(ctx, AnimateRequest{
		StartFrame: "/tmp/s.png",
		EndFrame:   "/tmp/e.png",
		Prompt:     "smooth dolly",
	})
	if err != nil {
		t.Fatalf("SubmitAnimate: %v", err)
	}
	if anim.JobID != "flowanim001" || gotAnimateStart != "/tmp/s.png" || gotAnimateEnd != "/tmp/e.png" {
		t.Fatalf("unexpected animate: %+v start=%q end=%q", anim, gotAnimateStart, gotAnimateEnd)
	}

	polled, err := client.GetJob(ctx, "flowanim001", 1)
	if err != nil || polled.State != "done" {
		t.Fatalf("GetJob: polled=%+v err=%v", polled, err)
	}

	canceled, err := client.CancelJob(ctx, "flowanim001", false)
	if err != nil || canceled.State != "canceled" {
		t.Fatalf("CancelJob: %+v err=%v", canceled, err)
	}

	_, err = client.SubmitVideo(ctx, VideoRequest{Prompt: "test"})
	var ipcErr *IPCError
	if !errors.As(err, &ipcErr) || ipcErr.StatusCode != 429 || ipcErr.Code != "credits_exhausted" {
		t.Fatalf("expected 429 credits_exhausted IPCError, got %v", err)
	}
}

func TestReadOnlySnapshotNeverInvokesEnsureWorker(t *testing.T) {
	t.Parallel()
	homeDir, sockPath := shortTempSocketPath(t)
	markerPath := filepath.Join(homeDir, "bin-invoked.marker")
	fakeBin := filepath.Join(homeDir, "fake-flow-bin.sh")
	script := fmt.Sprintf("#!/bin/sh\ntouch %q\nexit 1\n", markerPath)
	if err := os.WriteFile(fakeBin, []byte(script), 0o755); err != nil {
		t.Fatalf("write fakeBin: %v", err)
	}

	nowMs := time.Now().UnixMilli()
	creditsPayload, _ := json.Marshal(map[string]any{
		"credits":        0,
		"reset_text":     "Jan 1 00:00",
		"plan_tier":      "ULTRA",
		"source":         "live",
		"fetched_at":     nowMs,
		"fetched_at_iso": time.Now().UTC().Format(time.RFC3339),
	})
	if err := os.WriteFile(filepath.Join(homeDir, "credits.json"), creditsPayload, 0o600); err != nil {
		t.Fatalf("write credits.json: %v", err)
	}
	// Dead PID in ready.json should report state="offline".
	readyPayload, _ := json.Marshal(map[string]any{
		"pid":         99999999,
		"state":       "busy",
		"max_running": 2,
	})
	if err := os.WriteFile(filepath.Join(homeDir, "ready.json"), readyPayload, 0o600); err != nil {
		t.Fatalf("write ready.json: %v", err)
	}

	client := NewClient(ClientConfig{
		HomeDir:              homeDir,
		SocketPath:           sockPath,
		BinPath:              fakeBin,
		DisableAutoDiscovery: true,
	})
	defer client.Close()

	snap := client.ReadOnlySnapshot(context.Background())
	if !snap.Available || snap.Source != "snapshot" || snap.State != "offline" {
		t.Fatalf("unexpected disk snapshot: %+v", snap)
	}
	if snap.Credits == nil || *snap.Credits != 0 || !snap.CreditsExhausted {
		t.Fatalf("expected credits=0 & credits_exhausted=true, got %+v", snap)
	}
	if _, err := os.Stat(markerPath); !os.IsNotExist(err) {
		t.Fatal("ReadOnlySnapshot MUST NEVER execute ensure-worker binary!")
	}
}

func TestEnsureWorkerLegacyBinaryReturnsErrFlowUDSUnsupported(t *testing.T) {
	t.Parallel()
	homeDir, sockPath := shortTempSocketPath(t)
	legacyBin := filepath.Join(homeDir, "legacy-flow.sh")
	if err := os.WriteFile(legacyBin, []byte("#!/bin/sh\necho 'Unknown command: ensure-worker' >&2\nexit 1\n"), 0o755); err != nil {
		t.Fatalf("write legacyBin: %v", err)
	}

	client := NewClient(ClientConfig{
		HomeDir:              homeDir,
		SocketPath:           sockPath,
		BinPath:              legacyBin,
		DisableAutoDiscovery: true,
	})
	defer client.Close()

	err := client.EnsureWorker(context.Background())
	if !errors.Is(err, ErrFlowUDSUnsupported) {
		t.Fatalf("expected ErrFlowUDSUnsupported for legacy binary, got %v", err)
	}
}

func TestEnsureWorkerWarmPathSkipsSpawn(t *testing.T) {
	t.Parallel()
	homeDir, sockPath := shortTempSocketPath(t)
	var healthHits atomic.Int32
	mux := http.NewServeMux()
	mux.HandleFunc("/v1/health", func(w http.ResponseWriter, r *http.Request) {
		healthHits.Add(1)
		_ = json.NewEncoder(w).Encode(map[string]any{"ok": true, "ipc_version": "1", "state": "idle"})
	})
	startMockUDSServer(t, sockPath, mux)

	markerPath := filepath.Join(homeDir, "should-not-run.marker")
	fakeBin := filepath.Join(homeDir, "bin.sh")
	_ = os.WriteFile(fakeBin, []byte(fmt.Sprintf("#!/bin/sh\ntouch %q\nexit 1\n", markerPath)), 0o755)

	client := NewClient(ClientConfig{
		HomeDir:              homeDir,
		SocketPath:           sockPath,
		BinPath:              fakeBin,
		DisableAutoDiscovery: true,
	})
	defer client.Close()

	if err := client.EnsureWorker(context.Background()); err != nil {
		t.Fatalf("EnsureWorker warm: %v", err)
	}
	if healthHits.Load() < 1 {
		t.Fatal("expected UDS /v1/health probe")
	}
	if _, err := os.Stat(markerPath); !os.IsNotExist(err) {
		t.Fatal("warm EnsureWorker should not spawn binary when socket is healthy")
	}

	// Verify read-only snapshot prefers live UDS over disk.
	snap := client.ReadOnlySnapshot(context.Background())
	if snap.Source != "uds" || !snap.Available || !strings.EqualFold(snap.State, "idle") {
		t.Fatalf("expected uds snapshot, got %+v", snap)
	}
}
