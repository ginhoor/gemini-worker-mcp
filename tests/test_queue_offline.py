"""Offline tests for worker.py using only the standard library."""

from __future__ import annotations

import importlib.util
import json
import os
import sys
from pathlib import Path
from unittest.mock import patch

import pytest

ROOT = Path(__file__).resolve().parents[1]
WORKER_DIR = ROOT


def _load_worker():
    spec = importlib.util.spec_from_file_location("gemini_worker_module", WORKER_DIR / "worker.py")
    assert spec and spec.loader
    module = importlib.util.module_from_spec(spec)
    sys.modules[spec.name] = module
    spec.loader.exec_module(module)
    return module


@pytest.fixture()
def worker_env(tmp_path: Path):
    w = _load_worker()
    data_dir = tmp_path / "data"
    data_dir.mkdir()
    example = json.loads((WORKER_DIR / "settings.example.json").read_text(encoding="utf-8"))
    with (
        patch.object(w, "DATA", data_dir),
        patch.object(w, "launch"),
        patch.dict(os.environ, {}, clear=False),
    ):
        os.environ.pop("GEMINI_WORKER_CONFIG", None)
        yield w, data_dir, example


def test_config_path_uses_data_dir_and_env_override(worker_env):
    w, data_dir, example = worker_env
    assert example["max_running"] == 5
    assert w.config_path() == data_dir / "settings.json"
    (data_dir / "settings.json").write_text(json.dumps(example), encoding="utf-8")
    assert w.settings()["task"]["fixed_home"] is True
    assert w.settings()["max_running"] == 5

    custom = data_dir / "override.json"
    custom.write_text(
        json.dumps({"chat": {"model": "neon"}, "task": {"model": "carbon"}, "max_running": 50}),
        encoding="utf-8",
    )
    with patch.dict(os.environ, {"GEMINI_WORKER_CONFIG": str(custom)}, clear=False):
        assert w.config_path() == custom
        assert w.settings()["chat"]["model"] == "neon"
        assert w.settings()["max_running"] == 50


def test_fixed_home_plan_and_project_containment(worker_env):
    w, data_dir, example = worker_env
    (data_dir / "settings.json").write_text(json.dumps(example), encoding="utf-8")
    home = str(Path.home().resolve())
    req = w.plan("check readme", mode="task", project=str(ROOT))
    assert req["folder"] == home
    assert req["project"] == str(ROOT)
    assert req["prompt"].endswith("\n\ncheck readme")
    assert str(ROOT) in req["prompt"]

    # Explicit opt-out via empty folder still forbids project
    assert w.plan("no folder", mode="task", folder="")["folder"] is None
    with pytest.raises(ValueError):
        w.plan("bad", mode="task", folder="", project=str(ROOT))
    with pytest.raises(ValueError):
        w.plan("escape", mode="task", project="/Users")


def test_queue_dedup_followup_and_cancel(worker_env):
    w, data_dir, example = worker_env
    example["task"]["fixed_home"] = False
    (data_dir / "settings.json").write_text(json.dumps(example), encoding="utf-8")
    with w.db() as conn:
        first = w.enqueue(w.plan("hello"), request_id="req-1")
        dup = w.enqueue(w.plan("hello"), request_id="req-1")
        assert first["job_id"] == dup["job_id"]

        conn.execute(
            "UPDATE jobs SET state='done', conversation='conv-1', answer='ok' WHERE id=?",
            (first["job_id"],),
        )
        child = w.enqueue(w.validate_prompt("next step", 120), parent=first["job_id"])
        assert child["parent"] == first["job_id"]
        assert w.cancel(child["job_id"])["state"] == "canceled"


def test_queued_job_surfaces_blocker_and_returns_early(worker_env):
    import time

    w, data_dir, example = worker_env
    (data_dir / "settings.json").write_text(json.dumps(example), encoding="utf-8")
    (data_dir / "ready.json").write_text(
        json.dumps({"state": "draft_present", "running": 0, "queued": 1}),
        encoding="utf-8",
    )
    with patch.object(w, "online", return_value=True):
        job = w.enqueue(w.plan("hello"))
        assert job["worker_state"] == "draft_present"
        assert "草稿" in job["blocked_reason"]

        started = time.monotonic()
        res = w.result(job["job_id"], wait_seconds=15)
        elapsed = time.monotonic() - started
        assert res["state"] == "queued"
        assert res["worker_state"] == "draft_present"
        assert "blocked_reason" in res
        assert elapsed < 5.0

    # When Worker is busy running another task, no false blocker should be reported.
    (data_dir / "ready.json").write_text(
        json.dumps({"state": "busy", "running": 1, "queued": 1}),
        encoding="utf-8",
    )
    with patch.object(w, "online", return_value=True):
        res_busy = w.result(job["job_id"], wait_seconds=0)
        assert "blocked_reason" not in res_busy


