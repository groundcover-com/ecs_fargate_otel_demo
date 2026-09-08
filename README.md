# ECS Fargate OpenTelemetry Sidecar Test

A four-service FastAPI application for validating **Approach 1: one
OpenTelemetry Collector sidecar per ECS Fargate task** against groundcover.

```text
operator -> gateway -> orders (2 replicas) -> inventory
                                      \----> payments
```

One `GET /checkout` crosses four services and three task-to-task network hops.
The services emit:

- FastAPI server spans, `requests` client spans, and manual child spans
- OTLP application logs plus trace-correlated JSON logs to CloudWatch
- Request/error counters and work/downstream latency histograms
- ECS task/container CPU, memory, network, and storage metrics from the
  sidecar's `awsecscontainermetrics` receiver

All services use the same image. `SERVICE_ROLE` selects `gateway`, `orders`,
`inventory`, or `payments`.

## Architecture

Each task contains:

```text
Python app -- OTLP/HTTP --> 127.0.0.1:4318 collector sidecar
                                          |
                                          +-- OTLP/HTTPS --> groundcover
```

The collector receiver binds only to loopback. Containers in an `awsvpc` task
share a network namespace, so the app can reach it but the task ENI cannot.

Services use AWS Cloud Map private DNS:

- `orders.ecs-otel-test.local`
- `inventory.ecs-otel-test.local`
- `payments.ecs-otel-test.local`

The target account is already at its VPC quota, so the stack reads two public
subnets from the existing default VPC and never modifies them. Tasks receive
public IPs for ECR, CloudWatch, Secrets Manager, and groundcover egress. Only
the gateway accepts inbound traffic, and only from the operator's detected
public `/32`; internal services accept port 8000 solely from their upstream
service security group.

This public-subnet layout is intentionally inexpensive for a short test. For
production, use private subnets with NAT or VPC endpoints and expose the
application through an ALB.

## Repository layout

```text
app/                      FastAPI app and OTel SDK bootstrap
docker/                   non-root ARM64-capable image and entrypoint
otel/                     production sidecar and local debug collector configs
infra/                    Terraform and reusable ECS service module
scripts/                  login, deploy, endpoint, load, and cleanup helpers
outputs/                  instrumentation guide and validation findings
docker-compose.yaml       credential-free local verification
```

The detailed design recommendations are in
[`outputs/otel-sdk-fargate-instrumentation-guide.md`](outputs/otel-sdk-fargate-instrumentation-guide.md).

## Prerequisites

- `saml2aws`, configured for the target AWS account
- AWS CLI v2
- Terraform 1.5 or later
- Docker Desktop, Rancher Desktop, or another Docker-compatible runtime
- `jq`, `curl`, and Python 3
- A groundcover BYOC ingestion endpoint
- A groundcover ingestion key whose type is **Third Party**

