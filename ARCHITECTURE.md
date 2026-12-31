# Architecture — django-traceid

## Purpose

End-to-end request/trace id propagation for Django. Every log line emitted while
handling a request carries the same `trace_id`, so a full flow (HTTP → services →
ORM → background jobs → pub/sub) can be retraced with a single query in Loki,
Kibana or Sentry. The package is project-agnostic and zero-config: it touches no
existing service and does no monkey-patching. Async- and thread-safe via
`contextvars.ContextVar` (not `threading.local`).

## Stack

- **Language:** Python 3.12+ (hard floor — uses PEP 695 generic syntax; tested on 3.14).
- **Framework:** Django 4.2+ (new-style middleware, `import_string`, the
  `setting_changed` signal, `AppConfig`).
- **Runtime dependency:** `Django>=4.2` only (see `pyproject.toml`).
- **Dev tooling:** pytest, pytest-django, pytest-cov, ruff, mypy, django-stubs.
- **Packaging:** `pyproject.toml` (src layout), ships `py.typed` (typed package).

## Layout

- `src/django_traceid/` — the package (src layout):
  - `__init__.py` — public API re-exports and `__version__` (from installed metadata).
  - `context.py` — `ContextVar`-backed trace id storage: `get_trace_id`,
    `set_trace_id`, `reset_trace_id`, `trace_context`, `generate_trace_id`.
  - `middleware.py` — `TraceIdMiddleware` (reads/sets request/response headers).
  - `filters.py` — `TraceIdFilter` logging filter (injects `trace_id` into records).
  - `conf.py` — settings access with defaults (`REQUEST_HEADER`/`RESPONSE_HEADER`
    = `X-Request-ID`, `GENERATOR` = `django_traceid.context.generate_trace_id`,
    plus a `SENTRY_TAG` option) reloaded on the `setting_changed` signal.
  - `apps.py` — Django `AppConfig`.
  - `rq.py` — background-job propagation: `TRACE_KWARG`, `enqueue_with_trace`,
    `restore_trace_context`, `trace_aware`.
- `tests/` — pytest suite (settings, urls, and tests incl. `test_rq.py`).
- `examples/demo/` — minimal Django demo project.
- `docs/`, `standards/`, `legal/`, `scripts/` — supporting material.
- Root: `README.md`, `AGENTS.md`, `CLAUDE.md`, `CONTRIBUTING.md`, `CHANGELOG.md`,
  `Makefile`, `Dockerfile.test`, `Dockerfile.typecheck`, `pyproject.toml`,
  `.pre-commit-config.yaml`, `cliff.toml`, `GitVersion.yml`.

## Entrypoints

This is a library, not an application. Integration points:

- **Public API:** `from django_traceid import ...` — `TraceIdMiddleware`,
  `TraceIdFilter`, `get_trace_id`/`set_trace_id`/`reset_trace_id`/`trace_context`,
  `generate_trace_id`, and the RQ helpers (`enqueue_with_trace`,
  `restore_trace_context`, `trace_aware`, `TRACE_KWARG`).
- **Middleware:** add `TraceIdMiddleware` to Django `MIDDLEWARE`.
- **Logging:** wire `TraceIdFilter` into `LOGGING` and reference `%(trace_id)s`
  (plain formatter) or the field directly (JSON).

## Data / external deps

- No database, no persistence: the trace id lives only in a request-scoped
  `ContextVar`.
- **HTTP headers:** reads incoming `REQUEST_HEADER` (default `X-Request-ID`) and
  sets outgoing `RESPONSE_HEADER` (default `X-Request-ID`); reuses the incoming id
  when present, otherwise generates one via the configured `GENERATOR`.
- **Optional Sentry:** when `SENTRY_TAG` is enabled and `sentry_sdk` is present in
  the host project, tags the current Sentry scope (soft/optional integration).
- **Optional RQ / background jobs:** helpers in `rq.py` carry the trace id across
  enqueue/execute boundaries.

## Internal design

> Tags: **FACT** (verified in source), **INFERENCE** (reasoned from code).

### Core mechanism — the context var (FACT)

`context.py` holds a module-level `ContextVar` for the current trace id. Because it is a
`ContextVar` (not `threading.local`), the value is isolated **per thread and per asyncio
task**, with zero dependency on Django. `set_trace_id` returns a token; `reset_trace_id(token)`
restores the previous value; `trace_context(trace_id)` is a context manager that binds for a
`with` block and restores afterward, treating `None` as a no-op.
`generate_trace_id` returns a UUID v4 as 32 lowercase hex chars (no dashes).

