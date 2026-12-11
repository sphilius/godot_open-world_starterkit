#!/usr/bin/env python3
"""Record a cloud Claude Code thread's usage totals in the project's shared ledger.

Cloud containers are wiped when a thread ends, so each thread runs this as its last step
(see CLAUDE.md, "End of every thread"). It reads only metadata: token counts, cache counts,
model, effort, timestamps and turn durations. It never copies message text, tool input or
tool output into the ledger.

Inputs (both are saved copies of the session-record tool output; a wrapper such as the
untrusted-content envelope around the JSON is tolerated):
  --session FILE   output of get_session for this thread (required)
  --events FILE..  zero or more pages of list_events with kinds ["result"] (optional; adds
                   request, turn and minute counts)

Output: one JSON line appended to <ledger-dir>/ledger.jsonl, then <ledger-dir>/ledger.csv
rewritten with the latest row per session. Re-running for the same session appends a newer
row; readers take the row with the latest recorded_at, so repeated runs never double count.

Usage:
  python3 tools/ledger/record_thread.py --session /tmp/ledger/session.json \
      --events /tmp/claude-tool-results/*/toolu_*.json --thread-title "Fix Safari export"
"""
from __future__ import annotations

import argparse
import csv
import datetime as dt
import json
import os
import sys
from pathlib import Path

DEFAULT_LEDGER_DIR = Path("/mnt/project-files/usage-ledger")
SCHEMA_VERSION = 1
ACTIVE_MERGE_MINUTES = 15  # turns closer than this count as one active window

CSV_FIELDS = [
    "session_id", "thread_title", "role", "model", "effort", "created_at", "updated_at",
    "turns", "model_requests", "fresh_input_tokens", "cache_creation_tokens",
    "cache_read_tokens", "logical_input_tokens", "output_tokens", "cache_read_percent",
    "api_equivalent_usd", "busy_minutes", "active_minutes", "wall_minutes",
    "max_context_tokens", "subagents", "recorded_at", "source",
]


def _extract_json(text: str) -> dict:
    """Return the first JSON object in text, skipping any wrapper around it."""
    decoder = json.JSONDecoder()
    for marker in ('{"ccr"', "{"):
        start = text.find(marker)
        while start != -1:
            try:
                obj, _ = decoder.raw_decode(text, start)
                return obj
            except json.JSONDecodeError:
                start = text.find(marker, start + 1)
    raise ValueError("no JSON object found")


def load_record(path: Path) -> dict:
    """Load a saved tool result: raw JSON, a [{"type":"text","text":...}] list, or wrapped text."""
    raw = path.read_text(encoding="utf-8")
    try:
        data = json.loads(raw)
    except json.JSONDecodeError:
        data = _extract_json(raw)
    if isinstance(data, list):  # persisted MCP tool result
        text = "".join(part.get("text", "") for part in data if isinstance(part, dict))
        data = _extract_json(text)
    return data.get("ccr", data)


def _ts(value: str | None) -> dt.datetime | None:
    if not value:
        return None
    return dt.datetime.fromisoformat(value.replace("Z", "+00:00"))


def summarize_session(session: dict) -> dict:
    """Session-level totals from get_session (these include every turn so far)."""
    meta = session.get("external_metadata") or {}
    ctx = session.get("session_context") or {}
    usage = meta.get("usage") or {}
    fresh = int(usage.get("input_tokens") or 0)
    write = int(usage.get("cache_write_tokens") or 0)
    read = int(usage.get("cache_read_tokens") or 0)
    logical = fresh + write + read
    created, updated = _ts(session.get("created_at")), _ts(session.get("updated_at"))
    return {
        "session_id": session.get("id"),
        "role": "coordinator" if not session.get("parent_session_id") else "thread",
        "model": meta.get("last_served_model") or ctx.get("model") or session.get("configured_model"),
        "effort": ctx.get("effort_level"),
        "created_at": session.get("created_at"),
        "updated_at": session.get("updated_at"),
        "fresh_input_tokens": fresh,
        "cache_creation_tokens": write,
        "cache_read_tokens": read,
        "logical_input_tokens": logical,
        "output_tokens": int(usage.get("output_tokens") or 0),
        "cache_read_percent": round(100 * read / logical, 2) if logical else None,
        "api_equivalent_usd": round(float(usage["cost_usd"]), 4) if "cost_usd" in usage else None,
        "wall_minutes": round((updated - created).total_seconds() / 60, 1) if created and updated else None,
        "max_context_tokens": (meta.get("context_usage") or {}).get("used_tokens"),
    }