Find the endpoint and key under
[groundcover Settings > Ingestion Keys](https://app.groundcover.com/settings?selectedTab=ingestion-keys).

## Local verification

Local mode needs no AWS or groundcover credentials. It runs one shared
collector with the debug exporter so received telemetry appears in its logs.

```sh
docker compose up --build -d

curl -s localhost:8000/health | jq
curl -s localhost:8000/checkout | jq
curl -s "localhost:8000/checkout?fail=payments" | jq
curl -s localhost:8000/work | jq
curl -s localhost:8000/error | jq

docker compose logs collector
docker compose down -v
```

The `trace_id` in the successful checkout response must be identical in the
nested orders, inventory, and payments responses. A local verified trace has
19 spans across all four `service.name` values and five levels of span depth.

## Authenticate with saml2aws

```sh
./scripts/aws-login.sh
```

The login is interactive and may require a password plus MFA approval.
Credentials are short-lived; rerun the script after an `ExpiredToken` error.
The default profile and region can be overridden:

```sh
AWS_PROFILE_NAME=my-profile AWS_REGION=us-west-2 ./scripts/aws-login.sh
```

## Configure deployment

Copy the non-secret example:

```sh
cp infra/terraform.tfvars.example infra/terraform.tfvars
```

Create the encrypted Secrets Manager entries:

```sh
./scripts/store-groundcover-secret.sh https://<your-byoc-endpoint>
```

Do not include `/v1/traces`, `/v1/metrics`, or `/v1/logs`; the OTLP/HTTP
exporter appends those paths.

The script prompts silently for the key and pipes it to the AWS CLI over stdin.
It writes only secret ARNs and the non-secret endpoint to the mode-600,
gitignored `infra/secret.auto.tfvars`. Terraform therefore never receives or
stores the plaintext key. ECS injects the raw key only into collector
containers at task startup.

## Deploy

```sh
./scripts/deploy.sh v1
```

The script:

1. validates the AWS session and groundcover variables;
2. initializes Terraform;
3. creates the ECR repository;
4. builds and pushes the app for `linux/arm64`;
5. applies dedicated security groups, ECS, IAM, Cloud Map, logs, and services;
6. waits for every ECS service to stabilize.

For x86 Fargate, set `fargate_cpu_architecture = "X86_64"` in
`terraform.tfvars` and run:

```sh
PLATFORM=linux/amd64 ./scripts/deploy.sh v1
```

The desired tasks are:

- gateway: 1
- orders: 2
- inventory: 1
- payments: 1

Each task has two containers: `app` and `otel-collector`.

## Smoke test

Resolve the current task ENI addresses:

```sh
./scripts/endpoints.sh
GATEWAY_URL="$(./scripts/endpoints.sh --gateway)"
```

Generate one trace:

```sh
curl -s "${GATEWAY_URL}/checkout" | jq
```

Generate and propagate an error:

```sh
curl -s -o /tmp/checkout-error.json -w 'HTTP %{http_code}\n' \
  "${GATEWAY_URL}/checkout?fail=payments"
jq . /tmp/checkout-error.json
```

Generate a repeatable traffic mix:

```sh
./scripts/loadgen.sh 100
```

The load generator creates successful multi-hop traces, downstream failures,
local work, and controlled 500 responses. It prints a sample trace ID.

## Validate in groundcover

Allow 30–60 seconds for SDK and collector batches, then check these workloads:

- `fargate-python-gateway`
- `fargate-python-orders`
- `fargate-python-inventory`
- `fargate-python-payments`

Acceptance checks:

1. One checkout trace has a single root and spans from all four workloads.
2. The service graph has `gateway -> orders -> inventory` and
   `orders -> payments`.
3. Failed checkouts are error traces and identify the injected downstream.
4. OTLP logs include `checkout completed`, `process completed`, and injected
   error records with trace and span IDs.
5. Metrics include `app.requests`, `app.errors`, `app.work.duration`, and
   `app.downstream.duration`.
6. Infrastructure metrics include `ecs.task.*` and `container.*`.
7. Resource attributes include ECS task ARN/family/revision, region,
   availability zone, `env_name`, `cluster`, and `app.otel.approach`.

Record live findings in
[`outputs/approach1-sidecar-validation.md`](outputs/approach1-sidecar-validation.md).

### Where to find the generated spans

1. Open [groundcover](https://app.groundcover.com/) and select the
   **experiments** workspace.
2. Open **APM → Traces** (shown as **Explore → Traces** in some navigation
   layouts).
3. Set the time range to the last hour and filter workload to
   `fargate-python-gateway`.
4. Search for the `Sample trace_id` printed by `./scripts/loadgen.sh`, or any
   trace ID copied from the trace list, to open a verified complete trace.

That trace contains 19 spans with this path:

```text
gateway GET /checkout
  -> orders GET /process
       -> inventory GET /process -> inventory.db_query
       -> payments GET /process  -> payments.authorize_card
```

Other useful filters:

- env: `ecs-otel-test`
- cluster: `ecs-fargate-otel-test`
- workloads: `fargate-python-gateway`, `fargate-python-orders`,
  `fargate-python-inventory`, `fargate-python-payments`

For trace-correlated logs, open **Logs** and filter by the same trace ID:

```text
trace_id:<sample-trace-id>
```

## CloudWatch and ECS diagnostics

```sh
aws ecs describe-services \
  --cluster ecs-otel-test \
  --services ecs-otel-test-gateway \
  --profile default --region us-east-1 \
  --query 'services[0].events[:10].message'

aws logs tail /ecs/ecs-otel-test-gateway \
  --profile default --region us-east-1 --follow
```

App and collector streams share a log group but have `app/` and `collector/`
stream prefixes.

If the application is healthy but groundcover receives nothing, inspect the
collector stream first. Typical causes are:

- wrong BYOC endpoint;
- key is not a Third Party ingestion key;
- revoked or malformed key;
- no HTTPS egress or DNS;
- an exporter response error.

## Sidecar lifecycle behavior

The task definition declares `app dependsOn otel-collector` with `START`.
ECS reverses dependencies during shutdown, so the app receives `SIGTERM`
first, flushes all three SDK providers, and then the collector exits.

The app waits up to 30 seconds for `localhost:4318` before starting. It starts
anyway after the timeout: unavailable telemetry must not make the application
unavailable.

The collector is essential. A collector crash causes ECS to replace that one
task, which restores telemetry instead of leaving a silently unmonitored app.

## Optional direct-OTLP connectivity fallback

This project validates the sidecar approach. A narrow fallback exists solely
to isolate connectivity problems:

```hcl
enable_direct_otlp_smoke_test = true
```

It removes the collector from the gateway task and injects
`OTEL_EXPORTER_OTLP_HEADERS` into the app from Secrets Manager. Leave it
`false` for the intended test.

## Cleanup

```sh
./scripts/destroy.sh
```

For non-interactive cleanup:

```sh
./scripts/destroy.sh --yes
```

Terraform removes ECS services and task definitions, Cloud Map, dedicated
security groups, log groups, IAM roles, and the ECR images/repository. It does
not own or alter the existing default VPC and subnets.
The cleanup script then removes the out-of-band Secrets Manager entries by ARN
with immediate deletion and removes `infra/secret.auto.tfvars`.

After cleanup, confirm there are no `ecs-otel-test` resources left in the
target account.
