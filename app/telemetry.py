"""OpenTelemetry bootstrap for the ECS Fargate sample services.

This module is deliberately configured almost entirely through standard OTEL_*
environment variables so that the exact same container image can run in every
deployment approach (sidecar collector, direct OTLP, central collector) with no
code change. Only the endpoint and a handful of resource attributes differ.

Signals produced:
  traces  - FastAPI server spans, requests client spans, manual work spans
  metrics - a request counter, an error counter, and a latency histogram
  logs    - OTLP log records, plus structured JSON on stdout for CloudWatch

See outputs/otel-sdk-fargate-instrumentation-guide.md for the reasoning behind
the choices made here.
"""

from __future__ import annotations

import json
import logging
import os
import socket
import sys
import time
from datetime import datetime, timezone
from typing import Any

from opentelemetry import metrics, trace
from opentelemetry.exporter.otlp.proto.http._log_exporter import OTLPLogExporter
from opentelemetry.exporter.otlp.proto.http.metric_exporter import OTLPMetricExporter
from opentelemetry.exporter.otlp.proto.http.trace_exporter import OTLPSpanExporter
from opentelemetry.sdk._logs import LoggerProvider, LoggingHandler
from opentelemetry.sdk._logs.export import BatchLogRecordProcessor
from opentelemetry.sdk.metrics import MeterProvider
from opentelemetry.sdk.metrics.export import PeriodicExportingMetricReader
from opentelemetry.sdk.resources import (
    TELEMETRY_SDK_LANGUAGE,
    TELEMETRY_SDK_NAME,
    TELEMETRY_SDK_VERSION,
    OTELResourceDetector,
    ProcessResourceDetector,
    Resource,
    ResourceDetector,
    get_aggregated_resources,
)
from opentelemetry.sdk.trace import TracerProvider
from opentelemetry.sdk.trace.export import BatchSpanProcessor
from opentelemetry.sdk.version import __version__ as OTEL_SDK_VERSION
from opentelemetry.trace import format_span_id, format_trace_id

LOGGER = logging.getLogger("telemetry")

SERVICE_ROLE = os.getenv("SERVICE_ROLE", "gateway")
SERVICE_NAME = os.getenv("OTEL_SERVICE_NAME", f"fargate-python-{SERVICE_ROLE}")
SERVICE_VERSION = os.getenv("SERVICE_VERSION", "0.1.0")

_providers: dict[str, Any] = {}
_otlp_log_handler: LoggingHandler | None = None


# ---------------------------------------------------------------------------
# Resource
# ---------------------------------------------------------------------------


def _default_attributes() -> dict[str, Any]:
    """Lowest-precedence resource attributes.

    Anything set through OTEL_SERVICE_NAME or OTEL_RESOURCE_ATTRIBUTES wins
    over these, because the env detector is merged on top.

    env_name, cluster, source and gc_env_type are the resource attributes
    groundcover reads to populate its env, cluster and source fields. They are
    ordinary resource attributes, not groundcover-specific SDK config.
    """
    return {
        "service.name": SERVICE_NAME,
        "service.version": SERVICE_VERSION,
        "service.namespace": os.getenv("SERVICE_NAMESPACE", "ecs-otel-test"),
        "service.instance.id": os.getenv("HOSTNAME") or socket.gethostname(),
        "deployment.environment": os.getenv("DEPLOYMENT_ENVIRONMENT", "staging"),
        "app.service.role": SERVICE_ROLE,
        "app.otel.approach": os.getenv("OTEL_APPROACH", "sidecar-collector"),
        "env_name": os.getenv("GC_ENV_NAME", "ecs-otel-test"),
        "cluster": os.getenv("GC_CLUSTER", "ecs-fargate-otel-test"),
        "source": os.getenv("GC_SOURCE", "aws-ecs-fargate"),
        "gc_env_type": os.getenv("GC_ENV_TYPE", "ecs"),
    }


