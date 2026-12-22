#lang racket/base

;; Entry point: racket cli/main.rkt [--data-dir <dir>] [--timeout <secs>] <command>
;; See docs/AGENT-OPERATIONS.md (generated from racket/syncpilot/operations.rkt).

(require "../racket/syncpilot/cli.rkt")

(module+ main
  (exit (run (vector->list (current-command-line-arguments)))))
