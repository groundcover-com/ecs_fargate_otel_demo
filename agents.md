# Agent Brief: ECS Fargate Python Sample App with Groundcover OpenTelemetry

## Goal

Build and deploy a small Python sample application on **Amazon ECS Fargate** that demonstrates three OpenTelemetry instrumentation approaches and sends telemetry to **Groundcover**:

1. OpenTelemetry Collector sidecar per ECS Fargate task
2. Direct OTLP export from the Python application to Groundcover
3. Central OpenTelemetry Collector running as a separate ECS Fargate service

The sample should generate enough telemetry to validate:

- APM traces
- Application logs
- Application metrics
- ECS Fargate task/runtime context where available

## Working Assumptions

- Runtime: Python
- App framework: FastAPI or Flask; prefer FastAPI unless the repo already uses Flask.
- Container runtime: Docker
- Deployment target: AWS ECS Fargate
- Network mode: `awsvpc`
- Telemetry protocol: OTLP over HTTPS for export to Groundcover
- Local app-to-collector protocol: OTLP/gRPC on `4317` or OTLP/HTTP on `4318`
- Secrets source: AWS Secrets Manager or SSM Parameter Store
- Infrastructure tooling: choose the repo's existing IaC pattern if present. If no pattern exists, use Terraform or AWS CDK consistently.

Do not hardcode Groundcover credentials, AWS account IDs, regions, or private endpoint values. Use variables, parameters, or documented placeholders.

## Required Deliverables

Create a runnable sample with:

- Python web service that emits traces, logs, and metrics
- Dockerfile for the app
- OpenTelemetry instrumentation setup
- ECS Fargate task/service definitions or IaC for all three approaches
- OpenTelemetry Collector config for sidecar and central collector modes
- README with setup, deployment, validation, and cleanup steps
- Clear environment variable documentation
- Minimal smoke-test endpoint that intentionally creates telemetry

## Sample Python App Requirements

The app should expose at least these endpoints:

- `GET /` returns a simple health or welcome payload
- `GET /health` returns health status
- `GET /work` creates a trace span, logs a structured message, increments a metric, and performs a small artificial delay
- `GET /error` creates a trace span, logs an error, increments an error metric, and returns a controlled 500 response

Telemetry behavior:

- Set `service.name` uniquely per deployment approach, or include an approach label as a resource attribute.
- Emit structured logs to stdout.
- Emit OpenTelemetry logs if practical for the selected Python instrumentation libraries.
- Emit at least one counter metric and one latency/histogram metric.
- Include environment attributes such as deployment environment, AWS region, ECS cluster, and approach name when available.

Suggested service names:

- `fargate-python-sidecar`
- `fargate-python-direct-otlp`
- `fargate-python-central-collector`

## Groundcover Configuration

Use placeholder variables for Groundcover settings:

```text
GROUNDCOVER_OTLP_ENDPOINT=<groundcover-otlp-endpoint>
GROUNDCOVER_API_KEY=<groundcover-api-key-or-token>
GROUNDCOVER_AUTH_HEADER=<header-name-and-value-if-needed>
```

Prefer standard OpenTelemetry environment variables where possible:

```text
OTEL_SERVICE_NAME=<service-name>
OTEL_RESOURCE_ATTRIBUTES=deployment.environment=staging,cloud.provider=aws,cloud.platform=aws_ecs,aws.ecs.launchtype=fargate
OTEL_EXPORTER_OTLP_ENDPOINT=<endpoint>
OTEL_EXPORTER_OTLP_PROTOCOL=http/protobuf
OTEL_EXPORTER_OTLP_HEADERS=<auth-headers>
```

Confirm Groundcover's required endpoint, protocol, and auth header format before finalizing production-ready examples.

## Approach 1: Sidecar Collector per ECS Fargate Task

### Intent

Run the Python app and an OpenTelemetry Collector as two containers in the same Fargate task. The app sends telemetry to `localhost`, and the sidecar forwards it to Groundcover.

### Architecture

