"""Sample multi-service app for the ECS Fargate sidecar-collector test.

Endpoints available on every role:
    GET /         identity payload
    GET /health   health status, excluded from tracing
    GET /work     manual span + structured log + counter + histogram + delay
    GET /error    error log, exception recorded on the span, controlled 500
    GET /process  do this role's work, then call this role's downstreams

Gateway only:
    GET /checkout          drive the full three-hop fan-out
    GET /checkout?fail=X   make role X return 500 so the error propagates up

Telemetry is configured at import time, before the app object exists, so that
FastAPI instrumentation binds to a real tracer provider.
"""

from __future__ import annotations

import logging
import os
import random
import time
from contextlib import asynccontextmanager
from typing import Any

import requests
from fastapi import FastAPI, Query, Request
from fastapi.responses import JSONResponse
from opentelemetry import trace
from opentelemetry.instrumentation.fastapi import FastAPIInstrumentor
from opentelemetry.instrumentation.requests import RequestsInstrumentor
from opentelemetry.trace import Status, StatusCode, format_trace_id

import telemetry
from roles import RoleSpec, current_role, downstream_url

RESOURCE = telemetry.configure_telemetry()

ROLE: RoleSpec = current_role()
TRACER = telemetry.get_tracer("app")
LOG = logging.getLogger("app")

DOWNSTREAM_TIMEOUT_SECONDS = float(os.getenv("DOWNSTREAM_TIMEOUT_SECONDS", "10"))


@asynccontextmanager
async def lifespan(_: FastAPI):
    LOG.info(
        "service starting",
        extra={"role": ROLE.name, "downstreams": list(ROLE.downstreams)},
    )
    yield
    LOG.info("service stopping, flushing telemetry", extra={"role": ROLE.name})
    telemetry.shutdown_telemetry()


app = FastAPI(title=f"fargate-otel-{ROLE.name}", lifespan=lifespan)

# /health is excluded so that ECS and load balancer probes do not bury the
# interesting traces. Kept overridable for demonstrations.
FastAPIInstrumentor.instrument_app(
    app,
    excluded_urls=os.getenv("OTEL_PYTHON_FASTAPI_EXCLUDED_URLS", "health"),
)
RequestsInstrumentor().instrument()

_session = requests.Session()


# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------


def _count(route: str, outcome: str) -> None:
    if telemetry.instruments is not None:
        telemetry.instruments.requests.add(
            1, {"service.role": ROLE.name, "route": route, "outcome": outcome}
        )


def _count_error(route: str, kind: str) -> None:
    if telemetry.instruments is not None:
        telemetry.instruments.errors.add(
            1, {"service.role": ROLE.name, "route": route, "error.kind": kind}
        )


def _current_trace_id() -> str | None:
    context = trace.get_current_span().get_span_context()
    return format_trace_id(context.trace_id) if context.is_valid else None


def _do_local_work(route: str) -> float:
    """Run this role's simulated unit of work inside a manual child span."""
    low, high = ROLE.work_delay_ms
    with TRACER.start_as_current_span(ROLE.work_span) as span:
        for key, value in ROLE.attributes.items():
            span.set_attribute(key, value)
        span.set_attribute("app.service.role", ROLE.name)
        span.set_attribute("app.route", route)

        with telemetry.Timer() as timer:
            time.sleep(random.uniform(low, high) / 1000.0)

        span.set_attribute("app.work.duration_ms", round(timer.elapsed * 1000, 3))

    telemetry.record_work(ROLE.name, route, timer.elapsed)
    return timer.elapsed


def _call_downstream(name: str, fail: str | None) -> dict[str, Any]:
    """Call one downstream /process.

    The requests instrumentation injects the W3C traceparent header, which is
    what stitches the hops of the trace together across Fargate tasks. No
    manual header handling is needed here.
    """
    url = f"{downstream_url(name)}/process"
    params = {"fail": fail} if fail else None

    with telemetry.Timer() as timer:
        try:
            response = _session.get(
                url, params=params, timeout=DOWNSTREAM_TIMEOUT_SECONDS
            )
            body: dict[str, Any]
            try:
                body = response.json()
            except ValueError:
                body = {"raw": response.text[:500]}
            result = {
                "service": name,
                "status_code": response.status_code,
                "body": body,
            }
        except requests.RequestException as exc:
            _count_error("downstream", type(exc).__name__)
            LOG.error(
                "downstream call failed",
                extra={"downstream": name, "url": url, "error": str(exc)},
            )
            result = {"service": name, "status_code": None, "error": str(exc)}

    if telemetry.instruments is not None:
        telemetry.instruments.downstream_duration.record(
            timer.elapsed,
            {
                "service.role": ROLE.name,
                "downstream": name,
                "status_code": str(result.get("status_code")),
            },
        )
    return result


def _fan_out(route: str, fail: str | None) -> tuple[list[dict[str, Any]], bool]:
    """Call every downstream sequentially and report whether any failed.

    Sequential on purpose: concurrent calls from a sync endpoint would need
    explicit context propagation into worker threads, which is a distraction
    from the deployment pattern being tested.
    """
    results = [_call_downstream(name, fail) for name in ROLE.downstreams]
    any_failed = any(
        r.get("status_code") is None or int(r["status_code"]) >= 500 for r in results
    )
    if any_failed:
        span = trace.get_current_span()
        span.set_status(Status(StatusCode.ERROR, "downstream failure"))
        span.set_attribute("app.downstream.failed", True)
    return results, any_failed


