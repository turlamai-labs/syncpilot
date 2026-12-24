#lang racket/base

;; Updater tests: platform mapping, manifest URL construction, download
;; progress accounting, the sticky rollout bucket, and the full offline
;; trust chain — craft a manifest, sign it with a throwaway Ed25519 key,
;; verify it, and select updates the same way the live checker does.
;; (fetch-update-manifest itself only accepts HTTPS, so the network half is
;; exercised in production; everything it does with the bytes is tested here.)

(require crypto
         crypto/all
         rackunit
         net/base64
         (except-in rivet/distribution
                    platform-symbol
                    architecture-symbol
                    installer-extension)
         racket/file
         racket/list
         racket/path
         racket/tcp
         "../syncpilot/settings.rkt"
         "../syncpilot/updater.rkt"
         "../syncpilot/version.rkt")

(use-all-factories!)

;; The commit seam the backend binds to manager-update-settings!: a box
;; standing in for the manager's settings cell.
(define (make-cell [initial (default-settings)])
  (define cell (box initial))
  (cons cell (lambda (s) (set-box! cell s))))

(test-case "platform symbols match rivet release manifests"
  ;; SyncPilot is Linux-only: the updater always manages the Linux
  ;; artifact, on any host the domain-core tests happen to run on.
  (check-equal? (platform-symbol) 'linux)
  (check-not-false (memq (architecture-symbol) '(arm64 x64))))

(test-case "installer extension follows platform"
  (check-equal? (installer-extension) ".tar.gz"))

(test-case "manifest url joins base and canonical feed name"
  (check-equal? (manifest-url (default-settings))
                "https://dl.jrtx.site/turlamai-labs/syncpilot/releases/latest/download/update-manifest.json")
  (check-equal? github-update-base-url
                "https://github.com/turlamai-labs/syncpilot/releases/latest/download")
  ;; The manifest is read from the edge and the artifact from the same host;
  ;; the signed size and SHA-256 are untouched by the rewrite.
  (check-equal? (artifact-url-on
                 edge-release-base
                 "https://github.com/turlamai-labs/syncpilot/releases/download/v9.9.9/syncpilot-9.9.9-linux-amd64.deb")
                "https://dl.jrtx.site/turlamai-labs/syncpilot/releases/download/v9.9.9/syncpilot-9.9.9-linux-amd64.deb")
  (check-equal? (artifact-url-on
                 github-release-base
                 "https://github.com/turlamai-labs/syncpilot/releases/download/v9.9.9/syncpilot-9.9.9-linux-amd64.deb")
                "https://github.com/turlamai-labs/syncpilot/releases/download/v9.9.9/syncpilot-9.9.9-linux-amd64.deb")
  (check-equal? (artifact-url-on edge-release-base "https://example.com/other.deb")
                "https://example.com/other.deb")
  (check-equal?
   (manifest-url (struct-copy app-settings (default-settings)
                              [update-base-url "https://dl.example/sp/"]))
   "https://dl.example/sp/update-manifest.json")
  (check-equal?
   (manifest-url (struct-copy app-settings (default-settings)
                              [update-base-url "https://dl.example/sp"]))
   "https://dl.example/sp/update-manifest.json")
  ;; an empty override falls back to the embedded default
  (check-equal?
   (manifest-url (struct-copy app-settings (default-settings)
                              [update-base-url ""]))
   (string-append default-update-base-url "/update-manifest.json")))

(test-case "signed manifest verifies and selects updates"
  ;; throwaway keypair: same DER formats the release pipeline uses
  (define priv (generate-private-key 'eddsa '((curve ed25519))))
  (define priv-der (pk-key->datum priv 'OneAsymmetricKey))
  ;; derive the public half through the library: the rkt-private datum
  ;; element order differs between generated and DER-imported keys
  (define pub (datum->pk-key (pk-key->datum priv 'rkt-public) 'rkt-public))
  (define pub-der (pk-key->datum pub 'SubjectPublicKeyInfo))

  (define tmp (make-temporary-file "syncpilot-updater-~a" 'directory))
  (define priv-path (build-path tmp "priv.der"))
  (define manifest-path (build-path tmp "update-manifest.json"))
  (call-with-output-file priv-path
    (lambda (o) (write-bytes priv-der o)) #:exists 'truncate/replace)

  (define artifact
    (update-artifact 'linux 'x64
                     "https://example.com/syncpilot/SyncPilot-9.9.9.tar.gz"
                     "0000000000000000000000000000000000000000000000000000000000000000"
                     123456789 'targz '() #f))
  (define manifest
    (update-manifest app-identifier "9.9.9" 99 'stable
                     "2026-10-09T09:00:00Z" "0.0.0" "0.5.1" #t 100
                     (list artifact)))
  (call-with-output-file manifest-path
    (lambda (o) (write-signed-manifest manifest
                                       (read-ed25519-private-key priv-path)
                                       "test-key" o)
      (newline o)))

  ;; tamper check first: a modified payload must fail verification
  (define signed-bytes (file->bytes manifest-path))
  (define tampered
    (bytes-append
     (subbytes signed-bytes 0 40)
     #"9"
     (subbytes signed-bytes 41)))
  (check-exn exn:fail?
             (lambda ()
               (verify-signed-manifest (open-input-bytes tampered)
                                       (datum->pk-key pub-der 'SubjectPublicKeyInfo)
                                       #:key-id "test-key")))

  (define verified
    (verify-signed-manifest (open-input-bytes signed-bytes)
                            (datum->pk-key pub-der 'SubjectPublicKeyInfo)
                            #:key-id "test-key"))
  (check-equal? (update-manifest-version verified) "9.9.9")

  ;; selection policy: newer version for this app/channel/platform wins
  (define config
    (updater-config app-identifier "0.6.0" 'stable 'linux 'x64
                    (datum->pk-key pub-der 'SubjectPublicKeyInfo)
                    "test-key" 42 800000000 #f))
  (check-true (update-candidate? (select-update config verified)))
  ;; same version: nothing to do
  (check-false (select-update config
                              (struct-copy update-manifest verified
                                           [version "0.6.0"])))
  ;; older version: nothing to do
  (check-false (select-update config
                              (struct-copy update-manifest verified
                                           [version "0.5.1"])))
  ;; other channel is invisible
  (check-false (select-update config
                              (struct-copy update-manifest verified
                                           [channel 'beta])))
  ;; rollout: bucket 42 is excluded when rollout is 42 (bucket >= rollout)
  (check-false (select-update config
                              (struct-copy update-manifest verified
                                           [rollout 42])))
  (check-true (update-candidate?
               (select-update config
                              (struct-copy update-manifest verified
                                           [rollout 43]))))
  ;; other application identity must fail loudly
  (check-exn exn:fail?
             (lambda ()
               (select-update config
                              (struct-copy update-manifest verified
                                           [application-id "com.other.app"]))))

  ;; the destination filename carries the version and the platform installer
  (check-equal?
   (destination-path tmp (update-candidate verified artifact))
   (build-path tmp "updates"
               (string-append "SyncPilot-9.9.9" (installer-extension))))

  (delete-directory/files tmp))

(test-case "embedded public key decodes"
  ;; the shipped key must stay a valid SubjectPublicKeyInfo DER blob
  (check-true
   (pk-key? (datum->pk-key (base64-string->bytes update-public-key-b64)
                           'SubjectPublicKeyInfo))))

(test-case "rollout bucket is sticky and persisted"
  (define cell+commit! (make-cell))
  (define first-bucket
    (rollout-bucket (unbox (car cell+commit!)) (cdr cell+commit!)))
  (check-true (and (exact-integer? first-bucket) (<= 0 first-bucket 99)))
  (check-equal? (app-settings-rollout-bucket (unbox (car cell+commit!)))
                first-bucket
                "the assigned bucket is written back")
  ;; a later check reads the stored bucket: staged rollouts stay sticky
  (check-equal?
   (rollout-bucket (unbox (car cell+commit!)) (cdr cell+commit!))
   first-bucket))

(test-case "artifact verification enforces signed size and hash"
  (define tmp (make-temporary-file "syncpilot-verify-~a" 'directory))
  (define file-path (build-path tmp "installer.tar.gz"))
  (define payload #"syncpilot-installer-bytes")
  (call-with-output-file file-path
    (lambda (o) (write-bytes payload o)) #:exists 'truncate/replace)
  (define (candidate-for sha size)
    ;; the manifest half is not consulted by verification
    (update-candidate #f
                      (update-artifact 'linux 'x64
                                       "https://example.com/x.tar.gz"
                                       sha size 'targz '() #f)))
  (define good
    (candidate-for (sha256-file/hex file-path) (bytes-length payload)))
  (check-equal? (verify-update-artifact! good file-path) file-path)
  (check-exn exn:fail?
             (lambda ()
               (verify-update-artifact!
                (candidate-for (sha256-file/hex file-path)
                               (add1 (bytes-length payload)))
                file-path))
             "size must match the signed manifest")
  (call-with-output-file file-path
    (lambda (o) (write-bytes #"tampered" o)) #:exists 'truncate/replace)
  (check-exn exn:fail?
             (lambda () (verify-update-artifact! good file-path))
             "hash must match the signed manifest"))

(test-case "check error path reports through the state box"
  ;; a settings file whose override is not HTTPS: fetch-update-manifest
  ;; rejects the URL before any network I/O, and perform-check! must fold
  ;; the raise into a structured error result instead of propagating
  (reset-update-state!)
  (define cell+commit!
    (make-cell (struct-copy app-settings (default-settings)
                            [update-base-url "http://localhost:1/sp"])))
  (define result
    (perform-check! (unbox (car cell+commit!)) (cdr cell+commit!)))
  (check-equal? (hash-ref result 'status) "error")
  (check-equal? (hash-ref (update-state-snapshot) 'phase) "error"))

(test-case "identity constants agree with the manifest the pipeline signs"
  (check-equal? app-identifier "site.jrtx.syncpilot")
  (check-equal? app-channel 'stable)
  (check-not-false (regexp-match? #px"^[0-9]+\\.[0-9]+\\.[0-9]+$" app-version)))

(test-case "artifact download follows HTTP redirects"
  ;; syncpilot#1: GitHub release asset URLs answer with a 302 to their CDN;
  ;; the hand-rolled downloader saved the empty redirect body and failed the
  ;; signed size/SHA-256 check. rivet's download-update follows redirects
  ;; itself (rivet#153's built-in budget); a loopback server that 302s onto
  ;; the real artifact reproduces that shape end to end (plain HTTP is fine
  ;; — download-update only refuses nothing net/url accepts).
  (reset-update-state!)
  (define tmp (make-temporary-file "syncpilot-redirect-~a" 'directory))
  (define payload (make-bytes 90000 5))
  (define payload-path (build-path tmp "syncpilot-0.7.0-linux-x64.tar.gz"))
  (call-with-output-file payload-path
    (lambda (o) (write-bytes payload o)) #:exists 'truncate/replace)

  ;; claim an ephemeral-ish port by trial binding
  (define-values (listener port)
    (let loop ([candidate-port 24610])
      (with-handlers ([exn:fail:network? (lambda (_) (loop (add1 candidate-port)))])
        (define l (tcp-listen candidate-port 4 #t))
        (values l candidate-port))))

  ;; one server thread, two sequential connections: /redirect 302s onto
  ;; /artifact, which serves the payload bytes
  (define server
    (thread
     (lambda ()
       (let accept-loop ()
         (define-values (in out) (tcp-accept listener))
         (with-handlers ([exn:fail? void])
           (define request-line
             (let read-head ([first #f])
               (define line (read-line in 'return-linefeed))
               (cond
                 [(eof-object? line) (or first "GET / HTTP/1.1")]
                 [(string=? line "") (or first "GET / HTTP/1.1")]
                 [else (read-head (or first line))])))
           (cond
             [(regexp-match? #rx"^GET /redirect" request-line)
              (fprintf out
                       "HTTP/1.0 302 Found\r\nLocation: http://127.0.0.1:~a/artifact\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
                       port)]
             [else
              (fprintf out
                       "HTTP/1.0 200 OK\r\nContent-Length: ~a\r\nConnection: close\r\n\r\n"
                       (bytes-length payload))
              (write-bytes payload out)])
           (flush-output out)
           (close-input-port in)
           (close-output-port out))
         (accept-loop)))))

  (define candidate
    (update-candidate #f
                      (update-artifact 'linux 'x64
                                       (format "http://127.0.0.1:~a/redirect" port)
                                       (sha256-file/hex payload-path)
                                       (bytes-length payload)
                                       'targz '() #f)))
  (define config
    (updater-config app-identifier "0.6.0" 'stable 'linux 'x64
                    (datum->pk-key
                     (base64-string->bytes update-public-key-b64)
                     'SubjectPublicKeyInfo)
                    "test-key" 0
                    (* 4 (bytes-length payload)) #f))
  (define destination (build-path tmp "updates" "SyncPilot-0.7.0.tar.gz"))
  (check-equal? (download-with-progress! config candidate destination)
                destination)
  (check-equal? (file->bytes destination) payload)
  (check-equal? (hash-ref (update-state-snapshot) 'percent) 100)

  (kill-thread server)
  (tcp-close listener)
  (delete-directory/files tmp))
