"""End-to-end subprocess HTTP & SSE integration tests for Gemini Worker Phase 1 API Gateway.

Runs strictly against an isolated temporary GEMINI_WORKER_DATA_DIR with GEMINI_WORKER_NO_LAUNCH=1
and a threaded Python mock upstream runner driving queue.sqlite in WAL mode.
Touches zero real credentials, zero live databases, and zero desktop GUI apps.
"""

from __future__ import annotations

import contextlib
import fcntl
import http.client
import json
import os
import socket
import sqlite3
import stat
import subprocess
import tempfile
import threading
import time
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]


class MockUpstreamRunner:
    """Simulates DesktopQueue consuming queued jobs from queue.sqlite in WAL mode."""

    def __init__(self, data_dir: Path) -> None:
        self.data_dir = data_dir
        self._stop = threading.Event()
        self._thread: threading.Thread | None = None
        self._lock_file = None

    def start(self) -> None:
        self.data_dir.mkdir(parents=True, exist_ok=True)
        self._lock_file = (self.data_dir / "runner.lock").open("a")
        fcntl.flock(self._lock_file, fcntl.LOCK_EX | fcntl.LOCK_NB)
        self.set_ready_state("ready")
        self._thread = threading.Thread(target=self._loop, daemon=True)
        self._thread.start()

    def set_ready_state(self, state: str, extra: dict | None = None) -> None:
        payload = {
            "state": state,
            "running": 0,
            "queued": 0,
            "max_running": 5,
        }
        if extra:
            payload.update(extra)
        tmp = self.data_dir / "ready.json.tmp"
        tmp.write_text(json.dumps(payload), encoding="utf-8")
        tmp.replace(self.data_dir / "ready.json")

    def stop(self) -> None:
        self._stop.set()
        if self._thread is not None:
            self._thread.join(timeout=3.0)
        if self._lock_file is not None:
            try:
                fcntl.flock(self._lock_file, fcntl.LOCK_UN)
            except OSError:
                pass
            self._lock_file.close()
            self._lock_file = None

    def _loop(self) -> None:
        db_path = self.data_dir / "queue.sqlite"
        while not self._stop.is_set():
            if not db_path.is_file() or (self.data_dir / "paused").exists():
                time.sleep(0.04)
                continue
            try:
                conn = sqlite3.connect(db_path, timeout=5.0)
                conn.row_factory = sqlite3.Row
                try:
                    # Cooperatively honor .cancel markers for running jobs.
                    running_rows = conn.execute(
                        "SELECT id FROM jobs WHERE state='running'"
                    ).fetchall()
                    for r in running_rows:
                        jid = r["id"]
                        cancel_marker = self.data_dir / f"{jid}.cancel"
                        if cancel_marker.exists():
                            conn.execute(
                                "UPDATE jobs SET state='canceled', changed=?, parent=NULL WHERE id=? AND state='running'",
                                (time.time(), jid),
                            )
                            conn.commit()
                            cancel_marker.unlink(missing_ok=True)

                    rows = conn.execute(
                        "SELECT id, request, parent FROM jobs WHERE state='queued' ORDER BY rowid ASC"
                    ).fetchall()
                    for row in rows:
                        if self._stop.is_set():
                            break
                        jid = row["id"]
                        req = json.loads(row["request"])
                        prompt = req.get("prompt") or ""

                        # Jobs marked HOLD_QUEUED remain queued so tests can exercise
                        # concurrency limits, queued cancellation, and disconnect cleanup.
                        if "HOLD_QUEUED" in prompt:
                            continue

                        if "HOLD_RUNNING" in prompt:
                            conn.execute(
                                "UPDATE jobs SET state='running', conversation=?, changed=? WHERE id=? AND state='queued'",
                                (f"conv-{jid[:8]}", time.time(), jid),
                            )
                            conn.commit()
                            continue

                        if "SLOW_AFTER_TIMEOUT" in prompt:
                            conn.execute(
                                "UPDATE jobs SET state='running', conversation=?, changed=? WHERE id=? AND state='queued'",
                                (f"conv-{jid[:8]}", time.time(), jid),
                            )
                            conn.commit()
                            time.sleep(0.55)
                            conn.execute(
                                "UPDATE jobs SET state='done', actual_model='hydrogen', answer=?, changed=? WHERE id=? AND state='running'",
                                ("Completed in background after 504", time.time(), jid),
                            )
                            conn.commit()
                            continue

                        if "SSE_HEARTBEAT_JOB" in prompt:
                            conn.execute(
                                "UPDATE jobs SET state='running', conversation='conv-sse', changed=? WHERE id=? AND state='queued'",
                                (time.time(), jid),
                            )
                            conn.commit()
                            time.sleep(0.45)
                            big_md = (
                                "# 标题 Heading\n```python\nprint('你好🚀')\n```\n"
                                + ("多字节流式分块验证🌟Markdown|" * 110)
                            )
                            conn.execute(
                                "UPDATE jobs SET state='done', actual_model='neon', answer=?, changed=? WHERE id=? AND state='running'",
                                (big_md, time.time(), jid),
                            )
                            conn.commit()
                            continue

                        if "DOWNGRADE_JOB" in prompt:
                            conn.execute(
                                "UPDATE jobs SET state='done', conversation='conv-dg', actual_model='hydrogen', answer='downgraded reply', changed=? WHERE id=? AND state='queued'",
                                (time.time(), jid),
                            )
                            conn.commit()
                            continue

                        if "UPSTREAM_ERROR_JOB" in prompt:
                            conn.execute(
                                "UPDATE jobs SET state='error', error='gemini_server_error at /Users/demo_operator/internal.log', changed=? WHERE id=? AND state='queued'",
                                (time.time(), jid),
                            )
                            conn.commit()
                            continue

                        conv = req.get("conversation") or f"conv-{jid[:8]}"
                        actual = req.get("model") or "neon"
                        reply = f"MOCK_REPLY[{conv}]: {prompt}"
                        conn.execute(
                            "UPDATE jobs SET state='done', conversation=?, actual_model=?, answer=?, changed=? WHERE id=? AND state='queued'",
                            (conv, actual, reply, time.time(), jid),
                        )
                        conn.commit()
                finally:
                    conn.close()
            except sqlite3.Error:
                pass
            time.sleep(0.04)


