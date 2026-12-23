#lang racket/base

;; Stand-in for rslsync's Web UI used by cli-test.rkt (Linux start/stop
;; path). Started exactly like the real daemon — `--nodaemon --config
;; <conf>` — it reads port/login/password from the conf's webui section
;; and speaks the verified protocol (see docs/api-verified.md):
;; basic auth everywhere, POST /gui/token.html issues token + session
;; cookie, GET /gui/?token=…&action=… runs the action. `shutdown` answers
;; and exits. Folder items carry the same keys the daemon reports,
;; including the credentials the CLI must strip.

(require json
         racket/cmdline
         racket/string
         racket/tcp
         "../syncpilot/httputil.rkt"
         (only-in "support.rkt" start-raw-server! read-http-request respond!
                  parse-query query-lookup header-lookup req*-headers req*-target))

(module+ main
;; Launched exactly like the real daemon: `--nodaemon --config <conf>`.
(define conf-box (box #f))
(void
 (command-line
  #:once-each [("--config") conf "path to the daemon configuration file"
               (set-box! conf-box conf)]
  #:once-any [("--nodaemon") "stay in the foreground" (void)]
  #:args () (void)))
(define conf-path (unbox conf-box))

(define conf (read-json (open-input-file (string->path conf-path))))
(define webui (hash-ref conf 'webui))
(define listen (hash-ref webui 'listen))
(define colon (for/or ([i (in-naturals)] [c (in-string listen)])
                (and (char=? c #\:) i)))
(define port (string->number (substring listen (add1 colon))))
(define expected-auth (basic-auth-value (hash-ref webui 'login) (hash-ref webui 'password)))

(define token-box (box "TOK-0"))
(define cookie-box (box "sess-0"))
(define token-count (box 0))

(define folders
  (list (hasheq 'secret "SECRET-ONE"
                'readonlysecret "RO-ONE"
                'path "/home/user/Photos"
                'type "ReadWrite"
                'paused 0
                'error #f)
        (hasheq 'secret "SECRET-TWO"
                'readonlysecret "RO-TWO"
                'path "/srv/music"
                'type "ReadOnly"
                'paused 1
                'error "Permission denied")))

(define (handler cin cout)
  (define request (read-http-request cin))
  (cond
    [(not (equal? (header-lookup (req*-headers request) "authorization") expected-auth))
     (respond! cout 401 "")]
    [else
     (define target (req*-target request))
     (define q (index-of-char target #\?))
     (define path (if q (substring target 0 q) target))
     (cond
       [(string=? path "/gui/token.html")
        (set-box! token-count (add1 (unbox token-count)))
        (set-box! token-box (format "TOK-~a" (unbox token-count)))
        (set-box! cookie-box (format "sess-~a" (unbox token-count)))
        (respond! cout 200
                  (format "<html><div id='token'>~a</div></html>" (unbox token-box))
                  #:set-cookie (format "id=~a; Path=/" (unbox cookie-box)))]
       [(string=? path "/gui/")
        (define params (parse-query target))
        (define token (query-lookup params "token"))
        (cond
          ;; probe-port knocks with a bare GET /gui/ (no token): 2xx means
          ;; the daemon is up and the credentials are ours.
          [(not token) (respond! cout 200 "{}")]
          [(and (string? token) (string=? token (unbox token-box)))
           (define action (query-lookup params "action"))
           (case action
             [("version") (respond! cout 200 "{\"status\":200,\"value\":\"2.7.2.1375\"}")]
             [("getsyncfolders")
              (respond! cout 200
                        (jsexpr->string (hasheq 'folders folders 'status 200)))]
             [("shutdown")
              (respond! cout 200 "{\"status\":200,\"value\":null}")
              (sleep 0.2)
              (exit 0)]
             [else (respond! cout 404 "{\"error\":\"unknown action\",\"status\":404}")])]
          [else (respond! cout 400 "invalid request")])]
       [else (respond! cout 404 "not found")])]))

(define (index-of-char s c)
  (for/or ([x (in-string s)] [i (in-naturals)])
    (and (char=? x c) i)))

;; Listen on the port the conf names (start-raw-server! picks a free
;; port, which the CLI would never find).
(define host (substring listen 0 colon))
(define listener (tcp-listen port 16 #f host))
(let loop ()
  (define-values (cin cout) (tcp-accept listener))
  (thread (lambda ()
            (with-handlers ([exn:fail? void])
              (handler cin cout)
              (close-input-port cin)
              (close-output-port cout))))
  (loop)))
