# log-protocol

CLOS logging protocol for [cl-stack](https://github.com/egao1980/cl-stack).

**Protocol owns:** level gate, filters, redaction, async dispatch, layout (text / structured via serdes).  
**Product backends are separate repos.** In-tree: **`stream-log-backend`** (tests / default writer). log4cl / vom live in [`log-backend-log4cl`](https://github.com/egao1980/log-backend-log4cl) and [`log-backend-vom`](https://github.com/egao1980/log-backend-vom).

| System | Role |
|--------|------|
| `log-protocol` (`stack-log`) | API + level / filters / redaction / async + stream sink |
| [`log-backend-log4cl`](https://github.com/egao1980/log-backend-log4cl) | default backend (auto-select) |
| [`log-backend-vom`](https://github.com/egao1980/log-backend-vom) | alternate (`use-vom-backend`) |

With no backend configured (and in `configure` without `:stream` / `:file`), records go to **standard error**: the current `*error-output*` at each write, never standard output, which is the wire of a stdio JSON-RPC / MCP server. For standard output pass `:stream *standard-output*`.

## Quick use

```lisp
(asdf:load-system "log-backend-log4cl")
(stack-log:configure :level :info :layout :text)
(stack-log:info "started" :port 8080)

;; filter
(stack-log:add-filter (lambda (level logger msg fields)
                        (declare (ignore level logger fields))
                        (not (search "password" msg)))
                      :name :no-secrets)

;; async (protocol mailbox + worker; flush before exit)
(stack-log:configure :async t)
(stack-log:info "queued")
(stack-log:flush)
(stack-log:shutdown-async)
```

Structured:

```lisp
(asdf:load-system "sexp-protocol")
(stack-log:configure :layout :structured :format :sexp)
(stack-log:with-context (:request-id "abc")
  (stack-log:info "handled" :status 200))
```

## Logger name

`info`, `warn` and friends log as the package the call is **compiled in**, so a library's lines carry the library's name in any application, and filters can match on it. Through a function value (`info` kept in a variable, passed to `mapc`) the caller is unknown and the name is `*package*` at run time. `(funcall #'stack-log:info ...)` and `(apply #'stack-log:info ...)` can go either way: a compiler may turn them into a direct call, as CCL does for `(apply #'stack-log:info "m" (list :n 1))`. When the level or the fields are computed, name the logger with `log-record`:

```lisp
(stack-log:log-record level "MY-LIBRARY" "request done" (list :status 200))
```

Code built against 0.2.x has to be recompiled to get its own name (ASDF does this).

## Redaction

A redactor is a function of a key and a value that returns the value to log. It runs for every field, `with-context` fields included, and for the message (key `:message`), after the filters and before the async queue and any backend.

```lisp
(stack-log:add-redactor 'stack-log:redact-secrets :name :secrets)
(stack-log:info "login" :user "ann" :password "hunter2")
;; ... INFO MY-APP - login user=ann password=[REDACTED]

(stack-log:add-redactor (lambda (key value)
                          (if (eq key :email) "[EMAIL]" value))
                        :name :email)
(stack-log:remove-redactor :email)
```

`redact-secrets` (0.4.0) uses the rules of [redaction-protocol](https://github.com/egao1980/redaction-protocol):

- A field with a secret key (`:db-password`, `"X-Api-Key"`, `accessToken`, `:cookie`) is logged as `[REDACTED]`; `:max-tokens 5` is left alone.
- Secrets inside other strings and the message are replaced: `password=p1`, `postgres://u:p1@host`.
- A list or vector that holds a secret is logged as its printed text, redacted. A table is logged as a redacted copy. Other objects are not looked into.

None is installed by default. An error in a redactor goes to the caller and the record is not written.

## License

MIT — see [LICENSE](LICENSE).
