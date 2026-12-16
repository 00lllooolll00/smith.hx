(require "helix/static.scm")
(require (prefix-in helix. "helix/commands.scm"))
(require (prefix-in helix.editor. "helix/editor.scm"))
(require (prefix-in helix.misc. "helix/misc.scm"))
(require (prefix-in keymaps. "helix/keymaps.scm"))
(require "steel/result")
(require-builtin steel/filesystem)
(require-builtin steel/process)
(require-builtin steel/time)

(provide smith-root
         smith-registry-path
         smith-registry
         smith-lock-path
         smith-lock
         smith-restore
         smith-init
         smith-self-update
         smith-ensure
         smith-plugin
         smith-configure!
         smith-prune
         smith-list
         smith-profile
         smith-install
         smith-update
         smith-remove
         smith-enable
         smith-disable
         smith-load
         smith-load-all
         smith-activate!
         smith-loaded?
         smith-load-time
         smith-lazy-invoke!)

(define (smith-path-join . parts)
  (cond
    [(null? parts) ""]
    [(null? (cdr parts)) (car parts)]
    [else
     (let ([left (trim-end-matches (car parts) "/")]
           [right (trim-start-matches (apply smith-path-join (cdr parts)) "/")])
       (string-append left (path-separator) right))]))

(define (smith-config-root)
  (parent-name (get-init-scm-path)))

;;@doc
;; Directory where this manager keeps its registry and command logs.
(define (smith-root)
  (smith-path-join (smith-config-root) "steel" "plugins"))

;;@doc
;; File where the plugin manager stores installed plugin metadata.
(define (smith-registry-path)
  (smith-path-join (smith-root) "registry.scm"))

(define (smith-lock-path)
  (smith-path-join (smith-root) "smith-lock.scm"))

;; Forge installs packages below Steel's cogs directory.
(define (smith-forge-root)
  (smith-path-join (steel-home-location) "cogs"))

(define *smith-source*
  "https://github.com/00lllooolll00/smith.hx.git")

(define *smith-module-path*
  "smith.hx/smith.scm")

(define (smith-ensure-root!)
  (unless (path-exists? (smith-root))
    (create-directory! (smith-root))))

(define (smith-file->string path)
  (let ([port (open-input-file path)])
    (let ([contents (read-port-to-string port)])
      (close-port port)
      contents)))

(define (smith-make-plugin name source entry branch enabled?)
  (list name source entry branch enabled?))

(define (smith-plugin-name plugin) (list-ref plugin 0))
(define (smith-plugin-source plugin) (list-ref plugin 1))
(define (smith-plugin-entry plugin) (list-ref plugin 2))
(define (smith-plugin-branch plugin) (list-ref plugin 3))
(define (smith-plugin-enabled? plugin) (list-ref plugin 4))

(define (smith-plugin-path name)
  (smith-path-join (smith-forge-root) name))