def test_clear_blocker_requires_confirmation_and_handles_queue_and_maintenance(worker_env):
    import threading
    import time

    w, data_dir, example = worker_env
    example["task"]["fixed_home"] = False
    (data_dir / "settings.json").write_text(json.dumps(example), encoding="utf-8")

    with pytest.raises(ValueError):
        w.clear_blocker(confirm_clear=False)
    with pytest.raises(ValueError):
        w.clear_blocker(confirm_clear=True, clear_draft=False, cancel_queued=False)

    q1 = w.enqueue(w.plan("queued one"))["job_id"]
    running = w.enqueue(w.plan("running one"))["job_id"]
    with w.db() as conn:
        conn.execute("UPDATE jobs SET state='running' WHERE id=?", (running,))

    # Cancel queued-only without touching running jobs or composer
    out_q = w.clear_blocker(confirm_clear=True, clear_draft=False, cancel_queued=True)
    assert out_q["ok"] is True
    assert out_q["canceled_queued_ids"] == [q1]
    assert out_q["canceled_queued_count"] == 1
    assert w.result(q1)["state"] == "canceled"
    assert w.result(running)["state"] == "running"

    # Simulate Swift runner fulfilling maintenance clear_composer request
    def fake_swift():
        deadline = time.monotonic() + 5
        while time.monotonic() < deadline:
            with w.db() as conn:
                conn.execute(
                    "CREATE TABLE IF NOT EXISTS maintenance "
                    "(id TEXT PRIMARY KEY, op TEXT, requested REAL, done REAL, result TEXT, error TEXT)"
                )
                row = conn.execute(
                    "SELECT id, op FROM maintenance WHERE done IS NULL LIMIT 1"
                ).fetchone()
                if row:
                    payload = json.dumps(
                        {
                            "unminimized": False,
                            "closedMenus": 0,
                            "clearedDraft": True,
                            "removedAttachments": 1,
                            "current": "new",
                        }
                    )
                    conn.execute(
                        "UPDATE maintenance SET done=?, result=?, error=NULL WHERE id=?",
                        (time.time(), payload, row["id"]),
                    )
                    (data_dir / "ready.json").write_text(
                        json.dumps({"state": "ready", "running": 0, "queued": 0}),
                        encoding="utf-8",
                    )
                    return
            time.sleep(0.05)

    t = threading.Thread(target=fake_swift, daemon=True)
    t.start()
    out_c = w.clear_blocker(confirm_clear=True, clear_draft=True, cancel_queued=False)
    t.join(timeout=5)
    assert out_c["ok"] is True
    assert out_c["cleared_composer"]["clearedDraft"] is True
    assert out_c["cleared_composer"]["removedAttachments"] == 1
    assert out_c["worker_state"] == "ready"
    assert "blocked_reason" not in out_c


