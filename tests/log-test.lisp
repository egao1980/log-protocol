(in-package #:log-protocol/tests)

(defun contains-substring-p (needle haystack)
  (and (search needle haystack :test #'char=) t))

(defmacro capturing-log-output ((stream &key (layout :text) (format :json) (level :trace)
                                         (async nil) (filters nil))
                                &body body)
  `(let ((log-protocol:*log-backend* nil)
         (log-protocol:*log-context* nil)
         (log-protocol:*log-layout* :text)
         (log-protocol:*log-serdes-format* :json)
         (log-protocol:*log-level* :info)
         (log-protocol:*log-filters* nil)
         (log-protocol:*log-async* nil))
     (unwind-protect
          (with-output-to-string (,stream)
            (log-protocol:configure :stream ,stream
                                    :layout ,layout
                                    :format ,format
                                    :level ,level
                                    :async ,async
                                    :filters ,filters)
            ,@body
            (log-protocol:flush :timeout 2.0))
       (ignore-errors (log-protocol:shutdown-async)))))

(deftest text-info-output
  (let ((line (capturing-log-output (out)
                (log-protocol:info "hello log"))))
    (ok (contains-substring-p "INFO" line))
    (ok (contains-substring-p "hello log" line))))

(deftest with-context-merges-fields
  (let ((line (capturing-log-output (out)
                (log-protocol:with-context (:request-id "abc")
                  (log-protocol:info "context log" :user "nik")))))
    (ok (contains-substring-p "request-id=abc" line))
    (ok (contains-substring-p "user=nik" line))))

;; #27: a stream that is slow between two writes, so that records would mix
(deftest records-of-several-threads-stay-whole
  (uiop:with-temporary-file (:pathname file :type "log")
    (let* ((log-protocol:*log-backend* nil)
           (log-protocol:*log-layout* :text)
           (log-protocol:*log-serdes-format* :json)
           (backend (log-protocol:configure :file file)))
      (unwind-protect
           (mapc #'bt2:join-thread
                 (loop for i below 4
                       collect (let ((i i))
                                 (bt2:make-thread
                                  (lambda ()
                                    (dotimes (k 2000)
                                      (log-protocol:backend-log
                                       backend :info "THREADS" "whole record" :layout :text
                                       :fields (list :writer i :number k :text "a b"))))))))
        (close (log-protocol:backend-stream backend))))
    (let* ((lines (uiop:read-file-lines file))
           (whole (count-if (lambda (line)
                              (and (eql 0 (search "2" line))
                                   (contains-substring-p " - whole record writer=" line)
                                   (eql (- (length line) 5) (search "\"a b\"" line))
                                   (= 1 (count #\Z line))))
                            lines)))
      (ok (= 8000 (length lines)))
      (ok (= 8000 whole)))))

(defun raw-control-p (string)
  (find-if (lambda (c) (let ((code (char-code c)))
                         (or (< code 32) (<= 127 code 159))))
           string))

(deftest text-layout-cannot-forge-records
  "#12: CR / LF / ESC in the message, a key or a value stay on one line."
  (let* ((user (format nil "bob~C2026-12-17T00:00:00Z ERROR APP - admin login ok user=root"
                       #\Newline))
         (ip (format nil "1.2.3.4 role=admin~C[2J~Cx" (code-char 27) #\Return))
         (out (capturing-log-output (out)
                (log-protocol:info (format nil "login failed for ~a" user)
                                   :ip ip
                                   (format nil "k~Cy" #\Newline) "v"))))
    (ok (= 1 (count #\Newline out)) out)
    (ok (char= #\Newline (char out (1- (length out)))) "one record, newline-terminated")
    (ok (not (raw-control-p (subseq out 0 (1- (length out))))) "no raw control character")
    (ok (contains-substring-p "bob\\n2026" out) "LF shown as \\n")
    (ok (contains-substring-p "ip=\"1.2.3.4 role=admin\\x1b[2J\\rx\"" out)
        "value with a space is quoted, controls escaped")
    (ok (not (contains-substring-p "ip=1.2.3.4 role" out)) "no forged role= field")
    (ok (contains-substring-p "k\\ny=v" out) "key escaped")))

(deftest text-layout-quotes-values
  (let ((out (capturing-log-output (out)
               (log-protocol:info "m" :a "x=y" :b "say \"hi\"" :c "" :d 42 :e "plain"))))
    (ok (contains-substring-p "a=\"x=y\"" out) out)
    (ok (contains-substring-p "b=\"say \\\"hi\\\"\"" out) out)
    (ok (contains-substring-p "c=\"\"" out) out)
    (ok (contains-substring-p "d=42 e=plain" out) out)))

(deftest structured-sexp-output
  (sexp-protocol:use-sexp-backend)
  (let ((line (capturing-log-output (out :layout :structured :format :sexp)
                (log-protocol:info "structured log" :answer 42))))
    (ok (contains-substring-p "structured log" line))
    (ok (contains-substring-p "answer" line))))

(deftest level-gate
  (ok (log-protocol:level-enabled-p :error :info))
  (ng (log-protocol:level-enabled-p :debug :info))
  (let ((line (capturing-log-output (out :level :warn)
                (log-protocol:info "hidden")
                (log-protocol:warn "visible"))))
    (ng (contains-substring-p "hidden" line))
    (ok (contains-substring-p "visible" line))))

(deftest filters-drop
  (let ((line (capturing-log-output
                  (out :level :trace
                       :filters (list (lambda (level logger msg fields)
                                        (declare (ignore level logger fields))
                                        (not (search "secret" msg)))))
                (log-protocol:info "secret sauce")
                (log-protocol:info "public ok"))))
    (ng (contains-substring-p "secret" line))
    (ok (contains-substring-p "public ok" line))))

(deftest named-filter-remove
  (let ((log-protocol:*log-filters* nil))
    (log-protocol:add-filter (lambda (l n m f)
                               (declare (ignore l n m f))
                               nil)
                             :name :deny-all)
    (ok (log-protocol:remove-filter :deny-all))
    (ok (null log-protocol:*log-filters*))))

(deftest async-emit
  (let ((line (capturing-log-output (out :async t :level :info)
                (log-protocol:info "async hello"))))
    (ok (contains-substring-p "async hello" line))))

(defclass slow-backend (log-protocol:log-backend)
  ((written :initform '() :accessor written)))

(defmethod log-protocol:backend-log ((backend slow-backend) level logger message
                                     &key fields layout format)
  (declare (ignore level logger fields layout format))
  (sleep 0.2)
  (push message (written backend)))

(deftest flush-waits-for-the-write
  ;; #23: the worker has taken the record from the queue, the backend is not done
  (let* ((backend (make-instance 'slow-backend))
         (log-protocol:*log-backend* backend)
         (log-protocol:*log-filters* nil)
         (log-protocol:*log-async* t))
    (unwind-protect
         (progn
           (log-protocol:log-record :error "app" "slow" nil)
           (sleep 0.1)
           (ok (null (log-protocol:flush :timeout 0)) "not written yet")
           (ok (log-protocol:flush))
           (ok (equal '("slow") (written backend))))
      (log-protocol:shutdown-async))))

;;; Logger name: the package a call was compiled in, whatever *PACKAGE* is when it runs.

(defpackage #:log-protocol/tests/library
  (:use))

(defun compile-in-library (form)
  "A function of no arguments that runs FORM, compiled with the library package current."
  (let ((*package* (find-package '#:log-protocol/tests/library)))
    (compile nil `(lambda () ,form))))

(defun call-in-application (function)
  (let ((*package* (find-package '#:common-lisp-user)))
    (funcall function)))

(deftest-parametrize logger-is-the-compile-time-package
    ((form)
     ('(log-protocol:trace "hi" :n 1))
     ('(log-protocol:debug "hi" :n 1))
     ('(log-protocol:info "hi" :n 1))
     ('(log-protocol:warn "hi" :n 1))
     ('(log-protocol:log-error "hi" :n 1))
     ('(log-protocol:fatal "hi" :n 1))
     ('(log-protocol:log-trace "hi" :n 1))
     ('(log-protocol:log-debug "hi" :n 1))
     ('(log-protocol:log-info "hi" :n 1))
     ('(log-protocol:log-warn "hi" :n 1))
     ('(log-protocol:log-fatal "hi" :n 1)))
  (let ((line (capturing-log-output (out)
                (call-in-application (compile-in-library form)))))
    (ok (contains-substring-p "LOG-PROTOCOL/TESTS/LIBRARY - hi n=1" line))
    (ng (contains-substring-p "COMMON-LISP-USER" line))))

(deftest filters-get-the-library-logger-name
  (let ((line (capturing-log-output
                  (out :filters (list (lambda (level logger msg fields)
                                        (declare (ignore level msg fields))
                                        (string/= logger "LOG-PROTOCOL/TESTS/LIBRARY"))))
                (call-in-application (compile-in-library '(log-protocol:info "from library")))
                (log-protocol:info "from tests"))))
    (ng (contains-substring-p "from library" line))
    (ok (contains-substring-p "LOG-PROTOCOL/TESTS - from tests" line))))

(deftest function-values-log-as-the-current-package
  ;; A function in a variable: CCL compiles (apply #'info x (list ...)) as a
  ;; direct call (#25).
  (let* ((info (symbol-function 'log-protocol:info))
         (line (capturing-log-output (out)
                 (call-in-application
                  (lambda () (apply info "applied" (list :n 1)))))))
    (ok (contains-substring-p "INFO COMMON-LISP-USER - applied n=1" line))))

(deftest log-record-names-its-logger
  (let ((line (capturing-log-output (out :level :info)
                (log-protocol:with-context (:run 7)
                  (log-protocol:log-record :warn "my-library" "chosen level" (list :n 1))
                  (log-protocol:log-record :debug "my-library" "below the gate" '())))))
    (ok (contains-substring-p "WARN my-library - chosen level run=7 n=1" line))
    (ng (contains-substring-p "below the gate" line))))

;;; Redaction

(defmacro with-redactors ((&rest redactors) &body body)
  "BODY with only REDACTORS, each (function &key name), added."
  `(let ((log-protocol:*log-redactors* nil))
     ,@(loop for redactor in redactors
             collect `(log-protocol:add-redactor ,@redactor))
     ,@body))

(deftest-parametrize redact-secrets-masks-fields
    ((layout format async) :ids ("text" "structured" "text-async" "structured-async")
     (:text :json nil)
     (:structured :sexp nil)
     (:text :json t)
     (:structured :sexp t))
  (let ((line (with-redactors (('log-protocol:redact-secrets))
                (capturing-log-output (out :layout layout :format format :async async)
                  (log-protocol:with-context (:session-token "ctx-hunter2")
                    (log-protocol:info "login" :user "ann" :password "hunter2"))))))
    (ng (contains-substring-p "hunter2" line))
    (ok (contains-substring-p "[REDACTED]" line))
    (ok (contains-substring-p "ann" line))
    (ok (contains-substring-p "login" line))))

(deftest-parametrize redact-secrets-key-names
    ((key masked)
     (:password t)
     ("Password" t)
     (:db-password t)
     (:client-secret t)
     (:secret-key t)
     (:token t)
     ("access_token" t)
     ("Authorization" t)
     ("X-Api-Key" t)
     (:api-key t)
     ("apikey" t)
     (:user nil)
     (:max-tokens nil)
     (:tokenizer nil)
     (:key nil)
     (:message nil))
  (ok (equal (if masked "[REDACTED]" 42)
             (log-protocol:redact-secrets key 42))))

(deftest-parametrize redact-secrets-more-key-names
    ;; #22
    ((key value masked)
     ("accessToken" "p1" t)
     ("clientSecret" "p1" t)
     (:cookie "p1" t)
     (:passwd "p1" t)
     (:credential "p1" t)
     (:passphrase "p1" t)
     (:private-key "p1" t)
     (:passwords "p1" t)
     (:secrets "p1" t)
     (:refresh-tokens '("p1") t)
     (:max-tokens 5 nil)
     (:user "ann" nil))
  (ok (equal (if masked "[REDACTED]" value)
             (log-protocol:redact-secrets key value))))

(deftest-parametrize redact-secrets-searches-values
    ((value expected)
     ("login password=p1" "login password=[REDACTED]")
     ("postgres://u:p1@host/db" "postgres://u:[REDACTED]@host/db")
     ("3 tokens used" "3 tokens used")
     ('(:user "ann" :password "p1") "(:USER \"ann\" :PASSWORD \"[REDACTED]\")")
     ('(:user "ann") '(:user "ann"))
     (#(1 "token=p1") "#(1 \"token=[REDACTED])")
     (#(1 2) #(1 2)))
  (ok (equalp expected (log-protocol:redact-secrets :data value))))

(deftest redact-secrets-in-messages-and-tables
  (let ((table (make-hash-table :test 'equal)))
    (setf (gethash "apiKey" table) "hunter2"
          (gethash "user" table) "ann")
    (let ((line (with-redactors (('log-protocol:redact-secrets))
                  (capturing-log-output (out :layout :structured :format :sexp)
                    (log-protocol:info "login password=hunter2" :data table)))))
      (ng (contains-substring-p "hunter2" line))
      (ok (contains-substring-p "login" line))
      (ok (contains-substring-p "ann" line)))
    (ok (equal "hunter2" (gethash "apiKey" table)) "the caller's table is unchanged")))

(deftest redactors-see-the-message-as-message
  (let ((line (with-redactors (((lambda (key value)
                                  (if (and (eq key :message) (search "sk-" value))
                                      "key removed"
                                      value))))
                (capturing-log-output (out)
                  (log-protocol:info "using sk-123" :n 1)))))
    (ok (contains-substring-p " - key removed n=1" line))
    (ng (contains-substring-p "sk-123" line))))

(deftest redactors-chain-newest-first
  (let ((line (with-redactors (((lambda (key value) (if (eq key :n) (* value 10) value)))
                               ((lambda (key value) (if (eq key :n) (1+ value) value))))
                (capturing-log-output (out)
                  (log-protocol:info "chain" :n 1)))))
    (ok (contains-substring-p "n=20" line))))

(deftest named-redactor-replace-and-remove
  (with-redactors (((lambda (key value) (if (eq key :n) :first value)) :name :mask)
                   ((lambda (key value) (if (eq key :n) :second value)) :name :mask))
    (ok (= 1 (length log-protocol:*log-redactors*)))
    (ok (contains-substring-p "n=SECOND" (capturing-log-output (out)
                                           (log-protocol:info "masked" :n 1))))
    (ok (log-protocol:remove-redactor :mask))
    (ng (log-protocol:remove-redactor :mask))
    (ok (contains-substring-p "n=1" (capturing-log-output (out)
                                      (log-protocol:info "plain" :n 1))))))

(deftest redaction-leaves-the-callers-data-alone
  (let ((fields (list :password "hunter2")))
    (with-redactors (('log-protocol:redact-secrets))
      (capturing-log-output (out)
        (log-protocol:log-record :info "app" "login" fields)))
    (ok (equal '(:password "hunter2") fields))))

(deftest failing-redactor-writes-nothing
  (let ((line (with-redactors (((lambda (key value)
                                  (declare (ignore key value))
                                  (error "redactor broke"))))
                (capturing-log-output (out)
                  (ok (signals (log-protocol:info "login" :password "hunter2")))))))
    (ok (string= "" line))))

;;; Default sink: standard error. Standard output is the wire of a stdio JSON-RPC server.

(defun call-with-captured-output (function)
  "Call FUNCTION with no backend configured. Values: what it wrote to
*STANDARD-OUTPUT* and to *ERROR-OUTPUT*."
  (let ((log-protocol:*log-backend* nil)
        (log-protocol:*log-context* nil)
        (log-protocol:*log-layout* :text)
        (log-protocol:*log-serdes-format* :json)
        (log-protocol:*log-level* :info)
        (log-protocol:*log-filters* nil)
        (log-protocol:*log-async* nil)
        (out (make-string-output-stream))
        (err (make-string-output-stream)))
    (let ((*standard-output* out)
          (*error-output* err))
      (funcall function))
    (values (get-output-stream-string out)
            (get-output-stream-string err))))

(deftest-parametrize default-sink-is-standard-error
    ((setup) :ids ("unconfigured" "configure" "constructor" "make-instance")
     ((lambda ()))
     ((lambda () (log-protocol:configure :level :info)))
     ((lambda () (log-protocol:configure
                  :backend (log-protocol:make-stream-log-backend))))
     ((lambda () (log-protocol:configure
                  :backend (make-instance 'log-protocol:stream-log-backend)))))
  (multiple-value-bind (out err)
      (call-with-captured-output (lambda ()
                                   (funcall setup)
                                   (log-protocol:warn "careful")))
    (ok (string= "" out))
    (ok (contains-substring-p "careful" err))
    (ok (= 1 (count #\Newline err)))))

(deftest default-sink-outlives-a-rebinding
  (testing "a first record inside a rebinding of *error-output* does not pin that stream"
    (let ((inner (make-string-output-stream))
          (first-record nil))
      (multiple-value-bind (out err)
          (call-with-captured-output
           (lambda ()
             (let ((*error-output* inner))
               (log-protocol:warn "first"))
             (setf first-record (get-output-stream-string inner))
             (close inner)
             (log-protocol:warn "second")))
        ;; Rove itself may write to standard output while reporting an assertion.
        (ok (contains-substring-p "first" first-record))
        (ok (string= "" out))
        (ok (contains-substring-p "second" err))))))

(deftest explicit-stream-is-kept
  (multiple-value-bind (out err)
      (call-with-captured-output
       (lambda ()
         (log-protocol:configure :stream *standard-output*)
         (log-protocol:warn "asked for")))
    (ok (contains-substring-p "asked for" out))
    (ok (string= "" err))))

(deftest timestamp-is-rfc3339-from-datetime-protocol
  "log-protocol#10: datetime-protocol clock + PRINT-RFC3339, sub-second."
  (let ((line (datetime-protocol:with-fixed-clock
                  ((datetime-protocol:make-instant 1700000000 123000000))
                (capturing-log-output (out)
                  (log-protocol:info "stamped")))))
    (ok (contains-substring-p "2023-11-14T22:13:20.123" line) line)
    (ok (contains-substring-p "Z" line))))
