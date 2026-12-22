#lang racket/base

;; Instance lock: the desktop app and the CLI share one data directory
;; (~/.local/share/site.jrtx.syncpilot), so they also share one write
;; mutex. The lock is a directory `<data-dir>/syncpilot.lock/` — `mkdir`
;; is atomic on every filesystem SyncPilot runs on — holding a `pid` file.
;; A lock whose pid is no longer alive is stale and may be taken over.
;;
;; Readers (status, folders) never take the lock; writers (daemon start /
;; stop, settings) must hold it, so a CLI write refuses with the reason
;; "desktop instance running (pid N)" instead of racing the app.

(require racket/file
         racket/format
         racket/path
         racket/string
         racket/os)

(provide (struct-out exn:fail:instance-lock)
         lock-dir
         lock-holder
         acquire-lock!
         release-lock!
         current-pid-alive?
         current-lock-dir-name)

(struct exn:fail:instance-lock exn:fail (pid)
  #:transparent)

;; Parameterized so the lock can sit in a temp dir during tests.
(define current-lock-dir-name (make-parameter "syncpilot.lock"))

;; Linux-only product: /proc is the liveness source. Elsewhere the answer
;; is "unknown", which the caller treats as alive (never break open a lock
;; we cannot prove stale).
(define (default-pid-alive? pid)
  (if (eq? (system-type 'os) 'unix)
      (directory-exists? (build-path "/proc" (~a pid)))
      #t))

(define current-pid-alive? (make-parameter default-pid-alive?))

(define (lock-dir data-dir)
  (build-path data-dir (current-lock-dir-name)))

(define (pid-path data-dir)
  (build-path (lock-dir data-dir) "pid"))

;; -> (or/c #f exact-positive-integer?)
;; #f when nobody holds the lock; the holder pid otherwise (stale locks
;; are removed on the way, so the answer reflects who is really running).
(define (lock-holder data-dir)
  (define dir (lock-dir data-dir))
  (cond
    [(not (directory-exists? dir)) #f]
    [else
     (define pid
       (with-handlers ([exn:fail? (lambda (_) #f)])
         (string->number (string-trim (file->string (pid-path data-dir))))))
     (cond
       [(and (exact-positive-integer? pid) ((current-pid-alive?) pid)) pid]
       [else
        ;; stale (holder exited without releasing) or unreadable: take it
        ;; over so one crashed app never blocks every later start.
        (with-handlers ([exn:fail:filesystem? (lambda (_) #f)])
          (delete-directory/files dir))
        #f])]))

;; Take the lock for this process. Raises exn:fail:instance-lock naming
;; the current holder when the lock is live. Returns the lock directory.
(define (acquire-lock! data-dir)
  (make-directory* data-dir)
  (define dir (lock-dir data-dir))
  (define held (lock-holder data-dir))
  (when held (refuse! held))
  (with-handlers ([exn:fail:filesystem?
                   (lambda (_)
                     ;; lost the mkdir race: someone took it between the
                     ;; check and the mkdir — report that holder.
                     (refuse! (or (lock-holder data-dir) (getpid))))])
    (make-directory dir))
  (with-handlers ([exn:fail:filesystem? void])
    (display-to-file (~a (getpid)) (pid-path data-dir) #:exists 'truncate))
  dir)

(define (refuse! pid)
  (raise (exn:fail:instance-lock
          (~a "another SyncPilot instance (pid " pid ") is using this data directory")
          (current-continuation-marks)
          pid)))

;; Release only when this process still holds the lock.
(define (release-lock! data-dir)
  (with-handlers ([exn:fail:filesystem? void])
    (define pid
      (with-handlers ([exn:fail? (lambda (_) #f)])
        (string->number (string-trim (file->string (pid-path data-dir))))))
    (when (equal? pid (getpid))
      (delete-directory/files (lock-dir data-dir))))
  (void))