def test_usage_limits_reads_cache_and_refreshes_via_maintenance(worker_env):
    import threading
    import time

    w, data_dir, example = worker_env
    (data_dir / "settings.json").write_text(json.dumps(example), encoding="utf-8")

    # 1. Cached usage.json returned immediately without triggering maintenance
    cached_payload = {
        "fetched_at": time.time() - 30,
        "mode": "idle",
        "interval_s": 1800,
        "items": [
            {"label": "5 小时限额", "window": "5h", "percent_used": 12, "percent_remaining": 88, "reset_text": "重置时间：14:00"},
            {"label": "每周限额", "window": "weekly", "percent_used": 5, "percent_remaining": 95, "reset_text": "重置时间：周日 09:00"},
        ],
        "summary": "5小时 12% · 每周 5%",
    }
    (data_dir / "usage.json").write_text(json.dumps(cached_payload, ensure_ascii=False), encoding="utf-8")
    res_cached = w.usage_limits(refresh=False)
    assert res_cached["source"] == "cache"
    assert res_cached["summary"] == "5小时 12% · 每周 5%"
    assert res_cached["age_s"] >= 29

    # 2. refresh=True triggers maintenance op=refresh_usage and returns fresh usage.json
    def fake_swift_usage():
        deadline = time.monotonic() + 5
        while time.monotonic() < deadline:
            with w.db() as conn:
                conn.execute(
                    "CREATE TABLE IF NOT EXISTS maintenance "
                    "(id TEXT PRIMARY KEY, op TEXT, requested REAL, done REAL, result TEXT, error TEXT)"
                )
                row = conn.execute(
                    "SELECT id, op FROM maintenance WHERE done IS NULL LIMIT 1"
                ).fetchone()
                if row and row["op"] == "refresh_usage":
                    fresh = {
                        "fetched_at": time.time(),
                        "mode": "manual",
                        "interval_s": 60,
                        "items": [
                            {"label": "5 小时限额", "window": "5h", "percent_used": 20, "percent_remaining": 80, "reset_text": "重置时间：14:00"}
                        ],
                        "summary": "5小时 20%",
                    }
                    (data_dir / "usage.json").write_text(
                        json.dumps(fresh, ensure_ascii=False), encoding="utf-8"
                    )
                    conn.execute(
                        "UPDATE maintenance SET done=?, result=?, error=NULL WHERE id=?",
                        (time.time(), json.dumps(fresh, ensure_ascii=False), row["id"]),
                    )
                    return
            time.sleep(0.05)

    t = threading.Thread(target=fake_swift_usage, daemon=True)
    t.start()
    res_live = w.usage_limits(refresh=True)
    t.join(timeout=5)
    assert res_live["source"] == "live"
    assert res_live["summary"] == "5小时 20%"
    assert res_live["items"][0]["percent_remaining"] == 80


def test_recover_accepts_done_job_and_rejects_queued(worker_env):
    import threading
    import time

    w, data_dir, example = worker_env
    (data_dir / "settings.json").write_text(json.dumps(example), encoding="utf-8")
    job = w.enqueue(w.plan("report"))
    jid = job["job_id"]
    with pytest.raises(ValueError):
        w.recover(jid)

    with w.db() as conn:
        conn.execute(
            "UPDATE jobs SET state='done', conversation='sidebar.conversation.c_1', answer='truncated' WHERE id=?",
            (jid,),
        )

    def fake_recover():
        deadline = time.monotonic() + 5
        while time.monotonic() < deadline:
            with w.db() as conn:
                conn.execute(
                    "CREATE TABLE IF NOT EXISTS recovery (id TEXT PRIMARY KEY, requested REAL, error TEXT)"
                )
                row = conn.execute("SELECT id FROM recovery WHERE id=?", (jid,)).fetchone()
                if row:
                    conn.execute(
                        "UPDATE jobs SET answer='full recovered text' WHERE id=?", (jid,)
                    )
                    conn.execute("DELETE FROM recovery WHERE id=?", (jid,))
                    return
            time.sleep(0.05)

    t = threading.Thread(target=fake_recover, daemon=True)
    t.start()
    recovered = w.recover(jid)
    t.join(timeout=5)
    assert recovered["state"] == "done"
    assert recovered["answer"] == "full recovered text"


