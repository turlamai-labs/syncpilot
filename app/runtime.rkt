#lang racket/base
(require racket/string
         "../racket/syncpilot/instance-lock.rkt"
         "../racket/syncpilot/manager.rkt"
         "../racket/syncpilot/proxy.rkt"
         "../racket/syncpilot/settings.rkt")
(provide current-data-dir require-runtime runtime domain:daemon-status-json
         domain:get-settings-json domain:save-settings-json save-settings-fields!
         runtime-initialize! runtime-start! runtime-stop! runtime-restart!
         runtime-autostop! runtime-shutdown!)
(define current-data-dir (make-parameter #f))

(define runtime
  (box #f)) ; (cons manager proxy-handle) once init ran

;; The desktop app holds the data directory's instance lock for its whole
;; life (held-lock-dir = the data dir, #f when not held); the CLI's write commands see it and refuse instead of racing the
;; app (see racket/syncpilot/instance-lock.rkt).
(define held-lock-dir (box #f))

(define (require-runtime who)
  (or (unbox runtime)
      (error who "backend is not initialized; call init first")))


;; Stage a replacement listener before releasing the current one. A failed
;; bind leaves the original proxy intact.
(define (ensure-proxy-port! proxy config)
  (if (= (proxy-handle-port proxy) (proxy-config-daemon-port config))
      (start-proxy! config #:exclude-port (proxy-config-daemon-port config))
      proxy))

(define (trim-or-empty v)
  (string-trim (if (string? v) v "")))


(define (runtime-initialize! notify)
  (unless (unbox runtime)
    (define dir (or (current-data-dir) (default-data-dir)))
    ;; Take the instance lock first: a second desktop instance must stop
    ;; here rather than fight the running one over rslsync.conf.
    (acquire-lock! dir)
    (set-box! held-lock-dir dir)
    (define settings (load-settings dir))
    (define mgr (make-manager dir settings))
    ;; The notify callback runs on manager threads; it inherits the request
    ;; thread's event emitter, so State + Event both stay observable.
    (set-manager-notify! mgr notify)
    ;; Proxy for the official Web UI (auth injected, ephemeral port).
    (define proxy
      (start-proxy!
       (proxy-config (app-settings-webui-port settings)
                     (app-settings-webui-login settings)
                     (app-settings-webui-password settings))
       ;; the daemon binds this port later; the proxy must never take it
       #:exclude-port (app-settings-webui-port settings)))
    (set-box! runtime (cons mgr proxy))
    (notify (manager-status mgr))
    (start-supervisor! mgr)
    (when (app-settings-autostart-daemon settings)
      ;; Bring the daemon up in the background: init must return quickly
      ;; (the boot page follows up via get-handoff / daemon-changed).
      (thread
       (lambda ()
         (with-handlers ([exn:fail? void])
           (ensure-running! mgr))))))
  (void))


(define (domain:daemon-status-json)
  (define s (manager-status (car (require-runtime 'daemon-status-json))))
  (hasheq 'phase (symbol->string (daemon-status-phase s))
          'pid (or (daemon-status-pid s) 'null)
          'uptimeSecs (or (daemon-status-uptime-secs s) 'null)
          'binary (or (daemon-status-binary s) 'null)
          'error (or (daemon-status-error s) 'null)
          'autostart (daemon-status-autostart s)))


(define (domain:get-settings-json)
  (define s (manager-settings (car (require-runtime 'get-settings-json))))
  (hasheq 'rslsyncPath (app-settings-rslsync-path s)
          'webuiPort (app-settings-webui-port s)
          'webuiLogin (app-settings-webui-login s)
          'hasPassword (not (string=? (app-settings-webui-password s) ""))
          'deviceName (app-settings-device-name s)
          'autostart (app-settings-autostart-daemon s)
          'restartOnCrash (app-settings-restart-on-crash s)
          'keepDaemonOnExit (app-settings-keep-daemon-on-exit s)
          'closeToTray (app-settings-close-to-tray s)
          'language (app-settings-language s)
          'settingsVersion (app-settings-settings-version s)))


(define (save-settings-fields! field)
  (define rt (require-runtime 'save-settings))
  (define mgr (car rt))
  (define proxy (cdr rt))
  (define current (manager-settings mgr))
  (define port (validate-port! 'save-settings (field 'webui-port)))
  (define updated
    (struct-copy app-settings current
                 [rslsync-path (trim-or-empty (field 'rslsync-path))]
                 [webui-port port]
                 [webui-login (trim-or-empty (field 'webui-login))]
                 [device-name (trim-or-empty (field 'device-name))]
                 [autostart-daemon (field 'autostart)]
                 [restart-on-crash (field 'restart-on-crash)]
                 [keep-daemon-on-exit (field 'keep-daemon-on-exit)]
                 [close-to-tray (field 'close-to-tray)]
                 [language (validate-language!
                            'save-settings
                            (field 'language))]))
  ;; Persist via the manager (single source of truth), then keep the
  ;; auth-injecting proxy in sync with the new credentials/port.
  (define config
    (proxy-config (app-settings-webui-port updated)
                  (app-settings-webui-login updated)
                  (app-settings-webui-password updated)))
  (define new-proxy (ensure-proxy-port! proxy config))
  (with-handlers ([exn:fail?
                   (lambda (e)
                     (unless (eq? proxy new-proxy) (stop-proxy! new-proxy))
                     (raise e))])
    (manager-update-settings! mgr updated))
  (set-proxy-config! new-proxy config)
  (set-box! runtime (cons mgr new-proxy))
  (unless (eq? proxy new-proxy) (stop-proxy! proxy))
  updated)


(define (domain:save-settings-json path port login device autostart restart keep tray language)
  (define fields
    (hasheq 'rslsync-path path 'webui-port port 'webui-login login
            'device-name device 'autostart autostart 'restart-on-crash restart
            'keep-daemon-on-exit keep 'close-to-tray tray 'language language))
  (save-settings-fields! (lambda (key) (hash-ref fields key)))
  (domain:get-settings-json))


(define (runtime-start!) (ensure-running! (car (require-runtime 'daemon-start))))
(define (runtime-stop!) (stop! (car (require-runtime 'daemon-stop))))
(define (runtime-restart!) (restart! (car (require-runtime 'daemon-restart))))
(define (runtime-autostop!)
  (when (unbox runtime)
    (define mgr (car (require-runtime 'daemon-autostop)))
    (unless (app-settings-keep-daemon-on-exit (manager-settings mgr)) (stop! mgr))))

;; Orderly exit path: release the instance lock so the CLI can write again.
;; A crash leaves the lock behind; the holder pid check makes it stale.
(define (runtime-shutdown!)
  (define dir (unbox held-lock-dir))
  (when dir
    (with-handlers ([exn:fail? void]) (release-lock! dir))
    (set-box! held-lock-dir #f)))
