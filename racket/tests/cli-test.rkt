#lang racket/base

;; CLI contract tests (issue #58): every command as a real subprocess
;; against a temporary data directory, compared with golden JSON files
;; (racket/tests/golden/). Paths, the mock port and the test pid are
;; normalized so the goldens stay readable. The Linux-only start/stop
;; path runs a generated fake rslsync (fake-daemon.rkt) through the real
;; detached spawn; other hosts print one honest skip line.

(require json
         rackunit
         racket/file
         racket/format
         racket/os
         racket/path
         racket/runtime-path
         racket/string
         racket/system
         racket/tcp
         "support.rkt"
         "../syncpilot/instance-lock.rkt"
         "../syncpilot/manager.rkt"
         "../syncpilot/settings.rkt")

(define-runtime-path cli-main "../../cli/main.rkt")
(define-runtime-path fake-daemon-source "fake-daemon.rkt")
(define-runtime-path golden-dir "golden")
(define unix? (eq? (system-type 'os) 'unix))

(define (free-port)
  (define l (tcp-listen 0 1 #f "127.0.0.1"))
  (define-values (_h p _rh _rp) (tcp-addresses l #t))
  (tcp-close l)
  p)
(define-runtime-path support-source "support.rkt")
(define-runtime-path httputil-source "../syncpilot/httputil.rkt")

;; --------------------------------------------------------------- utilities

(define (make-data-dir)
  (make-temporary-file "syncpilot-cli-~a" 'directory))

(define racket-exe
  (or (find-executable-path "racket") (find-system-path 'exec-file)))

;; -> (values exit-code parsed-json-or-#f stdout-text)
(define (run-cli data-dir . args)
  (define out-path (make-temporary-file "cli-out-~a"))
  (define out (open-output-file out-path #:exists 'truncate))
  (define-values (p _so _si _se)
    (apply subprocess out #f #f racket-exe
           (path->string cli-main)
           "--data-dir" (path->string data-dir)
           (map ~a args)))
  (close-output-port out)
  (subprocess-wait p)
  (define code (subprocess-status p))
  (define text (file->string out-path))
  (delete-file out-path)
  (define parsed
    (with-handlers ([exn:fail? (lambda (_) #f)])
      (read-json (open-input-string
                  (for/last ([l (in-list (string-split text "\n"))]
                             #:unless (string=? (string-trim l) ""))
                    l)))))
  (values code parsed text))

(define (write-settings! dir port #:binary [binary ""] #:login [login "syncpilot"] #:password [password "pw"])
  (persist-settings! dir
                     (app-settings binary port login password "test-device"
                                   #t #t #t #t "system" #f #f #f 2)))

;; Replace machine-specific values so the goldens stay stable.
(define (normalize v data-dir [port #f] [pid #f] [binary-path #f])
  (define dir-text (path->string (simplify-path data-dir)))
  (define (fix-string s)
    (define with-dir (string-replace s dir-text "<dataDir>"))
    (define with-bin (if binary-path (string-replace with-dir binary-path "<binary>") with-dir))
    (define with-pid (if pid (string-replace with-bin (number->string pid) "<pid>") with-bin))
    (if port (string-replace with-pid (number->string port) "<port>") with-pid))
  (define (fix-number n)
    (cond
      [(and port (= n port)) "<port>"]
      [(and pid (= n pid)) "<pid>"]
      [else n]))
  (cond
    [(hash? v) (for/hasheq ([(k val) (in-hash v)])
                 (values k (normalize val data-dir port pid binary-path)))]
    [(list? v) (map (lambda (x) (normalize x data-dir port pid binary-path)) v)]
    [(string? v) (fix-string v)]
    [(number? v) (fix-number v)]
    [else v]))

(define (golden name)
  (with-input-from-file (build-path golden-dir name) read-json))

;; Goldens are reviewed files: SYNCPILOT_UPDATE_GOLDEN=1 rewrites them with
;; the current (normalized) output; review the diff before committing.
(define (check-golden name actual)
  (define path (build-path golden-dir name))
  (when (getenv "SYNCPILOT_UPDATE_GOLDEN")
    (make-directory* golden-dir)
    (display-to-file (string-append (jsexpr->string actual) "\n") path #:exists 'replace))
  (with-check-info* (list (make-check-info 'golden name)
                          (make-check-info 'actual actual))
                    (lambda ()
                      (check-equal? actual (golden name)))))

(define (error-code v)
  (hash-ref (hash-ref v 'error) 'code))

;; --------------------------------------------------------------- helpers

;; The fake daemon with an absolute shebang and absolute requires of
;; support.rkt and httputil.rkt, since it is generated into a temporary
;; directory and started from there. A require string must be relative
;; (Racket rejects absolute or ".."-bearing strings as module paths), so
;; the absolute paths go through (file ...) with forward slashes so the
;; text parses the same way on every platform.
(define (module-file-require p)
  (format "(file \"~a\")" (string-replace (path->string (simplify-path (path->complete-path p))) "\\" "/")))

(define (write-fake-rslsync! path)
  (define text (file->string fake-daemon-source))
  (define fixed
    (string-replace (string-replace text
                                    "\"../syncpilot/httputil.rkt\""
                                    (module-file-require httputil-source))
                    "\"support.rkt\""
                    (module-file-require support-source)))
  ;; The shebang must name the interpreter by an absolute path: a kernel
  ;; shebang line is not resolved through PATH, and the daemon is started
  ;; from the data directory, not from the test's working directory.
  ;; current-racket-path is a path on some platforms and a string on
  ;; others; normalize before path->string.
  (define racket-path
    (let ([rp (cond [(and (current-racket-path) (complete-path? (current-racket-path)))
                     (current-racket-path)]
                    [(find-executable-path "racket")]
                    [else (current-racket-path)])])
      (if (string? rp) (string->path rp) rp)))
  (display-to-file (string-append "#!" (path->string racket-path) "\n" fixed) path #:exists 'replace)
  (file-or-directory-permissions path #o755)
  path)

;; The generated fake has to start on its own before the detached-start
;; test can mean anything: `--help` loads every module of the script and
;; exits 0 without touching a conf. On a failure the fake's stderr is the
;; evidence (a shebang that does not resolve, a missing module, ...).
(define (check-fake-rslsync-boots! path)
  (define err-path (build-path (path-only path) "fake-rslsync-stderr.txt"))
  (define err (open-output-file err-path #:exists 'truncate))
  (define-values (p _out _in _err) (subprocess #f #f err path "--help"))
  (subprocess-wait p)
  (close-output-port err)
  (define code (subprocess-status p))
  (define text (with-handlers ([exn:fail? (lambda (_) "")]) (file->string err-path)))
  (delete-file err-path)
  (with-check-info* (list (make-check-info 'stderr text))
                    (lambda ()
                      (check-equal? code 0 "the generated fake daemon must start under its shebang"))))

;; ------------------------------------------------------ lock unit contract

(test-case "instance lock: one holder, named on refusal, released by owner"
  (define dir (make-data-dir))
  (acquire-lock! dir)
  (define me (getpid))
  (check-equal? (lock-holder dir) me)
  (define refused
    (with-handlers ([exn:fail:instance-lock? (lambda (e) (exn:fail:instance-lock-pid e))])
      (acquire-lock! dir)
      #f))
  (check-equal? refused me)
  (release-lock! dir)
  (check-false (lock-holder dir)))

(test-case "instance lock: a dead holder is stale, not a blocker"
  (define dir (make-data-dir))
  (make-directory (lock-dir dir))
  (display-to-file "999999" (build-path (lock-dir dir) "pid"))
  (parameterize ([current-pid-alive? (lambda (pid) (not (= pid 999999)))])
    (check-false (lock-holder dir))
    (acquire-lock! dir)
    (check-equal? (lock-holder dir) (getpid))
    (release-lock! dir)))

;; ------------------------------------------------------------ goldens

(test-case "status without a settings file is exit 3, nothing is created"
  (define dir (make-data-dir))
  (define-values (code v _) (run-cli dir "status"))
  (check-equal? code 3)
  (check-golden "status-missing.json" (normalize v dir))
  (check-false (file-exists? (settings-path dir))))

(test-case "check-config reports a missing binary and is otherwise exit 3"
  (define dir (make-data-dir))
  (write-settings! dir 38889)
  (define-values (code v _tu) (parameterize ([current-well-known-binary-paths '()]
                                           [current-path-env ""])
                            (run-cli dir "check-config")))
  (check-equal? (list code (hash-ref v 'ok) (map (lambda (i) (hash-ref i 'code)) (hash-ref v 'issues)))
               (list 3 #f '("binary-not-found"))))

(test-case "check-config is exit 0 with an executable binary"
  (define dir (make-data-dir))
  (define bin (make-temporary-file "fake-rslsync-~a"))
  (write-settings! dir 38889 #:binary (path->string bin))
  (with-handlers ([exn:fail? void]) (file-or-directory-permissions bin #o755))
  (define-values (code v _tu) (parameterize ([current-well-known-binary-paths '()]
                                           [current-path-env ""])
                            (run-cli dir "check-config")))
  (check-equal? (list code (hash-ref v 'ok) (hash-ref v 'issues)) (list 0 #t '()))
  (check-golden "check-config-ok.json" (normalize v dir #f #f (path->string bin)))
  (check-false (hash-has-key? (hash-ref v 'settings) 'webuiPassword)))

(test-case "usage errors are exit 2 with a code"
  (define dir (make-data-dir))
  (define-values (code v _) (run-cli dir "no-such-command"))
  (check-equal? (list code (error-code v)) (list 2 "unknown-command"))
  (define-values (code2 v2 _text2) (run-cli dir "--timeout" "soon" "status"))
  (check-equal? (list code2 (error-code v2)) (list 2 "usage")))

(test-case "a live desktop lock refuses start/stop with the reason; reads still work"
  (define dir (make-data-dir))
  (write-settings! dir 38889)
  (acquire-lock! dir)
  (define me (getpid))
  (define-values (code v _tu) (parameterize ([current-well-known-binary-paths '()]
                                           [current-path-env ""])
                            (run-cli dir "start")))
  (check-equal? (list code (error-code v)) (list 1 "desktop-instance-running"))
  (check-golden "desktop-refusal.json" (normalize v dir #f me))
  (define-values (code2 _v2 _t2) (run-cli dir "stop"))
  (check-equal? code2 1)
  (define-values (code3 v3 _t3) (run-cli dir "status"))
  (check-equal? (list code3 (hash-ref v3 'phase) (hash-ref v3 'desktopInstance))
               (list 0 "stopped" #t))
  (release-lock! dir))

(test-case "folders and status read the running daemon; secrets never leave"
  (define dir (make-data-dir))
  (define mock
    (start-resilio-mock! #:login "syncpilot" #:password "pw"
                         #:routes
                         (list (cons "version" (cons 200 "{\"status\":200,\"value\":\"2.7.2.1375\"}"))
                               (cons "getsyncfolders"
                                     (cons 200
                                           (jsexpr->string
                                            (hasheq 'status 200
                                                    'folders
                                                    (list (hasheq 'secret "S1" 'readonlysecret "R1"
                                                                  'path "/home/u/Photos" 'type "ReadWrite" 'paused 0)
                                                          (hasheq 'secret "S2" 'path "/srv/m" 'type "ReadOnly"
                                                                  'ispaused "1" 'error "Permission denied")))))))))
  (define port (car mock))
  (write-settings! dir port)
  (define-values (code v _tf) (run-cli dir "folders"))
  (check-equal? (list code (hash-ref v 'ok)) (list 0 #t))
  (check-golden "folders.json" (normalize v dir port))
  (check-false (string-contains? (jsexpr->string v) "S1"))
  (define-values (code2 v2 _ts) (run-cli dir "status"))
  (check-golden "status-running.json" (normalize v2 dir port))
  (check-equal? (list code2 (hash-ref v2 'phase) (hash-ref v2 'version))
               (list 0 "running" "2.7.2.1375"))
  (define-values (code3 v3 _tm) (run-cli (make-data-dir) "status"))
  (check-equal? (list code3 (error-code v3)) (list 3 "settings-missing")))

(test-case "start (detached) → running → stop → stopped against the fake daemon"
  (unless unix?
    (displayln "skip: detached start needs setsid/nohup (Linux CI runs this)"))
  (when unix?
    (define dir (make-data-dir))
    (define port (free-port))
    (define fake (build-path dir "fake-rslsync"))
    (write-fake-rslsync! fake)
    (check-fake-rslsync-boots! fake)
    (write-settings! dir port #:binary (path->string fake))
    (define-values (code v _tu) (parameterize ([current-well-known-binary-paths '()]
                                             [current-path-env ""])
                              (run-cli dir "--timeout" "20" "start")))
    (check-equal? (list code (hash-ref v 'ok) (hash-ref v 'phase (lambda () (jsexpr->string v)))
                        (hash-ref v 'adopted (lambda () (jsexpr->string v))))
                 (list 0 #t "running" #f))
    (define-values (code2 v2 _ts2) (run-cli dir "status"))
    (check-equal? (list code2 (hash-ref v2 'phase (lambda () (jsexpr->string v2)))) (list 0 "running"))
    (define-values (code3 v3 _ta) (run-cli dir "start"))
    (check-equal? (list code3 (hash-ref v3 'adopted (lambda () (jsexpr->string v3)))) (list 0 #t))
    (define-values (code4 v4 _tst) (run-cli dir "stop"))
    (check-equal? (list code4 (hash-ref v4 'phase (lambda () (jsexpr->string v4)))) (list 0 "stopped"))
    (define-values (code5 v5 _ts3) (run-cli dir "status"))
    (check-equal? (list code5 (hash-ref v5 'phase (lambda () (jsexpr->string v5)))) (list 0 "stopped"))))