;; In-memory cache of registry.scm to avoid repeated disk reads during startup.
(define *smith-registry-cache* #false)

;; Names declared by smith-ensure / smith-plugin during the current init.scm evaluation.
;; The registry remains the durable record of packages managed by this module.
(define *smith-declared-plugin-names* '())

;; Map of plugin-name -> load duration in milliseconds for plugins loaded in this session.
(define *smith-loaded-plugins* (hash))

;; Map of plugin-name -> declaration metadata hash:
;;   'mode        -> 'eager | 'lazy | 'defer | 'disabled
;;   'config      -> list of quoted configuration forms
;;   'configured? -> boolean
;;   'cmds        -> list of lazy command name strings
;;   'events      -> list of lazy Helix hook event symbols
;;   'defer-ms    -> non-negative integer or #false
;;   'enabled?    -> boolean
(define *smith-plugin-meta* (hash))

;; List of (plugin-name . delay-ms) entries waiting to be scheduled by smith-init.
(define *smith-deferred-queue* '())

;; Whether the global bridge for lazy command stubs has been required.
(define *smith-lazy-bridge-ready* #false)

;; Set-like hash of already-registered lazy stub command names.
(define *smith-registered-stubs* (hash))

;; Set-like hash of already-registered "plugin-name:event" hooks.
(define *smith-registered-events* (hash))

(define (smith-declare-plugin! name)
  (unless (member name *smith-declared-plugin-names*)
    (set! *smith-declared-plugin-names* (cons name *smith-declared-plugin-names*))))

;;@doc
;; Return the raw plugin registry as a list. Pass #true to bypass the in-memory cache.
(define (smith-registry [refresh? #false])
  (if (and (not refresh?) (list? *smith-registry-cache*))
      *smith-registry-cache*
      (let* ([registry (smith-registry-path)]
             [plugins (if (path-exists? registry)
                          (let ([port (open-input-file registry)])
                            (let ([parsed (read port)])
                              (close-port port)
                              (if (list? parsed) parsed '())))
                          '())])
        (set! *smith-registry-cache* plugins)
        plugins)))

(define (smith-save-registry! plugins)
  (smith-ensure-root!)
  (let ([port (open-output-file (smith-registry-path) #:exists 'truncate)])
    (write plugins port)
    (display "\n" port)
    (close-port port))
  (set! *smith-registry-cache* plugins))

(define (smith-remove-spec name plugins)
  (cond
    [(null? plugins) '()]
    [(equal? name (smith-plugin-name (car plugins))) (smith-remove-spec name (cdr plugins))]
    [else (cons (car plugins) (smith-remove-spec name (cdr plugins)))]))

(define (smith-upsert-spec plugin plugins)
  (cons plugin (smith-remove-spec (smith-plugin-name plugin) plugins)))

(define (smith-find-spec name plugins)
  (cond
    [(null? plugins) #false]
    [(equal? name (smith-plugin-name (car plugins))) (car plugins)]
    [else (smith-find-spec name (cdr plugins))]))

(define (smith-find-spec-by-source source plugins)
  (cond
    [(null? plugins) #false]
    [(equal? source (smith-plugin-source (car plugins))) (car plugins)]
    [else (smith-find-spec-by-source source (cdr plugins))]))

(define (smith-replace-spec plugin plugins)
  (smith-upsert-spec plugin plugins))

(define (smith-valid-name? name)
  (and (not (equal? name ""))
       (not (string-contains? name "/"))
       (not (string-contains? name "\\"))
       (not (string-contains? name ":"))
       (not (string-contains? name ".."))))

(define (smith-assert-valid-name! name)
  (unless (smith-valid-name? name)
    (error (string-append "invalid plugin name: " name))))

(define (smith-last-item items)
  (if (null? (cdr items))
      (car items)
      (smith-last-item (cdr items))))

(define (smith-unique-list items [seen '()])
  (cond
    [(null? items) '()]
    [(member (car items) seen) (smith-unique-list (cdr items) seen)]
    [else (cons (car items) (smith-unique-list (cdr items) (cons (car items) seen)))]))

(define (smith-strip-url-suffixes source)
  (let* ([no-query (car (split-many source "?"))]
         [no-fragment (car (split-many no-query "#"))])
    (trim-end-matches no-fragment "/")))

(define (smith-derive-name source)
  (let* ([cleaned (smith-strip-url-suffixes source)]
         [last-path-part (smith-last-item (split-many cleaned "/"))]
         [last-scp-part (smith-last-item (split-many last-path-part ":"))]
         [name (trim-end-matches last-scp-part ".git")])
    (smith-assert-valid-name! name)
    name))

(define (smith-github-shorthand? source)
  (and (not (string-contains? source "://"))
       (not (starts-with? source "git@"))
       (= (length (split-many source "/")) 2)))

(define (smith-normalize-source source)
  (if (smith-github-shorthand? source)
      (string-append "https://github.com/" source ".git")
      source))

(define (smith-quote-string value)
  (string-append "\""
                 (string-replace
                   (string-replace value "\\" "\\\\")
                   "\""
                   "\\\"")
                 "\""))

(define (smith-run-command program args cwd)
  (smith-ensure-root!)
  (let* ([stdout-path (smith-path-join (smith-root) ".last-command.stdout")]
         [stderr-path (smith-path-join (smith-root) ".last-command.stderr")]
         [builder (command program args)])
    (when cwd (with-current-dir builder cwd))
    (with-stdout builder (open-output-file stdout-path #:exists 'truncate))
    (with-stderr builder (open-output-file stderr-path #:exists 'truncate))
    (let* ([child (unwrap-ok (spawn-process builder))]
           [status (unwrap-ok (wait child))]
           [stdout (smith-file->string stdout-path)]
           [stderr (smith-file->string stderr-path)])
      (if (equal? status 0)
          stdout
          (error
            (string-append program
                           " failed with status "
                           (to-string status)
                           "\n"
                           stdout
                           stderr))))))

(define (smith-run-forge args)
  (smith-run-command "forge" args #false))

(define (smith-installed-path output)
  (let ([matches
         (filter (lambda (line) (string-contains? line "Installed package to:"))
                 (split-many output "\n"))])
    (if (null? matches)
        #false
        (trim (smith-last-item
                (split-many (smith-last-item matches) "Installed package to:"))))))

(define (smith-forge-install-source! source branch force?)
  (let* ([branch-args (if branch (list "--rev" branch) '())]
         [force-args (if force? (list "--force") '())]
         [args (append (list "pkg" "install" "--git" source)
                       (append branch-args force-args))]
         [output (smith-run-forge args)]
         [installed-path (smith-installed-path output)])
    (unless installed-path
      (error "Forge did not report the installed package path"))
    installed-path))

(define (smith-forge-install! plugin force?)
  (let ([installed-path
         (smith-forge-install-source! (smith-plugin-source plugin)
                                      (smith-plugin-branch plugin)
                                      force?)])
    (unless (path-exists? (smith-plugin-directory plugin))
      (error
        (string-append
          "Forge installed package name does not match expected name: "
          (smith-plugin-name plugin)
          ". Installed to "
          installed-path
          "; check package-name in cog.scm.")))))

(define (smith-plugin-directory plugin)
  (smith-plugin-path (smith-plugin-name plugin)))

(define (smith-candidate-entries name)
  (let* ([base (trim-end-matches name ".hx")]
         [candidates (list "helix.scm"
                           "init.scm"
                           "plugin.scm"
                           (string-append name ".scm"))])
    (if (equal? base name)
        (append candidates (list "cog.scm"))
        (append candidates (list (string-append base ".scm") "cog.scm")))))

(define (smith-first-existing-entry smith-plugin-directory entries)
  (cond
    [(null? entries) #false]
    [(path-exists? (smith-path-join smith-plugin-directory (car entries))) (car entries)]
    [else (smith-first-existing-entry smith-plugin-directory (cdr entries))]))

(define (smith-resolve-entry smith-plugin-directory requested-entry name)
  (cond
    [requested-entry
     (if (path-exists? (smith-path-join smith-plugin-directory requested-entry))
         requested-entry
         (error (string-append "plugin entry not found: " requested-entry)))]
    [else
     (let ([entry (smith-first-existing-entry smith-plugin-directory (smith-candidate-entries name))])
       (if entry
           entry
           (error
             (string-append
               "plugin entry not found. Expected helix.scm, init.scm, plugin.scm, "
               name
               ".scm, or cog.scm"))))]))

(define (smith-resolve-existing-entry smith-plugin-directory plugin requested-entry)
  (let ([current-entry (smith-plugin-entry plugin)])
    (cond
      [requested-entry
       (smith-resolve-entry smith-plugin-directory requested-entry (smith-plugin-name plugin))]
      [(and (not (equal? current-entry "cog.scm"))
            (path-exists? (smith-path-join smith-plugin-directory current-entry)))
       current-entry]
      [else
       (smith-resolve-entry smith-plugin-directory #false (smith-plugin-name plugin))])))

;;@doc
;; Return #true if the given plugin has been loaded in this Helix session.
(define (smith-loaded? name)
  (hash-contains? *smith-loaded-plugins* name))

;;@doc
;; Return the recorded load duration in milliseconds for `name`, or #false if not yet loaded.
(define (smith-load-time name)
  (hash-try-get *smith-loaded-plugins* name))

(define (smith-load-spec plugin [force? #false])
  (let* ([name (smith-plugin-name plugin)]
         [entry-path (smith-path-join (smith-plugin-path name) (smith-plugin-entry plugin))])
    (if (and (not force?) (smith-loaded? name))
        (string-append "already loaded " name)
        (begin
          (unless (path-exists? entry-path)
            (error (string-append "plugin entry not found: " entry-path)))
          (let ([start (instant/now)]
                [require-expression (string-append "(require " (smith-quote-string entry-path) ")")])
            (eval-string require-expression)
            (let ([elapsed (duration->millis (instant/elapsed start))])
              (set! *smith-loaded-plugins* (hash-insert *smith-loaded-plugins* name elapsed))
              (string-append "loaded " name " (" (to-string elapsed) "ms)")))))))

(define (smith-install-existing plugin target entry branch [load? #true])
  (let ([resolved-entry (smith-resolve-existing-entry target plugin entry)])
    (when (and branch (not (equal? branch (smith-plugin-branch plugin))))
      (error
        (string-append
          "plugin already installed with a different branch: "
          (smith-plugin-name plugin))))
    (let ([updated (smith-make-plugin (smith-plugin-name plugin)
                                      (smith-plugin-source plugin)
                                      resolved-entry
                                      (smith-plugin-branch plugin)
                                      #true)])
      (unless (equal? updated plugin)
        (smith-save-registry! (smith-replace-spec updated (smith-registry))))
      (when load?
        (smith-load-spec updated))
      (string-append "already installed " (smith-plugin-name plugin)))))

;;@doc
;; Install a plugin through Forge and optionally load its entry file.
;;
;; `source` can be a full git URL or a GitHub shorthand such as "owner/repo".
;; `name`, `entry`, and revision are optional. The entry defaults to the first
;; existing file from helix.scm, init.scm, plugin.scm, <name>.scm, or cog.scm.
(define (smith-install source [name #false] [entry #false] [branch #false] [load? #true])
  (let* ([url (smith-normalize-source source)]
         [plugins (smith-registry)]
         [existing (if name
                       (smith-find-spec name plugins)
                       (smith-find-spec-by-source url plugins))])
    (cond
      [existing
       (unless (equal? url (smith-plugin-source existing))
         (error
           (string-append
             "plugin already installed with a different source: "
             (smith-plugin-name existing))))
       (let ([target (smith-plugin-directory existing)])
         (if (path-exists? target)
             (smith-install-existing existing target entry branch load?)
             (begin
               (smith-ensure-root!)
               (smith-forge-install! existing #false)
               (smith-install-existing existing target entry branch load?))))]
      [(and name (path-exists? (smith-plugin-path name)))
       (smith-ensure-root!)
       (smith-assert-valid-name! name)
       (let* ([target (smith-plugin-path name)]
              [resolved-entry (smith-resolve-entry target entry name)]
              [plugin (smith-make-plugin name url resolved-entry branch #true)])
         (smith-save-registry! (smith-upsert-spec plugin plugins))
         (when load?
           (smith-load-spec plugin))
         (string-append "registered existing " name))]
      [else
       ;; Force the first unmanaged install so Forge always reports the root
       ;; package path, even when it was installed independently beforehand.
       (smith-ensure-root!)
       (let* ([target (smith-forge-install-source! url branch (not name))]
              [smith-plugin-name (or name (file-name target))]
              [expected-target (smith-plugin-path smith-plugin-name)])
         (smith-assert-valid-name! smith-plugin-name)
         (unless (equal? target expected-target)
           (error (string-append "Forge package name does not match explicit name: "
                                 smith-plugin-name
                                 "; installed to "
                                 target)))
         (let* ([resolved-entry (smith-resolve-entry target entry smith-plugin-name)]
                [plugin (smith-make-plugin smith-plugin-name url resolved-entry branch #true)])
           (smith-save-registry! (smith-upsert-spec plugin (smith-registry)))
           (when load?
             (smith-load-spec plugin))
           (string-append "installed " smith-plugin-name)))])))

;;@doc
;; Ensure a plugin is installed and (by default) loaded. This is intended for init.scm.
(define (smith-ensure source [name #false] [entry #false] [branch #false] [load? #true])
  (let* ([url (smith-normalize-source source)]
         [plugins (smith-registry)]
         [known (if name
                    (smith-find-spec name plugins)
                    (smith-find-spec-by-source url plugins))]
         [label (or name source)])
    (when known (smith-declare-plugin! (smith-plugin-name known)))
    (with-handler
      (lambda (err)
        (let ([message (string-append "plugin install skipped: " label ": " (to-string err))])
          (helix.misc.set-warning! message)
          message))
      (let* ([result (smith-install source name entry branch load?)]
             [installed (if name
                            (smith-find-spec name (smith-registry))
                            (smith-find-spec-by-source url (smith-registry)))])
        (when installed (smith-declare-plugin! (smith-plugin-name installed)))
        result))))

;;@doc
;; Evaluate configuration forms after a plugin has been installed and loaded.
(define (smith-configure! name forms)
  (cond
    [(null? forms) '()]
    [(path-exists? (smith-plugin-path name))
     (with-handler
       (lambda (err)
         (let ([message
                (string-append "plugin configuration skipped: "
                               name
                               ": "
                               (to-string err))])
           (helix.misc.set-warning! message)
           message))
       (map (lambda (form) (eval-string (to-string form))) forms))]
    [else
     (let ([message (string-append "plugin configuration skipped: "
                                   name
                                   ": package is not installed")])
       (helix.misc.set-warning! message)
       message)]))

(define (smith-configure-source! source forms)
  (if (null? forms)
      '()
      (let* ([url (smith-normalize-source source)]
             [plugin (smith-find-spec-by-source url (smith-registry))])
        (if plugin
            (smith-configure! (smith-plugin-name plugin) forms)
            (let ([message (string-append "plugin configuration skipped: "
                                          source
                                          ": package is not registered")])
              (helix.misc.set-warning! message)
              message)))))

;;@doc
;; Load a registered plugin if not yet loaded and run its deferred configuration forms once.
(define (smith-activate! name [force? #false])
  (let ([plugin (smith-find-spec name (smith-registry))])
    (unless plugin
      (error (string-append "unknown plugin: " name)))
    (let ([meta (hash-try-get *smith-plugin-meta* name)])
      (when (and meta (not (hash-try-get meta 'enabled?)) (not force?))
        (error (string-append "plugin is disabled: " name)))
      (let ([load-msg (smith-load-spec plugin force?)])
        (when meta
          (let ([cfg (hash-try-get meta 'config)]
                [configured? (hash-try-get meta 'configured?)])
            (when (and (or force? (not configured?))
                       (list? cfg)
                       (not (null? cfg)))
              (set! *smith-plugin-meta*
                    (hash-insert *smith-plugin-meta*
                                 name
                                 (hash-insert meta 'configured? #true)))
              (smith-configure! name cfg))))
        load-msg))))

;; Normalize a command spec from (cmd ...) into a clean command name string.
(define (smith-normalize-cmd raw)
  (let ([str (cond
               [(string? raw) raw]
               [(symbol? raw) (symbol->string raw)]
               [(and (list? raw) (= (length raw) 2) (equal? (car raw) 'quote))
                (let ([inner (cadr raw)])
                  (if (symbol? inner) (symbol->string inner) (to-string inner)))]
               [else (error (string-append "invalid lazy command name: " (to-string raw)))])])
    (let ([cleaned (trim-start-matches (trim str) ":")])
      (when (or (equal? cleaned "")
                (string-contains? cleaned " ")
                (string-contains? cleaned "\t")
                (string-contains? cleaned "\n")
                (string-contains? cleaned "(")
                (string-contains? cleaned ")")
                (string-contains? cleaned "\""))
        (error (string-append "invalid lazy command name: " str)))
      cleaned)))

;; Normalize an event spec from (event ...) into a Helix hook event symbol.
(define (smith-normalize-event raw)
  (cond
    [(symbol? raw) raw]
    [(string? raw) (string->symbol (trim raw))]
    [(and (list? raw) (= (length raw) 2) (equal? (car raw) 'quote))
     (let ([inner (cadr raw)])
       (cond
         [(symbol? inner) inner]
         [(string? inner) (string->symbol (trim inner))]
         [else (error (string-append "invalid lazy event: " (to-string raw)))]))]
    [else (error (string-append "invalid lazy event: " (to-string raw)))]))

;; Extract command names from declarative bindings whose target starts with ":".
(define (smith-extract-bind-cmds bindings)
  (filter
    (lambda (item) (not (equal? item #false)))
    (map
      (lambda (binding)
        (if (and (list? binding)
                 (= (length binding) 3)
                 (string? (list-ref binding 2))
                 (starts-with? (list-ref binding 2) ":"))
            (let* ([raw (trim (trim-start-matches (list-ref binding 2) ":"))]
                   [head (car (split-many raw " "))])
              (if (equal? head "") #false head))
            #false))
      bindings)))

(define (smith-ensure-lazy-bridge!)
  (unless *smith-lazy-bridge-ready*
    (eval-string
      (string-append "(require (only-in "
                     (smith-quote-string *smith-module-path*)
                     " smith-lazy-invoke!))"))
    (set! *smith-lazy-bridge-ready* #true)))

;;@doc
;; Entrypoint invoked by generated lazy command stubs. Loads the owning plugin,
;; applies its deferred config, and forwards arguments to the real command.
(define (smith-lazy-invoke! plugin-name cmd-name args)
  (let ([before (eval-string cmd-name)])
    (smith-activate! plugin-name)
    (let ([after (eval-string cmd-name)])
      (when (equal? before after)
        (error (string-append "lazy command '"
                              cmd-name
                              "' was not provided after loading plugin '"
                              plugin-name
                              "'")))
      (apply after args))))

(define (smith-register-lazy-cmds! plugin-name cmds)
  (let ([pending (filter (lambda (c) (not (hash-contains? *smith-registered-stubs* c))) cmds)])
    (unless (null? pending)
      (smith-ensure-lazy-bridge!)
      (let ([defs
             (string-join
               (map
                 (lambda (cmd)
                   (set! *smith-registered-stubs* (hash-insert *smith-registered-stubs* cmd plugin-name))
                   (string-append "(define (" cmd " . args) (smith-lazy-invoke! "
                                  (smith-quote-string plugin-name)
                                  " "
                                  (smith-quote-string cmd)
                                  " args))"))
                 pending)
               "\n")])
        (eval-string defs)))))

(define (smith-register-lazy-events! plugin-name events)
  (for-each
    (lambda (ev)
      (let ([key (string-append plugin-name ":" (symbol->string ev))])
        (unless (hash-contains? *smith-registered-events* key)
          (set! *smith-registered-events* (hash-insert *smith-registered-events* key #true))
          (helix.editor.register-hook
            ev
            (lambda (_event-arg)
              (unless (smith-loaded? plugin-name)
                (with-handler
                  (lambda (err)
                    (helix.misc.set-warning!
                      (string-append "lazy event load failed ("
                                     plugin-name
                                     " on "
                                     (symbol->string ev)
                                     "): "
                                     (to-string err))))
                  (smith-activate! plugin-name))))))))
    events))

(define (smith-schedule-deferred! plugin-name delay-ms)
  (let ([runner
         (lambda ()
           (unless (smith-loaded? plugin-name)
             (with-handler
               (lambda (err)
                 (helix.misc.set-warning!
                   (string-append "deferred plugin load failed ("
                                  plugin-name
                                  "): "
                                  (to-string err))))
               (smith-activate! plugin-name))))])
    (if (and (number? delay-ms) (> delay-ms 0))
        (helix.misc.enqueue-thread-local-callback-with-delay delay-ms runner)
        (helix.misc.enqueue-thread-local-callback runner))))

(define (smith-string-list? values)
  (cond
    [(null? values) #true]
    [(string? (car values)) (smith-string-list? (cdr values))]
    [else #false]))

(define (smith-nested-binding keys command)
  (if (null? (cdr keys))
      (hash (car keys) command)
      (hash (car keys) (smith-nested-binding (cdr keys) command))))

(define (smith-apply-binding! binding)
  (unless (and (list? binding)
               (= (length binding) 3)
               (string? (list-ref binding 0))
               (list? (list-ref binding 1))
               (not (null? (list-ref binding 1)))
               (smith-string-list? (list-ref binding 1))
               (or (string? (list-ref binding 2))
                   (symbol? (list-ref binding 2))))
    (error
      (string-append
        "invalid Smith binding: "
        (to-string binding)
        "; expected (mode (key ...) command)")))
  (keymaps.add-global-keybinding
    (hash (list-ref binding 0)
          (smith-nested-binding (list-ref binding 1)
                                (list-ref binding 2)))))

;; Register declarative global bindings without evaluating the keymap macro.
;; Each binding is (mode (key ...) command), for example
;; '("normal" ("space" "e") ":forest-open").
(define (smith-apply-bindings! bindings)
  (unless (null? bindings)
    (for-each smith-apply-binding! bindings))
  (string-append "registered "
                 (to-string (length bindings))
                 " Smith keybindings"))

;; Core runtime handler for declarative (smith-plugin ...) declarations.
(define (smith-register-plugin! source explicit-name explicit-entry branch
                                config-forms bindings raw-cmds raw-events
                                defer-ms lazy-flag enabled?)
  (let* ([url (smith-normalize-source source)]
         [cmds (smith-unique-list (map smith-normalize-cmd raw-cmds))]
         [events (smith-unique-list (map smith-normalize-event raw-events))]
         [has-triggers? (or (not (null? cmds))
                            (not (null? events))
                            (number? defer-ms))]
         [lazy? (cond
                  [(equal? lazy-flag 'auto) has-triggers?]
                  [else (if lazy-flag #true #false)])]
         [effective-cmds (if lazy?
                             (smith-unique-list (append cmds (smith-extract-bind-cmds bindings)))
                             '())]
         [mode (cond
                 [(not enabled?) 'disabled]
                 [(and lazy? (number? defer-ms)) 'defer]
                 [lazy? 'lazy]
                 [else 'eager])]
         [eager-load? (equal? mode 'eager)])
    ;; Always ensure installation/registration so smith-prune knows this plugin is declared.
    (smith-ensure source explicit-name explicit-entry branch eager-load?)
    (let* ([plugins (smith-registry)]
           [plugin (if explicit-name
                       (smith-find-spec explicit-name plugins)
                       (smith-find-spec-by-source url plugins))])
      (when plugin
        (let* ([name (smith-plugin-name plugin)]
               [meta (hash 'mode mode
                           'config config-forms
                           'configured? #false
                           'cmds effective-cmds
                           'events events
                           'defer-ms defer-ms
                           'enabled? (if enabled? #true #false))])
          (set! *smith-plugin-meta* (hash-insert *smith-plugin-meta* name meta))
          (when enabled?
            (cond
              [(equal? mode 'eager)
               (unless (null? config-forms)
                 (set! *smith-plugin-meta*
                       (hash-insert *smith-plugin-meta*
                                    name
                                    (hash-insert meta 'configured? #true)))
                 (smith-configure! name config-forms))]
              [else
               (unless (null? effective-cmds)
                 (smith-register-lazy-cmds! name effective-cmds))
               (unless (null? events)
                 (smith-register-lazy-events! name events))
               (when (number? defer-ms)
                 (set! *smith-deferred-queue*
                       (append *smith-deferred-queue* (list (cons name defer-ms)))))])
            (unless (null? bindings)
              (smith-apply-bindings! bindings))))))))

(define-syntax smith-quote-list
  (syntax-rules ()
    [(smith-quote-list) '()]
    [(smith-quote-list first rest ...)
     (cons 'first (smith-quote-list rest ...))]))

(define-syntax smith-plugin-emit
  (syntax-rules ()
    [(smith-plugin-emit (source name entry-spec branch)
                        cfgs binds cmds events defer-ms lazy-flag enabled-expr entry-override)
     (smith-register-plugin! source name (or entry-override entry-spec) branch
                             cfgs binds cmds events defer-ms lazy-flag enabled-expr)]
    [(smith-plugin-emit (source name entry-spec)
                        cfgs binds cmds events defer-ms lazy-flag enabled-expr entry-override)
     (smith-register-plugin! source name (or entry-override entry-spec) #false
                             cfgs binds cmds events defer-ms lazy-flag enabled-expr)]
    [(smith-plugin-emit source
                        cfgs binds cmds events defer-ms lazy-flag enabled-expr entry-override)
     (smith-register-plugin! source #false entry-override #false
                             cfgs binds cmds events defer-ms lazy-flag enabled-expr)]))

(define-syntax smith-plugin-parse
  (syntax-rules (init config bind cmd event defer lazy enabled entry)
    [(smith-plugin-parse spec cfgs binds cmds events defer-ms lazy-flag enabled-expr entry-expr)
     (smith-plugin-emit spec cfgs binds cmds events defer-ms lazy-flag enabled-expr entry-expr)]
    [(smith-plugin-parse spec cfgs binds cmds events defer-ms lazy-flag enabled-expr entry-expr
                         (init form ...) rest ...)
     (begin
       form ...
       (smith-plugin-parse spec cfgs binds cmds events defer-ms lazy-flag enabled-expr entry-expr
                           rest ...))]
    [(smith-plugin-parse spec cfgs binds cmds events defer-ms lazy-flag enabled-expr entry-expr
                         (config form ...) rest ...)
     (smith-plugin-parse spec (append cfgs (smith-quote-list form ...)) binds cmds events defer-ms lazy-flag enabled-expr entry-expr
                         rest ...)]
    [(smith-plugin-parse spec cfgs binds cmds events defer-ms lazy-flag enabled-expr entry-expr
                         (bind binding ...) rest ...)
     (smith-plugin-parse spec cfgs (append binds (smith-quote-list binding ...)) cmds events defer-ms lazy-flag enabled-expr entry-expr
                         rest ...)]
    [(smith-plugin-parse spec cfgs binds cmds events defer-ms lazy-flag enabled-expr entry-expr
                         (cmd name ...) rest ...)
     (smith-plugin-parse spec cfgs binds (append cmds (smith-quote-list name ...)) events defer-ms lazy-flag enabled-expr entry-expr
                         rest ...)]
    [(smith-plugin-parse spec cfgs binds cmds events defer-ms lazy-flag enabled-expr entry-expr
                         (event ev ...) rest ...)
     (smith-plugin-parse spec cfgs binds cmds (append events (smith-quote-list ev ...)) defer-ms lazy-flag enabled-expr entry-expr
                         rest ...)]
    [(smith-plugin-parse spec cfgs binds cmds events defer-ms lazy-flag enabled-expr entry-expr
                         (defer) rest ...)
     (smith-plugin-parse spec cfgs binds cmds events 0 lazy-flag enabled-expr entry-expr
                         rest ...)]
    [(smith-plugin-parse spec cfgs binds cmds events defer-ms lazy-flag enabled-expr entry-expr
                         (defer ms) rest ...)
     (smith-plugin-parse spec cfgs binds cmds events ms lazy-flag enabled-expr entry-expr
                         rest ...)]
    [(smith-plugin-parse spec cfgs binds cmds events defer-ms lazy-flag enabled-expr entry-expr
                         (lazy flag) rest ...)
     (smith-plugin-parse spec cfgs binds cmds events defer-ms flag enabled-expr entry-expr
                         rest ...)]
    [(smith-plugin-parse spec cfgs binds cmds events defer-ms lazy-flag enabled-expr entry-expr
                         (enabled flag) rest ...)
     (smith-plugin-parse spec cfgs binds cmds events defer-ms lazy-flag flag entry-expr
                         rest ...)]
    [(smith-plugin-parse spec cfgs binds cmds events defer-ms lazy-flag enabled-expr entry-expr
                         (entry file) rest ...)
     (smith-plugin-parse spec cfgs binds cmds events defer-ms lazy-flag enabled-expr file
                         rest ...)]))

;;@doc
;; Declare a plugin with optional phases and lazy-loading triggers in any order:
;;   (init form ...)      - run before install/load in caller's environment
;;   (config form ...)    - run once immediately after the plugin is loaded
;;   (bind binding ...)   - declarative global keybindings (mode (keys ...) cmd)
;;   (cmd name ...)       - lazy-load when any listed command is first invoked
;;   (event ev ...)       - lazy-load when any listed Helix hook event fires
;;   (defer [delay-ms])   - defer loading until after Helix finishes startup
;;   (lazy #true|#false)  - override automatic lazy detection
;;   (enabled expr)       - keep declared (not pruned) while skipping load/binds
;;   (entry "file.scm")   - override auto-detected entry file
(define-syntax smith-plugin
  (syntax-rules ()
    [(smith-plugin spec clause ...)
     (smith-plugin-parse spec '() '() '() '() #false 'auto #true #false clause ...)]))

;;@doc
;; Remove every manager-owned Forge package not declared by smith-ensure/smith-plugin
;; during the current init.scm evaluation. Other Forge packages are never touched.
(define (smith-prune)
  (let ([stale (filter (lambda (plugin)
                         (not (member (smith-plugin-name plugin) *smith-declared-plugin-names*)))
                       (smith-registry))])
    (if (null? stale)
        "No undeclared plugins"
        (string-join
          (map (lambda (plugin) (smith-remove (smith-plugin-name plugin))) stale)
          "\n"))))

(define (smith-should-eager-load? plugin)
  (let* ([name (smith-plugin-name plugin)]
         [meta (hash-try-get *smith-plugin-meta* name)])
    (and (smith-plugin-enabled? plugin)
         (not (smith-loaded? name))
         (or (not meta)
             (equal? (hash-try-get meta 'mode) 'eager)))))

;;@doc
;; Synchronize declared plugins, schedule deferred loads, and ensure eager plugins are loaded.
;; With the default 'auto mode, undeclared manager-owned packages are removed when init.scm
;; contains at least one smith-ensure/smith-plugin call. Pass #true or #false to override pruning.
(define (smith-init [prune? 'auto])
  (with-handler
    (lambda (err)
      (let ([message (string-append "smith init failed: " (to-string err))])
        (helix.misc.set-warning! message)
        message))
    (let* ([should-prune? (if (equal? prune? 'auto)
                              (not (null? *smith-declared-plugin-names*))
                              prune?)]
           [prune-result (if should-prune? (smith-prune) #false)]
           [targets (if (null? *smith-declared-plugin-names*)
                        (filter smith-should-eager-load? (smith-registry))
                        (filter (lambda (plugin)
                                  (and (member (smith-plugin-name plugin) *smith-declared-plugin-names*)
                                       (smith-should-eager-load? plugin)))
                                (smith-registry)))]
           [load-result (map (lambda (plugin) (smith-activate! (smith-plugin-name plugin))) targets)]
           [deferred *smith-deferred-queue*])
      (set! *smith-deferred-queue* '())
      (for-each (lambda (item)
                  (smith-schedule-deferred! (car item) (cdr item)))
                deferred)
      (let ([summary (if (null? load-result)
                         "Smith initialized"
                         (string-join load-result "\n"))])
        (if prune-result
            (string-append prune-result "\n" summary)
            summary)))))

;;@doc
;; Update this manager through Forge. The current Steel engine keeps the loaded
;; definitions until the configuration is reloaded.
(define (smith-self-update [ignored #false])
  (let ([manager (smith-make-plugin "smith.hx"
                                    *smith-source*
                                    "smith.scm"
                                    #false
                                    #true)])
    (smith-forge-install! manager #true)
    "updated smith.hx; restart Helix or reload Steel configuration"))

(define (smith-commit plugin)
  (trim (smith-run-command "git"
                           (list "rev-parse" "HEAD")
                           (smith-plugin-directory plugin))))

(define (smith-lock-entry plugin)
  (list (smith-plugin-name plugin)
        (smith-plugin-source plugin)
        (smith-plugin-entry plugin)
        (smith-plugin-enabled? plugin)
        (smith-commit plugin)))

;;@doc
;; Write the exact installed commit of every Smith-managed plugin.
(define (smith-lock [path #false])
  (let* ([target (or path (smith-lock-path))]
         [entries (map smith-lock-entry (smith-registry))]
         [port (open-output-file target #:exists 'truncate)])
    (write entries port)
    (display "\n" port)
    (close-port port)
    (string-append "locked "
                   (to-string (length entries))
                   " plugins to "
                   target)))

(define (smith-read-lock path)
  (unless (path-exists? path)
    (error (string-append "Smith lock file not found: " path)))
  (let ([port (open-input-file path)])
    (let ([entries (read port)])
      (close-port port)
      entries)))

(define (smith-restore-entry entry)
  (let* ([name (list-ref entry 0)]
         [source (list-ref entry 1)]
         [plugin-entry (list-ref entry 2)]
         [enabled? (list-ref entry 3)]
         [revision (list-ref entry 4)]
         [plugin (smith-make-plugin name source plugin-entry revision enabled?)])
    (smith-forge-install! plugin #true)
    (smith-run-command "git"
                       (list "checkout" "--detach" revision)
                       (smith-plugin-directory plugin))
    (unless (equal? revision (smith-commit plugin))
      (error (string-append "failed to restore " name " at " revision)))
    plugin))

;;@doc
;; Restore all locked plugins at their exact commits and replace the registry.
(define (smith-restore [path #false])
  (let* ([source (or path (smith-lock-path))]
         [plugins (map smith-restore-entry (smith-read-lock source))])
    (smith-save-registry! plugins)
    (smith-load-enabled plugins #true)
    (string-append "restored "
                   (to-string (length plugins))
                   " plugins from "
                   source)))

(define (smith-update-spec plugin [dirty-action "ask"])
  (smith-forge-install! plugin #true)
  (string-append "updated " (smith-plugin-name plugin)))

(define (smith-update-all plugins [dirty-action "ask"])
  (string-join
    (map (lambda (plugin) (smith-update-spec plugin dirty-action)) plugins)
    "\n"))

;;@doc
;; Update one plugin by name, or every installed plugin when no name is given.
(define (smith-update [name #false] [dirty-action "ask"])
  (let ([plugins (smith-registry)])
    (if name
        (let ([plugin (smith-find-spec name plugins)])
          (unless plugin (error (string-append "unknown plugin: " name)))
          (smith-update-spec plugin dirty-action))
        (if (null? plugins)
            "No plugins installed"
            (smith-update-all plugins dirty-action)))))

;;@doc
;; Remove a plugin from the registry and uninstall its Forge package by default.
(define (smith-remove name [delete-files? #true])
  (let* ([plugins (smith-registry)]
         [plugin (smith-find-spec name plugins)])
    (unless plugin (error (string-append "unknown plugin: " name)))
    (when (and delete-files? (path-exists? (smith-plugin-path name)))
      (smith-run-forge (list "pkg" "uninstall" name)))
    (smith-save-registry! (smith-remove-spec name plugins))
    (string-append "removed " name)))

(define (smith-set-enabled! name enabled?)
  (let* ([plugins (smith-registry)]
         [plugin (smith-find-spec name plugins)])
    (unless plugin (error (string-append "unknown plugin: " name)))
    (let ([updated (smith-make-plugin (smith-plugin-name plugin)
                                      (smith-plugin-source plugin)
                                      (smith-plugin-entry plugin)
                                      (smith-plugin-branch plugin)
                                      enabled?)])
      (smith-save-registry! (smith-replace-spec updated plugins))
      updated)))

;;@doc
;; Enable a plugin for future `smith-load-all` calls and load it now.
(define (smith-enable name)
  (smith-set-enabled! name #true)
  (smith-activate! name #true)
  (string-append "enabled " name))

;;@doc
;; Disable a plugin for future `smith-load-all` calls. This does not unload code
;; already evaluated in the current Steel engine.
(define (smith-disable name)
  (smith-set-enabled! name #false)
  (string-append "disabled " name))

;;@doc
;; Load one installed plugin by name (including running its deferred config).
(define (smith-load name)
  (smith-activate! name))

(define (smith-load-enabled plugins [force? #false])
  (cond
    [(null? plugins) '()]
    [(smith-plugin-enabled? (car plugins))
     (cons (smith-activate! (smith-plugin-name (car plugins)) force?)
           (smith-load-enabled (cdr plugins) force?))]
    [else (smith-load-enabled (cdr plugins) force?)]))

;;@doc
;; Load every enabled plugin from the registry.
(define (smith-load-all)
  (let ([loaded (smith-load-enabled (smith-registry))])
    (if (null? loaded)
        "No enabled plugins"
        (string-join loaded "\n"))))

(define (smith-trigger-summary meta)
  (if (not meta)
      ""
      (let* ([cmds (or (hash-try-get meta 'cmds) '())]
             [events (or (hash-try-get meta 'events) '())]
             [defer-ms (hash-try-get meta 'defer-ms)]
             [p1 (if (not (null? cmds))
                     (list (string-append "cmd: " (string-join cmds ", ")))
                     '())]
             [p2 (if (not (null? events))
                     (list (string-append "event: "
                                          (string-join (map symbol->string events) ", ")))
                     '())]
             [p3 (if (number? defer-ms)
                     (list (string-append "defer: " (to-string defer-ms) "ms"))
                     '())]
             [parts (append p1 (append p2 p3))])
        (if (null? parts)
            ""
            (string-append " | " (string-join parts "; "))))))

(define (smith-status-label plugin)
  (let* ([name (smith-plugin-name plugin)]
         [meta (hash-try-get *smith-plugin-meta* name)]
         [mode (if meta (hash-try-get meta 'mode) (if (smith-plugin-enabled? plugin) 'eager 'disabled))]
         [elapsed (smith-load-time name)]
         [triggers (smith-trigger-summary meta)])
    (cond
      [(or (not (smith-plugin-enabled? plugin)) (equal? mode 'disabled))
       "disabled"]
      [(number? elapsed)
       (string-append "loaded " (to-string elapsed) "ms (" (symbol->string mode) triggers ")")]
      [(equal? mode 'defer)
       (string-append "deferred" triggers)]
      [(equal? mode 'lazy)
       (string-append "lazy" triggers)]
      [else
       "enabled (not loaded)"])))

(define (smith-spec->line plugin)
  (string-append (smith-plugin-name plugin)
                 " ["
                 (smith-status-label plugin)
                 "] "
                 (smith-plugin-source plugin)
                 " -> "
                 (smith-plugin-entry plugin)))

(define (smith-list-text)
  (let ([plugins (smith-registry)])
    (if (null? plugins)
        "No plugins installed"
        (string-join (map smith-spec->line plugins) "\n"))))

;;@doc
;; Show installed plugins and their live load status in a scratch buffer.
(define (smith-list)
  (let ([content (smith-list-text)])
    (helix.new)
    (helix.editor.set-scratch-buffer-name! "*smith-list*")
    (insert_string (string-append content "\n"))
    (helix.goto-line 1)))

(define (smith-insert-sorted-desc entry sorted)
  (cond
    [(null? sorted) (list entry)]
    [(>= (cdr entry) (cdr (car sorted))) (cons entry sorted)]
    [else (cons (car sorted) (smith-insert-sorted-desc entry (cdr sorted)))]))

(define (smith-sort-timings entries)
  (let loop ([rest entries] [acc '()])
    (if (null? rest)
        acc
        (loop (cdr rest) (smith-insert-sorted-desc (car rest) acc)))))

(define (smith-sum-ms entries)
  (let loop ([rest entries] [acc 0])
    (if (null? rest)
        acc
        (loop (cdr rest) (+ acc (cdr (car rest)))))))

(define (smith-profile-text)
  (let* ([plugins (smith-registry)]
         [loaded-entries
          (filter
            (lambda (item) (number? (cdr item)))
            (map (lambda (p)
                   (let ([name (smith-plugin-name p)])
                     (cons name (smith-load-time name))))
                 plugins))]
         [sorted (smith-sort-timings loaded-entries)]
         [total-ms (smith-sum-ms sorted)]
         [pending-plugins
          (filter (lambda (p) (not (smith-loaded? (smith-plugin-name p)))) plugins)]
         [header
          (string-append "Smith Profile: "
                         (to-string (length sorted))
                         " loaded ("
                         (to-string total-ms)
                         "ms total), "
                         (to-string (length pending-plugins))
                         " not loaded\n")]
         [loaded-lines
          (if (null? sorted)
              (list "  (no plugins loaded yet)")
              (map (lambda (item)
                     (let* ([name (car item)]
                            [ms (cdr item)]
                            [meta (hash-try-get *smith-plugin-meta* name)]
                            [mode (if meta (symbol->string (hash-try-get meta 'mode)) "eager")])
                       (string-append "  " (to-string ms) "ms\t" name " [" mode "]")))
                   sorted))]
         [pending-lines
          (if (null? pending-plugins)
              '()
              (cons "\nPending / Disabled:"
                    (map (lambda (p)
                           (string-append "  -\t"
                                          (smith-plugin-name p)
                                          " ["
                                          (smith-status-label p)
                                          "]"))
                         pending-plugins)))])
    (string-join (append (list header "Loaded:") (append loaded-lines pending-lines)) "\n")))

;;@doc
;; Show plugin load times and lazy status sorted by duration in a scratch buffer.
(define (smith-profile)
  (let ([content (smith-profile-text)])
    (helix.new)
    (helix.editor.set-scratch-buffer-name! "*smith-profile*")
    (insert_string (string-append content "\n"))
    (helix.goto-line 1)))