def _build_resource() -> Resource:
    detectors: list[ResourceDetector] = [
        OTELResourceDetector(),
        ProcessResourceDetector(),
    ]

    # The ECS detector calls the task metadata endpoint, which only exists
    # inside a real task. Skipping it locally avoids a startup stall.
    if os.getenv("ECS_CONTAINER_METADATA_URI_V4") or os.getenv("ECS_CONTAINER_METADATA_URI"):
        try:
            from opentelemetry.sdk.extension.aws.resource.ecs import (
                AwsEcsResourceDetector,
            )

            detectors.append(AwsEcsResourceDetector(raise_on_error=False))
        except Exception:  # pragma: no cover - defensive, never fail startup
            LOGGER.warning("aws_ecs resource detector unavailable", exc_info=True)

    # initial_resource is the *lowest* priority input: get_aggregated_resources
    # merges each detector on top of it, and merge lets the incoming side win.
    # Passing it explicitly also avoids the default of Resource.create(), which
    # would stamp service.name="unknown_service" and clobber our value.
    initial = Resource(
        {
            TELEMETRY_SDK_LANGUAGE: "python",
            TELEMETRY_SDK_NAME: "opentelemetry",
            TELEMETRY_SDK_VERSION: OTEL_SDK_VERSION,
            **_default_attributes(),
        }
    )
    return get_aggregated_resources(detectors, initial_resource=initial)


# ---------------------------------------------------------------------------
# Structured stdout logging
# ---------------------------------------------------------------------------

_RESERVED_LOG_FIELDS = frozenset(logging.LogRecord("", 0, "", 0, "", None, None).__dict__) | {
    "message",
    "asctime",
    "taskName",
}


class JsonFormatter(logging.Formatter):
    """Emit one JSON object per line, including trace correlation IDs.

    On Fargate a collector sidecar cannot read another container's stdout, so
    these lines reach CloudWatch through the awslogs driver rather than through
    the OTel pipeline. Including trace_id keeps them joinable to traces.
    """

    def format(self, record: logging.LogRecord) -> str:
        payload: dict[str, Any] = {
            "timestamp": datetime.fromtimestamp(record.created, timezone.utc).isoformat(),
            "level": record.levelname,
            "logger": record.name,
            "message": record.getMessage(),
            "service_name": SERVICE_NAME,
            "service_role": SERVICE_ROLE,
        }

        span_context = trace.get_current_span().get_span_context()
        if span_context.is_valid:
            payload["trace_id"] = format_trace_id(span_context.trace_id)
            payload["span_id"] = format_span_id(span_context.span_id)

        for key, value in record.__dict__.items():
            if key not in _RESERVED_LOG_FIELDS and not key.startswith("_"):
                payload[key] = value

        if record.exc_info:
            payload["exception"] = self.formatException(record.exc_info)

        return json.dumps(payload, default=str)


class _ExcludeOtelInternalLogs(logging.Filter):
    """Prevent exporter diagnostics from recursively entering the exporter.

    Internal OTel logs still go to the stdout handler and therefore CloudWatch.
    Sending an OTLP export failure through the same failing OTLP exporter would
    otherwise create a feedback loop precisely when the endpoint or key is bad.
    """

    def filter(self, record: logging.LogRecord) -> bool:
        return not record.name.startswith("opentelemetry.")


def _configure_logging(logger_provider: LoggerProvider) -> None:
    global _otlp_log_handler

    level = getattr(logging, os.getenv("LOG_LEVEL", "INFO").upper(), logging.INFO)

    stdout_handler = logging.StreamHandler(sys.stdout)
    stdout_handler.setFormatter(JsonFormatter())

    # Sends the same records through OTLP so they arrive in groundcover as
    # application logs alongside traces and metrics.
    otlp_handler = LoggingHandler(level=level, logger_provider=logger_provider)
    otlp_handler.addFilter(_ExcludeOtelInternalLogs())
    _otlp_log_handler = otlp_handler

    root = logging.getLogger()
    root.handlers.clear()
    root.addHandler(stdout_handler)
    root.addHandler(otlp_handler)
    root.setLevel(level)

    # uvicorn installs its own handlers; make them propagate to root instead so
    # access logs are JSON formatted and trace correlated too.
    for name in ("uvicorn", "uvicorn.error", "uvicorn.access"):
        uvicorn_logger = logging.getLogger(name)
        uvicorn_logger.handlers.clear()
        uvicorn_logger.propagate = True


# ---------------------------------------------------------------------------
# Instruments
# ---------------------------------------------------------------------------


