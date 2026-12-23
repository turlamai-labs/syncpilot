#lang racket/base
;; Initial daemon-management carrier. No credentials cross this API.
(require glaze/app glaze/api glaze/api-macros glaze/types glaze/events
         racket/runtime-path "../app/runtime.rkt")
(provide api bus)
(define bus (make-event-bus))
(define lock (make-semaphore 1))
(define (notify _status)
  ;; Consumers pull the explicit redacted JSON status after notification.
  (bus-broadcast! bus 'daemon-changed (hasheq 'changed #t)))
(define (with-runtime thunk)
  (call-with-semaphore lock
    (lambda ()
      (runtime-initialize! notify)
      (thunk))))
(define-api-routes api
  [(POST "api/health" #:returns GValue)
   (health) (hasheq 'ok #t 'carrier "glaze")]
  [(POST "api/settings/get" #:returns GValue)
   (getSettings) (with-runtime domain:get-settings-json)]
  [(POST "api/settings/save" #:returns GValue)
   (saveSettings [rslsyncPath GString] [webuiPort GInt64] [webuiLogin GString]
                 [deviceName GString] [autostart GBool] [restartOnCrash GBool]
                 [keepDaemonOnExit GBool] [closeToTray GBool] [language GString])
   (with-runtime
    (lambda ()
      (domain:save-settings-json rslsyncPath webuiPort webuiLogin deviceName
                                 autostart restartOnCrash keepDaemonOnExit closeToTray language)))]
  [(POST "api/daemon/status" #:returns GValue)
   (status) (with-runtime domain:daemon-status-json)]
  [(POST "api/daemon/start" #:returns GValue)
   (startDaemon)
   (with-runtime (lambda () (runtime-start!) (domain:daemon-status-json)))]
  [(POST "api/daemon/stop" #:returns GValue)
   (stopDaemon)
   (with-runtime (lambda () (runtime-stop!) (domain:daemon-status-json)))]
  [(POST "api/daemon/restart" #:returns GValue)
   (restartDaemon)
   (with-runtime (lambda () (runtime-restart!) (domain:daemon-status-json)))])
(define-runtime-path public-dir "web")
(module+ main
  (define-values (_kind stop)
    (run-app #:public-dir public-dir #:api api #:events bus
             #:transport 'native #:app-id "syncpilot" #:title "SyncPilot"
             #:width 1100 #:height 760))
  (dynamic-wind void stop
    (lambda () (with-handlers ([exn:fail? void])
                 (runtime-autostop!)))))