def summarize_events(pages: list[dict]) -> dict:
    """Turn-level counts from list_events result pages, deduplicated by event and message id."""
    seen_events: set[str] = set()
    message_ids: set[str] = set()
    intervals: list[tuple[dt.datetime, dt.datetime]] = []
    busy_ms = 0
    subagents = 0
    origins: dict[str, int] = {}
    for page in pages:
        for event in page.get("data", []):
            result = event.get("result")
            if not result:
                continue
            uid = result.get("uuid") or event.get("created_at")
            if uid in seen_events:
                continue
            seen_events.add(uid)
            info = result.get("internal_anthropic_catchall") or {}
            begun = info.get("begun_message_ids") or []
            if not begun:  # bookkeeping turn with no model request
                continue
            message_ids.update(begun)
            duration = int(info.get("duration_ms") or 0)
            busy_ms += duration
            end = _ts(event.get("created_at"))
            if end:
                intervals.append((end - dt.timedelta(milliseconds=duration), end))
            subagents += int((info.get("subagent_stats") or {}).get("spawned") or 0)
            kind = (info.get("origin") or {}).get("kind", "none")
            origins[kind] = origins.get(kind, 0) + 1
    intervals.sort()
    merged: list[list[dt.datetime]] = []
    gap = dt.timedelta(minutes=ACTIVE_MERGE_MINUTES)
    for begin, end in intervals:
        if merged and begin - merged[-1][1] <= gap:
            merged[-1][1] = max(merged[-1][1], end)
        else:
            merged.append([begin, end])
    return {
        "turns": len(intervals),
        "model_requests": len(message_ids),
        "busy_minutes": round(busy_ms / 60000, 1),
        "active_minutes": round(sum((e - b).total_seconds() for b, e in merged) / 60, 1),
        "subagents": subagents,
        "turn_origins": origins,
    }


def build_row(session: dict, pages: list[dict], title: str | None, note: str | None) -> dict:
    row = {"schema": SCHEMA_VERSION, **summarize_session(session)}
    row["thread_title"] = title or session.get("title")
    if pages:
        row.update(summarize_events(pages))
    else:
        row.update({k: None for k in ("turns", "model_requests", "busy_minutes", "active_minutes", "subagents")})
    row["recorded_at"] = dt.datetime.now(dt.timezone.utc).isoformat(timespec="seconds")
    row["source"] = "record_thread.py"
    if note:
        row["note"] = note
    return row


def latest_rows(ledger: Path) -> list[dict]:
    """Latest row per session_id, oldest session first."""
    latest: dict[str, dict] = {}
    if ledger.exists():
        for line in ledger.read_text(encoding="utf-8").splitlines():
            if not line.strip():
                continue
            row = json.loads(line)
            key = row.get("session_id")
            if key not in latest or row.get("recorded_at", "") >= latest[key].get("recorded_at", ""):
                latest[key] = row
    return sorted(latest.values(), key=lambda r: r.get("created_at") or "")


def append_row(ledger_dir: Path, row: dict) -> Path:
    ledger_dir.mkdir(parents=True, exist_ok=True)
    ledger = ledger_dir / "ledger.jsonl"
    with ledger.open("a", encoding="utf-8") as handle:
        handle.write(json.dumps(row, sort_keys=True) + "\n")
        handle.flush()
        os.fsync(handle.fileno())
    with (ledger_dir / "ledger.csv").open("w", newline="", encoding="utf-8") as handle:
        writer = csv.DictWriter(handle, fieldnames=CSV_FIELDS, extrasaction="ignore")
        writer.writeheader()
        writer.writerows(latest_rows(ledger))
    return ledger


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--session", type=Path, required=True)
    parser.add_argument("--events", type=Path, nargs="*", default=[])
    parser.add_argument("--ledger-dir", type=Path, default=DEFAULT_LEDGER_DIR)
    parser.add_argument("--thread-title")
    parser.add_argument("--note")
    parser.add_argument("--dry-run", action="store_true", help="print the row, write nothing")
    args = parser.parse_args(argv)

    session = load_record(args.session)
    pages = [load_record(p) for p in args.events]
    row = build_row(session, pages, args.thread_title, args.note)
    if not row.get("session_id"):
        print("error: session file has no id; is it get_session output?", file=sys.stderr)
        return 2
    if args.dry_run:
        print(json.dumps(row, indent=2, sort_keys=True))
        return 0
    ledger = append_row(args.ledger_dir, row)
    print(f"recorded {row['session_id']} in {ledger}: "
          f"{row['logical_input_tokens']:,} logical input ({row['cache_read_percent']}% cache read), "
          f"{row['output_tokens']:,} output, {row['busy_minutes']} busy min")
    return 0


if __name__ == "__main__":
    sys.exit(main())
