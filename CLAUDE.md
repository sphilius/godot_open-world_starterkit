@AGENTS.md

## Claude Code specifics

- Cloud sessions: `.claude/hooks/session-start.sh` installs Godot and builds the import cache.
  For Blender and the rest, put `bash tools/setup/gamedev_env.sh` in the environment's setup
  script (see `docs/DEV_ENVIRONMENT.md`).
- Local sessions on Windows with Blender MCP handle the interactive M2 art work
  (`docs/vertical-slice/PROMPTS.md` §2A–2C); cloud sessions handle headless Blender scripting,
  import, retargeting and everything in Godot.

## End of every thread: usage ledger

Cloud containers are wiped when a thread ends, so record this thread's usage first. Do it once,
just before your final reply; it reads metadata only (tokens, cache, model, effort, minutes),
never message text. Takes about 2 minutes.

1. Call `get_session` with no `session_id`. Save the JSON it returns to `/tmp/ledger/session.json`
   (a Bash heredoc is fine).
2. Call `list_events` for that session id with `kinds: ["result"]`, `limit: 100`, paging with
   `before_id` = `first_id` until `has_more` is false. Results too large to show inline are saved
   to `/tmp/claude-tool-results/`; save the others to `/tmp/ledger/events-N.json`. Pass only
   this session's pages. If the thread is long, stop after 5 pages and add `--note "events partial"`.
3. Run `python3 tools/ledger/record_thread.py --session /tmp/ledger/session.json --events <pages>`.

The ledger is `/mnt/project-files/usage-ledger/ledger.jsonl` (append-only; latest row per session
wins) with a `ledger.csv` summary beside it. Tests: `python3 -m unittest tools/ledger/test_record_thread.py`.