```text
┌───────────────────────────────────────────────────────────────┐
│ ECS Fargate Task                                               │
│ awsvpc task ENI                                                │
│                                                               │
│  ┌──────────────────────┐       OTLP        ┌───────────────┐ │
│  │ Python App            │ ───────────────► │ OTel Collector │ │
│  │ Container             │  localhost       │ Sidecar        │ │
│  │                      │  4317 / 4318      │ Container      │ │
│  └──────────────────────┘                  └───────┬───────┘ │
└────────────────────────────────────────────────────│──────────┘
                                                     │
                                                     │ OTLP/HTTPS
                                                     ▼
                                           ┌──────────────────┐
                                           │ Groundcover      │
                                           └──────────────────┘
```

### Implementation Notes

- Add both app and collector containers to the same ECS task definition.
- Configure the app exporter endpoint as `http://localhost:4318` or `http://localhost:4317`, depending on protocol.
- Give the collector enough CPU and memory; start modestly, then tune from observed usage.
- Configure container dependency ordering so the collector is healthy before the app is considered fully ready.
- Add collector health checks where supported.
- Use `batch` and `memory_limiter` processors.
- Store Groundcover credentials in Secrets Manager or SSM and inject them only into the collector container if possible.
- Ensure the task security group allows egress to Groundcover.

### Collector Config Shape

The sidecar collector should include:

- OTLP receiver for traces, metrics, and logs
- Memory limiter processor
- Batch processor
- Resource or attributes processor for Fargate metadata enrichment
- OTLP exporter to Groundcover

## Approach 2: Direct OTLP from Python App to Groundcover

### Intent

Run only the Python app container in the Fargate task. The app exports telemetry directly to Groundcover.

### Architecture

```text
┌──────────────────────────────────────────────┐
│ ECS Fargate Task                              │
│ awsvpc task ENI                               │
│                                              │
│  ┌────────────────────────────────────────┐  │
│  │ Python App Container                    │  │
│  │                                        │  │
│  │ - OTel SDK / auto-instrumentation      │  │
│  │ - OTLP exporter to Groundcover         │  │
│  └───────────────────────┬────────────────┘  │
└──────────────────────────│───────────────────┘
                           │
                           │ OTLP/HTTPS
                           ▼
                 ┌──────────────────┐
                 │ Groundcover      │
                 └──────────────────┘
```

### Implementation Notes

- Configure the Python process with the Groundcover OTLP endpoint directly.
- Inject Groundcover credentials into the app container.
- Keep exporter timeouts and retries conservative so telemetry export cannot meaningfully harm request handling.
- Document that this mode has less control over enrichment, redaction, batching, and retry behavior.
- Use this deployment first as a connectivity smoke test.

## Approach 3: Central Collector ECS Fargate Service

### Intent

Run the OpenTelemetry Collector as its own ECS Fargate service. The Python app service sends telemetry to the collector over the VPC, and the collector forwards it to Groundcover.

### Architecture

```text
┌────────────────────────┐       ┌────────────────────────┐
│ Fargate App Task A      │       │ Fargate App Task B      │
│ Python App              │       │ Python App              │
└───────────┬────────────┘       └───────────┬────────────┘
            │                                │
            └───────────────┬────────────────┘
                            │
                            │ Internal OTLP
                            ▼
              ┌──────────────────────────────┐
              │ ECS Fargate Service           │
              │ Central OTel Collector Tasks  │
              └───────────────┬──────────────┘
                              │
                              │ OTLP/HTTPS
                              ▼
                    ┌──────────────────┐
                    │ Groundcover      │
                    └──────────────────┘
```

### Implementation Notes

- Create a dedicated collector ECS service.
- Expose the collector internally using one of:
  - ECS Service Connect
  - AWS Cloud Map
  - Internal Network Load Balancer
  - Internal Application Load Balancer for OTLP/HTTP only
- Configure app tasks to export to the internal collector endpoint.
- Add security group ingress from app task security groups to the collector's OTLP port.
- Add collector egress to Groundcover.
- Run at least two collector tasks for production-like testing.
- Configure autoscaling if this is more than a demo.
- Store Groundcover credentials only in collector tasks.

