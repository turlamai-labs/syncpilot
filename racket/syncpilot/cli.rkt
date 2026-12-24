#lang racket/base

;; SyncPilot CLI — the one-shot, programmatic entry next to the desktop
;; app (issue #58). Runs on Linux where rslsync runs. Every command
;; prints exactly one JSON object and exits with 0 success · 1 failure ·
;; 2 usage error · 3 settings/config invalid. Read commands never write
;; anything; write commands take the shared instance lock, so they refuse
;; with the reason while the desktop app is running instead of racing it.
;; No MCP, no local API: the daemon's own Web UI API (loopback) is the
;; only remote surface.

(require json
         racket/format
         racket/path
         racket/string
         "action-api.rkt"
         "conf.rkt"
         "instance-lock.rkt"
         "manager.rkt"
         "operations.rkt"
         "settings.rkt")

(provide run
         write-json
         usage-text)

(define usage-text
  (string-append
   "usage: racket cli/main.rkt [--data-dir <dir>] [--timeout <secs>] <command>\n"
   "commands:\n"
   "  status         daemon phase, port, version, binary, who holds the lock\n"
   "  start          start rslsync detached (adopts a compatible running daemon)\n"
   "  stop           graceful API shutdown\n"
   "  folders        sync folders with every *secret* key removed\n"
   "  check-config   validate settings/binary without changing anything\n"
   "  operations     the agent operation table\n"
   "--data-dir defaults to ~/.local/share/site.jrtx.syncpilot\n"))

;; ------------------------------------------------------------ error channel

(struct cli-error (code message exit) #:transparent)

(define (config-error code message)
  (cli-error code message exit-config))

(define (failure code message)
  (cli-error code message exit-failure))

;; ------------------------------------------------------------ JSON writing

;; Sorted keys, one line: the output is a contract (golden tests), so its
;; shape must not depend on hash iteration order.
(define (write-json out v)
  (cond
    [(hash? v)
     (display "{" out)
     (define keys (sort (hash-keys v) string<? #:key symbol->string))
     (for ([k (in-list keys)] [i (in-naturals)])
       (unless (zero? i) (display "," out))
       (display (jsexpr->string (symbol->string k)) out)
       (display ":" out)
       (write-json out (hash-ref v k)))
     (display "}" out)]
    [(list? v)
     (display "[" out)
     (for ([item (in-list v)] [i (in-naturals)])
       (unless (zero? i) (display "," out))
       (write-json out item))
     (display "]" out)]
    [(eq? v #t) (display "true" out)]
    [(eq? v #f) (display "false" out)]
    [(eq? v 'null) (display "null" out)]
    [(string? v) (display (jsexpr->string v) out)]
    [(number? v) (display (~a v) out)]
    [(symbol? v) (display (jsexpr->string (symbol->string v)) out)]
    [else (error 'cli "cannot serialize ~s" v)]))

(define (emit out v)
  (write-json out v)
  (newline out))

(define (ok command . fields)
  (define h (make-hasheq (list (cons 'ok #t) (cons 'command command))))
  (let loop ([fs fields])
    (unless (null? fs)
      (hash-set! h (car fs) (cadr fs))
      (loop (cddr fs))))
  h)

;; ------------------------------------------------------------ entry points

(define (run argv [out (current-output-port)])
  (with-handlers ([exn:fail:instance-lock?
                   (lambda (e)
                     (emit out (refusal-json e))
                     exit-failure)]
                  [cli-error?
                   (lambda (e)
                     ;; --help already printed the usage text; no JSON then.
                     (unless (string=? (cli-error-code e) "help")
                       (emit out (hasheq 'ok #f
                                         'command (or (error-command) "unknown")
                                         'error (hasheq 'code (cli-error-code e)
                                                        'message (cli-error-message e)))))
                     (cli-error-exit e))]
                  [exn:fail?
                   (lambda (e)
                     (emit out (hasheq 'ok #f
                                       'command (or (error-command) "unknown")
                                       'error (hasheq 'code "internal"
                                                      'message (exn-message e))))
                     exit-failure)])
    (define-values (data-dir timeout command args) (parse-argv argv out))
    (current-command command)
    (case command
      [("status") (cmd-status data-dir out)]
      [("start") (cmd-start data-dir timeout out)]
      [("stop") (cmd-stop data-dir timeout out)]
      [("folders") (cmd-folders data-dir out)]
      [("check-config") (cmd-check-config data-dir out)]
      [("operations") (emit out (ok "operations" 'operations (agent-operations))) exit-ok]
      [else (error 'cli "unhandled command ~a" command)])))

;; Which command an error belongs to, for the error JSON.
(define current-command (make-parameter #f))
(define (error-command) (current-command))

(define (refusal-json e)
  (define pid (exn:fail:instance-lock-pid e))
  (hasheq 'ok #f
          'command (or (error-command) "unknown")
          'error
          (hasheq 'code "desktop-instance-running"
                  'pid pid
                  'message
                  (format "the SyncPilot desktop app (pid ~a) is using this data directory; start/stop the daemon from its tray menu, or quit the app and retry"
                          pid))))

;; -> (values data-dir timeout-secs command remaining-args)
(define (parse-argv argv out)
  (define dir (box #f))
  (define timeout (box #f))
  (define (need-value flag rest)
    (if (pair? rest)
        (values (car rest) (cdr rest))
        (raise (cli-error "usage" (format "~a needs a value" flag) exit-usage))))
  (let loop ([rest argv])
    (cond
      [(null? rest)
       (display usage-text out)
       (raise (cli-error "usage" "no command given" exit-usage))]
      [(member (car rest) '("--help" "-h"))
       (display usage-text out)
       (raise (cli-error "usage" "help" exit-ok))]
      [(string=? (car rest) "--data-dir")
       (define-values (v more) (need-value "--data-dir" (cdr rest)))
       (set-box! dir (string->path v))
       (loop more)]
      [(string=? (car rest) "--timeout")
       (define-values (v more) (need-value "--timeout" (cdr rest)))
       (define secs (string->number v))
       (unless (and (real? secs) (positive? secs))
         (raise (cli-error "usage" "--timeout needs a positive number of seconds" exit-usage)))
       (set-box! timeout secs)
       (loop more)]
      [(string-prefix? (car rest) "--")
       (raise (cli-error "usage" (format "unknown option ~a" (car rest)) exit-usage))]
      [else
       (unless (member (car rest) CLI-COMMANDS)
         (display usage-text out)
         (raise (cli-error "unknown-command"
                           (format "unknown command ~a" (car rest))
                           exit-usage)))
       (values (unbox dir) (unbox timeout) (car rest) (cdr rest))])))

;; -------------------------------------------------------------- shared bits

(define (resolve-data-dir dir)
  (simplify-path (or dir (default-data-dir))))

;; Settings for a command; 'missing/'corrupt become exit-3 errors.
(define (require-settings data-dir)
  (define s (read-settings data-dir))
  (cond
    [(eq? s 'missing)
     (raise (config-error
             "settings-missing"
             (format "no syncpilot-settings.json in ~a; start the desktop app once, then retry"
                     (path->string data-dir))))]
    [(eq? s 'corrupt)
     (raise (config-error
             "settings-corrupt"
             (format "syncpilot-settings.json in ~a is not valid JSON"
                     (path->string data-dir))))]
    [else s]))

(define (client-for s)
  (make-client (app-settings-webui-port s)
               (app-settings-webui-login s)
               (app-settings-webui-password s)))

;; 'compatible 'foreign 'unreachable
(define (probe s)
  (with-handlers ([exn:fail? (lambda (_) 'unreachable)])
    (probe-port (client-for s))))

(define (phase-string probe)
  (case probe
    [(compatible) "running"]
    [(foreign) "foreign"]
    [else "stopped"]))

(define (safe-version s)
  (with-handlers ([exn:fail? (lambda (_) 'null)])
    (version! (client-for s))))

;; Hold the instance lock around a write; a live holder (the desktop app
;; or another CLI) is reported, never overridden.
(define (with-write-lock data-dir body)
  (acquire-lock! data-dir)
  (dynamic-wind void body (lambda () (release-lock! data-dir))))

(define (wait-until-deadline secs thunk)
  (let loop ([deadline (+ (current-inexact-milliseconds) (* 1000 secs))])
    (define v (thunk))
    (cond
      [v v]
      [(> (current-inexact-milliseconds) deadline) #f]
      [else (sleep 0.25) (loop deadline)])))

;; ----------------------------------------------------------------- commands

(define (cmd-status data-dir out)
  (define dir (resolve-data-dir data-dir))
  (define s (require-settings dir))
  (define seen (probe s))
  (define holder (lock-holder dir))
  (emit out (ok "status"
                'dataDir (path->string dir)
                'port (app-settings-webui-port s)
                'phase (phase-string seen)
                'version (if (eq? seen 'compatible) (safe-version s) 'null)
                'binary (let ([b (find-binary* s)]) (if b (path->string b) 'null))
                'desktopInstance (and holder #t)
                'lockPid (or holder 'null)))
  (if (eq? seen 'foreign) exit-failure exit-ok))

(define (cmd-start data-dir timeout out)
  (define dir (resolve-data-dir data-dir))
  (define s (require-settings dir))
  (define secs (or timeout 30))
  (define result
    (with-write-lock
     dir
     (lambda ()
       (define initial (probe s))
       (cond
         [(eq? initial 'compatible) (cons 'running #t)]
         [(eq? initial 'foreign)
          (raise (failure "port-conflict"
                          (format "port ~a answers to other credentials (another Resilio Sync daemon); free the port or change it in the desktop app"
                                  (app-settings-webui-port s))))]
         [else
          (define binary
            (or (find-binary* s)
                (raise (config-error
                        "binary-not-found"
                        "rslsync binary not found; install Resilio Sync or set its path in the desktop app's Settings"))))
          (write-conf! dir s)
          (define code (spawn-detached! binary (conf-path dir)))
          (unless (zero? code)
            (raise (failure "spawn-failed"
                            (format "could not launch ~a (shell exit ~a)" (path->string binary) code))))
          (define up
            (wait-until-deadline
             secs
             (lambda ()
               (define p (probe s))
               (and (not (eq? p 'unreachable)) p))))
          (cond
            [(eq? up 'compatible) (cons 'running #f)]
            [(eq? up 'foreign)
             (raise (failure "port-conflict"
                             (format "port ~a was taken by another daemon while starting"
                                     (app-settings-webui-port s))))]
            [else
             (raise (failure
                     "daemon-not-answering"
                     (format "rslsync was launched but did not answer on port ~a within ~as"
                             (app-settings-webui-port s) secs)))])]))))
  (emit out (ok "start"
                'phase (car result)
                'port (app-settings-webui-port s)
                'version (safe-version s)
                'adopted (cdr result)
                'pid 'null))
  exit-ok)

;; Leave the daemon running after this process exits: the child is put in
;; its own session by setsid and reparented when the shell returns.
(define (spawn-detached! binary conf)
  (define script
    (format "setsid nohup ~a --nodaemon --config ~a >/dev/null 2>&1 &"
            (sh-quote (path->string binary))
            (sh-quote (path->string conf))))
  (define code
    (with-handlers ([exn:fail? (lambda (_) 999)])
      (define-values (p _so _si _se)
        (subprocess #f #f #f "/bin/sh" "-c" script))
      (subprocess-wait p)
      (subprocess-status p)))
  code)

(define (sh-quote s)
  (string-append "'" (string-replace s "'" "'\\''") "'"))

(define (cmd-stop data-dir timeout out)
  (define dir (resolve-data-dir data-dir))
  (define s (require-settings dir))
  (define secs (or timeout 10))
  (define phase
    (with-write-lock
     dir
     (lambda ()
       (define initial (probe s))
       (cond
         [(eq? initial 'unreachable) "stopped"]
         [(eq? initial 'foreign)
          (raise (failure "port-conflict"
                          (format "port ~a answers to other credentials; SyncPilot will not stop a daemon it did not start"
                                  (app-settings-webui-port s))))]
         [else
          (shutdown! (client-for s))
          (define gone (wait-until-deadline secs (lambda () (eq? (probe s) 'unreachable))))
          (unless gone
            (raise (failure "daemon-still-answering"
                            (format "shutdown was sent but the daemon still answers after ~as" secs))))
          "stopped"]))))
  (emit out (ok "stop" 'phase phase))
  exit-ok)

;; Every *secret* key is a folder credential: it never leaves the daemon.
(define (strip-secrets h)
  (if (hash? h)
      (for/hash ([k (in-list (hash-keys h))]
                 #:unless (string-contains? (symbol->string k) "secret"))
        (values k (hash-ref h k)))
      h))

;; getsyncfolders item field names are not verified (docs/api-verified.md
;; "unknown"), so `paused` is derived from whichever spelling is present.
(define (normalize-folder h)
  (define raw (strip-secrets h))
  (define paused
    (cond
      [(not (hash? h)) #f]
      [else
       (define v (or (hash-ref h 'paused #f) (hash-ref h 'ispaused #f)))
       (cond [(boolean? v) v]
             [(number? v) (not (zero? v))]
             [(string? v) (not (member v '("0" "" "false")))]
             [else #f])]))
  (hash-set raw 'paused paused))

(define (cmd-folders data-dir out)
  (define dir (resolve-data-dir data-dir))
  (define s (require-settings dir))
  (define seen (probe s))
  (unless (eq? seen 'compatible)
    (raise (if (eq? seen 'foreign)
               (failure "port-conflict" "port answers to other credentials; SyncPilot will not read another daemon")
               (failure "daemon-not-running" "the daemon is not running; run `start` first"))))
  (define items (get-sync-folders! (client-for s)))
  (emit out (ok "folders" 'folders (map normalize-folder items)))
  exit-ok)

(define (cmd-check-config data-dir out)
  (define dir (resolve-data-dir data-dir))
  (define s (read-settings dir))
  (define issues '())
  (define (issue! code message)
    (set! issues (cons (hasheq 'code code 'message message) issues)))
  (define settings-view 'null)
  (define binary 'null)
  (cond
    [(eq? s 'missing)
     (issue! "settings-missing"
             (format "no syncpilot-settings.json in ~a; the desktop app creates it on first start"
                     (path->string dir)))]
    [(eq? s 'corrupt)
     (issue! "settings-corrupt" "syncpilot-settings.json is not valid JSON")]
    [else
     (unless (valid-port? (app-settings-webui-port s))
       (issue! "port-out-of-range" "webui_port must be 1024..=65535"))
     (unless (valid-language? (app-settings-language s))
       (issue! "language-invalid" "language must be one of system/zh/en"))
     (define b (find-binary* s))
     (unless b
       (issue! "binary-not-found"
               (if (string=? (string-trim (app-settings-rslsync-path s)) "")
                   "rslsync not found in the well-known locations or $PATH"
                   (format "rslsync_path points to a file that is not executable: ~a"
                           (app-settings-rslsync-path s)))))
     (set! binary (if b (path->string b) 'null))
     (set! settings-view
           (hasheq 'rslsyncPath (app-settings-rslsync-path s)
                   'webuiPort (app-settings-webui-port s)
                   'webuiLogin (app-settings-webui-login s)
                   'hasPassword (not (string=? (app-settings-webui-password s) ""))
                   'deviceName (app-settings-device-name s)
                   'autostart (app-settings-autostart-daemon s)
                   'restartOnCrash (app-settings-restart-on-crash s)
                   'keepDaemonOnExit (app-settings-keep-daemon-on-exit s)
                   'language (app-settings-language s)
                   'settingsVersion (app-settings-settings-version s)))])
  (define ordered (reverse issues))
  (emit out (hasheq 'ok (null? ordered)
                    'command "check-config"
                    'dataDir (path->string dir)
                    'issues ordered
                    'settings settings-view
                    'binary binary
                    'lockPid (or (lock-holder dir) 'null)))
  (if (null? ordered) exit-ok exit-config))
