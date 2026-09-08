#!/bin/sh
# Wait for the OTel Collector sidecar, then hand PID 1 to uvicorn.
#
# Why this exists: the official otel/opentelemetry-collector-contrib image is
# distroless with no shell, so an ECS healthCheck command cannot run inside it.
# That means `dependsOn: [{ condition: HEALTHY }]` is not available for the
# sidecar and ECS will happily start the app before the collector is listening.
# Any spans, metrics or logs exported in that window are lost.
#
# Rather than add a custom collector image just to get a health check, the app
# blocks here until the OTLP receiver accepts a TCP connection. Python is
# already in the image, so this needs no extra dependencies.
#
# Configure with:
#   OTEL_WAIT_FOR_HOSTPORT   host:port to probe, e.g. localhost:4318.
#                            Unset or empty disables waiting.
#   OTEL_WAIT_TIMEOUT_SECONDS  give up and start anyway (default 30).
set -eu

if [ -n "${OTEL_WAIT_FOR_HOSTPORT:-}" ]; then
    python - <<'PY'
import os
import socket
import sys
import time

target = os.environ["OTEL_WAIT_FOR_HOSTPORT"]
host, _, port = target.partition(":")
port = int(port or "4318")
timeout = float(os.environ.get("OTEL_WAIT_TIMEOUT_SECONDS", "30"))

deadline = time.monotonic() + timeout
attempt = 0
while time.monotonic() < deadline:
    attempt += 1
    try:
        with socket.create_connection((host, port), timeout=2):
            print(
                f"collector reachable at {host}:{port} after {attempt} attempt(s)",
                file=sys.stderr,
            )
            sys.exit(0)
    except OSError:
        time.sleep(0.5)

# Deliberately not fatal. A missing collector should degrade telemetry, not
# take the service down.
print(
    f"collector at {host}:{port} not reachable within {timeout}s, starting anyway",
    file=sys.stderr,
)
PY
fi

# --workers 1 is deliberate. The Python SDK's BatchSpanProcessor and
# PeriodicExportingMetricReader are not fork-safe, and uvicorn's own --workers
# uses spawn, which defeats the usual register_at_fork workaround. Scale by
# raising the ECS service desired count instead of by adding workers.
#
# Access logging is left on. uvicorn's protocols decide whether to emit access
# records via access_logger.hasHandlers(), and telemetry.py attaches the root
# JSON handler and re-enables propagation, so --no-access-log would not
# actually suppress them. They are trace correlated, so they are worth having.
exec uvicorn main:app \
    --host 0.0.0.0 \
    --port "${APP_PORT:-8000}" \
    --workers 1 \
    --timeout-graceful-shutdown "${GRACEFUL_SHUTDOWN_SECONDS:-20}"
