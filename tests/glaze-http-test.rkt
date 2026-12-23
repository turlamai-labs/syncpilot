#lang racket/base
;; Exercise actual Glaze settings and status routes without starting rslsync.
(require rackunit json net/http-client racket/file racket/port racket/string
         glaze/server "../host/main.rkt" "../app/runtime.rkt"
         "../racket/syncpilot/settings.rkt")
(module+ test
  (define root (make-temporary-file "syncpilot-http-~a" 'directory))
  (define cust (make-custodian))
  (define token "syncpilot-local-test-token")
  (define initial
    (struct-copy app-settings (default-settings)
                 [autostart-daemon #f] [restart-on-crash #f]
                 [webui-password "fixture-only-password"]))
  (define (start)
    (let loop ([attempt 0])
      (with-handlers ([exn:fail:network?
                       (lambda (e) (if (< attempt 40) (loop (add1 attempt)) (raise e)))])
        (start-server #:port (+ 20000 (random 45000)) #:public-dir root
                      #:api api #:events bus #:api-token token))))
  (dynamic-wind
    void
    (lambda ()
      (persist-settings! root initial)
      (parameterize ([current-data-dir root] [current-custodian cust])
        (define-values (port shutdown) (start))
        (define (call method path [data #f] #:authorized? [authorized? #t])
          (define headers
            (append (if authorized? (list (string-append "X-Glaze-Token: " token)) '())
                    (if data '("Content-Type: application/json") '())))
          (define-values (status _headers in)
            (if data
                (http-sendrecv "127.0.0.1" path #:port port #:method method
                               #:headers headers #:data (jsexpr->string data))
                (http-sendrecv "127.0.0.1" path #:port port #:method method #:headers headers)))
          (values (bytes->string/utf-8 status)
                  (dynamic-wind void (lambda () (port->string in)) (lambda () (close-input-port in)))))
        (define (ok? status) (string-contains? status " 200 "))
        (define (post path [data (hasheq)])
          (define-values (status body) (call "POST" path data))
          (check-true (ok? status) status)
          (check-false (string-contains? body "fixture-only-password"))
          (string->jsexpr body))
        (define fields
          (hasheq 'rslsyncPath "" 'webuiPort 38890 'webuiLogin "fixture-user"
                  'deviceName "Fixture device" 'autostart #f 'restartOnCrash #f
                  'keepDaemonOnExit #t 'closeToTray #t 'language "en"))
        (dynamic-wind
          void
          (lambda ()
            (define-values (client-status client) (call "GET" "/glaze/api.js" #:authorized? #f))
            (check-true (ok? client-status))
            (for ([name '("settingsGet" "settingsSave" "daemonStart" "daemonStop" "daemonRestart")])
              (check-true (string-contains? client name)))
            (define-values (denied _) (call "POST" "/api/settings/save" fields #:authorized? #f))
            (check-false (ok? denied))
            (check-false (unbox runtime))
            (define settings (post "/api/settings/get"))
            (check-true (hash-ref settings 'hasPassword))
            (check-false (hash-ref settings 'autostart))
            (check-equal? (hash-ref (post "/api/daemon/status") 'phase) "stopped")
            (define saved (post "/api/settings/save" fields))
            (check-equal? (hash-ref saved 'deviceName) "Fixture device")
            (check-equal? (hash-ref saved 'webuiPort) 38890)
            (check-equal? (app-settings-webui-password (load-settings root)) "fixture-only-password")
            (check-equal? (app-settings-language (load-settings root)) "en")
            (define-values (bad _bad)
              (call "POST" "/api/settings/save" (hash-set fields 'webuiPort "invalid")))
            (check-false (ok? bad))
            (check-equal? (post "/api/settings/get") saved)
            (check-equal? (hash-ref (post "/api/daemon/status") 'phase) "stopped"))
          shutdown)))
    (lambda ()
      (custodian-shutdown-all cust)
      (set-box! runtime #f)
      (delete-directory/files root))))