def _identity() -> dict[str, Any]:
    return {
        "service": telemetry.SERVICE_NAME,
        "role": ROLE.name,
        "version": telemetry.SERVICE_VERSION,
        "approach": RESOURCE.attributes.get("app.otel.approach"),
        "task_arn": RESOURCE.attributes.get("aws.ecs.task.arn"),
        "availability_zone": RESOURCE.attributes.get("cloud.availability_zone"),
        "instance": RESOURCE.attributes.get("service.instance.id"),
    }


# ---------------------------------------------------------------------------
# Routes
# ---------------------------------------------------------------------------


@app.get("/")
def root() -> dict[str, Any]:
    _count("/", "ok")
    return {
        "message": f"ECS Fargate OpenTelemetry sample, role={ROLE.name}",
        "downstreams": list(ROLE.downstreams),
        **_identity(),
    }


@app.get("/health")
def health() -> dict[str, str]:
    return {"status": "ok", "role": ROLE.name}


@app.get("/work")
def work() -> dict[str, Any]:
    """Local-only telemetry generator: one span, one log, one counter, one histogram."""
    elapsed = _do_local_work("/work")
    LOG.info(
        "work unit completed",
        extra={
            "role": ROLE.name,
            "duration_ms": round(elapsed * 1000, 3),
            "work_span": ROLE.work_span,
        },
    )
    _count("/work", "ok")
    return {
        "status": "ok",
        "role": ROLE.name,
        "duration_ms": round(elapsed * 1000, 3),
        "trace_id": _current_trace_id(),
    }


@app.get("/error")
def error() -> JSONResponse:
    """Controlled 500 with an exception recorded on the active span."""
    span = trace.get_current_span()
    exc = RuntimeError(f"intentional failure injected in role {ROLE.name}")
    span.record_exception(exc)
    span.set_status(Status(StatusCode.ERROR, str(exc)))
    span.set_attribute("app.error.intentional", True)

    LOG.error(
        "intentional error endpoint invoked",
        extra={"role": ROLE.name, "error": str(exc)},
    )
    _count("/error", "error")
    _count_error("/error", "intentional")

    return JSONResponse(
        status_code=500,
        content={
            "status": "error",
            "role": ROLE.name,
            "detail": str(exc),
            "trace_id": _current_trace_id(),
        },
    )


@app.get("/process")
def process(
    fail: str | None = Query(
        default=None,
        description="Role name that should fail, propagated to downstreams",
    ),
) -> JSONResponse:
    """This role's unit of work, then its downstreams. Present on every role."""
    _do_local_work("/process")

    if fail == ROLE.name:
        span = trace.get_current_span()
        exc = RuntimeError(f"injected failure in {ROLE.name}")
        span.record_exception(exc)
        span.set_status(Status(StatusCode.ERROR, str(exc)))
        LOG.error(
            "injected downstream failure",
            extra={"role": ROLE.name, "requested_failure": fail},
        )
        _count("/process", "error")
        _count_error("/process", "injected")
        return JSONResponse(
            status_code=500,
            content={
                "status": "error",
                "role": ROLE.name,
                "detail": str(exc),
                "trace_id": _current_trace_id(),
            },
        )

    results, any_failed = _fan_out("/process", fail)

    LOG.info(
        "process completed",
        extra={
            "role": ROLE.name,
            "downstream_count": len(results),
            "downstream_failed": any_failed,
        },
    )
    _count("/process", "error" if any_failed else "ok")

    return JSONResponse(
        status_code=500 if any_failed else 200,
        content={
            "status": "error" if any_failed else "ok",
            "role": ROLE.name,
            "trace_id": _current_trace_id(),
            "downstreams": results,
        },
    )


@app.get("/checkout")
def checkout(
    fail: str | None = Query(
        default=None, description="Role name that should fail: orders, inventory, payments"
    ),
) -> JSONResponse:
    """Primary trace generator. Only meaningful on the gateway role."""
    if not ROLE.downstreams:
        _count("/checkout", "ok")
        return JSONResponse(
            status_code=200,
            content={
                "status": "ok",
                "role": ROLE.name,
                "note": "leaf role has no downstreams; use /work or /process",
                "trace_id": _current_trace_id(),
            },
        )

    _do_local_work("/checkout")
    results, any_failed = _fan_out("/checkout", fail)

    LOG.info(
        "checkout completed",
        extra={
            "role": ROLE.name,
            "requested_failure": fail,
            "downstream_failed": any_failed,
        },
    )
    _count("/checkout", "error" if any_failed else "ok")

    return JSONResponse(
        status_code=500 if any_failed else 200,
        content={
            "status": "error" if any_failed else "ok",
            "role": ROLE.name,
            "trace_id": _current_trace_id(),
            "hops": results,
        },
    )


@app.exception_handler(Exception)
async def unhandled_exception_handler(request: Request, exc: Exception) -> JSONResponse:
    LOG.error(
        "unhandled exception",
        extra={"role": ROLE.name, "path": request.url.path},
        exc_info=(type(exc), exc, exc.__traceback__),
    )
    _count_error(request.url.path, type(exc).__name__)
    return JSONResponse(
        status_code=500,
        content={"status": "error", "role": ROLE.name, "detail": "internal server error"},
    )
