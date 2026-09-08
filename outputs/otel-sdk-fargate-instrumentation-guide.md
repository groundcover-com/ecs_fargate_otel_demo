# Instrumenting the OpenTelemetry SDK in ECS Fargate Tasks

Recommendations for putting the OpenTelemetry SDK inside a container that runs
on ECS Fargate, alongside a collector sidecar, exporting to groundcover.

Every recommendation here is either exercised by the code in this repository
or was hit as a real problem while building it. Where something bit us, that is
called out, because those are the parts that are easy to get wrong and hard to
diagnose later.

Contents:

1. [Zero-code versus programmatic bootstrap](#1-zero-code-versus-programmatic-bootstrap)
2. [Process model and fork safety](#2-process-model-and-fork-safety)
3. [Resource attributes and ECS metadata](#3-resource-attributes-and-ecs-metadata)
4. [Exporter configuration for a localhost sidecar](#4-exporter-configuration-for-a-localhost-sidecar)
5. [Container startup and shutdown ordering](#5-container-startup-and-shutdown-ordering)
6. [Context propagation across Fargate services](#6-context-propagation-across-fargate-services)
7. [Sampling](#7-sampling)
8. [Metrics](#8-metrics)
9. [Logs](#9-logs)
10. [Sizing the collector sidecar](#10-sizing-the-collector-sidecar)
11. [Failure modes](#11-failure-modes)
12. [Environment variable reference and anti-patterns](#12-environment-variable-reference-and-anti-patterns)

---

## 1. Zero-code versus programmatic bootstrap

There are two ways to get the SDK running.

**Zero-code**, wrapping your process with the auto-instrumentation launcher:

```dockerfile
RUN pip install opentelemetry-distro opentelemetry-exporter-otlp \
 && opentelemetry-bootstrap --action=install
ENTRYPOINT ["opentelemetry-instrument", "uvicorn", "main:app"]
```

**Programmatic**, initialising providers in your own code, which is what this
repository does in `app/telemetry.py`.

### Recommendation

Use zero-code when you are adding telemetry to an application you do not want
to modify, or when you want every installed library instrumented without
thinking about it. It is genuinely the fastest path to a first trace.

Use programmatic setup when telemetry behaviour is part of what you are
testing, when you need resource attributes that no detector can supply, or when
you need explicit control over flush-on-shutdown. On Fargate the shutdown
control matters more than usual, for the reasons in section 5.

The important Fargate-specific caveat for zero-code: `opentelemetry-instrument`
has to wrap **PID 1**, which means it belongs in the image `ENTRYPOINT`, not
buried in a shell script that then backgrounds your server. If you override
`command` in the ECS task definition, you must repeat the wrapper there, and
it is easy to silently lose instrumentation by overriding `command` for an
unrelated reason.

A middle path worth knowing about is programmatic auto-instrumentation, which
gives you the library coverage of the launcher with the lifecycle control of
doing it yourself:

```python
from opentelemetry.instrumentation.auto_instrumentation import initialize
initialize()
```

### What this repository does

`app/telemetry.py` builds all three providers explicitly and then instruments
only FastAPI and `requests`. Two consequences worth copying:

- Telemetry is configured at **import time**, before the `FastAPI` object
  exists. `FastAPIInstrumentor.instrument_app` resolves a tracer when it runs,
  so if you configure providers after creating the app you get spans attached
  to a no-op provider and no data, with no error message.
- Configuration comes entirely from `OTEL_*` environment variables. The same
  image runs as all four services, and would run unchanged in the direct-export
  and central-collector approaches. Only the task definition differs.

---

## 2. Process model and fork safety

This is the single most common way to lose telemetry from a Python service, and
it is invisible until you look for missing data.

`BatchSpanProcessor`, `PeriodicExportingMetricReader` and
`BatchLogRecordProcessor` all start background threads and hold locks. None of
them are fork-safe. If the SDK is initialised in a parent process that then
forks workers, each child inherits a lock the parent held and a thread object
that does not exist in the child. The result is dropped spans, dropped metrics,
or an outright deadlock.

The failure modes by server, and what to do:

| Server | Behaviour | Recommendation |
|---|---|---|
| `uvicorn --workers 1` | Safe, nothing forks | **Preferred on Fargate** |
| `uvicorn --workers N` | Uses `spawn`, so `register_at_fork` hooks never run | Do not use |
| `gunicorn -k uvicorn.workers.UvicornWorker` | Loads the app after forking | Safe without extra work |
| `gunicorn --preload` | Loads before forking | Needs a `post_fork` hook |
| `uWSGI` | Loads before forking by default | Set `lazy-apps = true` |
| Hypercorn | Uses `spawn` | Not supported |

### Recommendation: one worker per task, scale with desiredCount

On Fargate you already have a horizontal scaling primitive, and it is better
than in-container workers:

```hcl
desired_count = 2   # two tasks, one uvicorn worker each
```

This is what `docker/entrypoint.sh` does, and the reasons go beyond fork safety:

- Each task reports its own `service.instance.id`, so per-instance metrics and
  the ECS task metrics from the sidecar line up with the process producing them.
- A task is the unit of scheduling, placement and failure on Fargate. Matching
  one process to one task means CPU and memory limits mean what they appear to.
- No fork means no fork-safety questions at all.

If you genuinely need multiple workers in one task, use Gunicorn with
`UvicornWorker` and initialise per worker:

```python
# gunicorn_config.py
def post_fork(server, worker):
    import telemetry
    telemetry.configure_telemetry()
```

```sh
gunicorn --config gunicorn_config.py -k uvicorn.workers.UvicornWorker \
         --workers 4 main:app
```

### Threads inside a request

Related trap, since Python context is `contextvars`-based:

- FastAPI runs `def` (non-async) endpoints in a worker thread via anyio, and
  anyio **copies the context**, so trace context flows correctly. This is why
  the endpoints in `app/main.py` are deliberately `def` rather than `async def`
  and can make blocking `requests` calls without losing the parent span.
- A bare `ThreadPoolExecutor` does **not** copy context. Fan out that way and
  the child spans become orphaned roots. If you need concurrency, capture the
  context and reattach it in the worker, or use `contextvars.copy_context()`.

`app/main.py` fans out to downstreams sequentially specifically to avoid
needing that, since concurrency is not what this test is about.

---

## 3. Resource attributes and ECS metadata

Resource attributes decide where telemetry lands in the backend. Getting them
right is most of the work of a useful deployment.

### The groundcover mapping

groundcover derives its own fields from resource attributes, or from request
headers:

| groundcover field | Resource attribute | Request header |
|---|---|---|
| `workload` | `service.name` | `x-groundcover-service-name` |
| `env` | `env_name` | `x-groundcover-env-name` |
| `env_type` | `gc_env_type` | `x-groundcover-env-type` |
| `cluster` | `cluster` | `x-groundcover-cluster` |
| `source` | `source` | `x-groundcover-source` |

**Headers take precedence over resource attributes.** This has a consequence
that is easy to miss and expensive to debug:

> Set identity through resource attributes, and use headers only for the
> `apikey`. A collector exporter's headers apply to every request it sends, so
> setting `x-groundcover-service-name` there would label all telemetry passing
> through that collector as one workload, collapsing four services into one.

`otel/sidecar-collector.yaml` sends only `apikey` as a header. Identity is set
per service through `OTEL_RESOURCE_ATTRIBUTES` and `OTEL_SERVICE_NAME`.

### ECS metadata: two places to get it

ECS injects `ECS_CONTAINER_METADATA_URI_V4` into every container. Both the SDK
and the collector can read it.

**Collector side**, which is the recommendation:

```yaml
processors:
  resource_detection/ecs:
    detectors: [env, ecs]
    timeout: 5s
    override: false
```

**SDK side**, using `opentelemetry-sdk-extension-aws`:

```python
from opentelemetry.sdk.extension.aws.resource.ecs import AwsEcsResourceDetector
detectors.append(AwsEcsResourceDetector(raise_on_error=False))
```

or declaratively, if you let `Resource.create()` build the detector list:

```sh
OTEL_EXPERIMENTAL_RESOURCE_DETECTORS=env,aws_ecs
```

Prefer detecting in the **collector**. It keeps AWS-specific code out of the
application, it applies uniformly to every signal including ones the app never
produced, and it works for languages whose ECS detector is less mature. Detect
in the SDK as well only when the application itself needs the values, which is
the case in this repository purely so `/` can echo the task ARN back.

Whichever you choose, always set `service.name` explicitly. No detector can
guess it, and the fallback is unhelpful.

### A real trap in the Python SDK

The Python SDK will silently overwrite your service name. If you build a
resource with `get_aggregated_resources` and omit `initial_resource`:

```python
# WRONG: service.name comes back as "unknown_service"
resource = Resource(my_attributes).merge(get_aggregated_resources(detectors))
```

`get_aggregated_resources` defaults its `initial_resource` to
`Resource.create()`, and `Resource.create()` stamps
`service.name = "unknown_service"` whenever the name is not already set. That
placeholder then wins the merge, because `merge` lets the incoming resource
override. Your carefully chosen name is gone and nothing warns you.

Pass your attributes as `initial_resource` instead. It is the lowest-priority
input, which is exactly the precedence you want: code defaults at the bottom,
detectors above them, and `OTEL_RESOURCE_ATTRIBUTES` on top.

```python
initial = Resource({
    TELEMETRY_SDK_LANGUAGE: "python",
    TELEMETRY_SDK_NAME: "opentelemetry",
    TELEMETRY_SDK_VERSION: OTEL_SDK_VERSION,
    **defaults,
})
resource = get_aggregated_resources(detectors, initial_resource=initial)
```

### Attributes worth setting on Fargate

```sh
OTEL_SERVICE_NAME=fargate-python-orders
OTEL_RESOURCE_ATTRIBUTES=env_name=staging,cluster=my-cluster,source=aws-ecs-fargate,gc_env_type=ecs,deployment.environment=staging,cloud.provider=aws,cloud.platform=aws_ecs,aws.ecs.launchtype=fargate
```

The ECS detector adds `aws.ecs.task.arn`, `aws.ecs.task.family`,
`aws.ecs.task.revision`, `aws.ecs.cluster.arn`, `aws.ecs.launchtype`,
`cloud.region`, `cloud.availability_zone` and `cloud.account.id`. Task family
and revision are the two that repay the effort: they let you attribute a
latency change to a specific deployment.

Skip the ECS detector when the metadata endpoint is absent, or it stalls
start-up for its full timeout on every local run:

```python
if os.getenv("ECS_CONTAINER_METADATA_URI_V4"):
    detectors.append(AwsEcsResourceDetector(raise_on_error=False))
```

---

## 4. Exporter configuration for a localhost sidecar

### Endpoint

Containers in an `awsvpc` task share a network namespace, so the app reaches
its sidecar over loopback:

```sh
OTEL_EXPORTER_OTLP_ENDPOINT=http://localhost:4318
OTEL_EXPORTER_OTLP_PROTOCOL=http/protobuf
```

Two details that cause support tickets:

- With the **base** endpoint variable, the OTLP/HTTP exporter appends the
  signal path itself, giving `/v1/traces`, `/v1/metrics` and `/v1/logs`. With
  the **per-signal** variables, such as
  `OTEL_EXPORTER_OTLP_TRACES_ENDPOINT`, no path is appended and you must
  supply the full URL. Mixing these up produces 404s from the collector.
- Use `http://`, not `https://`. Terminating TLS on loopback inside a single
  task's network namespace buys nothing and is one more certificate to manage.

### gRPC or HTTP

Either works. `http/protobuf` is the better default here:

- It survives being put behind an ALB later without change, which gRPC does not.
- Debugging is easier: a 404 or a 401 from the collector is legible.
- Python's HTTP exporter has fewer dependencies than the gRPC one.

Choose gRPC when throughput per connection matters more than debuggability. For
a central collector reached by DNS, note that gRPC keeps long-lived connections
and will pin to one collector task unless you put a real load balancer in front.

### Never expose the receiver on the task ENI

Bind the sidecar's receiver to loopback:

```yaml
receivers:
  otlp:
    protocols:
      http:
        endpoint: 127.0.0.1:4318
```

The default of `0.0.0.0:4318` would publish an unauthenticated OTLP receiver on
the task's ENI. With `127.0.0.1` no security group mistake can expose it,
because the listener is not on a routable address at all. This is a real
advantage of the sidecar approach over a central collector, where the receiver
must be reachable over the VPC and needs security group rules to protect it.

### Queue and timeout settings

Keep the app's export path bounded so telemetry cannot degrade request
handling:

```sh
OTEL_BSP_SCHEDULE_DELAY=2000          # ms between batch exports
OTEL_BSP_MAX_EXPORT_BATCH_SIZE=512
OTEL_BSP_MAX_QUEUE_SIZE=2048          # spans dropped beyond this, by design
```

A bounded queue that drops spans is the correct behaviour. The alternative is
unbounded memory growth inside a task with a hard memory limit, where the
kernel resolves the problem by killing your application.

Retries belong in the collector, not the app. `otel/sidecar-collector.yaml`
carries a `sending_queue` and `retry_on_failure` with a five minute
`max_elapsed_time`; the app just hands data to loopback and moves on. Moving
retry out of the application process is the main reason to run a sidecar at all.

---

## 5. Container startup and shutdown ordering

### Shutdown: ECS reverses dependencies, and that is what you want

From the ECS API reference for `dependsOn`: "The dependencies defined for
container startup and shutdown. When a dependency is defined for container
startup, for container shutdown it is reversed."

So declaring that the app depends on the collector gets you the right
behaviour at **both** ends:

```json
{
  "name": "app",
  "stopTimeout": 30,
  "dependsOn": [{ "containerName": "otel-collector", "condition": "START" }]
}
```

- **Startup**: the collector starts before the app.
- **Shutdown**: the app receives `SIGTERM` first and the collector stays alive,
  still accepting OTLP, while the app flushes its final batch.

Give the collector a longer `stopTimeout` than the app so the ordering has room
to play out. Fargate caps `stopTimeout` at **120 seconds** and defaults to 30:

```hcl
app_stop_timeout_seconds       = 30
collector_stop_timeout_seconds = 60
```

### Startup: the health check you cannot have

The obvious configuration is `condition: "HEALTHY"`, which waits for the
sidecar's own container health check. On Fargate with the upstream collector
image, you cannot use it.

`otel/opentelemetry-collector-contrib` is distroless. It contains the collector
binary and CA certificates, and no shell, no `curl` and no `wget`. An ECS
`healthCheck` is a command executed inside the container, so there is nothing
available to run one with. `condition: "HEALTHY"` requires the dependency to
have a health check configured, so it is unavailable too.

That leaves `condition: "START"`, which only guarantees the container was
started, not that the OTLP receiver is listening. Telemetry emitted in that gap
is silently lost. Options, worst to best:

1. Accept the loss. Fine if you do not care about start-up spans.
2. Build a custom collector image with a shell in it. Now you own an image.
3. Use AWS's ADOT collector image, which ships a health check binary, at the
   cost of trailing upstream contrib.
4. **Have the application wait.** No custom image, no lost spans.

`docker/entrypoint.sh` takes the fourth option, using the Python interpreter
that is already in the image:

```sh
if [ -n "${OTEL_WAIT_FOR_HOSTPORT:-}" ]; then
    python -c '
import os, socket, sys, time
host, _, port = os.environ["OTEL_WAIT_FOR_HOSTPORT"].partition(":")
deadline = time.monotonic() + float(os.environ.get("OTEL_WAIT_TIMEOUT_SECONDS", "30"))
while time.monotonic() < deadline:
    try:
        with socket.create_connection((host, int(port)), timeout=2):
            sys.exit(0)
    except OSError:
        time.sleep(0.5)
'
fi
exec uvicorn main:app --host 0.0.0.0 --port "${APP_PORT}" --workers 1
```

Two properties matter. It **times out rather than failing**, because a missing
collector should degrade telemetry and not take the service down. And it ends
in `exec`, so uvicorn becomes PID 1 and receives `SIGTERM` directly instead of
having a shell swallow it.

### Flushing on shutdown

`SIGTERM` has to reach the interpreter and trigger a flush. uvicorn converts
`SIGTERM` into an ASGI lifespan shutdown event, so a lifespan handler is the
idiomatic hook:

```python
@asynccontextmanager
async def lifespan(_: FastAPI):
    yield
    telemetry.shutdown_telemetry()   # force_flush() then shutdown()
```

Call `force_flush()` before `shutdown()` on all three providers. Flushing only
the tracer provider is a common mistake that quietly discards the final metric
interval and the last log batch.

Verify it rather than assuming. Stopping a container should produce the flush
log line before the process exits:

```
{"message": "service stopping, flushing telemetry", "service_role": "payments"}
{"message": "Application shutdown complete."}
```

### Should the collector be `essential`?

A genuine trade-off, exposed as `collector_essential`:

- `essential = true` (the default here): a collector crash replaces the whole
  task. Telemetry self-heals, at the cost of a brief app restart. Blast radius
  is one task, matching the sidecar model.
- `essential = false`: the app keeps serving, but that task stops reporting
  and never resumes, because ECS does not restart individual non-essential
  containers. You get a silently unmonitored task, which is worse than a
  restart while you are evaluating whether telemetry is reliable.

---

## 6. Context propagation across Fargate services

The SDK defaults to W3C `traceparent` and `tracestate`, which is what you want.
Nothing special is needed on Fargate, and this repository does nothing special:
`RequestsInstrumentor` injects the headers and `FastAPIInstrumentor` extracts
them. That alone produced a verified trace spanning four services and three
network hops.

What the network does to those headers:

| Path | Preserves `traceparent` | Notes |
|---|---|---|
| Cloud Map private DNS | Yes | Plain DNS, nothing inspects the request |
| Internal or external NLB | Yes | Layer 4, passes bytes through |
| ALB | Yes | Adds `X-Amzn-Trace-Id`, does not strip `traceparent` |
| API Gateway | Usually | Verify header forwarding for your integration |
| Service Connect (Envoy) | Yes | Envoy may add its own headers as well |

If you interoperate with AWS services that speak X-Ray, accept both formats
rather than switching:

```sh
OTEL_PROPAGATORS=tracecontext,baggage,xray
```

Order matters only for injection, where the first entry wins. Extraction tries
all of them.

### Verifying the shape, not just the arrival

A trace that "works" can still be wrong. Reconstruct the tree and assert on it.
Against the local compose stack, a single `GET /checkout` produces:

```
[gateway]   GET /checkout (Server)
  [gateway]   GET (Client)
    [orders]    GET /process (Server)
      [orders]    GET (Client)
        [inventory] GET /process (Server)
          [inventory] inventory.db_query (Internal)
      [orders]    GET (Client)
        [payments]  GET /process (Server)
          [payments]  payments.authorize_card (Internal)
      [orders]    orders.build_order (Internal)
  [gateway]   gateway.validate_request (Internal)
```

19 spans, four services, five levels deep. The properties to check are that
every hop has a **Client span followed by a Server span in the next service**,
and that there is exactly **one root**. Multiple roots for one logical request
means propagation is broken somewhere, even though data is arriving.

---

## 7. Sampling

### Start with everything

```sh
OTEL_TRACES_SAMPLER=always_on
```

While you are validating a deployment pattern, sampling is an extra variable
that turns "is my configuration wrong?" into "or was that trace just not
sampled?". Keep all of it until the pipeline is proven.

### Then sample at the head, consistently

```sh
OTEL_TRACES_SAMPLER=parentbased_traceidratio
OTEL_TRACES_SAMPLER_ARG=0.1
```

`parentbased_*` is the only correct choice in a multi-service topology. It
respects the upstream decision, so a sampled trace stays complete across all
hops. Using a non-parent-based sampler independently in each service gives you
traces with holes in them: the gateway keeps a trace and payments drops its
part of it, and you cannot tell that from a genuinely missing span.

Set the same ratio everywhere. In this repository that falls out naturally,
since `otel_traces_sampler_arg` is one Terraform variable applied to all four
services.

### Tail sampling belongs in the collector

Head sampling decides before knowing whether the request was slow or failed,
which is exactly backwards from what you want to keep. Tail sampling fixes
that, and the sidecar is where it goes:

```yaml
processors:
  tail_sampling:
    decision_wait: 10s
    policies:
      - name: errors
        type: status_code
        status_code: { status_codes: [ERROR] }
      - name: slow
        type: latency
        latency: { threshold_ms: 1000 }
      - name: baseline
        type: probabilistic
        probabilistic: { sampling_percentage: 10 }
```

The Fargate caveat is real, though: a sidecar only sees the spans from its own
task. It can make a complete decision about a **single-service** trace, but for
the multi-hop traces here, each service's sidecar decides about its own spans
independently and can produce partial traces. Tail sampling a distributed trace
correctly needs all spans of that trace to reach one collector, which means a
central collector service, load balanced by trace ID. That is a legitimate
argument for Approach 3 once volume justifies it, and worth stating plainly
rather than discovering later.

---

## 8. Metrics

### What the SDK should produce

Application metrics come from the SDK. This repository emits a counter and two
histograms:

```python
self.requests = meter.create_counter("app.requests", unit="{request}")
self.duration = meter.create_histogram("app.work.duration", unit="s")
```

`OTEL_METRIC_EXPORT_INTERVAL` controls push frequency, in milliseconds. Default
60000. Use 15000 for a test so you are not waiting a minute to see whether
anything works; go back to the default in production, because every interval is
a request per task.

### Cardinality

Attributes multiply. Every distinct combination is a separate time series.

Safe: `service.role`, `route`, `outcome`, `status_code`, `error.kind`. All
bounded, all chosen deliberately in `app/main.py`.

Dangerous: user IDs, request IDs, full URL paths with IDs embedded, raw
exception messages. One of those in a counter attribute can generate more
series than the rest of your application combined.

Note that `route` must be the **template**, `/orders/{id}`, not the resolved
path. FastAPI instrumentation gets this right by default; hand-rolled
attributes often do not.

### Fargate infrastructure metrics

Be precise about this, because it is where sidecar expectations are most often
wrong:

> A collector sidecar does **not** collect host metrics on Fargate. There is no
> host to collect them from. `hostmetrics` in a Fargate sidecar reports on the
> microVM as the container sees it, which is not a useful number.

Three real options:

1. **`awsecscontainermetrics` receiver in the sidecar.** Reads the ECS Task
   Metadata Endpoint v4 and emits genuine task and container CPU, memory,
   network and ephemeral storage metrics. Requires Fargate platform version
   **1.4.0 or later**, which is why the ECS service here pins
   `platform_version = "1.4.0"` rather than using `LATEST`.
2. **CloudWatch Container Insights**, enabled on the cluster, then forwarded
   from CloudWatch into your backend separately.
3. **Neither**, and accept that you have application metrics only.

Option 1 is the one thing the sidecar can do that no other deployment approach
can, because the metadata endpoint is only reachable from inside the task:

```yaml
receivers:
  awsecscontainermetrics:
    collection_interval: 20s

processors:
  filter/ecs_metrics:
    metrics:
      include:
        match_type: regexp
        metric_names: [^ecs\.task\..*, ^container\..*]
```

Keep the `container.*` metrics, not just `ecs.task.*`. They are what lets you
measure the app container and the collector container separately, which is how
you answer "what is the sidecar actually costing me" with data instead of a
guess.

Put these on a **separate pipeline** from the application's OTLP metrics.
Sharing one pipeline means the filter that trims ECS metrics also silently
drops your own counters.

---

## 9. Logs

Logs need an explicit decision on Fargate, and the decision is usually "both".

### The Fargate constraint

> A collector sidecar cannot read another container's stdout on Fargate.

There is no shared log file, no Docker socket, and no host filesystem to read
from. `filelog` has nothing to point at. Getting stdout into a collector
requires the application to send it, or a FireLens log router to forward it.

### The three paths

| Path | Mechanism | Gets to groundcover | Survives app crash |
|---|---|---|---|
| OTLP logs | SDK log handler to sidecar | Yes, through the collector | No, buffered in-process |
| stdout to CloudWatch | `awslogs` driver | Needs a separate integration | Yes, ECS captures the stream |
| FireLens | `fluent-bit` sidecar | Yes, direct | Yes |

### Recommendation: OTLP plus stdout

Run both, which is what this repository does. They fail differently, and that
is the point: OTLP logs are correlated and structured but buffered in the
process, so a hard crash loses the last batch. `awslogs` is captured by the
ECS agent outside your process, so it survives anything your code does.

```python
stdout_handler = logging.StreamHandler(sys.stdout)
stdout_handler.setFormatter(JsonFormatter())       # to CloudWatch via awslogs
otlp_handler = LoggingHandler(logger_provider=logger_provider)  # to sidecar

root = logging.getLogger()
root.addHandler(stdout_handler)
root.addHandler(otlp_handler)
```

### Correlate stdout logs with traces

CloudWatch logs are far more useful with trace IDs in them. Pull the active
span context in your formatter:

```python
span_context = trace.get_current_span().get_span_context()
if span_context.is_valid:
    payload["trace_id"] = format_trace_id(span_context.trace_id)
    payload["span_id"] = format_span_id(span_context.span_id)
```

Which yields lines you can pivot from CloudWatch straight to a trace:

```json
{"timestamp": "...", "level": "INFO", "message": "checkout completed",
 "service_name": "fargate-python-gateway",
 "trace_id": "<trace-id>", "span_id": "<span-id>",
 "downstream_failed": true}
```

### A uvicorn interaction worth knowing

uvicorn's protocol implementations decide whether to emit access logs by
calling `access_logger.hasHandlers()`. If you attach a handler to the **root**
logger and leave `uvicorn.access` propagating, `hasHandlers()` becomes true and
access logging switches back on, **even if you passed `--no-access-log`**.

We hit this: the flag appeared to do nothing. Either accept the access logs, as
this repository does since they are trace-correlated and useful, or set
`logging.getLogger("uvicorn.access").propagate = False`. What you should not do
is leave a `--no-access-log` flag in place that does not do what it says.

---

## 10. Sizing the collector sidecar

### Task and container sizing

Fargate bills at the **task** level, so the sidecar's cost is whatever it forces
the task size up to. If the app fits comfortably today, the sidecar may well be
free; if it is near a boundary, you pay for the next step up.

Starting point for a low-throughput service, which is what this repository uses:

```hcl
task_cpu    = 512   # 0.5 vCPU for the whole task
task_memory = 1024  # MiB for the whole task

app_container_memory_reservation       = 640
collector_container_memory_reservation = 256
```

Container-level `memoryReservation` is a **soft** limit used for scheduling.
Deliberately leaving 128 MiB of the task's 1024 unreserved gives both
containers room to spike without one starving the other.

### Deriving memory_limiter from the reservation

`memory_limiter` must know the ceiling it is protecting, and hardcoding it
guarantees drift when someone resizes the container. Derive it:

```hcl
{ name = "COLLECTOR_MEMORY_LIMIT_MIB", value = tostring(floor(reservation * 0.7)) }
{ name = "COLLECTOR_MEMORY_SPIKE_MIB", value = tostring(floor(reservation * 0.2)) }
```

```yaml
processors:
  memory_limiter:
    check_interval: 1s
    limit_mib: ${env:COLLECTOR_MEMORY_LIMIT_MIB:-180}
    spike_limit_mib: ${env:COLLECTOR_MEMORY_SPIKE_MIB:-50}
```

Roughly 70% as the soft limit and 20% as the spike allowance leaves headroom
for the Go runtime's non-heap memory. Put `memory_limiter` **first** in every
pipeline, so backpressure is applied at admission rather than after data has
already been buffered.

### Delivering the config without a custom image

The collector's env confmap provider reads a whole YAML document from an
environment variable:

```hcl
command = ["--config=env:OTEL_CONFIG"]
environment = [{ name = "OTEL_CONFIG", value = file("otel/sidecar-collector.yaml") }]
```

You get a version-controlled config, no custom image to build and patch, and no
volume to mount. Two things to watch: task definitions have a 64 KiB total size
limit, which a collector config will not approach; and Terraform must read the
file with `file()` and not `templatefile()`, or it will try to interpret the
`${env:...}` placeholders that the collector is supposed to expand.

### Keep credentials out of the task definition

```hcl
secrets = [{
  name      = "GROUNDCOVER_API_KEY"
  valueFrom = var.groundcover_ingestion_key_secret_arn
}]
```

Create that secret out of band and pass only its ARN into Terraform. If
Terraform creates the secret version from a sensitive variable, the plaintext
still exists in Terraform state; marking a value `sensitive` only redacts CLI
output. `scripts/store-groundcover-secret.sh` reads the key silently, sends it
to Secrets Manager over stdin, and writes only the ARN to a mode-600,
gitignored auto-tfvars file.

The ECS agent resolves this at task start using the **execution** role, so the
value never appears in the task definition JSON, in `describe-task-definition`
output, or in the image. Reference it from the collector config as
`${env:GROUNDCOVER_API_KEY}`.

In the sidecar approach only the collector container gets the credential. The
application container never learns the groundcover endpoint or key at all: it
only knows about `http://localhost:4318`. That containment is a real security
argument for Approach 1 over direct export.

---

## 11. Failure modes

What actually goes wrong, and how each one presents.

### The collector is not listening yet

**Cause:** `condition: "START"` returned before the OTLP receiver bound.
**Presents as:** start-up spans missing, no errors anywhere, everything looks
fine.
**Detect:** compare the first span timestamp with the task start time.
**Fix:** the entrypoint wait from section 5.

### The ingestion key is wrong or revoked

**Presents as:** application completely healthy, nothing in groundcover. The
app cannot see this failure, because from its point of view loopback accepted
the data.
**Detect:** the collector's own logs. Set `collector_log_level = "debug"` and
read the collector's log stream:

```sh
aws logs tail /ecs/ecs-otel-test-gateway --filter-pattern "otlp_http" --follow
```

**Note:** groundcover requires a **Third Party** type ingestion key. Another
key type authenticates but rejects this traffic, which looks identical to a bad
key.

### The collector crashes or OOMs

**Presents as:** with `essential = true`, the task is replaced and there is a
gap in all signals plus a brief request interruption. With `essential = false`,
the app keeps serving and that one task goes dark permanently.
**Detect:** ECS service events, and `ecs.task.*` metrics stopping for one task
while others continue.

### Exporter backpressure

**Presents as:** dropped spans once `OTEL_BSP_MAX_QUEUE_SIZE` fills. This is
the designed behaviour and is preferable to the alternative.
**Detect:** the collector's internal metrics, and gaps that correlate with
traffic spikes.
**Fix:** raise the queue, shorten `OTEL_BSP_SCHEDULE_DELAY`, or sample.

### Egress is blocked

**Presents as:** collector logs full of connection timeouts to the groundcover
endpoint.
**Cause on Fargate:** a task in a private subnet with no NAT gateway and no VPC
endpoints. Very common.
**Check:** the task's subnet has a route to a NAT gateway or an internet
gateway, the security group allows egress on 443, and DNS resolves from inside
the task. `enable_execute_command = true` on the service lets you check from
inside:

```sh
aws ecs execute-command --cluster <c> --task <t> --container app \
    --interactive --command "/bin/sh"
```

### Two drills worth running deliberately

Neither is hypothetical; both are in the validation plan for this repository.

1. **Break the key.** Put a wrong value in the secret, force a new deployment,
   and confirm the app stays healthy while telemetry stops. This proves
   telemetry failures are isolated from request handling.
2. **Kill a sidecar.** Stop the collector container in one task and observe
   what the app does and how long the signal gap lasts.

---

## 12. Environment variable reference and anti-patterns

### Application container

| Variable | Value used here | Why |
|---|---|---|
| `OTEL_SERVICE_NAME` | `fargate-python-<role>` | Becomes the groundcover workload |
| `OTEL_RESOURCE_ATTRIBUTES` | `env_name=...,cluster=...,source=aws-ecs-fargate,gc_env_type=ecs,...` | groundcover env, cluster and source fields |
| `OTEL_EXPORTER_OTLP_ENDPOINT` | `http://localhost:4318` | The sidecar, over the shared network namespace |
| `OTEL_EXPORTER_OTLP_PROTOCOL` | `http/protobuf` | Debuggable, ALB-compatible |
| `OTEL_METRIC_EXPORT_INTERVAL` | `15000` | Push interval, ms. Default 60000 |
| `OTEL_TRACES_SAMPLER` | `always_on` | Keep everything while validating |
| `OTEL_TRACES_SAMPLER_ARG` | unset | Ratio for `parentbased_traceidratio` |
| `OTEL_BSP_SCHEDULE_DELAY` | `2000` | Batch export interval, ms |
| `OTEL_BSP_MAX_EXPORT_BATCH_SIZE` | `512` | Spans per export |
| `OTEL_BSP_MAX_QUEUE_SIZE` | `2048` | Bounded queue; drops rather than grows |
| `OTEL_PYTHON_FASTAPI_EXCLUDED_URLS` | `health` | Keeps probe noise out of traces |
| `OTEL_WAIT_FOR_HOSTPORT` | `localhost:4318` | Entrypoint waits for the sidecar |
| `SERVICE_ROLE` | `gateway` \| `orders` \| ... | Selects the role from one image |
| `DOWNSTREAM_<ROLE>_URL` | `http://orders.ecs-otel-test.local:8000` | Cloud Map DNS target |

Injected by ECS automatically:

| Variable | Use |
|---|---|
| `ECS_CONTAINER_METADATA_URI_V4` | ECS resource detector and `awsecscontainermetrics` |

### Collector container

| Variable | Source | Why |
|---|---|---|
| `OTEL_CONFIG` | Terraform `file()` | Whole config, via `--config=env:` |
| `GROUNDCOVER_OTLP_ENDPOINT` | Terraform variable | BYOC endpoint |
| `GROUNDCOVER_API_KEY` | Secrets Manager, ECS `secrets` | Never in the task definition |
| `GC_SERVICE_NAME` | `fargate-python-<role>` | Workload for signals with no app resource |
| `GC_ENV_NAME`, `GC_CLUSTER` | Terraform variables | groundcover env and cluster |
| `COLLECTOR_MEMORY_LIMIT_MIB` | 70% of the reservation | `memory_limiter` soft limit |
| `COLLECTOR_MEMORY_SPIKE_MIB` | 20% of the reservation | `memory_limiter` spike allowance |
| `COLLECTOR_LOG_LEVEL` | `info` | `debug` when export is failing |

### Anti-patterns

Application:

- Configuring the SDK **after** creating the FastAPI app. Instrumentation binds
  a no-op tracer and you get nothing, silently.
- `uvicorn --workers N` with the SDK initialised at import. Not fork-safe;
  metrics in particular go missing.
- Calling `get_aggregated_resources` without `initial_resource` and expecting
  your `service.name` to survive. It will not.
- Flushing only the tracer provider on shutdown, losing the last metric
  interval and log batch.
- Unbounded exporter queues, trading a data problem for an OOM kill.
- High-cardinality metric attributes: user IDs, request IDs, raw paths.
- Fanning out with `ThreadPoolExecutor` and wondering why child spans are
  orphaned.

Task definition:

- No `dependsOn`, so the app starts first and shutdown ordering is undefined.
- Leaving `stopTimeout` at the 30 second default when the flush needs longer.
- Credentials as plaintext `environment` entries instead of `secrets`.
- `platform_version = "LATEST"` while relying on `awsecscontainermetrics`,
  which needs 1.4.0 or later. Pin it so the requirement is visible.
- A shell wrapper as the entrypoint that does not `exec`, so `SIGTERM` never
  reaches the interpreter and no flush happens.
- Overriding `command` on an image whose `ENTRYPOINT` was
  `opentelemetry-instrument`, quietly removing all instrumentation.

Collector:

- Binding the OTLP receiver to `0.0.0.0` in a sidecar, publishing an
  unauthenticated receiver on the task ENI.
- `x-groundcover-service-name` as an exporter header, collapsing every service
  behind that collector into one workload.
- `memory_limiter` last in the pipeline, or absent.
- One metrics pipeline shared between `awsecscontainermetrics` and application
  OTLP metrics, so an ECS metric filter drops your own counters.
- Expecting `hostmetrics` or `filelog` to work. There is no host, and no access
  to another container's stdout.
- `templatefile()` instead of `file()` for a config containing `${env:...}`.