class APIGatewayIntegrationTest(unittest.TestCase):
    _build_dir: tempfile.TemporaryDirectory | None = None
    _bin_path: Path | None = None

    @classmethod
    def setUpClass(cls) -> None:
        env_bin = os.environ.get("GEMINI_WORKER_TEST_BIN")
        if env_bin:
            cls._bin_path = Path(env_bin)
            return
        cls._build_dir = tempfile.TemporaryDirectory(prefix="gw-p1-gateway-app-")
        subprocess.run(
            [
                "bash",
                str(ROOT / "scripts/build.sh"),
                "--ad-hoc",
                "--out",
                cls._build_dir.name,
            ],
            cwd=str(ROOT),
            check=True,
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
            text=True,
        )
        cls._bin_path = Path(cls._build_dir.name) / "Gemini Worker.app/Contents/MacOS/GeminiWorker"
        assert cls._bin_path.is_file(), f"Missing built binary: {cls._bin_path}"

    @classmethod
    def tearDownClass(cls) -> None:
        if cls._build_dir is not None:
            cls._build_dir.cleanup()

    def setUp(self) -> None:
        self.tmp = tempfile.TemporaryDirectory(prefix="gw-p1-case-")
        self.addCleanup(self.tmp.cleanup)
        self.data_dir = Path(self.tmp.name) / "data"
        self.data_dir.mkdir(mode=0o700)
        self.config_file = self.data_dir / "settings.json"
        cfg = json.loads((ROOT / "settings.example.json").read_text(encoding="utf-8"))
        cfg["custom_models"] = ["oxygen"]
        self.config_file.write_text(json.dumps(cfg), encoding="utf-8")

    def _env(self) -> dict[str, str]:
        env = dict(os.environ)
        env["GEMINI_WORKER_DATA_DIR"] = str(self.data_dir)
        env["GEMINI_WORKER_CONFIG"] = str(self.config_file)
        env["GEMINI_WORKER_NO_LAUNCH"] = "1"
        return env

    def _run_cli(self, *args: str, expect_ok: bool = True) -> subprocess.CompletedProcess[str]:
        assert self._bin_path is not None
        proc = subprocess.run(
            [str(self._bin_path), *args],
            env=self._env(),
            capture_output=True,
            text=True,
            timeout=20,
        )
        if expect_ok and proc.returncode != 0:
            self.fail(
                f"CLI {args} failed (rc={proc.returncode}):\nSTDOUT:\n{proc.stdout}\nSTDERR:\n{proc.stderr}"
            )
        return proc

    def _start_gateway(
        self,
        host: str = "127.0.0.1",
        wait_timeout: float = 10.0,
        keepalive_seconds: float = 0.2,
    ) -> tuple[subprocess.Popen[str], int]:
        assert self._bin_path is not None
        proc = subprocess.Popen(
            [
                str(self._bin_path),
                "api-gateway",
                "--host",
                host,
                "--port",
                "0",
                "--wait-timeout",
                str(wait_timeout),
                "--keepalive-seconds",
                str(keepalive_seconds),
            ],
            stdin=subprocess.DEVNULL,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            env=self._env(),
            text=True,
        )

        def cleanup_gateway() -> None:
            if proc.poll() is None:
                proc.terminate()
                try:
                    proc.wait(timeout=3)
                except subprocess.TimeoutExpired:
                    proc.kill()
                    proc.wait(timeout=3)
            for s in (proc.stdout, proc.stderr):
                if s and not s.closed:
                    s.close()

        self.addCleanup(cleanup_gateway)
        assert proc.stderr is not None
        line = proc.stderr.readline().strip()
        if not line:
            rc = proc.wait(timeout=3)
            self.fail(f"api-gateway exited early (rc={rc})")
        info = json.loads(line)
        self.assertTrue(info["listening"])
        self.assertTrue(info["loopback_only"])
        return proc, int(info["port"])

    def _http_json(
        self,
        port: int,
        method: str,
        path: str,
        api_key: str | None = None,
        body: dict | None = None,
        headers: dict[str, str] | None = None,
        host: str = "127.0.0.1",
    ) -> tuple[int, dict[str, str], dict]:
        conn = http.client.HTTPConnection(host, port, timeout=15)
        try:
            req_headers: dict[str, str] = {}
            if api_key is not None:
                req_headers["Authorization"] = f"Bearer {api_key}"
            if headers:
                req_headers.update(headers)
            payload = None
            if body is not None:
                payload = json.dumps(body).encode("utf-8")
                req_headers.setdefault("Content-Type", "application/json")
            conn.request(method, path, body=payload, headers=req_headers)
            resp = conn.getresponse()
            raw = resp.read().decode("utf-8")
            resp_headers = {k.lower(): v for k, v in resp.getheaders()}
            return resp.status, resp_headers, json.loads(raw) if raw else {}
        finally:
            conn.close()

    def test_cli_loopback_enforcement_and_key_digest_lifecycle(self) -> None:
        # Non-loopback binds & P2/P3 exposure flags must be hard-rejected in Phase 1.
        for bad_args in (
            ("api-gateway", "--host", "0.0.0.0", "--port", "0"),
            ("api-gateway", "--host", "::", "--port", "0"),
            ("api-gateway", "--host", "100.64.0.1", "--port", "0"),
            ("api-gateway", "--allow-remote-bind"),
            ("api-gateway", "--tailscale"),
            ("api-gateway", "--funnel"),
        ):
            bad = self._run_cli(*bad_args, expect_ok=False)
            self.assertNotEqual(bad.returncode, 0, f"Expected rejection for {bad_args}")

        # Reserved 'local' key_id must be rejected.
        bad_key = self._run_cli("api-key", "create", "--key-id", "local", expect_ok=False)
        self.assertNotEqual(bad_key.returncode, 0)

        # Create, list, verify 0600 digest-only storage, and revoke via CLI.
        created = json.loads(
            self._run_cli(
                "api-key",
                "create",
                "--key-id",
                "svc-alpha",
                "--label",
                "Alpha Client",
                "--scopes",
                "chat,jobs:read,usage:read",
                "--rpm",
                "60",
                "--max-concurrent",
                "2",
                "--daily-quota",
                "50",
                "--ttl",
                "24h",
            ).stdout
        )
        raw_secret = created["api_key"]
        self.assertTrue(raw_secret.startswith("gw_sk_svc-alpha_"))
        self.assertNotIn("salt", created["key"])
        self.assertNotIn("secret_sha256", created["key"])

        reg_file = self.data_dir / "api-keys.json"
        self.assertEqual(stat.S_IMODE(reg_file.stat().st_mode), 0o600)
        reg_raw = reg_file.read_text(encoding="utf-8")
        self.assertNotIn(raw_secret, reg_raw)
        self.assertNotIn(raw_secret.split("gw_sk_svc-alpha_", 1)[1], reg_raw)

        listed = json.loads(self._run_cli("api-key", "list").stdout)
        self.assertEqual(listed["count"], 1)
        self.assertEqual(listed["keys"][0]["key_id"], "svc-alpha")
        self.assertTrue(listed["keys"][0]["enabled"])
        self.assertNotIn("secret_sha256", listed["keys"][0])

        revoked = json.loads(self._run_cli("api-key", "revoke", "svc-alpha").stdout)
        self.assertEqual(revoked["revoked"], "svc-alpha")
        self.assertFalse(revoked["key"]["enabled"])

    def test_end_to_end_openai_sse_jobs_migration_isolation_and_limits(self) -> None:
        # 1. Seed a pre-P1 legacy queue.sqlite WITHOUT owner_key_id to verify seamless migration.
        db_path = self.data_dir / "queue.sqlite"
        with contextlib.closing(sqlite3.connect(db_path)) as conn:
            conn.execute(
                """
                CREATE TABLE jobs (
                  id TEXT PRIMARY KEY,
                  created REAL,
                  changed REAL,
                  state TEXT,
                  request TEXT,
                  conversation TEXT,
                  answer TEXT,
                  image_manifest TEXT,
                  video_manifest TEXT,
                  error TEXT,
                  parent TEXT,
                  restored INTEGER DEFAULT 0,
                  dedup TEXT UNIQUE,
                  actual_model TEXT,
                  incomplete INTEGER DEFAULT 0
                )
                """
            )
            conn.execute(
                "INSERT INTO jobs(id,created,changed,state,request,conversation,answer) VALUES(?,?,?,?,?,?,?)",
                (
                    "legacypre01",
                    1700000000.0,
                    1700000002.0,
                    "done",
                    json.dumps({"mode": "chat", "model": "carbon", "prompt": "legacy prompt"}),
                    "conv-legacy",
                    "legacy cli answer",
                ),
            )
            conn.commit()

        runner = MockUpstreamRunner(self.data_dir)
        runner.start()
        self.addCleanup(runner.stop)

        key_a = json.loads(
            self._run_cli(
                "api-key",
                "create",
                "--key-id",
                "key-a",
                "--rpm",
                "120",
                "--max-concurrent",
                "2",
                "--daily-quota",
                "20",
            ).stdout
        )["api_key"]
        key_b = json.loads(
            self._run_cli(
                "api-key",
                "create",
                "--key-id",
                "key-b",
                "--rpm",
                "3",
                "--max-concurrent",
                "1",
                "--daily-quota",
                "2",
            ).stdout
        )["api_key"]

        gw_proc, port = self._start_gateway(wait_timeout=4.0, keepalive_seconds=0.18)

        # Verify legacy row migrated to owner_key_id='local' and CLI still reads it cleanly.
        legacy_cli = json.loads(self._run_cli("result", "legacypre01").stdout)
        self.assertEqual(legacy_cli["state"], "done")
        self.assertEqual(legacy_cli["answer"], "legacy cli answer")

        # Unauthenticated /healthz works, while /v1/health requires Bearer key and leaks zero paths.
        st, _, hz = self._http_json(port, "GET", "/healthz")
        self.assertEqual(st, 200)
        self.assertEqual(hz, {"ok": True})

        st, _, health = self._http_json(port, "GET", "/v1/health", api_key=key_a)
        self.assertEqual(st, 200)
        self.assertEqual(health["status"], "healthy")
        self.assertNotIn(str(self.data_dir), json.dumps(health))

        # /v1/models lists Phase 1 models + custom_models.
        st, _, models = self._http_json(port, "GET", "/v1/models", api_key=key_a)
        self.assertEqual(st, 200)
        model_ids = {m["id"] for m in models["data"]}
        self.assertTrue(
            {"gemini-thinking", "gemini-pro", "gemini-fast", "gemini-auto", "gemini-oxygen"}.issubset(
                model_ids
            )
        )

        # Multi-turn Mode A chat completion + downgrade reporting + ignored_parameters.
        st, hdrs, comp1 = self._http_json(
            port,
            "POST",
            "/v1/chat/completions",
            api_key=key_a,
            body={
                "model": "gemini-thinking",
                "temperature": 0.5,
                "messages": [
                    {"role": "system", "content": "System rule"},
                    {"role": "user", "content": "Turn 1"},
                    {"role": "assistant", "content": "Reply 1"},
                    {"role": "user", "content": "DOWNGRADE_JOB Turn 2"},
                ],
            },
        )
        self.assertEqual(st, 200)
        self.assertEqual(comp1["model"], "gemini-fast")
        self.assertTrue(comp1["x_gemini"]["model_downgraded"])
        self.assertTrue(comp1["x_gemini"]["usage_estimated"])
        self.assertEqual(comp1["x_gemini"]["ignored_parameters"], ["temperature"])
        job1_id = comp1["x_gemini"]["job_id"]
        self.assertEqual(hdrs.get("x-gemini-job-id"), job1_id)

        # Mode B stateful continuation via X-Gemini-Parent-Job-Id.
        st, _, comp2 = self._http_json(
            port,
            "POST",
            "/v1/chat/completions",
            api_key=key_a,
            headers={"X-Gemini-Parent-Job-Id": job1_id},
            body={
                "model": "gemini-thinking",
                "messages": [{"role": "user", "content": "Continue stateful conversation"}],
            },
        )
        self.assertEqual(st, 200)
        self.assertIn("conv-dg", comp2["choices"][0]["message"]["content"])

        # SSE streaming with `: keepalive` heartbeats and >1024-char lossless UTF-8 reassembly.
        conn = http.client.HTTPConnection("127.0.0.1", port, timeout=15)
        try:
            conn.request(
                "POST",
                "/v1/chat/completions",
                body=json.dumps(
                    {
                        "model": "gemini-thinking",
                        "stream": True,
                        "messages": [{"role": "user", "content": "SSE_HEARTBEAT_JOB"}],
                    }
                ).encode("utf-8"),
                headers={
                    "Authorization": f"Bearer {key_a}",
                    "Content-Type": "application/json",
                },
            )
            resp = conn.getresponse()
            self.assertEqual(resp.status, 200)
            sse_raw = resp.read().decode("utf-8")
        finally:
            conn.close()

        self.assertIn(": keepalive ", sse_raw)
        self.assertTrue(sse_raw.endswith("data: [DONE]\n\n"))
        assembled = []
        for line in sse_raw.splitlines():
            if line.startswith("data: ") and line != "data: [DONE]":
                evt = json.loads(line[6:])
                piece = evt["choices"][0].get("delta", {}).get("content")
                if piece:
                    assembled.append(piece)
        self.assertGreaterEqual(len(assembled), 2)
        expected_big = (
            "# 标题 Heading\n```python\nprint('你好🚀')\n```\n"
            + ("多字节流式分块验证🌟Markdown|" * 110)
        )
        self.assertEqual("".join(assembled), expected_big)

        # Hard security guardrails: task, paths, directives, secrets, tools, P2 media -> 400.
        for bad_body, expected_code in (
            ({"kind": "task", "prompt": "bad"}, "forbidden_parameter"),
            ({"kind": "ask", "project": "/tmp", "prompt": "bad"}, "forbidden_parameter"),
            ({"kind": "generate_image", "prompt": "cat"}, "unsupported_in_p1"),
            ({"kind": "ask", "prompt": "# gemini-worker:run\nwhoami"}, "forbidden_directive"),
            ({"kind": "ask", "prompt": f"my token is {key_a}"}, "secret_in_prompt"),
        ):
            st, _, err_doc = self._http_json(port, "POST", "/v1/jobs", api_key=key_a, body=bad_body)
            self.assertEqual(st, 400)
            self.assertEqual(err_doc["error"]["code"], expected_code)

        # Upstream error path sanitization on sync endpoint.
        st, _, up_err = self._http_json(
            port,
            "POST",
            "/v1/chat/completions",
            api_key=key_a,
            body={
                "model": "gemini-fast",
                "messages": [{"role": "user", "content": "UPSTREAM_ERROR_JOB"}],
            },
        )
        self.assertEqual(st, 502)
        self.assertNotIn("/Users/demo_operator", json.dumps(up_err))

        # Running-job cancellation via DELETE /v1/jobs/{id} signals .cancel -> runner transitions to canceled.
        st, _, hold_run = self._http_json(
            port,
            "POST",
            "/v1/jobs",
            api_key=key_a,
            headers={"Idempotency-Key": "idem-run-1"},
            body={"kind": "ask", "model": "gemini-fast", "prompt": "HOLD_RUNNING"},
        )
        self.assertIn(st, (200, 202))
        run_jid = hold_run["job_id"]

        # Wait briefly for mock runner to mark it running, then DELETE to cancel.
        deadline = time.monotonic() + 2.0
        while time.monotonic() < deadline:
            _, _, cur = self._http_json(port, "GET", f"/v1/jobs/{run_jid}", api_key=key_a)
            if cur["state"] == "running":
                break
            time.sleep(0.05)

        st, _, del_doc = self._http_json(port, "DELETE", f"/v1/jobs/{run_jid}", api_key=key_a)
        self.assertEqual(st, 200)
        self.assertEqual(del_doc["state"], "canceled")

        # Cross-key 404 isolation: Key A cannot see legacypre01; Key B cannot see Key A's jobs; RPM limit on Key B.
        st, _, legacy_404 = self._http_json(port, "GET", "/v1/jobs/legacypre01", api_key=key_a)
        self.assertEqual(st, 404)
        self.assertEqual(legacy_404["error"]["code"], "job_not_found")

        st, _, cross_b1 = self._http_json(port, "GET", f"/v1/jobs/{job1_id}", api_key=key_b)
        self.assertEqual(st, 404)
        st, _, b_job = self._http_json(
            port,
            "POST",
            "/v1/jobs",
            api_key=key_b,
            body={"kind": "ask", "prompt": "HOLD_QUEUED for key-b"},
        )
        self.assertEqual(st, 202)
        # Key B max_concurrent_jobs = 1 -> 2nd queued job hits 429 max_concurrent_jobs (and 3rd RPM request).
        st, _, b_conc = self._http_json(
            port,
            "POST",
            "/v1/jobs",
            api_key=key_b,
            body={"kind": "ask", "prompt": "2nd concurrent"},
        )
        self.assertEqual(st, 429)
        self.assertEqual(b_conc["error"]["x_limit_kind"], "max_concurrent_jobs")
        # 4th request within 60s on Key B (rpm=3) hits 429 rpm!
        st, b_hdrs, b_rpm = self._http_json(port, "GET", "/v1/jobs", api_key=key_b)
        self.assertEqual(st, 429)
        self.assertEqual(b_rpm["error"]["x_limit_kind"], "rpm")
        self.assertIn("retry-after", b_hdrs)

        # 504 gateway_timeout preserves x_job_id, and GET /v1/jobs/{id}?wait_seconds=3 recovers final answer.
        st, t_hdrs, t_err = self._http_json(
            port,
            "POST",
            "/v1/chat/completions",
            api_key=key_a,
            body={
                "model": "gemini-fast",
                "x_wait_timeout_seconds": 0.2,
                "messages": [{"role": "user", "content": "SLOW_AFTER_TIMEOUT"}],
            },
        )
        self.assertEqual(st, 504)
        slow_jid = t_err["error"]["x_job_id"]
        self.assertEqual(t_hdrs.get("x-gemini-job-id"), slow_jid)

        st, _, slow_done = self._http_json(
            port, "GET", f"/v1/jobs/{slow_jid}?wait_seconds=3", api_key=key_a
        )
        self.assertEqual(st, 200)
        self.assertEqual(slow_done["state"], "done")
        self.assertEqual(slow_done["answer"], "Completed in background after 504")

        # Client TCP disconnect while job is HOLD_QUEUED cancels it within <2s; X-Cancel-On-Disconnect: false keeps it queued.
        raw_sock = socket.create_connection(("127.0.0.1", port), timeout=5)
        req_body = json.dumps(
            {
                "model": "gemini-fast",
                "stream": True,
                "messages": [{"role": "user", "content": "HOLD_QUEUED disconnect_auto"}],
            }
        ).encode("utf-8")
        raw_req = (
            f"POST /v1/chat/completions HTTP/1.1\r\n"
            f"Host: 127.0.0.1:{port}\r\n"
            f"Authorization: Bearer {key_a}\r\n"
            f"Content-Type: application/json\r\n"
            f"Content-Length: {len(req_body)}\r\n\r\n"
        ).encode("utf-8") + req_body
        raw_sock.sendall(raw_req)
        first_bytes = raw_sock.recv(1024).decode("utf-8", errors="replace")
        raw_sock.close()

        disc_jid = None
        for line in first_bytes.splitlines():
            if line.lower().startswith("x-gemini-job-id:"):
                disc_jid = line.split(":", 1)[1].strip()
                break
        self.assertIsNotNone(disc_jid)

        deadline = time.monotonic() + 2.0
        final_state = None
        while time.monotonic() < deadline:
            _, _, jdoc = self._http_json(port, "GET", f"/v1/jobs/{disc_jid}", api_key=key_a)
            final_state = jdoc["state"]
            if final_state == "canceled":
                self.assertEqual(jdoc["error"], "client_disconnected")
                break
            time.sleep(0.05)
        self.assertEqual(final_state, "canceled")

        # Verify X-Cancel-On-Disconnect: false preserves queued job on client disconnect.
        keep_sock = socket.create_connection(("127.0.0.1", port), timeout=5)
        keep_body = json.dumps(
            {
                "model": "gemini-fast",
                "stream": True,
                "messages": [{"role": "user", "content": "HOLD_QUEUED keep_alive_after_close"}],
            }
        ).encode("utf-8")
        keep_req = (
            f"POST /v1/chat/completions HTTP/1.1\r\n"
            f"Host: 127.0.0.1:{port}\r\n"
            f"Authorization: Bearer {key_a}\r\n"
            f"X-Cancel-On-Disconnect: false\r\n"
            f"Content-Type: application/json\r\n"
            f"Content-Length: {len(keep_body)}\r\n\r\n"
        ).encode("utf-8") + keep_body
        keep_sock.sendall(keep_req)
        keep_head = keep_sock.recv(1024).decode("utf-8", errors="replace")
        keep_sock.close()
        keep_jid = next(
            line.split(":", 1)[1].strip()
            for line in keep_head.splitlines()
            if line.lower().startswith("x-gemini-job-id:")
        )
        time.sleep(0.4)
        _, _, keep_doc = self._http_json(port, "GET", f"/v1/jobs/{keep_jid}", api_key=key_a)
        self.assertEqual(keep_doc["state"], "queued")
        self._http_json(port, "POST", f"/v1/jobs/{keep_jid}/cancel", api_key=key_a)

        # Local CLI submit continues to coexist cleanly alongside HTTP gateway jobs on the same WAL DB.
        cli_job = json.loads(
            self._run_cli("submit", "--mode", "chat", "--prompt", "local cli side-by-side").stdout
        )
        cli_done = json.loads(self._run_cli("result", cli_job["job_id"], "--wait", "5").stdout)
        self.assertEqual(cli_done["state"], "done")
        # HTTP key still cannot see the newly created CLI job.
        st, _, cli_404 = self._http_json(
            port, "GET", f"/v1/jobs/{cli_job['job_id']}", api_key=key_a
        )
        self.assertEqual(st, 404)

        # Audit log redaction check & clean SIGTERM shutdown.
        log_text = (self.data_dir / "api-gateway.log").read_text(encoding="utf-8")
        self.assertNotIn(key_a, log_text)
        self.assertNotIn(key_b, log_text)
        self.assertNotIn(str(self.data_dir), log_text)

        # Verify SSE response uses Connection: close (matches non-chunked EOF framing).
        sse_sock = socket.create_connection(("127.0.0.1", port), timeout=5)
        sse_body = json.dumps(
            {
                "model": "gemini-fast",
                "stream": True,
                "messages": [{"role": "user", "content": "check sse connection header"}],
            }
        ).encode("utf-8")
        sse_req = (
            f"POST /v1/chat/completions HTTP/1.1\r\n"
            f"Host: 127.0.0.1:{port}\r\n"
            f"Authorization: Bearer {key_a}\r\n"
            f"Content-Type: application/json\r\n"
            f"Content-Length: {len(sse_body)}\r\n\r\n"
        ).encode("utf-8") + sse_body
        sse_sock.sendall(sse_req)
        sse_raw = b""
        while True:
            chunk = sse_sock.recv(4096)
            if not chunk:
                break
            sse_raw += chunk
        sse_sock.close()
        sse_head = sse_raw.split(b"\r\n\r\n", 1)[0].decode("utf-8", errors="replace").lower()
        self.assertIn("connection: close", sse_head)

        gw_proc.terminate()
        self.assertEqual(gw_proc.wait(timeout=5), 0)

    def test_ipv6_loopback_cli_bind_and_healthz(self) -> None:
        assert self._bin_path is not None
        key_out = json.loads(
            self._run_cli("api-key", "create", "--key-id", "ipv6-client", "--rpm", "20").stdout
        )
        api_key = key_out["api_key"]
        gw_proc = subprocess.Popen(
            [str(self._bin_path), "api-gateway", "--host", " ::1 ", "--port", "0"],
            stdin=subprocess.DEVNULL,
            env=self._env(),
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
        )

        def cleanup_v6() -> None:
            if gw_proc.poll() is None:
                gw_proc.terminate()
                try:
                    gw_proc.wait(timeout=5)
                except subprocess.TimeoutExpired:
                    gw_proc.kill()
                    gw_proc.wait(timeout=3)
            for s in (gw_proc.stdout, gw_proc.stderr):
                if s and not s.closed:
                    s.close()

        self.addCleanup(cleanup_v6)
        assert gw_proc.stderr is not None
        startup_line = gw_proc.stderr.readline().strip()
        info = json.loads(startup_line)
        self.assertTrue(info["listening"])
        self.assertEqual(info["host"], "::1")
        self.assertFalse(info["trust_proxy"])
        v6_port = int(info["port"])
        self.assertGreater(v6_port, 0)

        with socket.create_connection(("::1", v6_port), timeout=5) as s:
            s.sendall(
                f"GET /v1/models HTTP/1.1\r\nHost: [::1]:{v6_port}\r\nAuthorization: Bearer {api_key}\r\nConnection: close\r\n\r\n".encode(
                    "utf-8"
                )
            )
            chunks = []
            while True:
                data = s.recv(4096)
                if not data:
                    break
                chunks.append(data)
        resp = b"".join(chunks).decode("utf-8", errors="replace")
        self.assertTrue(resp.startswith("HTTP/1.1 200 OK"), resp[:120])

        gw_proc.terminate()
        self.assertEqual(gw_proc.wait(timeout=5), 0)


if __name__ == "__main__":
    unittest.main()
