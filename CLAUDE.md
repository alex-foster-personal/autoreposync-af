# Notes for coding agents

- `scripts/autoreposync.sh` is the whole tool; `scripts/lib/` holds one helper.
- Test with `python3 -m unittest discover -s tests -v`.
- Must run on macOS bash 3.2: no associative arrays, no `timeout`, no `flock`.
- No `set -e`: failures of a single target are logged and survived.
- `build_sync_snippet` is an unquoted heredoc. Escape `$` meant for the target, and never put a backtick in it.
- The sync must only ever fetch and fast-forward. Never add anything that can discard work.
- Do not install or load services from tests or CI.
