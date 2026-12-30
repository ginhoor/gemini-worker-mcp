"""End-to-end CLI and stdio MCP regressions against the native Swift GeminiWorker binary.

No real Gemini UI calls, no live queue DB, and no third-party Python dependencies required.
"""

from __future__ import annotations

import asyncio
import base64
import hashlib
import fcntl
import json
import os
import select
import sqlite3
import subprocess
import tempfile
import time
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
REPO_VERSION = (ROOT / "VERSION").read_text(encoding="utf-8").strip()
EXPECTED_TOOLS = {
    "health_check",
    "submit",
    "generate_image",
    "generate_video",
    "followup",
    "status",
    "result_by_id",
    "recover_answer",
    "cancel_job",
    "answer_question",
    "clear_blocker",
    "usage_limits",
    "list_jobs",
    "worker_ui_action",
}


class NativeWorkerIntegrationTest(unittest.TestCase):
    _build_dir: tempfile.TemporaryDirectory | None = None
    _bin_path: Path | None = None

    @classmethod
    def setUpClass(cls) -> None:
        env_bin = os.environ.get("GEMINI_WORKER_TEST_BIN")
        if env_bin:
            cls._bin_path = Path(env_bin)
            return
        cls._build_dir = tempfile.TemporaryDirectory(prefix="gemini-worker-test-app-")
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
        self.tmp = tempfile.TemporaryDirectory(prefix="gemini-worker-case-")
        self.addCleanup(self.tmp.cleanup)
        self.data_dir = Path(self.tmp.name) / "data"
        self.data_dir.mkdir(mode=0o700)
        self.config_file = self.data_dir / "settings.json"
        self.config_file.write_text(
            (ROOT / "settings.example.json").read_text(encoding="utf-8"),
            encoding="utf-8",
        )

    def _env(self, extra: dict[str, str] | None = None) -> dict[str, str]:
        env = dict(os.environ)
        env["GEMINI_WORKER_DATA_DIR"] = str(self.data_dir)
        env["GEMINI_WORKER_CONFIG"] = str(self.config_file)
        env["GEMINI_WORKER_NO_LAUNCH"] = "1"
        if extra:
            env.update(extra)
        return env

    def _run_cli(
        self,
        *args: str,
        stdin_text: str | None = None,
        expect_ok: bool = True,
        extra_env: dict[str, str] | None = None,
    ) -> subprocess.CompletedProcess[str]:
        assert self._bin_path is not None
        proc = subprocess.run(
            [str(self._bin_path), *args],
            input=stdin_text,
            env=self._env(extra_env),
            capture_output=True,
            text=True,
            timeout=20,
        )
        if expect_ok and proc.returncode != 0:
            self.fail(
                f"CLI {args} failed (rc={proc.returncode}):\nSTDOUT:\n{proc.stdout}\nSTDERR:\n{proc.stderr}"
            )
        return proc

    def _hold_runner_lock(self):
        lock_file = (self.data_dir / "runner.lock").open("a")
        fcntl.flock(lock_file, fcntl.LOCK_EX | fcntl.LOCK_NB)
        self.addCleanup(lock_file.close)
        return lock_file

    def _db(self) -> sqlite3.Connection:
        conn = sqlite3.connect(self.data_dir / "queue.sqlite")
        conn.row_factory = sqlite3.Row
        self.addCleanup(conn.close)
        return conn

    def test_version_and_bundled_resources(self) -> None:
        proc = self._run_cli("--version")
        self.assertEqual(proc.stdout.strip(), REPO_VERSION)
        assert self._bin_path is not None
        resources = self._bin_path.parent.parent / "Resources"
        self.assertTrue((resources / "SKILL.md").is_file())
        self.assertTrue((resources / "adapters/dsh/dsh-project.mjs").is_file())
        self.assertTrue((resources / "adapters/dsh/dsh-project-context.mjs").is_file())
        self.assertTrue((resources / "extensions/antigravity/plugin.json").is_file())
        self.assertTrue((resources / "extensions/antigravity/scripts/relay-hook.sh").is_file())
        self.assertTrue((resources / "extensions/codex/agents/gemini-worker-relay.toml").is_file())
        self.assertTrue((resources / "extensions/codex/skills/gemini-worker-relay/SKILL.md").is_file())
        self.assertTrue((resources / "extensions/codex/skills/gemini-worker-off/SKILL.md").is_file())
        self.assertTrue((resources / "extensions/dsh/local-plugins/gemini-worker-relay/index.mjs").is_file())
        self.assertTrue((resources / "extensions/dsh/local-plugins/gemini-worker-relay/relay-core.mjs").is_file())
        self.assertFalse((resources / "extensions/dsh/local-plugins/gemini-worker-relay/test_dsh_relay.mjs").exists())
        self.assertTrue((resources / "extensions/dsh/skills/gemini-worker-relay/SKILL.md").is_file())
        self.assertTrue((resources / "extensions/dsh/skills/gemini-worker-off/SKILL.md").is_file())
        plugin_skill = resources / "extensions/antigravity/skills/gemini-worker/SKILL.md"
        self.assertTrue(plugin_skill.is_file())
        self.assertEqual(
            (resources / "SKILL.md").read_bytes(),
            plugin_skill.read_bytes(),
        )

    def test_doctor_custom_models_bilingual_prompt_and_sync_skills(self) -> None:
        doc = json.loads(self._run_cli("doctor").stdout)
        self.assertEqual(doc["app_version"], REPO_VERSION)
        self.assertTrue(doc["config_valid"])
        self.assertIsInstance(doc["checks"], list)

        # Custom models configured in settings.json work in submit.
        cfg = json.loads(self.config_file.read_text(encoding="utf-8"))
        cfg["custom_models"] = ["oxygen"]
        self.config_file.write_text(json.dumps(cfg), encoding="utf-8")

        home_tmp = Path(tempfile.mkdtemp(prefix="gw-i18n-", dir=str(Path.home())))
        self.addCleanup(lambda: home_tmp.rmdir() if home_tmp.exists() else None)

        en_job = json.loads(
            self._run_cli(
                "submit",
                "--mode",
                "task",
                "--model",
                "oxygen",
                "--project",
                str(home_tmp),
                "--prompt",
                "Inspect build pipeline",
            ).stdout
        )
        self.assertEqual(en_job["model"], "oxygen")

        zh_job = json.loads(
            self._run_cli(
                "submit",
                "--mode",
                "task",
                "--project",
                str(home_tmp),
                "--prompt",
                "检查构建流程",
            ).stdout
        )

        conn = self._db()
        en_req = json.loads(
            conn.execute("SELECT request FROM jobs WHERE id=?", (en_job["job_id"],)).fetchone()["request"]
        )
        zh_req = json.loads(
            conn.execute("SELECT request FROM jobs WHERE id=?", (zh_job["job_id"],)).fetchone()["request"]
        )
        self.assertTrue(en_req["prompt"].startswith("Current project directory:"))
        self.assertTrue(zh_req["prompt"].startswith("当前项目目录："))

        skill_target = Path(self.tmp.name) / "custom-skills"
        synced = json.loads(self._run_cli("sync-skills", "--target", str(skill_target)).stdout)
        self.assertEqual(synced["count"], 1)
        self.assertTrue((skill_target / "gemini-worker/SKILL.md").is_file())

    def test_submit_dedup_followup_and_cancel(self) -> None:
        first = json.loads(
            self._run_cli(
                "submit", "--mode", "chat", "--prompt", "hello", "--request-id", "req-1"
            ).stdout
        )
        second = json.loads(
            self._run_cli(
                "submit", "--mode", "chat", "--prompt", "hello", "--request-id", "req-1"
            ).stdout
        )
        self.assertEqual(first["job_id"], second["job_id"])
        self.assertEqual(first["state"], "queued")

        conflict = self._run_cli(
            "submit",
            "--mode",
            "chat",
            "--prompt",
            "different",
            "--request-id",
            "req-1",
            expect_ok=False,
        )
        self.assertNotEqual(conflict.returncode, 0)

        # Complete job in SQLite and verify followup inherits conversation + model.
        conn = self._db()
        conn.execute(
            "UPDATE jobs SET state='done', conversation='conv-1', answer='ok', restored=1 WHERE id=?",
            (first["job_id"],),
        )
        conn.commit()

        done = json.loads(self._run_cli("result", first["job_id"]).stdout)
        self.assertEqual(done["state"], "done")
        self.assertEqual(done["answer"], "ok")
        self.assertTrue(done["restored"])

        child = json.loads(
            self._run_cli("followup", first["job_id"], "--prompt", "next question").stdout
        )
        self.assertEqual(child["parent"], first["job_id"])
        self.assertEqual(child["state"], "queued")

        canceled = json.loads(self._run_cli("cancel", child["job_id"]).stdout)
        self.assertEqual(canceled["state"], "canceled")

    def test_task_fixed_home_and_project_overlap_wait_reason(self) -> None:
        import pwd

        real_home = Path(pwd.getpwuid(os.getuid()).pw_dir).resolve()
        home_tmp = Path(tempfile.mkdtemp(prefix="gw-proj-", dir=str(real_home)))
        self.addCleanup(lambda: (sub_a.rmdir() if sub_a.exists() else None, sub_b.rmdir() if sub_b.exists() else None, home_tmp.rmdir() if home_tmp.exists() else None))
        sub_a = home_tmp / "a"
        sub_b = home_tmp / "b"
        sub_a.mkdir()
        sub_b.mkdir()

        j1 = json.loads(
            self._run_cli("submit", "--mode", "task", "--project", str(sub_a), "--prompt", "work a").stdout
        )
        j2 = json.loads(
            self._run_cli("submit", "--mode", "task", "--project", str(sub_a), "--prompt", "work a2").stdout
        )
        j3 = json.loads(
            self._run_cli("submit", "--mode", "task", "--project", str(sub_b), "--prompt", "work b").stdout
        )

        self.assertEqual(j1["folder"], str(real_home))
        self.assertEqual(j1["project"], str(sub_a.resolve()))
        self.assertEqual(j2["wait_reason"], "project_overlap")
        self.assertEqual(j2["blocked_by_job_id"], j1["job_id"])
        self.assertEqual(j3["wait_reason"], "dispatch_pending")

    def test_project_symlink_cannot_escape_folder(self) -> None:
        base = Path(self.tmp.name) / "base"
        outside = Path(self.tmp.name) / "outside"
        base.mkdir()
        outside.mkdir()
        escape_link = base / "escape"
        escape_link.symlink_to(outside)
        self.config_file.write_text(
            json.dumps(
                {
                    "chat": {"model": "carbon", "thinking": "high"},
                    "task": {"fixed_home": False, "model": "carbon", "folder": str(base)},
                    "folders": {},
                    "max_running": 5,
                }
            ),
            encoding="utf-8",
        )
        bad = self._run_cli(
            "submit",
            "--mode",
            "task",
            "--project",
            str(escape_link),
            "--prompt",
            "escape",
            expect_ok=False,
        )
        self.assertNotEqual(bad.returncode, 0)
        self.assertIn("outside", bad.stderr.lower())

    def test_watch_events_and_usage_cache(self) -> None:
        self._hold_runner_lock()
        job = json.loads(self._run_cli("submit", "--mode", "chat", "--prompt", "watch me").stdout)
        conn = self._db()
        conn.execute("UPDATE jobs SET state='running' WHERE id=?", (job["job_id"],))
        conn.commit()
        (self.data_dir / "ready.json").write_text(
            json.dumps(
                {
                    "state": "busy",
                    "running": 1,
                    "queued": 0,
                    "max_running": 5,
                    "usage_summary": "当前(5h) 10% · 每周 15%",
                    "active_jobs": {
                        job["job_id"]: {"idle_s": 120, "last_activity_at": time.time() - 120}
                    },
                }
            ),
            encoding="utf-8",
        )
        (self.data_dir / "usage.json").write_text(
            json.dumps({"fetched_at": time.time() - 10, "summary": "当前(5h) 10% · 每周 15%"}),
            encoding="utf-8",
        )

        usage = json.loads(self._run_cli("usage").stdout)
        self.assertEqual(usage["source"], "cache")
        self.assertEqual(usage["summary"], "当前(5h) 10% · 每周 15%")

        idle_evt = json.loads(
            self._run_cli(
                "watch", job["job_id"], "--poll", "0.1", "--idle-alert", "60", "--max-wait", "2"
            ).stdout
        )
        self.assertEqual(idle_evt["event"], "job_idle")
        self.assertEqual(idle_evt["triggered_ids"], [job["job_id"]])

        conn.execute(
            "UPDATE jobs SET state='done', answer='finished!' WHERE id=?", (job["job_id"],)
        )
        conn.commit()
        done_evt = json.loads(
            self._run_cli("watch", job["job_id"], "--poll", "0.1", "--max-wait", "2").stdout
        )
        self.assertEqual(done_evt["event"], "job_finished")
        self.assertEqual(done_evt["triggered_ids"], [job["job_id"]])
        self.assertEqual(done_evt["jobs"][0]["answer_len"], len("finished!"))

        # Watching two jobs when only one is done emits remaining_active_ids & watch_remaining_command.
        job2 = json.loads(self._run_cli("submit", "--mode", "chat", "--prompt", "still running").stdout)
        conn.execute("UPDATE jobs SET state='running' WHERE id=?", (job2["job_id"],))
        conn.commit()
        multi_evt = json.loads(
            self._run_cli("watch", job["job_id"], job2["job_id"], "--poll", "0.1", "--max-wait", "2").stdout
        )
        self.assertEqual(multi_evt["event"], "job_finished")
        self.assertEqual(multi_evt["triggered_ids"], [job["job_id"]])
        self.assertEqual(multi_evt["remaining_active_ids"], [job2["job_id"]])
        self.assertIn(f"watch {job2['job_id']}", multi_evt["watch_remaining_command"])

        # Composer draft_present stays quietly in queue/watch (no hard blocker abort),
        # while structural UI blockers (e.g. need_one_gemini_window) still surface blocked_reason & wake watch,
        # and 'paused' does NOT falsely block running job polling.
        (self.data_dir / "ready.json").write_text(
            json.dumps({"state": "paused", "running": 1, "queued": 0, "max_running": 5}),
            encoding="utf-8",
        )
        paused_status = json.loads(self._run_cli("status", job2["job_id"]).stdout)
        self.assertNotIn("blocked_reason", paused_status)

        (self.data_dir / "ready.json").write_text(
            json.dumps({"state": "draft_present", "running": 1, "queued": 0, "max_running": 5}),
            encoding="utf-8",
        )
        draft_status = json.loads(self._run_cli("status", job2["job_id"]).stdout)
        self.assertNotIn("blocked_reason", draft_status)
        self.assertEqual(draft_status["wait_reason"], "draft_present")
        self.assertEqual(draft_status["client_action"], "watch_or_wait")

        (self.data_dir / "ready.json").write_text(
            json.dumps({"state": "need_one_gemini_window", "running": 1, "queued": 0, "max_running": 5}),
            encoding="utf-8",
        )
        blocked_status = json.loads(self._run_cli("status", job2["job_id"]).stdout)
        self.assertEqual(blocked_status["worker_state"], "need_one_gemini_window")
        self.assertIn("blocked_reason", blocked_status)
        self.assertEqual(blocked_status["client_action"], "ask_user_before_clear_blocker")

        t0 = time.monotonic()
        short_res = json.loads(self._run_cli("result", job2["job_id"], "--wait", "10").stdout)
        self.assertLess(time.monotonic() - t0, 6.0)
        self.assertEqual(short_res["worker_state"], "need_one_gemini_window")
        self.assertIn("blocked_reason", short_res)

        blocked_evt = json.loads(
            self._run_cli("watch", job2["job_id"], "--poll", "0.1", "--max-wait", "8").stdout
        )
        self.assertEqual(blocked_evt["event"], "worker_blocked")
        self.assertEqual(blocked_evt["worker_state"], "need_one_gemini_window")
        self.assertEqual(blocked_evt["client_action"], "ask_user_before_clear_blocker")

    def test_history_wal_and_prune_retention(self) -> None:
        # Submit one real job so ClientDB initializes queue.sqlite in WAL mode.
        active = json.loads(
            self._run_cli("submit", "--mode", "chat", "--prompt", "still queued").stdout
        )
        now = time.time()
        old = now - 45 * 86400
        recent = now - 120
        conn = self._db()
        conn.execute(
            "CREATE TABLE IF NOT EXISTS maintenance (id TEXT PRIMARY KEY, op TEXT, requested REAL, done REAL, result TEXT, error TEXT)"
        )
        conn.execute(
            "CREATE TABLE IF NOT EXISTS recovery (id TEXT PRIMARY KEY, requested REAL, error TEXT, allow_switch INTEGER)"
        )
        req_json = json.dumps({"mode": "chat", "model": "carbon", "prompt": "x"})
        conn.execute(
            "INSERT INTO jobs(id,created,changed,state,request,answer) VALUES(?,?,?,?,?,?)",
            ("old-done", old, old, "done", req_json, "old answer"),
        )
        conn.execute(
            "INSERT INTO jobs(id,created,changed,state,request,error) VALUES(?,?,?,?,?,?)",
            ("old-err", old, old, "error", req_json, "gemini_server_error"),
        )
        conn.execute(
            "INSERT INTO jobs(id,created,changed,state,request,error) VALUES(?,?,?,?,?,?)",
            ("old-unconf", old, old, "unconfirmed", req_json, "runner_interrupted_check_gemini"),
        )
        conn.execute(
            "INSERT INTO jobs(id,created,changed,state,request,answer) VALUES(?,?,?,?,?,?)",
            ("recent-done", recent, recent, "done", req_json, "fresh answer"),
        )
        conn.execute(
            "INSERT INTO maintenance(id,op,requested,done) VALUES(?,?,?,?)",
            ("m-old", "refresh_usage", old, old),
        )
        conn.execute(
            "INSERT INTO maintenance(id,op,requested,done) VALUES(?,?,?,NULL)",
            ("m-pending", "clear_composer", old),
        )
        conn.execute(
            "INSERT INTO recovery(id,requested,error,allow_switch) VALUES(?,?,?,1)",
            ("old-done", old, "no_complete_answer"),
        )
        conn.commit()

        hist = json.loads(self._run_cli("history", "--limit", "10").stdout)
        self.assertTrue(hist["wal_mode"])
        self.assertEqual(hist["journal_mode"], "wal")
        self.assertEqual(hist["total_jobs"], 5)
        self.assertEqual(hist["retention"], {"days": 30, "max_jobs": 1000})
        self.assertEqual(hist["by_state"]["done"], 2)
        self.assertEqual(hist["by_error"]["gemini_server_error"], 1)
        self.assertEqual(len(hist["jobs"]), 5)

        only_done = json.loads(self._run_cli("history", "--state", "done", "--limit", "5").stdout)
        self.assertEqual({j["job_id"] for j in only_done["jobs"]}, {"old-done", "recent-done"})

        stats_only = json.loads(self._run_cli("history", "--stats").stdout)
        self.assertNotIn("jobs", stats_only)
        self.assertEqual(stats_only["total_jobs"], 5)

        dry = json.loads(self._run_cli("prune", "--dry-run").stdout)
        self.assertTrue(dry["dry_run"])
        self.assertEqual(dry["retention_days"], 30)
        self.assertEqual(dry["retention_max_jobs"], 1000)
        self.assertEqual(dry["deleted_jobs"], 2)
        self.assertEqual(dry["deleted_maintenance"], 1)
        self.assertEqual(dry["deleted_recovery"], 1)
        self.assertEqual(dry["remaining_jobs"], 3)

        # Dry run must not mutate DB.
        after_dry = json.loads(self._run_cli("history", "--stats").stdout)
        self.assertEqual(after_dry["total_jobs"], 5)

        pruned = json.loads(self._run_cli("prune", "--vacuum").stdout)
        self.assertFalse(pruned["dry_run"])
        self.assertEqual(pruned["deleted_jobs"], 2)
        self.assertEqual(pruned["deleted_maintenance"], 1)
        self.assertEqual(pruned["deleted_recovery"], 1)
        self.assertEqual(pruned["remaining_jobs"], 3)
        self.assertTrue(pruned["wal_mode"])
        self.assertTrue(pruned["vacuumed"])

        remaining = json.loads(self._run_cli("history", "--limit", "10").stdout)
        kept_ids = {j["job_id"] for j in remaining["jobs"]}
        self.assertEqual(kept_ids, {active["job_id"], "old-unconf", "recent-done"})
        self.assertEqual(remaining["maintenance_count"], 1)
        self.assertEqual(remaining["recovery_count"], 0)

    def test_stdio_mcp_jsonrpc_protocol(self) -> None:
        assert self._bin_path is not None
        proc = subprocess.Popen(
            [str(self._bin_path), "mcp"],
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            env=self._env(),
            bufsize=0,
        )
        def cleanup_proc() -> None:
            if proc.poll() is None:
                proc.kill()
                proc.wait(timeout=5)
            for stream in (proc.stdin, proc.stdout, proc.stderr):
                if stream and not stream.closed:
                    stream.close()

        self.addCleanup(cleanup_proc)
        assert proc.stdin and proc.stdout
        stdout_buf = bytearray()

        def send_json(obj: dict) -> None:
            assert proc.stdin
            proc.stdin.write((json.dumps(obj) + "\n").encode("utf-8"))
            proc.stdin.flush()

        def read_json(label: str, timeout: float = 5.0) -> dict:
            assert proc.stdout and proc.stderr
            fd = proc.stdout.fileno()
            deadline = time.monotonic() + timeout
            while True:
                nl = stdout_buf.find(b"\n")
                if nl != -1:
                    raw_line = bytes(stdout_buf[:nl]).decode("utf-8")
                    del stdout_buf[: nl + 1]
                    return json.loads(raw_line)
                remaining = deadline - time.monotonic()
                if remaining <= 0:
                    proc.kill()
                    proc.wait(timeout=5)
                    err_text = proc.stderr.read().decode("utf-8", errors="replace")
                    self.fail(f"Timed out waiting for {label}; stderr={err_text}")
                ready, _, _ = select.select([fd], [], [], remaining)
                if not ready:
                    continue
                chunk = os.read(fd, 65536)
                if not chunk:
                    proc.kill()
                    proc.wait(timeout=5)
                    err_text = proc.stderr.read().decode("utf-8", errors="replace")
                    self.fail(f"EOF waiting for {label}; stderr={err_text}")
                stdout_buf.extend(chunk)

        def rpc(obj: dict) -> dict:
            send_json(obj)
            return read_json(f"RPC response to {obj.get('method')}")

        init = rpc(
            {
                "jsonrpc": "2.0",
                "id": 1,
                "method": "initialize",
                "params": {
                    "protocolVersion": "2025-03-26",
                    "capabilities": {},
                    "clientInfo": {"name": "test-client", "version": "1.0"},
                },
            }
        )
        self.assertEqual(init["result"]["serverInfo"]["name"], "gemini_worker")
        self.assertEqual(init["result"]["serverInfo"]["version"], REPO_VERSION)
        self.assertIn("watch_command", init["result"]["instructions"])

        # Notification must not elicit a response.
        send_json({"jsonrpc": "2.0", "method": "notifications/initialized"})

        ping = rpc({"jsonrpc": "2.0", "id": 2, "method": "ping", "params": {}})
        self.assertEqual(ping["id"], 2)
        self.assertIn("result", ping)

        listed = rpc({"jsonrpc": "2.0", "id": 3, "method": "tools/list", "params": {}})
        tools = listed["result"]["tools"]
        tool_names = {t["name"] for t in tools}
        self.assertEqual(tool_names, EXPECTED_TOOLS)
        for tool in tools:
            self.assertIn("annotations", tool)
            self.assertIn("readOnlyHint", tool["annotations"])

        bad_submit = rpc(
            {
                "jsonrpc": "2.0",
                "id": 4,
                "method": "tools/call",
                "params": {"name": "submit", "arguments": {"prompt": "", "mode": "task"}},
            }
        )
        self.assertTrue(bad_submit["result"]["isError"])

        bad_clear = rpc(
            {
                "jsonrpc": "2.0",
                "id": 5,
                "method": "tools/call",
                "params": {"name": "clear_blocker", "arguments": {"confirm_clear": False}},
            }
        )
        self.assertTrue(bad_clear["result"]["isError"])

        # Strict JSON boolean validation: numeric 1 must NOT pass confirm_clear.
        bad_clear_int = rpc(
            {
                "jsonrpc": "2.0",
                "id": 51,
                "method": "tools/call",
                "params": {"name": "clear_blocker", "arguments": {"confirm_clear": 1}},
            }
        )
        self.assertTrue(bad_clear_int["result"]["isError"])

        good_submit = rpc(
            {
                "jsonrpc": "2.0",
                "id": 6,
                "method": "tools/call",
                "params": {"name": "submit", "arguments": {"prompt": "mcp hello", "mode": "chat"}},
            }
        )
        self.assertFalse(good_submit["result"]["isError"])
        submitted = json.loads(good_submit["result"]["content"][0]["text"])
        self.assertEqual(submitted["state"], "queued")

        # Strict JSON int validation: boolean True must NOT pass wait_seconds.
        bad_wait_bool = rpc(
            {
                "jsonrpc": "2.0",
                "id": 61,
                "method": "tools/call",
                "params": {
                    "name": "result_by_id",
                    "arguments": {"job_id": submitted["job_id"], "wait_seconds": True},
                },
            }
        )
        self.assertTrue(bad_wait_bool["result"]["isError"])

        status = rpc(
            {
                "jsonrpc": "2.0",
                "id": 7,
                "method": "tools/call",
                "params": {"name": "status", "arguments": {"job_id": submitted["job_id"]}},
            }
        )
        self.assertFalse(status["result"]["isError"])
        self.assertEqual(json.loads(status["result"]["content"][0]["text"])["job_id"], submitted["job_id"])

        listed_jobs = rpc(
            {
                "jsonrpc": "2.0",
                "id": 8,
                "method": "tools/call",
                "params": {"name": "list_jobs", "arguments": {"limit": 10}},
            }
        )
        self.assertFalse(listed_jobs["result"]["isError"])
        lj_payload = json.loads(listed_jobs["result"]["content"][0]["text"])
        self.assertEqual(lj_payload["total_jobs"], 1)
        self.assertEqual(listed_jobs["result"]["structuredContent"]["total_jobs"], 1)

        def call_image(n: int, tool: str, **kwargs: object) -> dict:
            return rpc({
                "jsonrpc": "2.0", "id": n, "method": "tools/call",
                "params": {"name": tool, "arguments": kwargs},
            })["result"]

        invalid = call_image(810, "generate_image", prompt="bowl", aspect_ratio="0:7")
        self.assertTrue(invalid["isError"])
        image_args = dict(prompt="blue bowl", aspect_ratio="1:1", request_id="image-1")
        created = call_image(811, "generate_image", **image_args)
        job = json.loads(created["content"][0]["text"])
        self.assertEqual(job["mode"], "chat")
        self.assertIn("watch_command", job)
        jid = job["job_id"]
        duplicate = call_image(812, "generate_image", **image_args)
        self.assertEqual(json.loads(duplicate["content"][0]["text"])["job_id"], jid)
        # Simulate a completed, image-only reply without a live Gemini window.
        png = base64.b64decode(
            "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII="
        )
        digest = hashlib.sha256(png).hexdigest()
        image_path = self.data_dir / "images" / jid / f"{digest}.png"
        image_path.parent.mkdir(parents=True)
        image_path.write_bytes(png)
        manifest = {"entries": [{"digest": digest, "width": 1, "height": 1, "size": len(png)}]}
        with sqlite3.connect(self.data_dir / "queue.sqlite") as db:
            db.execute(
                "UPDATE jobs SET state='done', answer='', image_manifest=? WHERE id=?",
                (json.dumps(manifest), jid),
            )
        result = call_image(813, "result_by_id", job_id=jid)
        self.assertEqual(len(result["content"]), 1)
        metadata = json.loads(result["content"][0]["text"])
        self.assertEqual(Path(metadata["images"][0]["path"]).resolve(), image_path.resolve())
        inline = call_image(814, "result_by_id", job_id=jid, image_mode="inline")
        self.assertEqual(inline["content"][1]["type"], "image")
        self.assertEqual(inline["content"][1]["mimeType"], "image/png")
        self.assertEqual(base64.b64decode(inline["content"][1]["data"]), png)
        self.assertTrue(call_image(815, "result_by_id", job_id=jid, image_mode="bad")["isError"])

        # generate_video tool validation, enqueue, dedup, and preview retrieval.
        bad_vid = call_image(820, "generate_video", prompt="test", duration=99)
        self.assertTrue(bad_vid["isError"])
        vid_args = dict(
            prompt="handheld sunlight clip",
            duration=15,
            aspect_ratio="9:16",
            format="video",
            request_id="video-1",
        )
        v_created = call_image(821, "generate_video", **vid_args)
        self.assertFalse(v_created["isError"])
        v_job = json.loads(v_created["content"][0]["text"])
        v_jid = v_job["job_id"]
        v_dup = call_image(822, "generate_video", **vid_args)
        self.assertEqual(json.loads(v_dup["content"][0]["text"])["job_id"], v_jid)
        fake_mp4 = b"\x00\x00\x00\x18ftypisom" + (b"\x00" * 64)
        v_digest = hashlib.sha256(fake_mp4).hexdigest()
        v_path = self.data_dir / "videos" / v_jid / f"{v_digest}.mp4"
        v_path.parent.mkdir(parents=True)
        v_path.write_bytes(fake_mp4)
        p_digest = hashlib.sha256(png).hexdigest()
        p_path = self.data_dir / "videos" / v_jid / f"{p_digest}.preview.png"
        p_path.write_bytes(png)
        v_manifest = {
            "entries": [{
                "digest": v_digest,
                "fileExtension": "mp4",
                "mimeType": "video/mp4",
                "width": 720,
                "height": 1280,
                "durationSeconds": 15.0,
                "fps": 24.0,
                "hasAudio": True,
                "size": len(fake_mp4),
                "previewDigest": p_digest,
            }]
        }
        with sqlite3.connect(self.data_dir / "queue.sqlite") as db:
            db.execute(
                "UPDATE jobs SET state='done', answer='', video_manifest=? WHERE id=?",
                (json.dumps(v_manifest), v_jid),
            )
        v_res = call_image(823, "result_by_id", job_id=v_jid, image_mode="preview")
        self.assertEqual(len(v_res["content"]), 2)
        self.assertEqual(v_res["content"][1]["type"], "image")
        v_meta = json.loads(v_res["content"][0]["text"])
        self.assertEqual(Path(v_meta["videos"][0]["path"]).resolve(), v_path.resolve())
        self.assertEqual(v_meta["videos"][0]["duration_s"], 15.0)

        # SEP-1865 MCP App live panel resource is listed and readable.
        res_list = rpc({"jsonrpc": "2.0", "id": 81, "method": "resources/list", "params": {}})
        uris = [r["uri"] for r in res_list["result"]["resources"]]
        self.assertIn("ui://gemini-worker/panel.html", uris)

        res_read = rpc(
            {
                "jsonrpc": "2.0",
                "id": 82,
                "method": "resources/read",
                "params": {"uri": "ui://gemini-worker/panel.html"},
            }
        )
        html_text = res_read["result"]["contents"][0]["text"]
        self.assertIn("ui/initialize", html_text)
        self.assertIn("worker_ui_action", html_text)
        self.assertEqual(res_read["result"]["contents"][0]["mimeType"], "text/html;profile=mcp-app")

        # App-only worker_ui_action toggles generate_image and emits notifications/tools/list_changed over stdio.
        send_json(
            {
                "jsonrpc": "2.0",
                "id": 83,
                "method": "tools/call",
                "params": {
                    "name": "worker_ui_action",
                    "arguments": {"action": "set_defaults", "generate_image_enabled": False},
                },
            }
        )
        received = [
            read_json("tools/list_changed or response 83 (#1)"),
            read_json("tools/list_changed or response 83 (#2)"),
        ]
        notifications = [m for m in received if "id" not in m]
        responses = [m for m in received if m.get("id") == 83]
        self.assertEqual(len(notifications), 1)
        self.assertEqual(notifications[0]["method"], "notifications/tools/list_changed")
        self.assertEqual(len(responses), 1)
        self.assertFalse(responses[0]["result"]["isError"])

        listed_after_disable = rpc({"jsonrpc": "2.0", "id": 84, "method": "tools/list", "params": {}})
        disabled_names = {t["name"] for t in listed_after_disable["result"]["tools"]}
        self.assertNotIn("generate_image", disabled_names)

        blocked_img = call_image(85, "generate_image", prompt="disabled test")
        self.assertTrue(blocked_img["isError"])
        self.assertIn("[FEATURE_DISABLED]", blocked_img["content"][0]["text"])

        # Re-enable generate_image and verify notification + restoration.
        send_json(
            {
                "jsonrpc": "2.0",
                "id": 86,
                "method": "tools/call",
                "params": {
                    "name": "worker_ui_action",
                    "arguments": {"action": "set_defaults", "generate_image_enabled": True},
                },
            }
        )
        received2 = [
            read_json("tools/list_changed or response 86 (#1)"),
            read_json("tools/list_changed or response 86 (#2)"),
        ]
        self.assertTrue(any(m.get("method") == "notifications/tools/list_changed" for m in received2))
        listed_restored = rpc({"jsonrpc": "2.0", "id": 87, "method": "tools/list", "params": {}})
        self.assertEqual({t["name"] for t in listed_restored["result"]["tools"]}, EXPECTED_TOOLS)

        # Cancel an in-flight long wait via notifications/cancelled so shutdown doesn't block 15s.
        send_json(
            {
                "jsonrpc": "2.0",
                "id": 9,
                "method": "tools/call",
                "params": {
                    "name": "result_by_id",
                    "arguments": {"job_id": submitted["job_id"], "wait_seconds": 15},
                },
            }
        )
        time.sleep(0.15)
        send_json(
            {
                "jsonrpc": "2.0",
                "method": "notifications/cancelled",
                "params": {"requestId": 9, "reason": "client_cancelled"},
            }
        )
        t0 = time.monotonic()
        proc.stdin.close()
        proc.wait(timeout=5)
        self.assertLess(time.monotonic() - t0, 3.0)
        self.assertEqual(proc.returncode, 0)

    def test_stdio_mcp_with_official_python_sdk_if_available(self) -> None:
        try:
            from mcp import ClientSession, StdioServerParameters
            from mcp.client.stdio import stdio_client
        except ImportError:
            self.skipTest("Optional mcp Python SDK not installed")
            return

        assert self._bin_path is not None

        async def verify() -> None:
            params = StdioServerParameters(
                command=str(self._bin_path), args=["mcp"], env=self._env()
            )
            async with stdio_client(params) as streams, ClientSession(*streams) as client:
                init = await client.initialize()
                self.assertEqual(init.serverInfo.name, "gemini_worker")
                names = {t.name for t in (await client.list_tools()).tools}
                self.assertEqual(names, EXPECTED_TOOLS)
                bad = await client.call_tool("submit", {"prompt": "", "mode": "task"})
                self.assertTrue(bad.isError)
                bad_clear = await client.call_tool("clear_blocker", {"confirm_clear": False})
                self.assertTrue(bad_clear.isError)

        asyncio.run(verify())

    def test_relay_cli_hook_and_mcp_http_cli(self) -> None:
        # 1. relay-state set / get / off + native relay-hook
        st = json.loads(
            self._run_cli(
                "relay-state",
                "set",
                "--session",
                "e2e-conv",
                "--enabled",
                "true",
                "--mode",
                "task",
                "--model",
                "carbon",
                "--subagent-id",
                "sub-e2e",
                "--last-job-id",
                "job-e2e",
            ).stdout
        )
        self.assertTrue(st["relay_enabled"])
        self.assertEqual(st["subagent_id"], "sub-e2e")

        hook_out = json.loads(
            self._run_cli(
                "relay-hook",
                stdin_text=json.dumps(
                    {"conversationId": "e2e-conv", "invocationNum": 0, "lastUserInput": "review code"}
                ),
            ).stdout
        )
        sys_msg = hook_out["injectSteps"][0]["systemMessage"]["systemMessage"]
        self.assertIn("sub-e2e", sys_msg)
        self.assertIn("job-e2e", sys_msg)

        # Codex & DSH explicit --harness relay-hook roundtrip
        codex_hook = json.loads(
            self._run_cli(
                "relay-hook",
                "--harness",
                "codex",
                stdin_text=json.dumps(
                    {
                        "hook_event_name": "UserPromptSubmit",
                        "session_id": "e2e-conv",
                        "turn_id": "turn-1",
                        "prompt": "review code",
                    }
                ),
            ).stdout
        )
        codex_ctx = codex_hook["hookSpecificOutput"]["additionalContext"]
        self.assertIn("harness=codex", codex_ctx)
        self.assertIn("followup_task(target='sub-e2e'", codex_ctx)

        dsh_hook = json.loads(
            self._run_cli(
                "relay-hook",
                "--harness",
                "dsh",
                stdin_text=json.dumps({"dsh_session_id": "e2e-conv", "prompt": "review code"}),
            ).stdout
        )
        self.assertEqual(dsh_hook["harness"], "dsh")
        self.assertIn("send_message(agent='sub-e2e'", dsh_hook["additionalContext"])

        # Isolated HOME install-plugin / --uninstall for codex & dsh
        iso_td = tempfile.TemporaryDirectory(prefix="gw-plugin-home-")
        self.addCleanup(iso_td.cleanup)
        iso_home = Path(iso_td.name)
        codex_res = json.loads(
            self._run_cli("install-plugin", "--target", "codex", extra_env={"HOME": str(iso_home)}).stdout
        )
        self.assertTrue(codex_res["codex"]["installed"])
        self.assertTrue((iso_home / ".codex/agents/gemini-worker-relay.toml").is_file())
        self.assertTrue((iso_home / ".codex/hooks.json").is_file())

        dsh_res = json.loads(
            self._run_cli("install-plugin", "--target", "dsh", extra_env={"HOME": str(iso_home)}).stdout
        )
        self.assertTrue(dsh_res["dsh"]["installed"])
        self.assertTrue((iso_home / ".dsh/local-plugins/gemini-worker-relay/index.mjs").is_file())
        self.assertTrue((iso_home / ".dsh/cordis.patch.yml").is_file())

        codex_un = json.loads(
            self._run_cli(
                "install-plugin", "--target", "codex", "--uninstall", extra_env={"HOME": str(iso_home)}
            ).stdout
        )
        self.assertTrue(codex_un["codex"]["uninstalled"])
        self.assertFalse((iso_home / ".codex/agents/gemini-worker-relay.toml").exists())

        dsh_un = json.loads(
            self._run_cli(
                "install-plugin", "--target", "dsh", "--uninstall", extra_env={"HOME": str(iso_home)}
            ).stdout
        )
        self.assertTrue(dsh_un["dsh"]["uninstalled"])
        self.assertFalse((iso_home / ".dsh/local-plugins/gemini-worker-relay/index.mjs").exists())

        off = json.loads(self._run_cli("relay-state", "off", "--session", "e2e-conv").stdout)
        self.assertFalse(off["relay_enabled"])
        idle_hook = json.loads(
            self._run_cli(
                "relay-hook",
                stdin_text=json.dumps(
                    {"conversationId": "e2e-conv", "invocationNum": 0, "lastUserInput": "hello"}
                ),
            ).stdout
        )
        self.assertEqual(idle_hook, {})

        # 2. mcp-http init / token / revoke CLI roundtrip
        init_res = json.loads(self._run_cli("mcp-http", "init").stdout)
        self.assertTrue(init_res["created"])
        self.assertTrue(init_res["endpoint_path"].endswith("/mcp"))

        tok_res = json.loads(
            self._run_cli("mcp-http", "token", "--ttl", "10m", "--scope", "readonly").stdout
        )
        self.assertTrue(tok_res["token"].startswith("gwt1."))
        self.assertEqual(tok_res["scope"], "readonly")

        rev_res = json.loads(self._run_cli("mcp-http", "revoke", tok_res["jti"]).stdout)
        self.assertEqual(rev_res["revoked"], tok_res["jti"])
        self.assertEqual(rev_res["revoked_count"], 1)

        # 3. client_action, watch_command and immediate-watch next_step are emitted on active submit/status responses
        job = json.loads(self._run_cli("submit", "--mode", "chat", "--prompt", "check contract").stdout)
        self.assertIn("client_action", job)
        self.assertIn(f"watch {job['job_id']}", job["watch_command"])
        self.assertIn("watch", job["next_step"])
        self.assertIn("IMMEDIATELY", job["next_step"])

        # 4. Running cancel surfaces cancel_requested across cancel/status and explains blocked Stop semantics
        with sqlite3.connect(self.data_dir / "queue.sqlite") as conn:
            conn.execute("UPDATE jobs SET state='running' WHERE id=?", (job["job_id"],))
            conn.commit()
        (self.data_dir / "ready.json").write_text(
            json.dumps({"state": "switch_failed", "running": 1, "queued": 0}),
            encoding="utf-8",
        )
        lock_fd = os.open(self.data_dir / "runner.lock", os.O_CREAT | os.O_RDWR, 0o600)
        try:
            fcntl.flock(lock_fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
            canceled = json.loads(self._run_cli("cancel", job["job_id"]).stdout)
            self.assertEqual(canceled["state"], "running")
            self.assertTrue(canceled["cancel_requested"])
            self.assertEqual(canceled["client_action"], "ask_user_before_clear_blocker")
            self.assertIn("Cancel requested", canceled["next_step"])

            st = json.loads(self._run_cli("status", job["job_id"]).stdout)
            self.assertTrue(st["cancel_requested"])
            self.assertIn("force", st["next_step"])

            # 5. cancel --force immediately clears a stuck running job and removes its .cancel marker.
            forced = json.loads(self._run_cli("cancel", job["job_id"], "--force").stdout)
            self.assertEqual(forced["state"], "canceled")
            self.assertEqual(forced["error"], "force_canceled")
            self.assertTrue(forced["force_canceled"])
            self.assertFalse((self.data_dir / f"{job['job_id']}.cancel").exists())
        finally:
            os.close(lock_fd)

    def test_check_update_cli_etag_and_local_drift(self) -> None:
        from http.server import BaseHTTPRequestHandler, HTTPServer
        import threading

        # 1. Cache-only check before any fetch reports source=none without hitting network.
        empty = json.loads(self._run_cli("check-update", "--cached").stdout)
        self.assertFalse(empty["update_available"])
        self.assertEqual(empty["source"], "none")

        # 2. Live check against a local mock GitHub Releases endpoint (200 -> ETag -> 304).
        seen_etags: list[str | None] = []

        class MockReleaseHandler(BaseHTTPRequestHandler):
            def do_GET(self) -> None:  # noqa: N802
                inm = self.headers.get("If-None-Match")
                seen_etags.append(inm)
                if inm == '"v9-etag"':
                    self.send_response(304)
                    self.send_header("ETag", '"v9-etag"')
                    self.end_headers()
                    return
                body = json.dumps(
                    {
                        "tag_name": "v9.9.0",
                        "name": "Gemini Worker v9.9.0",
                        "html_url": "https://github.com/ginhoor/gemini-worker-mcp/releases/tag/v9.9.0",
                        "published_at": "2026-12-16T00:00:00Z",
                        "draft": False,
                        "prerelease": False,
                    }
                ).encode("utf-8")
                self.send_response(200)
                self.send_header("Content-Type", "application/json")
                self.send_header("ETag", '"v9-etag"')
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)

            def log_message(self, format: str, *args: object) -> None:
                return

        server = HTTPServer(("127.0.0.1", 0), MockReleaseHandler)
        port = server.server_address[1]
        thread = threading.Thread(target=server.serve_forever, daemon=True)
        thread.start()
        self.addCleanup(server.shutdown)
        self.addCleanup(server.server_close)

        env = {
            "GEMINI_WORKER_UPDATE_URL": f"http://127.0.0.1:{port}/releases/latest",
            "GEMINI_WORKER_NO_UPDATE_CHECK": "0",
        }
        first = json.loads(self._run_cli("check-update", extra_env=env).stdout)
        self.assertTrue(first["update_available"])
        self.assertEqual(first["latest_version"], "9.9.0")
        self.assertEqual(first["source"], "github")
        self.assertTrue((self.data_dir / "update.json").is_file())

        # Second check sends If-None-Match and refreshes cleanly via 304.
        second = json.loads(self._run_cli("check-update", extra_env=env).stdout)
        self.assertTrue(second["update_available"])
        self.assertEqual(second["source"], "github_304")
        self.assertEqual(seen_etags, [None, '"v9-etag"'])

        # 3. Cached check-update & health both surface update + local MCP-vs-daemon drift without network.
        cached = json.loads(self._run_cli("check-update", "--cached").stdout)
        self.assertTrue(cached["update_available"])
        self.assertEqual(cached["source"], "cache")

        self._hold_runner_lock()
        (self.data_dir / "ready.json").write_text(
            json.dumps({"state": "ready", "version": "9.8.0", "running": 1, "queued": 0}),
            encoding="utf-8",
        )
        # Initialize queue.sqlite via submit and mark running so health returns immediately from ready.json.
        job = json.loads(self._run_cli("submit", "--mode", "chat", "--prompt", "drift check").stdout)
        with sqlite3.connect(self.data_dir / "queue.sqlite") as conn:
            conn.execute("UPDATE jobs SET state='running' WHERE id=?", (job["job_id"],))
            conn.commit()
        health = json.loads(self._run_cli("health").stdout)
        self.assertTrue(health["mcp_restart_recommended"])
        self.assertEqual(health["installed_daemon_version"], "9.8.0")
        self.assertTrue(health["update"]["update_available"])
        self.assertEqual(health["update"]["latest_version"], "9.9.0")

    def test_v360_schema_validator_attachments_connect_and_conversations(self) -> None:
        # 1. --schema validation on result + validate-schema CLI with standardized exit codes (0 / 1 / 2).
        schema = json.dumps(
            {
                "type": "object",
                "required": ["status", "score"],
                "additionalProperties": False,
                "properties": {
                    "status": {"type": "string", "enum": ["pass", "fail"]},
                    "score": {"type": "integer", "minimum": 0, "maximum": 100},
                },
            }
        )
        job = json.loads(
            self._run_cli("submit", "--mode", "chat", "--prompt", "return json").stdout
        )
        jid = job["job_id"]
        conn = self._db()
        conn.execute(
            "UPDATE jobs SET state='done', conversation='conv-schema', actual_model='auto', answer=? WHERE id=?",
            ('Result:\n```json\n{"status":"pass","score":95}\n```', jid),
        )
        conn.commit()

        ok_res = self._run_cli("result", jid, "--schema", schema)
        self.assertEqual(ok_res.returncode, 0)
        ok_doc = json.loads(ok_res.stdout)
        self.assertTrue(ok_doc["schema_valid"])
        self.assertEqual(ok_doc["parsed_json"], {"status": "pass", "score": 95})
        self.assertEqual(ok_doc["actual_model"], "auto")
        self.assertTrue(ok_doc["model_downgraded"])
        self.assertEqual(ok_doc["error_code"], "MODEL_DOWNGRADED")

        # Schema mismatch exits with code 1.
        conn.execute(
            "UPDATE jobs SET answer=? WHERE id=?",
            ('{"status":"pass","score":"not-int"}', jid),
        )
        conn.commit()
        bad_res = self._run_cli("result", jid, "--schema", schema, expect_ok=False)
        self.assertEqual(bad_res.returncode, 1)
        bad_doc = json.loads(bad_res.stdout)
        self.assertFalse(bad_doc["schema_valid"])
        self.assertTrue(len(bad_doc["schema_errors"]) >= 1)

        # Invalid schema argument exits with standard CLI usage code 2.
        bad_schema = self._run_cli("result", jid, "--schema", "{broken", expect_ok=False)
        self.assertEqual(bad_schema.returncode, 2)

        # Standalone validate-schema on stdin.
        val_ok = self._run_cli(
            "validate-schema", "--schema", schema, stdin_text='{"status":"fail","score":10}'
        )
        self.assertEqual(val_ok.returncode, 0)
        self.assertTrue(json.loads(val_ok.stdout)["schema_valid"])

        # 2. Safe attachments via CLI (--attach): valid PNG accepted; symlink & .env rejected.
        png = base64.b64decode(
            "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII="
        )
        png_path = Path(self.tmp.name) / "ref.png"
        png_path.write_bytes(png)
        att_job = json.loads(
            self._run_cli(
                "submit", "--mode", "chat", "--attach", str(png_path), "--prompt", "edit image"
            ).stdout
        )
        self.assertEqual(att_job["state"], "queued")

        secret_env = Path(self.tmp.name) / ".env"
        secret_env.write_bytes(png)
        blocked_secret = self._run_cli(
            "submit", "--mode", "chat", "--attach", str(secret_env), "--prompt", "leak", expect_ok=False
        )
        self.assertEqual(blocked_secret.returncode, 1)
        self.assertIn("SECRET_PATH_BLOCKED", blocked_secret.stderr)

        symlink_png = Path(self.tmp.name) / "link.png"
        symlink_png.symlink_to(png_path)
        blocked_link = self._run_cli(
            "submit", "--mode", "chat", "--attach", str(symlink_png), "--prompt", "link", expect_ok=False
        )
        self.assertEqual(blocked_link.returncode, 1)

        # 3. Managed conversations audit CLI.
        convs = json.loads(self._run_cli("conversations", "--stale-hours", "0").stdout)
        self.assertEqual(convs["total_managed_conversations"], 1)
        self.assertEqual(convs["conversations"][0]["conversation"], "conv-schema")

        # 4. Hardened connect transactions for openclaw & pi with isolated HOME + install guard.
        fake_home = Path(self.tmp.name) / "fake_home"
        fake_home.mkdir()
        home_env = {"HOME": str(fake_home), "PATH": "/usr/bin:/bin"}
        oc_missing = self._run_cli("connect", "openclaw", "--write", expect_ok=False, extra_env=home_env)
        self.assertNotEqual(oc_missing.returncode, 0)
        self.assertIn("CLIENT_NOT_INSTALLED", oc_missing.stderr + oc_missing.stdout)
        self.assertFalse((fake_home / ".openclaw").exists())
        pi_missing = self._run_cli("connect", "pi", "--write", expect_ok=False, extra_env=home_env)
        self.assertNotEqual(pi_missing.returncode, 0)
        self.assertIn("CLIENT_NOT_INSTALLED", pi_missing.stderr + pi_missing.stdout)
        self.assertFalse((fake_home / ".pi").exists())

        (fake_home / ".openclaw").mkdir(parents=True)
        (fake_home / ".openclaw" / "openclaw.json").write_text("{}", encoding="utf-8")
        (fake_home / ".pi" / "agent").mkdir(parents=True)
        (fake_home / ".pi" / "agent" / "settings.json").write_text("{}", encoding="utf-8")

        oc = json.loads(self._run_cli("connect", "openclaw", "--write", extra_env=home_env).stdout)
        self.assertTrue(oc["written"])
        self.assertTrue(oc["verified"])
        self.assertTrue((fake_home / ".openclaw" / "mcp.json").is_file())
        import pwd
        real_home = Path(pwd.getpwuid(os.getuid()).pw_dir)
        self.assertFalse((real_home / ".openclaw").exists())
        pi = json.loads(self._run_cli("connect", "pi", "--write", extra_env=home_env).stdout)
        self.assertTrue(pi["written"])
        self.assertTrue(pi["verified"])
        st = json.loads(self._run_cli("connect", "status", extra_env=home_env).stdout)
        self.assertEqual(len(st["targets"]), 2)
        self.assertEqual(st["drifted_clients"], [])
        rm = json.loads(self._run_cli("connect", "openclaw", "--remove", extra_env=home_env).stdout)
        self.assertTrue(rm["removed"])
        self.assertTrue(rm["verified"])


