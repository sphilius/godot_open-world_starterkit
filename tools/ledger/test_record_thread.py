"""Tests for record_thread.py: run with `python3 -m unittest tools/ledger/test_record_thread.py`."""
import json
import tempfile
import unittest
from pathlib import Path

import importlib.util

_SPEC = importlib.util.spec_from_file_location("record_thread", Path(__file__).with_name("record_thread.py"))
rt = importlib.util.module_from_spec(_SPEC)
_SPEC.loader.exec_module(rt)

SESSION = {"ccr": {
    "id": "session_test", "title": "Example thread", "parent_session_id": "session_parent",
    "created_at": "2026-12-07T14:00:00Z", "updated_at": "2026-12-07T15:00:00Z",
    "session_context": {"model": "model-a", "effort_level": "medium"},
    "external_metadata": {"last_served_model": "model-a", "context_usage": {"used_tokens": 1234},
                          "usage": {"input_tokens": 10, "cache_write_tokens": 90, "cache_read_tokens": 900,
                                    "output_tokens": 50, "cost_usd": 1.5}},
}}


def _result(uid, end, ms, ids, origin=None):
    info = {"begun_message_ids": ids, "duration_ms": ms, "subagent_stats": {"spawned": 0},
            "result": "SECRET TEXT THAT MUST NOT BE COPIED"}
    if origin:
        info["origin"] = {"kind": origin}
    return {"created_at": end, "result": {"uuid": uid, "internal_anthropic_catchall": info}}


EVENTS = {"ccr": {"data": [
    _result("a", "2026-12-07T14:05:00Z", 300000, ["m1", "m2"], "human"),
    _result("a", "2026-12-07T14:05:00Z", 300000, ["m1", "m2"], "human"),  # duplicate page overlap
    _result("b", "2026-12-07T14:10:00Z", 60000, ["m3"], "task-notification"),
    _result("c", "2026-12-07T14:50:00Z", 0, []),  # bookkeeping turn
    _result("d", "2026-12-07T14:50:00Z", 120000, ["m4"], "human"),
]}}


class RecordThreadTest(unittest.TestCase):
    def setUp(self):
        self.tmp = Path(tempfile.mkdtemp())
        self.session = self.tmp / "session.json"
        # Mimic the persisted MCP shape: a text part with a wrapper around the JSON.
        self.session.write_text(json.dumps([{"type": "text", "text": "<wrapper>\n" + json.dumps(SESSION) + "\n</wrapper>"}]))
        self.events = self.tmp / "events.json"
        self.events.write_text(json.dumps(EVENTS))

    def test_row_totals_and_dedup(self):
        row = rt.build_row(rt.load_record(self.session), [rt.load_record(self.events)], None, None)
        self.assertEqual(row["logical_input_tokens"], 1000)
        self.assertEqual(row["cache_read_percent"], 90.0)
        self.assertEqual(row["model_requests"], 4)      # m1..m4, duplicate dropped
        self.assertEqual(row["turns"], 3)               # bookkeeping turn ignored
        self.assertEqual(row["busy_minutes"], 8.0)
        self.assertEqual(row["active_minutes"], 12.0)   # 14:00-14:10 merged (gap < 15 min) + 14:48-14:50
        self.assertEqual(row["wall_minutes"], 60.0)
        self.assertEqual(row["role"], "thread")
        self.assertNotIn("SECRET", json.dumps(row))

    def test_rerun_keeps_one_csv_row(self):
        ledger_dir = self.tmp / "ledger"
        for _ in range(2):
            rt.main(["--session", str(self.session), "--events", str(self.events), "--ledger-dir", str(ledger_dir)])
        self.assertEqual(len((ledger_dir / "ledger.jsonl").read_text().splitlines()), 2)
        self.assertEqual(len((ledger_dir / "ledger.csv").read_text().splitlines()), 2)  # header + 1

    def test_session_only(self):
        row = rt.build_row(rt.load_record(self.session), [], "Title", None)
        self.assertIsNone(row["model_requests"])
        self.assertEqual(row["thread_title"], "Title")


if __name__ == "__main__":
    unittest.main()
