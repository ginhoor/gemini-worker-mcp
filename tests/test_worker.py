"""Queue and MCP regressions. No model calls, no real task DB or UI."""

import asyncio
import json
import os
import sys
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

from mcp import ClientSession, StdioServerParameters
from mcp.client.stdio import stdio_client

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import worker as w


class QueueTest(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        for obj in (patch.object(w, "DATA", Path(tmp.name)), patch.object(w, "launch")):
            obj.start()
            self.addCleanup(obj.stop)
        config = json.loads((w.ROOT / "settings.example.json").read_text())
        # Queue regressions below also exercise legacy per-folder configuration.
        config["task"]["fixed_home"] = False
        self.settings_patch = patch.object(w, "settings", return_value=config)
        self.settings_patch.start()
        self.addCleanup(self.settings_patch.stop)
        self.conn = w.db()
        self.addCleanup(self.conn.close)

    def test_example_defaults_to_fixed_home(self):
        config = json.loads((w.ROOT / "settings.example.json").read_text())
        self.assertIs(config["task"]["fixed_home"], True)
        with patch.object(w, "settings", return_value=config):
            self.assertEqual(w.plan("read", "task")["folder"], str(Path.home().resolve()))

    def test_multiple_clients(self):
        job = w.enqueue(w.plan("job"), request_id="retry")
        another = w.enqueue(w.plan("job"), request_id="retry")
        self.assertEqual(job["job_id"], another["job_id"])
        with self.assertRaises(ValueError):
            w.enqueue(w.plan("different"), request_id="retry")
        key = job["job_id"]
        self.conn.execute("UPDATE jobs SET state='unconfirmed' WHERE id=?", (key,))
        self.assertEqual(
            w.enqueue(w.plan("job"), request_id="retry")["state"], "unconfirmed"
        )

    def test_followup(self):
        parent = w.enqueue(w.plan("first", "task", "neon", folder=str(w.DATA)))[
            "job_id"
        ]
        self.conn.execute(
            "UPDATE jobs SET state='done',conversation='example',answer='1' WHERE id=?",
            (parent,),
        )
        child = w.enqueue(w.validate_prompt("next", 120), parent=parent)
        self.assertEqual(child["model"], "neon")
        self.assertEqual(child["folder"], str(w.DATA.resolve()))
        with self.assertRaises(ValueError):
            w.enqueue(w.validate_prompt("conflict", 120), parent=parent)
        self.assertEqual(w.cancel(child["job_id"])["state"], "canceled")
        self.assertEqual(
            w.enqueue(w.validate_prompt("again", 120), parent=parent)["state"], "queued"
        )

    def test_home_is_an_explicit_task_folder(self):
        home = str(Path.home().resolve())
        config = {"task": {"model": "carbon"}, "folders": {"example": "~"}}
        with patch.object(w, "settings", return_value=config):
            for value in ("~", "~/", home, "example"):
                self.assertEqual(w.plan("task", "task", folder=value)["folder"], home)
            self.assertIsNone(w.plan("task", "task")["folder"])
            config["task"]["folder"] = "example"
            self.assertEqual(w.plan("task", "task")["folder"], home)
            self.assertIsNone(w.plan("task", "task", folder="")["folder"])
            with self.assertRaises(ValueError):
                w.plan("task", "task", folder="/Users/..")

    def test_invalid_args(self):
        for params in [
            {"folder": "sample"},
            {"mode": "task", "thinking": "high"},
            {"mode": "task", "model": "auto"},
            {"mode": "task", "folder": "/"},
        ]:
            with self.assertRaises(ValueError):
                w.plan("job", **params)

    def test_fixed_home_and_project(self):
        config = {"chat": {"model": "carbon"}, "task": {"model": "carbon", "fixed_home": True},
                  "folders": {"legacy": "~"}}
        home = str(Path.home().resolve())
        with patch.object(w, "settings", return_value=config):
            request = w.plan("read", "task", project=str(w.ROOT))
            self.assertEqual(request["folder"], home)
            self.assertEqual(request["project"], str(w.ROOT))
            self.assertTrue(request["prompt"].endswith("\n\nread"))
            self.assertIn(str(w.ROOT), request["prompt"])
            self.assertEqual(w.plan("read", "task", folder=str(w.ROOT)), request)
            self.assertEqual(w.plan("read", "task", folder="legacy", project=str(w.ROOT)), request)
            self.assertEqual(w.plan("read", "task")["folder"], home)
            self.assertIsNone(w.plan("read", "task", folder="")["folder"])
            for params in ({"project": "/Users"}, {"project": "/"},
                           {"project": str(w.ROOT), "folder": ""}, {"project": ""}):
                with self.assertRaises(ValueError):
                    w.plan("read", "task", **params)
            with self.assertRaises(ValueError):
                w.plan("read", "chat", project=str(w.ROOT))
            with self.assertRaises(ValueError):
                w.plan("x" * 24000, "task", project=str(w.ROOT))

    def test_project_symlink_cannot_escape_folder(self):
        first = w.DATA / "first"
        second = w.DATA / "second"
        first.mkdir()
        second.mkdir()
        (first / "link").symlink_to(second, target_is_directory=True)
        with self.assertRaises(ValueError):
            w.plan("read", "task", folder=str(first), project=str(first / "link"))
        with self.assertRaises(ValueError):
            w.plan("read", "task", folder=str(first), project=str(second))

    def test_followup_retains_project_after_settings_change(self):
        config = {"task": {"model": "carbon", "fixed_home": True}, "folders": {}}
        with patch.object(w, "settings", return_value=config):
            parent = w.enqueue(w.plan("first", "task", project=str(w.ROOT)))["job_id"]
            self.conn.execute(
                "UPDATE jobs SET state='done',conversation='project-example' WHERE id=?", (parent,)
            )
            config["task"]["fixed_home"] = False
            child = w.enqueue(w.validate_prompt("next", 120), parent=parent)
            self.assertEqual(child["folder"], str(Path.home().resolve()))
            self.assertEqual(child["project"], str(w.ROOT))
            request = json.loads(w.get_job(self.conn, child["job_id"])["request"])
            self.assertTrue(request["prompt"].endswith("\n\nnext"))
            self.assertIn(str(w.ROOT), request["prompt"])

    def test_config_path_defaults_and_override(self):
        self.settings_patch.stop()
        with patch.dict(os.environ, {}, clear=False):
            os.environ.pop("GEMINI_WORKER_CONFIG", None)
            self.assertEqual(w.config_path(), w.DATA / "settings.json")
        custom = w.DATA / "custom-settings.json"
        with patch.dict(os.environ, {"GEMINI_WORKER_CONFIG": str(custom)}, clear=False):
            self.assertEqual(w.config_path(), custom)
            custom.write_text(json.dumps({"chat": {"model": "neon"}, "task": {"model": "carbon"}}))
            self.assertEqual(w.settings()["chat"]["model"], "neon")

    def test_default_data_dir_prefers_gemini_worker_with_legacy_fallback(self):
        with tempfile.TemporaryDirectory() as fake_home:
            home = Path(fake_home)
            preferred = home / "Library/Application Support/Gemini Worker"
            legacy = home / "Library/Application Support/Gemini Desktop Worker"
            with patch.dict(os.environ, {}, clear=False), patch.object(Path, "home", return_value=home):
                os.environ.pop("GEMINI_WORKER_DATA_DIR", None)
                self.assertEqual(w._default_data_dir(), preferred)
                legacy.mkdir(parents=True)
                self.assertEqual(w._default_data_dir(), legacy)
                preferred.mkdir(parents=True)
                self.assertEqual(w._default_data_dir(), preferred)

    def test_mcp(self):
        async def verify():
            env = dict(os.environ)
            env["GEMINI_WORKER_PYTHON"] = sys.executable
            env["GEMINI_WORKER_DATA_DIR"] = str(w.DATA)
            cfg = w.DATA / "settings.json"
            cfg.write_text((w.ROOT / "settings.example.json").read_text())
            env["GEMINI_WORKER_CONFIG"] = str(cfg)
            params = StdioServerParameters(
                command=str(w.ROOT / "gemini-worker"), args=["mcp"], env=env
            )
            async with stdio_client(params) as streams, ClientSession(*streams) as client:
                init = await client.initialize()
                self.assertEqual(init.serverInfo.name, "gemini_worker")
                names = {t.name for t in (await client.list_tools()).tools}
                self.assertEqual(
                    names,
                    {
                        "health_check",
                        "submit",
                        "result_by_id",
                        "cancel_job",
                        "followup",
                        "status",
                        "recover_answer",
                        "clear_blocker",
                        "usage_limits",
                    },
                )
                bad = await client.call_tool(
                    "submit", {"prompt": "", "mode": "task"}
                )
                self.assertTrue(bad.isError)
                unconfirmed_clear = await client.call_tool(
                    "clear_blocker", {"confirm_clear": False}
                )
                self.assertTrue(unconfirmed_clear.isError)

        asyncio.run(verify())


if __name__ == "__main__":
    unittest.main()