def test_queued_wait_reason_surfaces_project_overlap_capacity_and_disjoint(worker_env, tmp_path):
    w, data_dir, example = worker_env
    example["task"]["fixed_home"] = False
    example["max_running"] = 5
    (data_dir / "settings.json").write_text(json.dumps(example), encoding="utf-8")

    repo = (tmp_path / "repo").resolve()
    track_a = repo / "src_a"
    track_b = repo / "src_b"
    track_a.mkdir(parents=True)
    track_b.mkdir(parents=True)

    # Burst submit: J1 on track_a, J2 on same track_a -> immediate project_overlap on J2
    j1 = w.enqueue(w.plan("work a1", mode="task", folder=str(repo), project=str(track_a)))
    assert j1["wait_reason"] == "dispatch_pending"

    j2 = w.enqueue(w.plan("work a2", mode="task", folder=str(repo), project=str(track_a)))
    assert j2["wait_reason"] == "project_overlap"
    assert j2["blocked_by_job_id"] == j1["job_id"]
    assert j2["blocked_by_project"] == str(track_a)
    assert "互不相交" in j2["wait_hint"]

    # Disjoint sibling track_b is NOT blocked by track_a
    j3 = w.enqueue(w.plan("work b1", mode="task", folder=str(repo), project=str(track_b)))
    assert j3["wait_reason"] == "dispatch_pending"
    assert "blocked_by_job_id" not in j3

    # Parent repo root overlaps with running child track_a
    with w.db() as conn:
        conn.execute(
            "UPDATE jobs SET state='running', conversation='sidebar.conversation.c_1' WHERE id=?",
            (j1["job_id"],),
        )
    (data_dir / "ready.json").write_text(
        json.dumps({"state": "busy", "running": 1, "queued": 3, "max_running": 5}),
        encoding="utf-8",
    )
    j4 = w.enqueue(w.plan("work root", mode="task", folder=str(repo), project=str(repo)))
    assert j4["wait_reason"] == "project_overlap"
    assert j4["blocked_by_job_id"] == j1["job_id"]
    assert j4["blocked_by_project"] == str(track_a)

    # health() surfaces per-job wait_reason in queue_preview and top-level concurrency_hint
    h = w.health()
    by_id = {item["job_id"]: item for item in h["queue_preview"]}
    assert by_id[j1["job_id"]]["state"] == "running"
    assert "wait_reason" not in by_id[j1["job_id"]]
    assert by_id[j2["job_id"]]["wait_reason"] == "project_overlap"
    assert by_id[j2["job_id"]]["blocked_by_job_id"] == j1["job_id"]
    assert by_id[j3["job_id"]]["wait_reason"] == "dispatch_pending"
    assert by_id[j4["job_id"]]["wait_reason"] == "project_overlap"
    assert "concurrency_hint" in h

    # Capacity limit surfaces when max_running == 1 and disjoint job waits
    (data_dir / "ready.json").write_text(
        json.dumps({"state": "busy", "running": 1, "queued": 3, "max_running": 1}),
        encoding="utf-8",
    )
    with patch.object(w, "online", return_value=True):
        j3_status = w.result(j3["job_id"], wait_seconds=0)
        assert j3_status["wait_reason"] == "capacity_limit"
        assert "max_running=1" in j3_status["wait_hint"]

    # Paused worker takes precedence as worker_blocked
    (data_dir / "ready.json").write_text(
        json.dumps({"state": "paused", "running": 1, "queued": 3, "max_running": 5}),
        encoding="utf-8",
    )
    with patch.object(w, "online", return_value=True):
        j2_paused = w.result(j2["job_id"], wait_seconds=0)
        assert j2_paused["wait_reason"] == "worker_blocked"
        assert j2_paused["worker_state"] == "paused"


def test_running_job_surfaces_idle_telemetry_and_recover_allow_switch(worker_env):
    import threading
    import time

    w, data_dir, example = worker_env
    example["task"]["fixed_home"] = False
    (data_dir / "settings.json").write_text(json.dumps(example), encoding="utf-8")

    job = w.enqueue(w.plan("long work", timeout=600))
    jid = job["job_id"]
    with w.db() as conn:
        conn.execute(
            "UPDATE jobs SET state='running', conversation='sidebar.conversation.c_9' WHERE id=?",
            (jid,),
        )
    now_ts = time.time()
    (data_dir / "ready.json").write_text(
        json.dumps(
            {
                "state": "busy",
                "running": 1,
                "queued": 0,
                "max_running": 5,
                "active_jobs": {jid: {"idle_s": 42, "last_activity_at": now_ts - 42}},
            }
        ),
        encoding="utf-8",
    )
    with patch.object(w, "online", return_value=True):
        st = w.result(jid, wait_seconds=0, include=False)
        assert st["idle_s"] == 42
        assert st["stall_timeout_s"] == 600
        h = w.health()
        assert h["queue_preview"][0]["idle_s"] == 42
        assert h["queue_preview"][0]["stall_timeout_s"] == 600

    # Verify recover() records allow_switch=1 by default and allow_switch=0 when False
    with w.db() as conn:
        conn.execute("UPDATE jobs SET state='unconfirmed' WHERE id=?", (jid,))

    seen_flags = []

    def fake_recover_runner():
        deadline = time.monotonic() + 5
        while time.monotonic() < deadline and len(seen_flags) < 2:
            with w.db() as conn:
                conn.execute(
                    "CREATE TABLE IF NOT EXISTS recovery (id TEXT PRIMARY KEY, requested REAL, error TEXT, allow_switch INTEGER)"
                )
                row = conn.execute(
                    "SELECT id, allow_switch FROM recovery WHERE id=? AND error IS NULL", (jid,)
                ).fetchone()
                if row:
                    seen_flags.append(row["allow_switch"])
                    conn.execute("UPDATE jobs SET state='done', answer='ok' WHERE id=?", (jid,))
                    conn.execute("DELETE FROM recovery WHERE id=?", (jid,))
            time.sleep(0.05)

    t = threading.Thread(target=fake_recover_runner, daemon=True)
    t.start()
    assert w.recover(jid)["answer"] == "ok"
    assert w.recover(jid, allow_switch=False)["answer"] == "ok"
    t.join(timeout=5)
    assert seen_flags == [1, 0]