class Instruments:
    """Application metrics: one counter, one error counter, one histogram."""

    def __init__(self, meter: metrics.Meter) -> None:
        self.requests = meter.create_counter(
            "app.requests",
            unit="{request}",
            description="Requests handled, by role, route and outcome",
        )
        self.errors = meter.create_counter(
            "app.errors",
            unit="{error}",
            description="Handled errors, by role and route",
        )
        self.duration = meter.create_histogram(
            "app.work.duration",
            unit="s",
            description="Wall clock duration of simulated work units",
        )
        self.downstream_duration = meter.create_histogram(
            "app.downstream.duration",
            unit="s",
            description="Wall clock duration of calls to downstream services",
        )


instruments: Instruments | None = None


# ---------------------------------------------------------------------------
# Bootstrap and shutdown
# ---------------------------------------------------------------------------


def configure_telemetry() -> Resource:
    """Initialise providers. Must run before the first span is created.

    The OTLP exporters read OTEL_EXPORTER_OTLP_ENDPOINT, _HEADERS, _PROTOCOL
    and the per-signal overrides from the environment, so no endpoint appears
    in this file. In the sidecar approach the endpoint is http://localhost:4318.
    """
    global instruments

    if _providers:
        return _providers["resource"]

    resource = _build_resource()

    tracer_provider = TracerProvider(resource=resource)
    tracer_provider.add_span_processor(BatchSpanProcessor(OTLPSpanExporter()))
    trace.set_tracer_provider(tracer_provider)

    metric_reader = PeriodicExportingMetricReader(
        OTLPMetricExporter(),
        export_interval_millis=int(os.getenv("OTEL_METRIC_EXPORT_INTERVAL", "15000")),
    )
    meter_provider = MeterProvider(resource=resource, metric_readers=[metric_reader])
    metrics.set_meter_provider(meter_provider)

    logger_provider = LoggerProvider(resource=resource)
    logger_provider.add_log_record_processor(BatchLogRecordProcessor(OTLPLogExporter()))
    _configure_logging(logger_provider)

    instruments = Instruments(metrics.get_meter("app.instruments"))

    _providers.update(
        resource=resource,
        tracer=tracer_provider,
        meter=meter_provider,
        logger=logger_provider,
    )

    LOGGER.info(
        "telemetry configured",
        extra={
            "otlp_endpoint": os.getenv("OTEL_EXPORTER_OTLP_ENDPOINT", "<unset>"),
            "detected_ecs": bool(os.getenv("ECS_CONTAINER_METADATA_URI_V4")),
            "resource_attribute_count": len(resource.attributes),
        },
    )
    return resource


def shutdown_telemetry() -> None:
    """Flush and stop all three pipelines.

    ECS reverses dependsOn ordering on shutdown, so with the app declaring a
    dependency on the collector the app receives SIGTERM first and the sidecar
    is still accepting OTLP while this runs. uvicorn turns SIGTERM into a
    lifespan shutdown event, which is what calls this.
    """
    global _otlp_log_handler

    for name in ("tracer", "meter", "logger"):
        provider = _providers.get(name)
        if provider is None:
            continue
        try:
            if hasattr(provider, "force_flush"):
                provider.force_flush()
            if name == "logger" and _otlp_log_handler is not None:
                # Uvicorn emits its own shutdown logs after the lifespan hook
                # returns. Remove the closed OTLP handler so those records keep
                # going to stdout without producing "Shutdown called" warnings.
                logging.getLogger().removeHandler(_otlp_log_handler)
                _otlp_log_handler = None
            provider.shutdown()
        except Exception:  # pragma: no cover - shutdown must never raise
            LOGGER.warning("error shutting down %s provider", name, exc_info=True)


def get_tracer(name: str = "app") -> trace.Tracer:
    return trace.get_tracer(name)


def record_work(role: str, route: str, seconds: float) -> None:
    if instruments is not None:
        instruments.duration.record(seconds, {"service.role": role, "route": route})


class Timer:
    """Context manager returning elapsed seconds, used for histograms."""

    def __enter__(self) -> "Timer":
        self._start = time.perf_counter()
        self.elapsed = 0.0
        return self

    def __exit__(self, *exc_info: object) -> None:
        self.elapsed = time.perf_counter() - self._start
