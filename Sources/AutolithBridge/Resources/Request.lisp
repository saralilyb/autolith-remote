;; Evaluated as one lexical form through the world server's authenticated
;; management REPL. The server owns the live channel catalogue and submissions
;; use the native protocol. No definitions or observer hooks are installed.
(let* ((request (json-decode __REQUEST_JSON__))
       (server (or (world-server-local (configuration-create :defer-provider-validation-p t))
                   (error 'configuration-error :message "No local Autolith world server.")))
       (configuration (world-server-configuration server))
       ;; The endpoint prints at most 256 KiB. One transcript page stays well
       ;; below that, measured as printed (see PRINTED-SIZE).
       (transcript-budget 200000)
       ;; Longer texts are clipped and marked "clipped"; there is no full-text fetch.
       (event-text-limit 12000)
       (tool-text-limit 2000))
  (labels
      ((fail (message)
         (error 'configuration-error :message message))
       (required (key)
         (let ((value (json-get request key)))
           (unless (non-empty-string-p value)
             (fail (format nil "Missing string ~A." key)))
           value))
       (keyword-text (value)
         (cond ((keywordp value) (string-downcase (symbol-name value)))
               ((stringp value) value)
               (t "")))
       (unix-time (time)
         (when (typep time '(integer 2208988800)) (- time 2208988800)))
       (world-call (operation fields)
         (world-server-request server operation fields))
       (live-statuses ()
         ;; Without SERVER the remote catalogue omits live permission and activity fields.
         (world-channel-statuses configuration :server server))
       (live-status (identifier)
         (find identifier (live-statuses)
               :key (lambda (status) (getf status :session-id)) :test #'equal))
       (active-pathname (identifier)
         (conversation-storage-active-pathname
          (conversation-pathname-for-id configuration identifier)))
       (header (identifier)
         (let ((active (active-pathname identifier)))
           (and active (rest (ignore-errors (conversation-peek-header active))))))
       (updated-at (identifier)
         (let ((active (active-pathname identifier)))
           (or (and active (unix-time (file-write-date active))) 0)))
       (model-id (model provider)
         ;; Match the picker's qualified IDs, including providers that offer
         ;; the same model with different reasoning efforts.
         (or (ignore-errors
               (multiple-value-bind (name registration)
                   (provider-resolve-model model :provider provider)
                 (and registration (provider-model-selection-id name registration))))
             model ""))
       (efforts (model provider)
         (coerce (ignore-errors (configuration--reasoning-efforts-for model provider))
                 'vector))
       (live-json (fields)
         (let* ((identifier (getf fields :session-id))
                (application (hosted-application identifier))
                (provider (and application (config :model-provider (application-configuration application))))
                (model (getf fields :model)))
           (json-object "id" identifier
                        "pid" (current-process-id)
                        "title" (or (getf fields :conversation-title) "New session")
                        "state" (keyword-text (getf fields :state))
                        "workspace" (or (getf fields :cwd) "")
                        "model" (model-id model provider)
                        "effort" (getf fields :reasoning-effort)
                        "supportedEfforts" (efforts model provider)
                        "permissions" (keyword-text (getf fields :permission-mode))
                        "queued" (or (getf fields :queued-input-count) 0)
                        "jobs" (or (getf fields :job-live-count) 0))))
       (saved-permission-mode (identifier fields)
         ;; Follow application startup when no launch override is supplied.
         (when (getf fields :created-at)
           (or (permissions-channel-mode configuration
                                         (conversation-pathname-for-id configuration identifier)
                                         (getf fields :created-at))
               (world-server-permission-mode server))))
       (stopped-json (identifier world &optional (channel (world-channel-find world identifier)))
         (let ((fields (header identifier)))
           (when (or fields channel)
             ;; A segment header predates any model changes in that segment.
             ;; Autolith updates the resident agent when a selection changes.
             (let* ((agent (and channel
                                (find ':agent (world-channel-residents world identifier)
                                      :key #'participant-kind)))
                    (settings (and agent (participant-settings agent)))
                    (selection (if (getf settings :model) settings fields))
                    (model (getf selection :model))
                    (provider (getf selection :model-provider)))
               (json-object "id" identifier
                            "title" (or (and channel (channel-title channel))
                                        (getf fields :title)
                                        "Saved session")
                            "state" "stopped"
                            "workspace" (or (getf fields :directory) "")
                            "model" (model-id model provider)
                            "effort" (getf selection :reasoning-effort)
                            "supportedEfforts" (efforts model provider)
                            "permissions" (keyword-text (saved-permission-mode identifier fields))
                            "queued" 0 "jobs" 0)))))
       (status-json (identifier)
         (let ((live (live-status identifier)))
           (if live (live-json live)
               (stopped-json identifier (world-load configuration)))))
       (person-channels (world)
         (let* ((person (world-human-participant world))
                (owner (and person (participant-identifier person))))
           (remove-if-not (lambda (channel)
                            (and (not (channel-inbox-p channel))
                                 (equal (channel-owner channel) owner)))
                          (world-channels world))))
       (sessions ()
         (let* ((live (live-statuses))
                (world (world-load configuration))
                (stored (mapcar #'channel-identifier (world-channels world)))
                (rows (loop for channel in (person-channels world)
                            for identifier = (channel-identifier channel)
                            for fields = (find identifier live
                                               :key (lambda (status) (getf status :session-id))
                                               :test #'equal)
                            for session = (if fields (live-json fields) (stopped-json identifier world channel))
                            when session
                              do (setf (gethash "updatedAt" session) (updated-at identifier))
                              and collect session)))
           ;; A new session enters the world store with its first message; until
           ;; then only its host reports it.
           (dolist (fields live)
             (unless (member (getf fields :session-id) stored :test #'equal)
               (let ((session (live-json fields)))
                 (setf (gethash "updatedAt" session) (unix-time (get-universal-time)))
                 (push session rows))))
           (coerce rows 'vector)))
       (clip (text limit)
         "Return TEXT cut to LIMIT characters, and whether it was cut."
         (if (> (length text) limit)
             (values (concatenate 'string (subseq text 0 limit) "
[truncated]")
                     t)
             (values text nil)))
       (event-json (record)
         (let* ((fields (rest record))
                (kind (or (getf fields :role) (first record)))
                (content (or (when (eq (first record) ':user-operation)
                               (format nil "~A~%~A" (getf fields :source) (getf fields :result)))
                             (getf fields :content) (getf fields :output)
                             (getf fields :arguments) (getf fields :message) "")))
           (multiple-value-bind (text clipped)
               (clip (if (stringp content)
                         content
                         (with-standard-io-syntax
                           (let ((*print-readably* nil))
                             (prin1-to-string content))))
                     ;; Tool traffic is bulky; keep room for more turns.
                     (if (member (first record) '(:tool-call :tool-result))
                         tool-text-limit
                         event-text-limit))
             (let ((event (json-object "id" (princ-to-string (getf fields :seq))
                                       "timestamp" (unix-time (getf fields :time))
                                       "role" (keyword-text kind)
                                       "tool" (princ-to-string (or (getf fields :tool) ""))
                                       "text" text)))
               (when clipped (setf (gethash "clipped" event) t))
               event))))
       (printed-size (event)
         "Octets EVENT adds to the printed reply: its UTF-8 JSON, one escape
per quote or backslash when printed as a Lisp string, and a separator."
         (let ((json (json-encode event)))
           (+ (length (sb-ext:string-to-octets json :external-format :utf-8))
              (count-if (lambda (character) (member character '(#\" #\\))) json)
              1)))
       (visible-record (identifier record)
         (case (first record)
           (:message
            ;; The native projection hides private automatic input and uses
            ;; only public summaries for job notices and operation envelopes.
            (let* ((public (application-transcript--durable identifier record))
                   (data (getf public :data)))
              (when (getf data :text)
                (list :message :seq (getf (rest record) :seq) :time (getf public :time)
                      :role (or (getf data :role) (getf public :kind)) :content (getf data :text)))))
           (:async-lisp-event nil)
           (otherwise
            (let ((event (conversation-replay-project-record record)))
              (when (member (first event) '(:assistant :tool-call :tool-result :user-operation :error))
                event)))))
       (transcript-source ()
         (let* ((identifier (required "id"))
                (active (active-pathname identifier))
                (status (status-json identifier)))
           (unless status (fail "Conversation no longer exists."))
           (json-object
            "status" status
            "files" (coerce (when active
                              (mapcar #'namestring
                                      (conversation-storage-pathnames
                                       (conversation-pathname-for-id configuration identifier))))
                            'vector)
            ;; Until the first prompt all operations can share a sequence and
            ;; status. Include their contents in the cache revision, even when
            ;; the bounded in-memory operation list has reached its maximum.
            "context" (map 'vector #'operation-digest (pending-operations identifier)))))
       (operation-digest (operation)
         (fact-source-text-digest (prin1-to-string operation)))
       (pending-operations (identifier)
         (let ((application (and (null (active-pathname identifier))
                                 (hosted-application identifier))))
           (and application
                (conversation-user-operation-snapshot (application-conversation application)))))
       (initial-operations (identifier active)
         ;; Autolith moves the initial local operations into the first segment
         ;; header when the channel becomes durable. Later headers repeat them.
         (if active
             (let* ((identity (conversation-pathname-for-id configuration identifier))
                    (first (conversation-chunk-pathname identity 1)))
               (when (probe-file first)
                 (getf (rest (conversation-peek-header first)) :user-operation-records)))
             (pending-operations identifier)))
       (transcript ()
         ;; One page: the oldest shown events after the cursor that fit the
         ;; budget. "more" asks the caller to continue after the last id.
         (let* ((identifier (required "id"))
                (active (active-pathname identifier))
                (after (or (json-get request "after") 0))
                (initial nil)
                (kept nil)
                (size 0)
                (truncated nil)
                (more nil))
           (unless (typep after '(integer 0))
             (fail "after must be a nonnegative integer."))
           (unless (or active (live-status identifier))
             (fail "Conversation no longer exists."))
           ;; Reserve at least half a page for durable, numerically cursored
           ;; events. Each initial operation needs its own nonnumeric ID.
           (when (zerop after)
             (let ((seen (make-hash-table :test #'equal)))
               (loop for operation in (reverse (initial-operations identifier active))
                     for digest = (operation-digest operation)
                     for occurrence = (incf (gethash digest seen 0))
                     for event = (event-json operation)
                     do (setf (gethash "id" event) (format nil "operation-~A-~D" digest occurrence))
                        (let ((cost (printed-size event)))
                          (when (> (+ size cost) (floor transcript-budget 2))
                            (setf truncated t)
                            (return))
                          (incf size cost))
                        (push event initial))))
           (when active
             (block collect
               (conversation--map-storage-records
                (conversation-pathname-for-id configuration identifier)
                (lambda (record)
                  (when (> (or (getf (rest record) :seq) 0) after)
                    (let ((projected (visible-record identifier record)))
                      (when projected
                        (let* ((event (event-json projected))
                               (cost (printed-size event)))
                          ;; Escaped Unicode can make one message larger than
                          ;; half a page. A page with more history must always
                          ;; end on a numeric cursor, never a local operation.
                          (unless kept
                            (loop while (and initial (> (+ size cost) transcript-budget))
                                  do (decf size (printed-size (pop initial)))
                                     (setf truncated t)))
                          (when (and kept (> (+ size cost) transcript-budget))
                            (setf more t)
                            (return-from collect))
                          (incf size cost)
                          (push event kept)))))))))
           (json-object "events" (coerce (nconc initial (nreverse kept)) 'vector)
                        "more" (if more t :json-false)
                        "truncated" (if truncated t :json-false)
                        "replaceEvents" (if (zerop after) t :json-false))))
       (some-application ()
         (loop for host in (world-server--hosts server)
               when (world-host-live-p host) return (world-host-application host)))
       (hosted-application (identifier)
         (let ((host (world-server--find-host server identifier)))
           (and host (world-host-live-p host) (world-host-application host))))
       (world-channel-p (identifier)
         (let ((channel (world-channel-find (world-load configuration) identifier)))
           (and channel (equal (channel-identifier channel) identifier))))
       (upload (subscription image)
         ;; Upload chunks and submit on the same subscription before the bridge
         ;; removes the temporary attachment. The protocol caps chunks at 2 MiB.
         (with-open-file (input image :element-type '(unsigned-byte 8))
           (let* ((size (file-length input))
                  (bytes (make-array (min size (* 2 1024 1024)) :element-type '(unsigned-byte 8)))
                  (resource nil))
             (when (zerop size) (fail "The photo is empty."))
             (loop for offset from 0 below size by (length bytes)
                   for count = (min (length bytes) (- size offset))
                   for end = (+ offset count)
                   for more = (< end size)
                   do (unless (and (= count (read-sequence bytes input :end count))
                                   (or more (null (read-byte input nil nil))))
                        (fail "The photo changed during upload."))
                      (let* ((content (usb8-array-to-base64-string
                                       (if (= count (length bytes)) bytes (subseq bytes 0 count))))
                             (reply (apply #'channel-subscription-call subscription ':upload
                                           :content content :more-p more
                                           (if resource (list :resource-id resource :offset offset)
                                               (list :name (file-namestring image)))))
                             (id (getf reply :resource-id)))
                        (unless (and (non-empty-string-p id) (or (null resource) (equal id resource))
                                     (eql (getf reply :size) end) (eql (getf reply :more-p) more))
                          (fail "The server did not accept the photo."))
                        (setf resource id)))
             resource)))
       (tell (identifier text images)
         (when (and (input-lisp-p text) (application-lisp-input-incomplete-p text))
           (fail "The Lisp form is incomplete. Finish it before sending."))
         (when (and images (or (input-lisp-p text) (input-async-lisp-p text)))
           (fail "Photos go with a message, not with Lisp."))
         (unless (or (live-status identifier) (world-channel-p identifier))
           (fail "Conversation no longer exists."))
         ;; Use the same channel path for a new session and a saved one. A
         ;; submission acknowledges admission only. Never retry after a loss.
         (let ((connection (world-mux-connect (world-server-locator server))))
           (unwind-protect
                (let* ((opened (world-mux-call connection ':open :fields (list :channel identifier)))
                       (subscription (make-instance 'channel-subscription
                                                    :connection connection
                                                    :identifier identifier
                                                    :topics nil
                                                    :fields (list :incarnation (getf opened :incarnation)))))
                  (unless (equal identifier (getf opened :channel-id))
                    (fail "The channel identity changed."))
                  (unwind-protect
                       (progn
                         (channel-subscription-attach subscription)
                         (channel-subscription-submit
                          subscription text :steer-p t
                          :uploads (loop for image in images collect (upload subscription image))))
                    (channel-subscription-close subscription)))
             (world-mux-close connection))))
       (configured-model-items ()
         ;; The model picker's offer: credentialed providers and the configured one.
         (let ((current (ignore-errors (configuration-model-registration configuration))))
           (loop for registration in (provider-registrations)
                 when (or (eq registration current)
                          (ignore-errors
                            (eq (provider-credential-status configuration registration :refresh-p nil)
                                ':available)))
                   append (loop for metadata in (provider-registration-models registration)
                                collect (list :name (provider-model-selection-id
                                                     (provider-model-name metadata) registration)
                                              :group (provider-registration-name registration)
                                              :description (or (provider-model-description metadata) ""))))))
       (catalog ()
         ;; Prefer the requested channel's application, then any hosted one.
         ;; Without one, list configured models and no operation completions.
         (let* ((identifier (json-get request "id"))
                (application (or (and (non-empty-string-p identifier) (hosted-application identifier))
                                 (some-application))))
           (json-object
            "models" (coerce (mapcar (lambda (item)
                                       (json-object "id" (getf item :name)
                                                    "provider" (getf item :group)
                                                    "description" (getf item :description)))
                                     (if application
                                         (application--model-items application)
                                         (configured-model-items)))
                             'vector)
            "completions"
            (coerce (mapcar (lambda (item)
                              (json-object "name" (getf item :name)
                                           "hint" (or (getf item :argument) "")
                                           "description" (getf item :description)))
                            (append (and application (application-operation-completion-entries application))
                                    (let ((entries nil))
                                      (do-external-symbols (symbol (find-package '#:cl) entries)
                                        (when (fboundp symbol)
                                          (push (list :name (format nil "(~(~A~)" symbol)
                                                      :argument "" :description "Common Lisp")
                                                entries))))))
                    'vector))))
       (permission-mode ()
         (let ((mode (or (json-get request "permissions") "ask")))
           (or (cdr (assoc mode '(("ask" . :ask) ("auto" . :auto)
                                  ("sandbox" . :sandboxed) ("sandboxed" . :sandboxed)
                                  ("full" . :full-access) ("full-access" . :full-access))
                           :test #'equal))
               (fail "Invalid permission mode."))))
        (open-channel (resume-p)
          (if resume-p
              ;; A requested mode on resume is a precondition. In particular,
              ;; Siri sends Ask. Never overwrite saved authority to satisfy it.
              (let* ((identifier (required "id"))
                     (live (live-status identifier))
                     (mode (and (json-get request "permissions") (permission-mode))))
                (unless (or live (world-channel-p identifier))
                  (fail "Conversation no longer exists."))
                (when (and mode (not (eq mode (if live (getf live :permission-mode)
                                                  (saved-permission-mode identifier (header identifier))))))
                  (fail "The session has a different permission mode. Review it before resuming."))
                (let ((resumed (getf (world-call ':resume (list :channel-id identifier)) :channel-id)))
                  (unless (and (equal resumed identifier)
                               (or (null mode) (eq mode (getf (live-status identifier) :permission-mode))))
                    (fail "The session or its permission mode changed while resuming."))
                  resumed))
              ;; An explicit launch mode is saved with the channel, so it survives
              ;; the channel closing when idle.
              (let ((mode (permission-mode))
                    (directory (uiop:ensure-directory-pathname (required "workspace"))))
                (unless (uiop:directory-exists-p directory)
                  (fail "Workspace directory does not exist."))
                (getf (world-call ':open (list :directory (namestring (truename directory))
                                               :new-p t :permission-mode mode
                                               :launch (list :permission-mode mode)))
                      :channel-id)))))
    (json-encode
     (handler-case
       (let ((operation (required "operation")))
         (cond
           ((string= operation "identity")
            (let ((locator (world-server-locator server)))
              (json-object "id" (getf locator :server-id)
                           "host" (getf locator :host) "port" (getf locator :port))))
           ((string= operation "list") (json-object "sessions" (sessions)))
           ((string= operation "transcript") (transcript))
           ((string= operation "transcript-source") (transcript-source))
           ((string= operation "catalog") (catalog))
           ((string= operation "create") (json-object "id" (open-channel nil)))
           ((string= operation "resume") (json-object "id" (open-channel t)))
           ((string= operation "delete")
            (let ((identifier (required "id")))
              (when (live-status identifier)
                (fail "Stop the session before deleting it."))
              ;; A session stopped before its first message never entered the
              ;; world store, so there is nothing left to remove.
              (when (world-channel-p identifier)
                ;; The app confirms one stopped conversation. Reject a changed
                ;; scope or unconfirmed descendants under the removal lock.
                (channel-remove configuration (list identifier)
                                :expected-scope (list identifier) :tool-name "autolith-bridge"))
              (json-object "ok" t)))
           ((string= operation "tell")
            (let ((images (coerce (or (json-get request "images") #()) 'list))
                  (message (or (json-get request "message") "")))
              (unless (and (stringp message) (every #'stringp images)
                           (or images (non-empty-string-p message)))
                (fail "Missing string message."))
              (tell (required "id") message images))
            (json-object "ok" t))
           ((string= operation "pause")
            (world-call ':pause (list :channel-id (required "id")))
            (json-object "ok" t))
           ((member operation '("kill" "stop-idle") :test #'string=)
            (world-call (if (string= operation "stop-idle") ':park ':close)
                        (list :channel-id (required "id")))
            (json-object "ok" t))
           (t (fail "Unsupported companion operation."))))
       ;; Report failures as data; the endpoint would print the condition unreadably.
       (error (condition) (json-object "error" (princ-to-string condition)))))))