def test_watch_events_finish_blocked_idle_and_timeout(worker_env):
    import threading
    import time

    w, data_dir, example = worker_env
    example["task"]["fixed_home"] = False
    (data_dir / "settings.json").write_text(json.dumps(example), encoding="utf-8")

    with pytest.raises(ValueError):
        w.watch([])

    j1 = w.enqueue(w.plan("task one"))["job_id"]
    j2 = w.enqueue(w.plan("task two"))["job_id"]
    with w.db() as conn:
        conn.execute("UPDATE jobs SET state='running' WHERE id IN (?,?)", (j1, j2))
    (data_dir / "ready.json").write_text(
        json.dumps(
            {
                "state": "busy",
                "running": 2,
                "queued": 0,
                "usage_summary": "当前(5h) 5% · 每周 10%",
                "active_jobs": {
                    j1: {"idle_s": 5},
                    j2: {"idle_s": 120},
                },
            }
        ),
        encoding="utf-8",
    )

    with patch.object(w, "online", return_value=True):
        # 1. idle_alert triggers immediately when idle_s >= threshold
        ev_idle = w.watch([j1, j2], poll_seconds=0.1, idle_alert=60)
        assert ev_idle["event"] == "job_idle"
        assert ev_idle["triggered_ids"] == [j2]
        assert ev_idle["usage_summary"] == "当前(5h) 5% · 每周 10%"

        # 2. max_wait returns watch_timeout when nothing finishes
        ev_to = w.watch([j1, j2], poll_seconds=0.1, max_wait=0.25)
        assert ev_to["event"] == "watch_timeout"

        # 3. job_finished fires as soon as any watched job settles (compact payload, no answer body)
        def finish_j1():
            time.sleep(0.15)
            with w.db() as conn:
                conn.execute(
                    "UPDATE jobs SET state='done', changed=?, answer=? WHERE id=?",
                    (time.time(), "X" * 5000, j1),
                )

        t = threading.Thread(target=finish_j1, daemon=True)
        t.start()
        ev_done = w.watch([j1, j2], poll_seconds=0.1, max_wait=5.0)
        t.join(timeout=5)
        assert ev_done["event"] == "job_finished"
        assert ev_done["triggered_ids"] == [j1]
        by_id = {x["job_id"]: x for x in ev_done["jobs"]}
        assert by_id[j1]["answer_len"] == 5000
        assert "answer" not in by_id[j1]
        assert by_id[j2]["state"] == "running"

        # 4. worker_blocked fires when a queued job hits a persistent UI blocker
        j3 = w.enqueue(w.plan("task three"))["job_id"]
        (data_dir / "ready.json").write_text(
            json.dumps({"state": "draft_present", "running": 0, "queued": 1}),
            encoding="utf-8",
        )
        ev_blk = w.watch([j3], poll_seconds=0.1, blocker_grace=0.15, max_wait=5.0)
        assert ev_blk["event"] == "worker_blocked"
        assert ev_blk["worker_state"] == "draft_present"
        assert "blocked_reason" in ev_blk