## Logs on Fargate

Be explicit about log strategy. A sidecar collector does not automatically capture another container's stdout logs on Fargate.

Choose and document one or more of:

- Python app emits OpenTelemetry logs through OTLP.
- Python app writes structured logs to stdout and ECS sends them to CloudWatch using `awslogs`.
- FireLens routes stdout/stderr logs to another destination.
- App or log router forwards logs into the collector.

For this sample, prefer:

1. Structured stdout logs for baseline visibility.
2. OpenTelemetry application logs if practical with the selected Python packages.
3. A clear note if stdout logs are not part of the OTel pipeline.

## Metrics on Fargate

Application metrics should come from the Python OpenTelemetry SDK.

Fargate CPU and memory metrics usually come from ECS and CloudWatch rather than a host collector. Do not imply that a collector sidecar automatically captures host metrics.

If infrastructure metrics are required, document a separate path for ECS/CloudWatch metrics.

## Security and Networking

Required checks:

- Fargate tasks have outbound access to Groundcover when exporting directly or through sidecar.
- Central collector tasks have outbound access to Groundcover.
- App tasks can reach central collector tasks over the selected OTLP port.
- Security groups are scoped to required ports only.
- Secrets are not stored in source control, Docker images, or plaintext task definitions.
- Public ingress to the app is limited to the sample endpoint requirements.
- Collector OTLP receiver is not exposed publicly.

## Validation Plan

For each approach:

1. Deploy the service.
2. Confirm the ECS service reaches steady state.
3. Call `/health` to confirm the app is live.
4. Call `/work` repeatedly to generate traces, logs, and metrics.
5. Call `/error` to verify error traces and error logs.
6. Confirm telemetry appears in Groundcover under the expected service name.
7. Confirm resource attributes identify the approach and Fargate environment.
8. Check ECS task CPU and memory after telemetry generation.
9. Record any dropped telemetry, exporter errors, or collector warnings.

Recommended smoke commands to document in the README:

```text
curl http://<service-url>/health
curl http://<service-url>/work
curl http://<service-url>/error
```

## Cleanup Plan

Document cleanup for all created resources:

- ECS services
- ECS task definitions
- Load balancers or service discovery entries
- Security groups
- Log groups
- Secrets or parameters created for the sample
- ECR repositories or sample images
- IAM roles and policies

## Suggested Repository Structure

```text
.
├── app/
│   ├── main.py
│   ├── telemetry.py
│   └── requirements.txt
├── docker/
│   └── Dockerfile
├── otel/
│   ├── sidecar-collector.yaml
│   └── central-collector.yaml
├── infra/
│   ├── direct/
│   ├── sidecar/
│   └── central-collector/
├── README.md
└── agents.md
```

Adjust the structure to match the repo if a project layout already exists.

## Acceptance Criteria

The work is complete when:

- The Python app can run locally.
- The app container image can be built.
- All three Fargate deployment approaches are represented in runnable IaC or clearly documented ECS definitions.
- The sidecar approach sends telemetry through a task-local collector.
- The direct approach sends telemetry from the app directly to Groundcover.
- The central collector approach sends app telemetry to an internal collector service, then to Groundcover.
- Groundcover credentials are parameterized and not committed.
- The README explains deployment, validation, and cleanup.
- The comparison document in `outputs/ecs-otel-groundcover-approaches.md` remains aligned with the implementation.

## Agent Guidance

- Prefer small, verifiable increments.
- Keep the sample boring and reliable; the point is telemetry behavior, not application features.
- Favor official OpenTelemetry SDK and Collector patterns.
- Make Fargate constraints visible in comments and docs where they affect decisions.
- Do not use host-level agents, daemon services, host networking, or EC2-only ECS assumptions.
- Do not hide uncertainty around Groundcover-specific headers or endpoints. Use placeholders until verified.
- If real AWS deployment is not possible in the current environment, still produce runnable local code, container files, IaC, and exact deployment instructions.
