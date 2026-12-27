(in-package #:log-protocol)

;;; ---------------------------------------------------------------------------
;;; Conditions
;;; ---------------------------------------------------------------------------

(define-condition log-misconfiguration (error)
  ((message :initarg :message :reader log-misconfiguration-message))
  (:report (lambda (c s)
             (format s "log misconfiguration: ~a" (log-misconfiguration-message c)))))

;;; ---------------------------------------------------------------------------
;;; Backend (sinks/appenders stay backend-private)
;;; ---------------------------------------------------------------------------

(defclass log-backend () ()
  (:documentation "Base class for log-protocol backends. Appenders/sinks are backend config."))

(defun %default-stream ()
  "The sink when none is given: whatever *ERROR-OUTPUT* is at each write.
Never standard output (the wire of a stdio JSON-RPC server). Not the stream
itself: the default backend outlives a rebinding of *ERROR-OUTPUT*."
  (make-synonym-stream '*error-output*))

(defclass stream-log-backend (log-backend)
  ((stream :initarg :stream :accessor backend-stream :initform (%default-stream))
   (owns-stream :initarg :owns-stream :accessor %backend-owns-stream-p :initform nil)
   (pattern :initarg :pattern :accessor %backend-pattern :initform nil)
   ;; one record at a time: a stream need not lock, a record is several writes (#27)
   (lock :reader %backend-lock :initform (bt2:make-lock :name "log-protocol sink")))
  (:documentation "Minimal stream sink used by tests and as a default writer.
Without :STREAM it writes to the current *ERROR-OUTPUT*."))

(defvar *log-backend* nil)
(defvar *log-context* nil)
(defvar *log-layout* :text)
(defvar *log-serdes-format* :json)
(defvar *log-level* :info
  "Minimum enabled level. Protocol gate before filters/async/backend.")
(defvar *log-filters* nil
  "List of (name . fn) or bare fn. FN(level logger-name message fields) → generalized boolean.
   All must return true to emit. Empty = accept all.")

(defvar *log-redactors* nil
  "List of (name . fn) or bare fn, applied in order. FN(key value) → the value to log.
   Called for each field, *LOG-CONTEXT* included, and for the message with key :MESSAGE.
   Runs after the filters, before the async queue and any backend.")
(defvar *log-async* nil
  "NIL = sync emit. T / :mailbox = queue + worker thread (protocol-owned).")

(defparameter *log-pattern* "~a ~a ~a - ~a~@[ ~{~a=~a~^ ~}~]~%")

(defparameter +level-order+
  '((:trace . 0)
    (:debug . 1)
    (:info . 2)
    (:warn . 3)
    (:error . 4)
    (:fatal . 5)))

(defgeneric backend-log (backend level logger-name message &key fields layout format)
  (:documentation "Write one record. LAYOUT/FORMAT override globals when non-nil (async capture)."))

(defun make-stream-log-backend (&key (stream (%default-stream)) owns-stream pattern)
  "A STREAM-LOG-BACKEND on STREAM (default: the current *ERROR-OUTPUT*)."
  (make-instance 'stream-log-backend
                 :stream stream
                 :owns-stream owns-stream
                 :pattern pattern))

;;; ---------------------------------------------------------------------------
;;; Level (protocol)
;;; ---------------------------------------------------------------------------

(defun %level-rank (level)
  (or (cdr (assoc level +level-order+ :test #'eq))
      (error 'log-misconfiguration
             :message (format nil "unknown log level ~s" level))))

(defun level-enabled-p (level &optional (min *log-level*))
  "True when LEVEL is at or above MIN (default *LOG-LEVEL*)."
  (>= (%level-rank level) (%level-rank min)))

(defun set-level (level)
  "Set *LOG-LEVEL*. Returns LEVEL."
  (%level-rank level) ; validate
  (setf *log-level* level))

(defun %level-name (level)
  (string-upcase (symbol-name level)))

;;; ---------------------------------------------------------------------------
;;; Filters (protocol)
;;; ---------------------------------------------------------------------------

(defun %hook-fn (entry)
  (if (consp entry) (cdr entry) entry))

(defun %hook-name (entry)
  (when (consp entry) (car entry)))

(defun %remove-hook (name hooks)
  (remove name hooks :key #'%hook-name :test #'equal))

(defun %add-hook (fn name hooks)
  "HOOKS with FN in front; a hook already called NAME is replaced."
  (check-type fn (or function symbol))
  (if name
      (acons name fn (%remove-hook name hooks))
      (cons fn hooks)))

(defun add-filter (fn &key name)
  "Push FN onto *LOG-FILTERS*. Optional NAME for REMOVE-FILTER. Returns FN."
  (setf *log-filters* (%add-hook fn name *log-filters*))
  fn)

(defun remove-filter (name)
  "Remove named filter. Returns T when something was removed."
  (let ((before (length *log-filters*)))
    (setf *log-filters* (%remove-hook name *log-filters*))
    (< (length *log-filters*) before)))

(defun clear-filters ()
  (setf *log-filters* nil))

(defun %filters-pass (level logger-name message fields)
  (every (lambda (entry)
           (funcall (%hook-fn entry) level logger-name message fields))
         *log-filters*))

;;; ---------------------------------------------------------------------------
;;; Formatting helpers
;;; ---------------------------------------------------------------------------

(defun %utc-timestamp ()
  "Now (datetime-protocol *CLOCK*) as RFC 3339 UTC, with its fraction."
  (datetime-protocol:print-rfc3339 (datetime-protocol:now)))

(defun %field-key (key)
  (etypecase key
    (string key)
    (symbol (string-downcase (symbol-name key)))))

(defun %validate-fields (fields)
  (unless (evenp (length fields))
    (error 'log-misconfiguration
           :message (format nil "log fields must be key/value pairs, got ~s" fields)))
  fields)

(defun %merge-fields (fields)
  (%validate-fields *log-context*)
  (%validate-fields fields)
  (append *log-context* fields))

(defun add-redactor (fn &key name)
  "Push FN onto *LOG-REDACTORS*. Optional NAME for REMOVE-REDACTOR. Returns FN.
   FN(key value) returns the value to log; see *LOG-REDACTORS* and REDACT-SECRETS."
  (setf *log-redactors* (%add-hook fn name *log-redactors*))
  fn)

(defun remove-redactor (name)
  "Remove named redactor. Returns T when something was removed."
  (let ((before (length *log-redactors*)))
    (setf *log-redactors* (%remove-hook name *log-redactors*))
    (< (length *log-redactors*) before)))

(defun %redact (key value)
  (dolist (entry *log-redactors* value)
    (setf value (funcall (%hook-fn entry) key value))))

(defun %redact-fields (fields)
  "A fresh plist: the caller's list is never changed."
  (loop for (key value) on fields by #'cddr
        collect key
        collect (%redact key value)))

(defun redact-secrets (key value)
  "Redactor for secrets, by the rules of redaction-protocol. VALUE becomes
\"[REDACTED]\" when KEY names a secret (REDACTION-PROTOCOL:SECRET-KEY-P): :db-password,
\"X-Api-Key\" and accessToken do, :max-tokens with a number does not. Secrets in any
other string, the message included, are replaced in place (REDACT-TEXT). A list or
vector that holds a secret is logged as its printed text, redacted; a table as a
redacted copy."
  (if (redaction-protocol:secret-key-p (%field-key key) :value value)
      redaction-protocol:+redacted+
      (typecase value
        (string (redaction-protocol:redact-text value))
        ((or cons (vector t))
         (let* ((text (prin1-to-string value))
                (clean (redaction-protocol:redact-text text)))
           (if (string= text clean) value clean)))
        (hash-table
         (let ((copy (make-hash-table :test (hash-table-test value))))
           (maphash (lambda (k v) (setf (gethash k copy) (redact-secrets k v))) value)
           copy))
        (t value))))

(defun %control-char-p (char)
  "C0, DEL, C1 and the Unicode line / paragraph separators."
  (let ((code (char-code char)))
    (or (< code 32) (<= 127 code 159) (= code #x2028) (= code #x2029))))

(defun %write-escaped (string stream &key quote)
  "STRING to STREAM with control characters escaped (\\n \\r \\t \\xHH
   \\uHHHH). QUOTE: also escape backslash and double quote."
  (loop for char across string
        for code = (char-code char)
        do (cond ((char= char #\Newline) (write-string "\\n" stream))
                 ((char= char #\Return) (write-string "\\r" stream))
                 ((char= char #\Tab) (write-string "\\t" stream))
                 ((%control-char-p char)
                  (format stream (if (< code 256) "\\x~(~2,'0x~)" "\\u~(~4,'0x~)") code))
                 ((and quote (member char '(#\\ #\")))
                  (write-char #\\ stream)
                  (write-char char stream))
                 (t (write-char char stream)))))

(defun %text-escape (value)
  "VALUE printed (~a) with control characters escaped: one line, no
   terminal sequences."
  (let ((string (princ-to-string value)))
    (if (notany #'%control-char-p string)
        string
        (with-output-to-string (out) (%write-escaped string out)))))

(defun %text-key (key)
  "A field key that cannot end the field: controls escaped; space, = and
   double quote become _."
  (substitute-if #\_ (lambda (c) (member c '(#\Space #\= #\")))
                 (%text-escape (%field-key key))))

(defun %text-value (value)
  "logfmt value: quoted when empty or holding a space, =, a double quote, a
   backslash or a control character."
  (let ((string (princ-to-string value)))
    (if (and (plusp (length string))
             (notany (lambda (c) (or (%control-char-p c)
                                     (member c '(#\Space #\= #\" #\\))))
                     string))
        string
        (with-output-to-string (out)
          (write-char #\" out)
          (%write-escaped string out :quote t)
          (write-char #\" out)))))

(defun %text-fields (fields)
  (loop for (key value) on fields by #'cddr
        append (list (%text-key key) (%text-value value))))

(defun %fields-hash (fields)
  (let ((table (make-hash-table :test #'equal)))
    (loop for (key value) on fields by #'cddr
          do (setf (gethash (%field-key key) table) value))
    table))

(defun %structured-record (timestamp level logger-name message fields)
  (let ((record (make-hash-table :test #'equal)))
    (setf (gethash "ts" record) timestamp
          (gethash "level" record) (%level-name level)
          (gethash "logger" record) logger-name
          (gethash "msg" record) message
          (gethash "fields" record) (%fields-hash fields))
    record))

(defun %default-logger-name ()
  (or (and *package* (package-name *package*)) "app"))

(defun %ensure-backend ()
  (or *log-backend*
      (setf *log-backend* (make-stream-log-backend))))

(defmethod backend-log ((backend stream-log-backend) level logger-name message
                        &key fields layout format)
  (let* ((timestamp (%utc-timestamp))
         (fields (or fields '()))
         (layout (or layout *log-layout*))
         (format (or format *log-serdes-format*))
         (record (ecase layout
                   (:text
                    (cl:format nil
                               (or (%backend-pattern backend) *log-pattern*)
                               timestamp
                               (%level-name level)
                               (%text-escape logger-name)
                               (%text-escape message)
                               (%text-fields fields)))
                   (:structured
                    (cl:format nil "~a~%"
                               (serdes-protocol:encode
                                (%structured-record timestamp level logger-name message fields)
                                :format format)))))
         (stream (backend-stream backend)))
    (bt2:with-lock-held ((%backend-lock backend))
      (write-string record stream)
      (finish-output stream))))

;;; ---------------------------------------------------------------------------
;;; Async (protocol-owned mailbox; sinks stay on backend)
;;; ---------------------------------------------------------------------------

(defvar *%async-lock* nil)
(defvar *%async-queue* nil)
(defvar *%async-cv* nil)
(defvar *%async-thread* nil)
(defvar *%async-running* nil)

(defvar *%async-writing* 0
  "How many batches are taken from the queue and not yet written.")

(defstruct log-event
  level logger-name message fields layout format backend)

(defun %async-ensure-primitives ()
  (unless *%async-lock*
    (setf *%async-lock* (bt2:make-lock :name "log-protocol-async")
          *%async-cv* (bt2:make-condition-variable :name "log-protocol-async")
          *%async-queue* (list))))

(defun %write-event (event)
  (handler-case
      (backend-log (log-event-backend event)
                   (log-event-level event)
                   (log-event-logger-name event)
                   (log-event-message event)
                   :fields (log-event-fields event)
                   :layout (log-event-layout event)
                   :format (log-event-format event))
    (error (e)
      (format *error-output* "~&log-protocol async emit failed: ~a~%" e))))

(defun %async-worker ()
  (loop
    (let ((batch nil))
      (bt2:with-lock-held (*%async-lock*)
        (loop until (or (not *%async-running*) *%async-queue*)
              do (bt2:condition-wait *%async-cv* *%async-lock*))
        (unless *%async-queue*
          (return-from %async-worker))
        (setf batch (nreverse *%async-queue*)
              *%async-queue* nil)
        (incf *%async-writing*))
      (unwind-protect (mapc #'%write-event batch)
        (bt2:with-lock-held (*%async-lock*)
          (decf *%async-writing*))))))

(defun %ensure-async-worker ()
  (%async-ensure-primitives)
  (bt2:with-lock-held (*%async-lock*)
    (unless *%async-running*
      (setf *%async-running* t
            *%async-thread* (bt2:make-thread #'%async-worker
                                             :name "log-protocol-async")))))

(defun %enqueue (event)
  (%ensure-async-worker)
  (bt2:with-lock-held (*%async-lock*)
    (push event *%async-queue*)
    (bt2:condition-notify *%async-cv*)))

(defun flush (&key (timeout 5.0))
  "Block until every queued record is written (or TIMEOUT seconds). Sync mode = no-op.
   Returns T if all are, NIL on timeout."
  (unless *log-async*
    (return-from flush t))
  (%async-ensure-primitives)
  (let ((deadline (+ (get-internal-real-time)
                     (floor (* timeout internal-time-units-per-second)))))
    (loop
      (bt2:with-lock-held (*%async-lock*)
        (when (and (null *%async-queue*) (zerop *%async-writing*))
          (return-from flush t)))
      (when (> (get-internal-real-time) deadline)
        (return-from flush nil))
      (sleep 0.01))))

(defun shutdown-async ()
  "Stop the async worker after draining. Safe to call when async is off."
  (unless *%async-lock*
    (return-from shutdown-async nil))
  (flush :timeout 5.0)
  (let ((thread nil))
    (bt2:with-lock-held (*%async-lock*)
      (setf *%async-running* nil)
      (bt2:condition-notify *%async-cv*)
      (setf thread *%async-thread*
            *%async-thread* nil))
    (when (and thread (bt2:thread-alive-p thread))
      (bt2:join-thread thread)))
  t)

;;; ---------------------------------------------------------------------------
;;; Emit path: level → filters → sync|async → backend
;;; ---------------------------------------------------------------------------

(defun %emit (level logger-name message fields)
  (let ((backend (%ensure-backend))
        (layout *log-layout*)
        (format *log-serdes-format*))
    (if *log-async*
        (%enqueue (make-log-event :level level
                                  :logger-name logger-name
                                  :message message
                                  :fields fields
                                  :layout layout
                                  :format format
                                  :backend backend))
        (backend-log backend level logger-name message
                     :fields fields :layout layout :format format))))

(defun log-record (level logger-name message fields)
  "Log MESSAGE with the plist FIELDS at LEVEL (:trace :debug :info :warn :error
:fatal) as LOGGER-NAME, a string. For a caller that picks the level or builds the
fields at run time; INFO and friends name the logger themselves."
  (let ((fields (%merge-fields fields)))
    (when (and (level-enabled-p level)
               (%filters-pass level logger-name message fields))
      (if *log-redactors*
          (%emit level logger-name (%redact :message message) (%redact-fields fields))
          (%emit level logger-name message fields)))))

;;; ---------------------------------------------------------------------------
;;; Configure / context / DX
;;; ---------------------------------------------------------------------------

(defun configure (&key backend level (layout :text) (format :json)
                    stream file pattern
                    (async nil async-p) (filters nil filters-p))
  "Configure protocol gates + layout. STREAM/FILE are convenience sinks only —
   real appenders belong to backend configuration.
   ASYNC = NIL | T | :mailbox. FILTERS replaces *LOG-FILTERS* when supplied."
  (when level
    (set-level level))
  (setf *log-layout* layout
        *log-serdes-format* format)
  (when async-p
    (let ((want (and async t)))
      (when (and *log-async* (not want))
        (shutdown-async))
      (setf *log-async* (cond ((null async) nil)
                              ((member async '(t :mailbox) :test #'eq) t)
                              (t (error 'log-misconfiguration
                                        :message (format nil "async must be nil/t/:mailbox, got ~s" async)))))))
  (when filters-p
    (setf *log-filters*
          (mapcar (lambda (f)
                    (etypecase f
                      (function f)
                      (symbol (symbol-function f))
                      (cons f)))
                  filters)))
  (when (and stream file)
    (error 'log-misconfiguration :message "only one of STREAM or FILE may be supplied"))
  (when pattern
    (setf *log-pattern* pattern))
  (let ((selected
          (cond
            (backend backend)
            (file (make-stream-log-backend
                   :stream (open file :direction :output :if-exists :append :if-does-not-exist :create
                                 ;; CCL: a stream is its opener's alone unless asked (#27)
                                 #+ccl :sharing #+ccl :lock)
                   :owns-stream t
                   :pattern pattern))
            (stream (make-stream-log-backend :stream stream :pattern pattern))
            ((null *log-backend*) (make-stream-log-backend :pattern pattern))
            (t *log-backend*))))
    (setf *log-backend* selected)))

(defmacro with-context ((&rest fields) &body body)
  `(let ((*log-context* (append *log-context* (list ,@fields))))
     (log-protocol::%validate-fields *log-context*)
     ,@body))

(defmacro %define-level-function (name level)
  "Define NAME to log at LEVEL. A direct call names the package it is compiled in as
the logger, so a library's lines carry the library's name in any application.
A function value cannot know its caller and uses *PACKAGE* at run time."
  `(progn
     (defun ,name (message &rest fields)
       ,(format nil "Log MESSAGE with FIELDS (key value ...) at ~s. The logger is the package~@
the call is compiled in; through a function value it is *PACKAGE* at run time: use~@
LOG-RECORD there to name it. A compiler may take FUNCALL or APPLY of #'~a for a~@
direct call." level (string-downcase name))
       (log-record ,level (%default-logger-name) message fields))
     (define-compiler-macro ,name (message &rest fields)
       (list 'log-record ,level (%default-logger-name) message (cons 'list fields)))))

(%define-level-function trace :trace)

(%define-level-function debug :debug)

(%define-level-function info :info)

(%define-level-function warn :warn)

(%define-level-function log-error :error)

(%define-level-function fatal :fatal)

(%define-level-function log-trace :trace)

(%define-level-function log-debug :debug)

(%define-level-function log-info :info)

(%define-level-function log-warn :warn)

(%define-level-function log-fatal :fatal)