### HTTP flow — `TraceIdMiddleware` (FACT)

Per request (`middleware.py`):
1. Read the incoming id from the configured request header (`REQUEST_HEADER`, default
   `X-Request-ID`) via `request.META`. If `TRUST_INCOMING_HEADER` is true and the raw value
   passes validation, reuse it; otherwise generate a fresh id.
2. Validation of an incoming id: non-empty, length `<= INCOMING_MAX_LENGTH` (default 200), and
   matching the url-safe token pattern `_VALID_INCOMING` (`[A-Za-z0-9_.-]+`, per `middleware.py`).
   This is a **log-injection guard** (INFERENCE from comments + `README.md`).
3. Bind the id to the context, expose it as `request.trace_id`, call the handler, then set the
   `RESPONSE_HEADER` (default `X-Request-ID`) on the response, and reset the context.
4. Optionally tag Sentry (see “Configuration surface”).

**Sync + async** (FACT): the middleware advertises itself as both sync- and async-capable
(`asgiref` `iscoroutinefunction` / `markcoroutinefunction`) and adapts to the wrapped handler,
so it works under WSGI and ASGI.

**Streaming bodies** (FACT): for a sync streaming response the id stays bound until the body is
fully produced — the middleware wraps `streaming_content` in a generator that resets the id only
once the stream is exhausted, so log lines emitted mid-stream still carry it. Async streams are
left to the default reset (their body is iterated within the ASGI task scope).

### Logging integration — `TraceIdFilter` (FACT)

`filters.py`: a `logging.Filter` whose `filter()` sets an attribute (name from
`LOG_RECORD_ATTR`, default `trace_id`) to the current id, or `""` when outside a request
context, and always returns `True` (never drops a record). Formatters can reference the field
(`%(trace_id)s` or a JSON field) without raising. Wiring is done in the host project's
`LOGGING` config (see `README.md`).

### Cross-boundary propagation — `rq.py` (FACT, optional)

A `ContextVar` does not survive a fork/serialize, so the id travels as job metadata:
- `enqueue_with_trace(queue, func, ...)` injects the current id as the `TRACE_KWARG`
  (`_trace_id`) kwarg; an explicit `_trace_id` already in kwargs is preserved.
- `trace_aware` decorator: on the worker, pops `_trace_id` from kwargs (keeping the wrapped
  function's real signature), binds it for the call, then resets.
- `restore_trace_context(trace_id)` binds an id for a manual consumer loop (Redis/MQTT), returns
  the reset token (or `None` when falsy).
- Duck-typed: only requires the queue to expose `enqueue(func, *args, **kwargs)`, so RQ is
  **not imported** — no hard dependency. Celery/threads are supported by the same pattern
  (INFERENCE from docstring, not separately tested here — see TESTING.md).

### Configuration surface — `conf.py` (FACT)

All knobs live under one `TRACEID` dict in host Django settings; every key is optional. See
REQUIREMENTS.md for the full table. `traceid_settings` is a lazy accessor merging `DEFAULTS`
with the host dict, resolving import-string keys (`GENERATOR`) via `import_string`, caching
results, and reloading on the `setting_changed` signal (`_reload_on_change` receiver) — which
makes `override_settings` work in tests (INFERENCE).

Sentry tagging (`SENTRY_TAG`, default per `conf.py DEFAULTS`) is dependency-free: the middleware
imports the host project's own `sentry-sdk` lazily and skips silently if absent; on sentry-sdk
>= 2.0 it tags the per-request isolation scope so the id does not leak across requests sharing a
worker, falling back to the global tag otherwise (FACT, `middleware.py:_tag_sentry`).

### Dependency & portability posture (FACT)

- Runtime deps: Django only (`pyproject.toml`). `rq`, `sentry-sdk` are host-provided/optional.
- No monkey-patching; existing services untouched; enrichment is via a stdlib logging filter.
- Type-checked `mypy --strict`; ships `py.typed` marker (`Typing :: Typed` classifier).

## Build & test

Real commands (from `Makefile` / `pyproject.toml`):

```bash
make install       # pip install -e ".[dev]"
make test          # pytest (coverage: --cov-fail-under=85)
make test-cov      # tests with coverage
make lint          # ruff
make format        # ruff auto-format
make typecheck     # mypy in Docker (Dockerfile.typecheck)
make docker-test   # tests in Docker (Dockerfile.test), CI-compatible
make pre-commit    # pre-commit run --all-files
make ci            # lint + typecheck + test
```