class ShellMCPIntegrationTests(unittest.TestCase):
    _build_dir: tempfile.TemporaryDirectory | None = None
    _bin_path: Path | None = None

    @classmethod
    def setUpClass(cls) -> None:
        env_bin = os.environ.get("GEMINI_WORKER_TEST_BIN")
        if env_bin:
            cls._bin_path = Path(env_bin)
            return
        if NativeWorkerIntegrationTest._bin_path is not None and NativeWorkerIntegrationTest._bin_path.is_file():
            cls._bin_path = NativeWorkerIntegrationTest._bin_path
            return
        cls._build_dir = tempfile.TemporaryDirectory(prefix="gemini-worker-shell-mcp-app-")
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
        self.tmp = tempfile.TemporaryDirectory(prefix="gemini-shell-mcp-case-")
        self.addCleanup(self.tmp.cleanup)
        self.data_dir = Path(self.tmp.name) / "data"
        self.data_dir.mkdir(mode=0o700)
        self.workspace = Path(self.tmp.name) / "workspace"
        self.workspace.mkdir(mode=0o700)
        self.config_file = self.data_dir / "settings.json"
        self.config_file.write_text(
            (ROOT / "settings.example.json").read_text(encoding="utf-8"),
            encoding="utf-8",
        )

    def _env(self) -> dict[str, str]:
        env = dict(os.environ)
        env["GEMINI_WORKER_DATA_DIR"] = str(self.data_dir)
        env["GEMINI_WORKER_CONFIG"] = str(self.config_file)
        env["GEMINI_WORKER_NO_LAUNCH"] = "1"
        return env

    def _send_rpc(self, proc: subprocess.Popen[str], msg: dict) -> dict:
        assert proc.stdin is not None and proc.stdout is not None
        proc.stdin.write(json.dumps(msg) + "\n")
        proc.stdin.flush()
        line = proc.stdout.readline()
        self.assertTrue(line, "EOF waiting for JSON-RPC response")
        return json.loads(line)

    def test_shell_mcp_stdio_lifecycle_and_doctor(self) -> None:
        assert self._bin_path is not None
        proc = subprocess.Popen(
            [str(self._bin_path), "shell-mcp"],
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
            env=self._env(),
        )
        try:
            # 0. Scalar valid JSON returns -32600 (Invalid Request), malformed JSON returns -32700 (Parse Error)
            assert proc.stdin is not None and proc.stdout is not None
            for raw_scalar in ["null", "1", '"x"', "true"]:
                proc.stdin.write(raw_scalar + "\n")
                proc.stdin.flush()
                err_resp = json.loads(proc.stdout.readline())
                self.assertEqual(err_resp["error"]["code"], -32600, f"Expected -32600 for {raw_scalar}")
            proc.stdin.write("{bad\n")
            proc.stdin.flush()
            parse_resp = json.loads(proc.stdout.readline())
            self.assertEqual(parse_resp["error"]["code"], -32700)

            # 1. initialize + tools/list
            init_resp = self._send_rpc(
                proc,
                {
                    "jsonrpc": "2.0",
                    "id": 1,
                    "method": "initialize",
                    "params": {"protocolVersion": "2025-11-25"},
                },
            )
            self.assertEqual(init_resp["result"]["serverInfo"]["name"], "gemini_shell_mcp")

            list_resp = self._send_rpc(proc, {"jsonrpc": "2.0", "id": 2, "method": "tools/list"})
            tools = list_resp["result"]["tools"]
            self.assertEqual(
                {t["name"] for t in tools},
                {"host_exec", "read_log", "read_files", "edit_file", "rg_search"},
            )
            for t in tools:
                schema = t["inputSchema"]
                self.assertEqual(schema.get("additionalProperties"), False)
                self.assertNotIn("oneOf", schema)
                self.assertNotIn("anyOf", schema)

            # 2. Default disabled state fails closed
            disabled_resp = self._send_rpc(
                proc,
                {
                    "jsonrpc": "2.0",
                    "id": 3,
                    "method": "tools/call",
                    "params": {
                        "name": "host_exec",
                        "arguments": {"command": "echo hi", "cwd": str(self.workspace)},
                    },
                },
            )
            self.assertTrue(disabled_resp["result"]["isError"])
            self.assertIn("SHELL_MCP_DISABLED", disabled_resp["result"]["content"][0]["text"])

            # 3. Hot-reload enabled settings.json and test all 5 tools end-to-end
            cfg = json.loads(self.config_file.read_text(encoding="utf-8"))
            cfg["shell_mcp"] = {
                "enabled": True,
                "allowed_roots": [str(self.workspace)],
                "env_defaults": {},
                "default_timeout_seconds": 15,
                "max_timeout_seconds": 30,
                "max_output_chars": 256,
                "inject_routing_hint": False,
            }
            self.config_file.write_text(json.dumps(cfg), encoding="utf-8")

            # host_exec + read_log
            exec_resp = self._send_rpc(
                proc,
                {
                    "jsonrpc": "2.0",
                    "id": 4,
                    "method": "tools/call",
                    "params": {
                        "name": "host_exec",
                        "arguments": {
                            "command": "printf 'START_MARKER\\n'; i=0; while [ $i -lt 40 ]; do printf 'LINE-%02d: ok\\n' $i; i=$((i+1)); done",
                            "cwd": str(self.workspace),
                        },
                    },
                },
            )
            self.assertFalse(exec_resp["result"]["isError"])
            exec_data = exec_resp["result"]["structuredContent"]
            self.assertEqual(exec_data["exit_code"], 0)
            self.assertTrue(exec_data["truncated"])
            log_id = exec_data["log_id"]

            log_resp = self._send_rpc(
                proc,
                {
                    "jsonrpc": "2.0",
                    "id": 5,
                    "method": "tools/call",
                    "params": {
                        "name": "read_log",
                        "arguments": {"log_id": log_id, "offset": 0, "limit": 12},
                    },
                },
            )
            self.assertFalse(log_resp["result"]["isError"])
            self.assertEqual(log_resp["result"]["structuredContent"]["output"], "START_MARKER")
            self.assertEqual(log_resp["result"]["structuredContent"]["returned"], 12)

            # edit_file (single + atomic multi-edit) & read_files
            sample = self.workspace / "demo.swift"
            sample.write_text("let token = CancelToken()\nlet a = 1\nlet b = 2\n", encoding="utf-8")

            edit1 = self._send_rpc(
                proc,
                {
                    "jsonrpc": "2.0",
                    "id": 6,
                    "method": "tools/call",
                    "params": {
                        "name": "edit_file",
                        "arguments": {"path": str(sample), "target": "let a = 1", "replacement": "let a = 10"},
                    },
                },
            )
            self.assertFalse(edit1["result"]["isError"])

            edit2 = self._send_rpc(
                proc,
                {
                    "jsonrpc": "2.0",
                    "id": 7,
                    "method": "tools/call",
                    "params": {
                        "name": "edit_file",
                        "arguments": {
                            "path": str(sample),
                            "edits_json": json.dumps([
                                {"target": "let a = 10", "replacement": "let a = 100"},
                                {"target": "let b = 2", "replacement": "let b = 200"},
                            ]),
                        },
                    },
                },
            )
            self.assertFalse(edit2["result"]["isError"])
            self.assertEqual(edit2["result"]["structuredContent"]["edits_applied"], 2)

            read_resp = self._send_rpc(
                proc,
                {
                    "jsonrpc": "2.0",
                    "id": 8,
                    "method": "tools/call",
                    "params": {"name": "read_files", "arguments": {"paths": [str(sample)]}},
                },
            )
            self.assertFalse(read_resp["result"]["isError"])
            read_out = read_resp["result"]["structuredContent"]["output"]
            self.assertIn("let token = CancelToken()", read_out)
            self.assertIn("let a = 100", read_out)
            self.assertIn("let b = 200", read_out)

            # rg_search
            rg_resp = self._send_rpc(
                proc,
                {
                    "jsonrpc": "2.0",
                    "id": 9,
                    "method": "tools/call",
                    "params": {
                        "name": "rg_search",
                        "arguments": {"pattern": "CancelToken", "cwd": str(self.workspace)},
                    },
                },
            )
            self.assertFalse(rg_resp["result"]["isError"])
            self.assertGreaterEqual(rg_resp["result"]["structuredContent"]["matches"], 1)

            # EOF clean exit within 2s
            assert proc.stdin is not None
            proc.stdin.close()
            rc = proc.wait(timeout=2)
            self.assertEqual(rc, 0)
        finally:
            if proc.poll() is None:
                proc.kill()
                proc.wait(timeout=2)
            for stream in (proc.stdin, proc.stdout, proc.stderr):
                if stream is not None and not stream.closed:
                    stream.close()

        # 4. doctor includes shell_mcp section without leaking raw allowed_roots paths
        doctor_proc = subprocess.run(
            [str(self._bin_path), "doctor"],
            env=self._env(),
            capture_output=True,
            text=True,
            timeout=20,
            check=True,
        )
        doc = json.loads(doctor_proc.stdout)
        self.assertIn("shell_mcp", doc)
        self.assertTrue(doc["shell_mcp"]["enabled"])
        self.assertEqual(doc["shell_mcp"]["allowed_roots_count"], 1)
        self.assertEqual(doc["shell_mcp"]["missing_allowed_roots_count"], 0)
        self.assertTrue(doc["shell_mcp"]["log_dir_secure"])
        self.assertNotIn(str(self.workspace), json.dumps(doc["shell_mcp"]))
        shell_checks = [c for c in doc["checks"] if c["id"] == "shell_mcp"]
        self.assertEqual(len(shell_checks), 1)
        self.assertNotIn(str(self.workspace), shell_checks[0]["detail"])

    def test_install_cli_creates_space_free_shell_mcp_wrapper(self) -> None:
        assert self._bin_path is not None
        fake_home = Path(self.tmp.name) / "isolated_home"
        fake_home.mkdir(mode=0o700)
        env = self._env()
        env["HOME"] = str(fake_home)

        install_proc = subprocess.run(
            [str(self._bin_path), "install-cli"],
            env=env,
            capture_output=True,
            text=True,
            timeout=20,
            check=True,
        )
        info = json.loads(install_proc.stdout)
        cli_link = Path(info["installed"])
        wrapper = Path(info["shell_mcp_wrapper"])
        self.assertEqual(cli_link, fake_home / ".local/bin/gemini-worker")
        self.assertEqual(wrapper, fake_home / ".local/bin/gemini-worker-shell-mcp")
        self.assertTrue(cli_link.is_symlink())
        self.assertTrue(wrapper.is_file())
        self.assertEqual(wrapper.stat().st_mode & 0o777, 0o755)
        self.assertNotIn(" ", wrapper.name)

        # Spawn the generated wrapper directly and verify initialize + tools/list + aligned descriptions
        proc = subprocess.Popen(
            [str(wrapper)],
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
            env=env,
        )
        try:
            init_resp = self._send_rpc(
                proc,
                {
                    "jsonrpc": "2.0",
                    "id": 1,
                    "method": "initialize",
                    "params": {"protocolVersion": "2025-11-25"},
                },
            )
            self.assertEqual(init_resp["result"]["serverInfo"]["name"], "gemini_shell_mcp")

            list_resp = self._send_rpc(proc, {"jsonrpc": "2.0", "id": 2, "method": "tools/list"})
            tools = list_resp["result"]["tools"]
            host_exec = next(t for t in tools if t["name"] == "host_exec")
            self.assertIn("/bin/zsh -f -o NO_EQUALS -c", host_exec["description"])
            self.assertNotIn("/bin/zsh -lc", host_exec["description"])
            cmd_desc = host_exec["inputSchema"]["properties"]["command"]["description"]
            self.assertIn("/bin/zsh -f -o NO_EQUALS -c", cmd_desc)
            self.assertNotIn("/bin/zsh -lc", cmd_desc)

            assert proc.stdin is not None
            proc.stdin.close()
            self.assertEqual(proc.wait(timeout=2), 0)
        finally:
            if proc.poll() is None:
                proc.kill()
                proc.wait(timeout=2)
            for stream in (proc.stdin, proc.stdout, proc.stderr):
                if stream is not None and not stream.closed:
                    stream.close()


from test_api_gateway import APIGatewayIntegrationTest  # noqa: E402,F401


if __name__ == "__main__":
    unittest.main()
