# Approach 1 Validation: Collector Sidecar per Fargate Task

Status: **validated locally, on ECS Fargate, and in groundcover**

Last updated: 2026-09-03

## Scope

This report evaluates only Approach 1 from
`ecs-otel-groundcover-approaches.md`: one OpenTelemetry Collector sidecar in
every Fargate task.

The topology under test is:

```text
gateway -> orders (2 ECS tasks) -> inventory
                               \-> payments
```

The live deployment contains five Fargate tasks and ten containers.

## Local verification completed

The stack was built and run on ARM64 with Docker Compose using the production
application image and an OpenTelemetry Collector v0.154.0 debug exporter.

### Functional checks

| Check | Result |
|---|---|
| All four services start | Pass |
| `GET /health` | Pass |
| Successful `GET /checkout` | Pass, HTTP 200 |
| Injected payments failure | Pass, propagated HTTP 500 |
| Graceful app shutdown | Pass |
| Trace ID retained across every service response | Pass |

### Trace checks

One checkout produced:

- 19 spans
- four distinct `service.name` values
- one trace ID across gateway, orders, inventory, and payments
- five levels of span depth
- client/server span pairs at every network boundary
- manual child spans for gateway validation, order building, inventory DB
  simulation, and payment authorization simulation

Observed trace tree:

```text
[gateway] GET /checkout (Server)
  [gateway] GET (Client)
    [orders] GET /process (Server)
      [orders] GET (Client)
        [inventory] GET /process (Server)
          [inventory] inventory.db_query (Internal)
      [orders] GET (Client)
        [payments] GET /process (Server)
          [payments] payments.authorize_card (Internal)
      [orders] orders.build_order (Internal)
  [gateway] gateway.validate_request (Internal)
```

FastAPI's ASGI instrumentation also creates internal response-send spans,
which account for the remaining spans.

### Log checks

The local collector received 50 OTLP log records during the verification run.
Application stdout was emitted as JSON and included `trace_id` and `span_id`
while a request span was active.

Examples observed:

- `checkout completed`
- `process completed`
- `injected downstream failure`
- `service stopping, flushing telemetry`

The controlled error returned HTTP 500 through payments, orders, and gateway
without breaking trace continuity.

### Metric checks

The local collector received 473 metric blocks during the run, including:

- `app.requests`
- `app.errors`
- `app.work.duration`
- `app.downstream.duration`

The large local count includes repeated cumulative exports at the five-second
Compose test interval. Production uses a 15-second interval.

ECS task metrics cannot be validated outside Fargate because
`awsecscontainermetrics` requires the ECS Task Metadata Endpoint v4.

### Lifecycle checks

Stopping the payments container produced the app's
`service stopping, flushing telemetry` log before uvicorn reported application
shutdown complete. This confirms PID 1 receives SIGTERM and the ASGI lifespan
hook runs.

### Configuration checks

- `terraform validate`: pass
- `terraform fmt -check`: pass
- IDE diagnostics: no errors
- all shell scripts parse under macOS Bash 3.2
- production sidecar config starts successfully on Collector v0.154.0
- no deprecated collector component aliases remain
- collector config uses `otlp_http` and `resource_detection`

## Live ECS validation

Deployed to the configured AWS account, region `us-east-1`, cluster
`ecs-otel-test`.

The account was already at its VPC quota, so the implementation safely reused
two public subnets in the existing default VPC. Terraform creates and owns only
the dedicated security groups; it does not modify the existing VPC or subnets.

All four services reached steady state:

- gateway: 1 running, 0 pending
- orders: 2 running, 0 pending
- inventory: 1 running, 0 pending
- payments: 1 running, 0 pending

Every task runs on ARM64 Fargate platform 1.4.0 with two containers. Cloud Map
resolved all internal calls. The gateway security group exposes port 8000 only
to the detected operator `/32`; internal service security groups allow only
their upstream service.

The load run generated:

- 100 successful three-hop checkouts
- 20 propagated downstream failures
- 33 local work requests
- 10 controlled local errors

A final post-drill run added 10 successful checkouts, two propagated failures,
three work requests, and one controlled error.

## Groundcover results

Target: configured groundcover experiments workspace/backend.

### Trace structure

Groundcover analyzed a freshly generated `GET /checkout` trace and confirmed:

