(defsystem "log-protocol"
  :version "0.4.1"
  :description "CLOS logging protocol for cl-stack (level, filters, redaction, async; sinks via backends)"
  :author "Nikolai Matiushev"
  :license "MIT"
  :depends-on ("serdes-protocol" "bordeaux-threads" (:version "datetime-protocol" "0.5.1") (:version "redaction-protocol" "0.1.0"))
  :properties (:cl-repo (:ci (:with ("log-backend-log4cl" "log-backend-vom"))))
  :serial t
  :pathname "src"
  :components ((:file "package")
               (:file "protocol"))
  :in-order-to ((test-op (test-op "log-protocol/tests"))))

(defsystem "log-protocol/tests"
  :depends-on ("log-protocol" "sexp-protocol" (:version "rove" "0.15.1") (:version "rove-fixtures" "0.1.2"))
  :pathname "tests"
  :serial t
  :components ((:file "package")
               (:file "log-test"))
  :perform (test-op (o c)
             (unless (symbol-call :rove :run c)
               (error "tests failed for ~A" (component-name c)))))
