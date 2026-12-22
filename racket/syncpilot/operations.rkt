#lang racket/base

;; The agent operation table: every use case a one-shot tool can reach,
;; with its command, input shape, output JSON and permission. The CLI
;; dispatches from this table and docs/AGENT-OPERATIONS.md is rendered
;; from it (`racket racket/syncpilot/operations.rkt --markdown`), so the
;; three never disagree. racket/tests/cli-test.rkt pins the contract.

(require racket/format
         racket/string)

(provide agent-operations
         operations->markdown
         CLI-COMMANDS
         exit-ok exit-failure exit-usage exit-config)

(define exit-ok 0)
(define exit-failure 1)
(define exit-usage 2)
(define exit-config 3)

;; permission: 'read never touches the data directory; 'write changes the
;; daemon or the files it reads and needs the instance lock.
(define (agent-operations)
  (list
   (hasheq 'name "daemon-status"
           'command "status"
           'permission 'read
           'inputs "none (reads syncpilot-settings.json for port + credentials)"
           'output "{ok, command, dataDir, port, phase: running|stopped|foreign, version, binary, desktopInstance, lockPid}"
           'exit "0 · 3 settings missing or corrupt · 1 daemon answers but not to our credentials (phase foreign)")
   (hasheq 'name "daemon-start"
           'command "start"
           'permission 'write
           'inputs "none; optional --timeout <secs> (default 30)"
           'output "{ok, command, phase, port, version, adopted: bool, pid: null}"
           'exit "0 started or adopted · 3 settings/binary problem · 1 daemon did not answer or port is foreign")
   (hasheq 'name "daemon-stop"
           'command "stop"
           'permission 'write
           'inputs "none; optional --timeout <secs> (default 10)"
           'output "{ok, command, phase: stopped}"
           'exit "0 · 1 daemon still answers after the deadline")
   (hasheq 'name "sync-folder-list"
           'command "folders"
           'permission 'read
           'inputs "none"
           'output "{ok, command, folders: [{path, type, paused, error, …daemon fields}] } — every *secret* key removed"
           'exit "0 · 1 daemon not running")
   (hasheq 'name "config-check"
           'command "check-config"
           'permission 'read
           'inputs "none"
           'output "{ok, command, issues: [{code, message}], settings: {…no password}, binary, lockPid}"
           'exit "0 no issues · 3 at least one issue")
   (hasheq 'name "operation-table"
           'command "operations"
           'permission 'read
           'inputs "none"
           'output "the table itself (JSON by default)"
           'exit "0")))

(define CLI-COMMANDS
  (map (lambda (op) (hash-ref op 'command)) (agent-operations)))

(define (operations->markdown)
  (define rows
    (for/list ([op (in-list (agent-operations))])
      (format "| `~a` | `~a` | ~a | ~a | ~a | ~a |"
              (hash-ref op 'name)
              (hash-ref op 'command)
              (hash-ref op 'permission)
              (hash-ref op 'inputs)
              (hash-ref op 'output)
              (hash-ref op 'exit))))
  (string-append
   "# SyncPilot agent operations\n\n"
   "Generated from `racket/syncpilot/operations.rkt` — edit the table, not this file.\n\n"
   "Entry: `racket cli/main.rkt [--data-dir <dir>] <command>` on Linux, where rslsync runs.\n"
   "One-shot only: no MCP server, no local API. Every command prints one JSON object; "
   "`ok` is the first field to check. Exit codes: 0 success · 1 failure · 2 usage error · 3 settings/config invalid.\n\n"
   "| Use case | Command | Permission | Inputs | Output | Exit codes |\n"
   "|---|---|---|---|---|---|\n"
   (string-join rows "\n")
   "\n"))

(module+ main
  ;; `racket racket/syncpilot/operations.rkt` regenerates the document.
  (display (operations->markdown)))
