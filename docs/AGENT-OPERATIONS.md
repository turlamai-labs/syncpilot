# SyncPilot agent operations

Generated from `racket/syncpilot/operations.rkt` — edit the table, not this file.

Entry: `racket cli/main.rkt [--data-dir <dir>] <command>` on Linux, where rslsync runs.
One-shot only: no MCP server, no local API. Every command prints one JSON object; `ok` is the first field to check. Exit codes: 0 success · 1 failure · 2 usage error · 3 settings/config invalid.

| Use case | Command | Permission | Inputs | Output | Exit codes |
|---|---|---|---|---|---|
| `daemon-status` | `status` | read | none (reads syncpilot-settings.json for port + credentials) | {ok, command, dataDir, port, phase: running|stopped|foreign, version, binary, desktopInstance, lockPid} | 0 · 3 settings missing or corrupt · 1 daemon answers but not to our credentials (phase foreign) |
| `daemon-start` | `start` | write | none; optional --timeout <secs> (default 30) | {ok, command, phase, port, version, adopted: bool, pid: null} | 0 started or adopted · 3 settings/binary problem · 1 daemon did not answer or port is foreign |
| `daemon-stop` | `stop` | write | none; optional --timeout <secs> (default 10) | {ok, command, phase: stopped} | 0 · 1 daemon still answers after the deadline |
| `sync-folder-list` | `folders` | read | none | {ok, command, folders: [{path, type, paused, error, …daemon fields}] } — every *secret* key removed | 0 · 1 daemon not running |
| `config-check` | `check-config` | read | none | {ok, command, issues: [{code, message}], settings: {…no password}, binary, lockPid} | 0 no issues · 3 at least one issue |
| `operation-table` | `operations` | read | none | the table itself (JSON by default) | 0 |
