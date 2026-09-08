# Single image for all four service roles; SERVICE_ROLE selects behaviour.
# Build from the repository root:
#   docker buildx build --platform linux/arm64 -f docker/Dockerfile -t <tag> .
#
# Fargate runs this on ARM64 by default in this project (see the
# fargate_cpu_architecture Terraform variable), which matches Apple Silicon
# and avoids a slow cross-platform build.

FROM python:3.12-slim AS builder

ENV PIP_DISABLE_PIP_VERSION_CHECK=1 \
    PIP_NO_CACHE_DIR=1

RUN python -m venv /opt/venv
ENV PATH="/opt/venv/bin:${PATH}"

COPY app/requirements.txt /tmp/requirements.txt
RUN pip install --no-cache-dir -r /tmp/requirements.txt


FROM python:3.12-slim

ENV PYTHONUNBUFFERED=1 \
    PYTHONDONTWRITEBYTECODE=1 \
    PATH="/opt/venv/bin:${PATH}" \
    APP_PORT=8000

# Non-root. Fargate has no user namespace remapping, so this is the only thing
# keeping the process off uid 0.
RUN useradd --uid 10001 --create-home --shell /usr/sbin/nologin appuser

COPY --from=builder /opt/venv /opt/venv

WORKDIR /srv
COPY app/ /srv/
COPY docker/entrypoint.sh /usr/local/bin/entrypoint.sh
RUN chmod +x /usr/local/bin/entrypoint.sh

USER appuser
EXPOSE 8000

# The entrypoint optionally waits for the collector sidecar to accept
# connections, then execs uvicorn so that PID 1 receives SIGTERM directly and
# the lifespan shutdown hook can flush telemetry.
ENTRYPOINT ["/usr/local/bin/entrypoint.sh"]