- root: `fargate-python-gateway GET /checkout`
- 19 total spans
- gateway 5, orders 6, inventory 4, payments 4
- full gateway → orders → inventory/payments parent-child continuity
- no missing or orphan spans
- no error spans
- 0.150-second duration, within the observed p50/p95 baseline

The same trace has two correlated application logs from each of the four
workloads.

### APM

At the time of validation, Groundcover's OpenTelemetry APM aggregation showed:

| Workload | Requests | Errors | p95 |
|---|---:|---:|---:|
| gateway | 165 | 31 | 0.167 s |
| orders | 122 | 21 | 0.160 s |
| inventory | 114 | 5 | 0.058 s |
| payments | 114 | 8 | 0.092 s |

Counts include smoke tests and deliberate error injection.

### Logs

Groundcover received OTLP logs for all four workloads. An earlier representative
query returned gateway 338, orders 256, inventory 234, and payments 234 records,
including two error-level records per workload. Trace-ID lookup returns
`process completed` records from inventory, payments, and orders plus
`checkout completed` from gateway.

CloudWatch also holds separate `app/` and `collector/` stream prefixes, proving
the intended dual-path log strategy.

### Application metrics

Confirmed metric names:

- `app_requests_total`
- `app_errors_total`
- `app_work_duration_seconds_{bucket,count,sum}`
- `app_downstream_duration_seconds_{bucket,count,sum}`

The request counter matched generated traffic by service, route, and outcome.

### ECS task and container metrics

The `awsecscontainermetrics` receiver produced the full `ecs_task_*` family,
including CPU, memory, network, storage, and ephemeral storage metrics.

`ecs_task_memory_utilized_MiB` returned all five running tasks. The two orders
replicas appeared as separate task IDs.

Measured container memory at validation time:

| Service | App | Collector |
|---|---:|---:|
| gateway | 66 MiB | 53 MiB |
| inventory | 66 MiB | 54 MiB |
| orders | 65 MiB | 52 MiB |
| payments | 65 MiB | 53 MiB |

The collector therefore used approximately 52–54 MiB per task in this
low-volume test, well below its 256 MiB reservation.

Metric labels confirm ECS enrichment: cluster/service/task identifiers, task
family and revision, account, region, availability zone, container name,
`env_name`, `source`, and `app_otel_approach`.

## Failure-drill results

### Collector/task replacement: pass

One of the two orders tasks was stopped deliberately. The remaining replica
served all 20 checkouts during replacement with zero failures. ECS replaced the
stopped task and restored the desired count to two.

This validates the intended blast radius: one task, with no service outage when
more than one replica exists.

### Bad ingestion key: pass, with an operational lesson

The gateway collector was rolled with an invalid key. All 20 checkout requests
succeeded. Collector logs showed explicit non-retryable HTTP 401 responses for
logs and metrics and reported dropped-item counts, while the application
remained healthy.

The valid key was restored and the gateway rolled again. A final trace then
returned all four services, 19 spans, and complete parentage in Groundcover.

The drill exposed a restoration pitfall: `aws ... --output text` appends a
newline, so redirecting a secret through it changes the credential. The exact
key was restored through `store-groundcover-secret.sh`, which sends bytes over
stdin without text formatting. Any automated secret-backup drill must use
binary-safe output rather than AWS CLI text formatting.

## Recommendation

The combined local and live evidence supports the sidecar pattern for a
production-like Fargate deployment:

- Application code knows only `localhost:4318`, not the groundcover endpoint
  or credential.
- Trace propagation works across real service boundaries without custom
  propagation code.
- Retry, batching, memory limiting, resource enrichment, and authentication
  are outside the application process.
- ECS task/container metrics can be collected from inside each task.
- Collector failure is isolated to and self-heals at the task boundary.

The measured collector memory cost is modest at this traffic level, but the
economic decision is still made at Fargate task-size boundaries. If adding
roughly 55 MiB and collector CPU forces an existing service into the next task
size, compare that incremental bill against operating a highly available
central collector.

For this test, Approach 1 is the recommended default: it delivered complete
multi-hop traces, correlated logs, application metrics, and Fargate-native task
metrics; isolated invalid credentials from request handling; and confined a
collector failure to one replaceable task.

The live resources remain deployed for inspection. Run
`./scripts/destroy.sh --yes` when finished.
