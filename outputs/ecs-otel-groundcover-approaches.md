# ECS Fargate OpenTelemetry Instrumentation Approaches for Groundcover

This document compares three practical ways to instrument an **Amazon ECS Fargate** workload with OpenTelemetry for APM traces, logs, and metrics, then send those signals to Groundcover.

The approaches covered are:

1. OpenTelemetry Collector sidecar per Fargate task
2. Direct OTLP export from the application to Groundcover
3. Central OpenTelemetry Collector ECS Fargate service

Because this is ECS Fargate, assume:

- There is no host daemon or host-level collector.
- Each task runs with `awsvpc` networking and gets its own elastic network interface.
- Containers in the same task can communicate over `localhost`.
- Any direct export to Groundcover needs outbound network access from the task.
- Logs, traces, and metrics need to be handled deliberately because Fargate does not let you install node-level agents.

## Summary Recommendation

For a serious ECS Fargate test, start with **Approach 1: OpenTelemetry Collector sidecar per Fargate task**.

It is the best balance of realism, reliability, and control. The application sends telemetry to a local collector sidecar inside the same Fargate task, and the collector handles batching, retries, enrichment, filtering, and export to Groundcover.

Use **Approach 2: Direct OTLP from the application** for the fastest smoke test.

Use **Approach 3: Central OpenTelemetry Collector ECS Fargate service** when you have multiple services and want a shared telemetry pipeline, but only after you are comfortable operating the collector as production infrastructure.

## Fargate-Specific Comparison

| Approach | Best For | Main Benefit | Main Fargate Tradeoff | Recommendation |
|---|---|---|---|---|
| OTel Collector sidecar per Fargate task | Realistic test, production-like rollout, service-level isolation | Local collector inside every task | Higher task CPU/memory reservation | Best first serious test |
| Direct OTLP from application | Fast proof of connectivity | Fewest moving parts | App owns telemetry export behavior | Best smoke test |
| Central OTel Collector Fargate service | Multi-service platform pattern | Shared collector config and credentials | Requires internal networking, scaling, and availability design | Best later-stage platform pattern |

## Approach 1: OpenTelemetry Collector Sidecar per Fargate Task

### Architecture

```text
┌───────────────────────────────────────────────────────────────┐
│ ECS Fargate Task                                               │
│ awsvpc network mode, one task ENI                              │
│                                                               │
│  ┌──────────────────────┐       OTLP        ┌───────────────┐ │
│  │ Application           │ ───────────────► │ OTel Collector │ │
│  │ Container             │  localhost       │ Sidecar        │ │
│  │                      │  4317 / 4318      │ Container      │ │
│  │ - traces/APM          │                  │               │ │
│  │ - app metrics         │                  │ - batch       │ │
│  │ - OTel logs if used   │                  │ - retry       │ │
│  └──────────────────────┘                  │ - enrich      │ │
│                                            │ - filter      │ │
│                                            └───────┬───────┘ │
└────────────────────────────────────────────────────│──────────┘
                                                     │
                                                     │ outbound HTTPS / OTLP
                                                     ▼
                                           ┌──────────────────┐
                                           │ Groundcover      │
                                           │ OTLP endpoint    │
                                           └──────────────────┘
```

### How It Works

The Fargate task runs two containers:

- The application container
- An OpenTelemetry Collector sidecar container

The application exports traces, metrics, and optionally logs to the sidecar over `localhost`, usually using OTLP/gRPC on port `4317` or OTLP/HTTP on port `4318`.

The collector sidecar then sends the telemetry to Groundcover. This is useful on Fargate because you cannot install a node-level agent or rely on host-level scraping.

### Fargate Notes

- In ECS Fargate, containers in the same task share the task network namespace, so the application can usually send to `localhost:4317` or `localhost:4318`.
- The collector sidecar must be included in the task definition.
- The task size must include enough CPU and memory for both the application and collector.
- The task security group and subnet routing must allow egress to Groundcover.
- If the task runs in a private subnet, it usually needs NAT gateway egress or another approved outbound path.
- Collector config can be passed through an image, environment variable, mounted config file, or generated at container startup.
- Groundcover credentials should come from AWS Secrets Manager or SSM Parameter Store.

### Pros

- Works naturally with Fargate's task model.
- Gives each task a local telemetry pipeline.
- Keeps export retry, batching, filtering, and enrichment out of application code.
- Avoids a shared collector dependency during the first test.
- Limits failure impact to a single task.
- Makes it easier to standardize resource attributes such as service name, environment, region, cluster, and task family.
- Supports traces, metrics, and logs when the application and collector pipeline are configured for all three signals.

### Cons

- Adds a second container to every Fargate task.
- Requires additional CPU and memory reservation.
- Increases task definition complexity.
- Collector image and config updates require a new task deployment.
- At high task counts, repeated sidecars can be more expensive than a shared collector service.

### Tradeoffs

This approach favors **local reliability and operational control** over minimal resource usage.

For Fargate specifically, this is often the cleanest production-like model because the task is the unit of deployment and isolation. The sidecar travels with the app, does not require host access, and can be tested service by service.

The main cost is task size. If the application already runs close to its CPU or memory limits, the task definition may need to move up to the next Fargate size.

### Ideal Use Cases

- First serious ECS Fargate test with Groundcover.
- Production-like staging rollout.
- Services where telemetry should not depend on a shared collector service.
- Teams that want collector-level processing without building it into the app.
- Environments where each service team owns its own ECS task definition.

### Implementation Overview

1. Add OpenTelemetry SDK, agent, or auto-instrumentation to the application.
2. Configure the application to export OTLP to the local collector sidecar.
3. Add an OpenTelemetry Collector container to the Fargate task definition.
4. Configure container dependency ordering so the collector starts before or alongside the app.
5. Configure collector OTLP receivers for traces, metrics, and logs.
6. Add processors such as `batch`, `memory_limiter`, and resource/attribute enrichment.
7. Configure the collector OTLP exporter to send telemetry to Groundcover.
8. Inject Groundcover credentials from AWS Secrets Manager or SSM Parameter Store.
9. Confirm the task security group and subnet route allow outbound HTTPS to Groundcover.
10. Deploy one service in staging and validate traces, logs, and metrics in Groundcover.

### Example Flow

```text
Application OTel SDK or agent
        │
        ▼
localhost OTLP receiver on sidecar collector
        │
        ▼
collector processors
        │
        ▼
Groundcover OTLP exporter
        │
        ▼
Groundcover
```

## Approach 2: Direct OTLP from Application to Groundcover

### Architecture

```text
┌──────────────────────────────────────────────┐
│ ECS Fargate Task                              │
│ awsvpc network mode, one task ENI             │
│                                              │
│  ┌────────────────────────────────────────┐  │
│  │ Application Container                   │  │
│  │                                        │  │
│  │ - OTel SDK / auto-instrumentation      │  │
│  │ - OTLP exporter                        │  │
│  │ - Groundcover endpoint + credentials   │  │
│  └───────────────────────┬────────────────┘  │
└──────────────────────────│───────────────────┘
                           │
                           │ outbound HTTPS / OTLP
                           ▼
                 ┌──────────────────┐
                 │ Groundcover      │
                 │ OTLP endpoint    │
                 └──────────────────┘
```

### How It Works

The application sends telemetry directly to Groundcover using its OpenTelemetry exporter. There is no collector sidecar and no central collector service.

This is the fastest path for validating:

- Instrumentation works
- The Fargate task can reach Groundcover
- Groundcover credentials are correct
- Service names and resource attributes show up as expected

### Fargate Notes

- The application task needs direct outbound network access to Groundcover.
- Groundcover credentials must be available to the application container.
- Retry, batching, queueing, and failure behavior depend on the application runtime and OTel SDK configuration.
- If the exporter blocks, allocates too much memory, or retries aggressively, that pressure exists inside the application process.
- This approach does not give you a collector layer for redaction, transformation, routing, or tail sampling.

### Pros

- Simplest deployment shape.
- No collector image, sidecar, or collector config.
- Lowest Fargate task CPU and memory overhead.
- Good for a quick proof of concept.
- Easy to roll back because only application configuration changes are required.

### Cons

- Application owns telemetry export behavior.
- Groundcover credentials are present in every instrumented application task.
- Less control over filtering, enrichment, redaction, batching, and retries.
- Harder to standardize across many services.
- Telemetry export problems can affect application performance.
- Future migration to a collector requires changing the telemetry endpoint again.

### Tradeoffs

This approach favors **speed** over **control**.

For Fargate, direct OTLP is a good first smoke test because it avoids sidecar sizing and task definition complexity. It is less attractive as the long-term pattern if you expect several services, complex log handling, policy-based filtering, or consistent enrichment.

### Ideal Use Cases

- One-service proof of concept.
- Short-lived validation in development or staging.
- Applications that already have strong OpenTelemetry SDK configuration.
- Teams that want to prove Groundcover ingestion before changing task structure.

### Implementation Overview

1. Add OpenTelemetry SDK, agent, or auto-instrumentation to the application.
2. Configure the application OTLP exporter to send directly to Groundcover.
3. Inject Groundcover credentials into the application container.
4. Set resource attributes such as `service.name`, environment, AWS region, ECS cluster, task family, and task revision where available.
5. Confirm outbound access from the Fargate task to Groundcover.
6. Configure sampling, export interval, batching, timeout, and retry settings in the application runtime.
7. Deploy one task in staging.
8. Validate traces, logs, and metrics in Groundcover.
9. Watch application latency, CPU, memory, and error rate during export.

### Example Flow

```text
Application OTel SDK or agent
        │
        ▼
Application OTLP exporter
        │
        ▼
Groundcover
```

## Approach 3: Central OpenTelemetry Collector ECS Fargate Service

### Architecture

```text
┌────────────────────────┐       ┌────────────────────────┐
│ Fargate Task: Service A │       │ Fargate Task: Service B │
│ awsvpc task ENI         │       │ awsvpc task ENI         │
│                        │       │                        │
│ ┌────────────────────┐ │       │ ┌────────────────────┐ │
│ │ Application         │ │       │ │ Application         │ │
│ │ OTLP exporter      │ │       │ │ OTLP exporter      │ │
│ └─────────┬──────────┘ │       │ └─────────┬──────────┘ │
└───────────│────────────┘       └───────────│────────────┘
            │                                │
            └───────────────┬────────────────┘
                            │
                            │ VPC internal OTLP
                            │ Service Connect, Cloud Map,
                            │ or internal load balancer
                            ▼
              ┌──────────────────────────────┐
              │ ECS Fargate Service           │
              │ Central OTel Collector Tasks  │
              │                              │
              │ - receive telemetry           │
              │ - batch and retry             │
              │ - enrich and filter           │
              │ - export to Groundcover       │
              └───────────────┬──────────────┘
                              │
                              │ outbound HTTPS / OTLP
                              ▼
                    ┌──────────────────┐
                    │ Groundcover      │
                    │ OTLP endpoint    │
                    └──────────────────┘
```

### How It Works

The collector runs as its own ECS Fargate service. Application tasks send OTLP telemetry over the VPC to that service. The collector service processes telemetry and forwards it to Groundcover.

The central collector can be exposed internally through:

- ECS Service Connect
- AWS Cloud Map service discovery
- An internal Network Load Balancer
- An internal Application Load Balancer if using compatible OTLP/HTTP routing

### Fargate Notes

- There is still no host-level collector; the collector is just another Fargate service.
- Application tasks must be able to reach the collector on the chosen OTLP port through security groups and VPC routing.
- Collector tasks need outbound access to Groundcover.
- The collector service should run at least two tasks across availability zones for production use.
- Autoscaling should be based on collector CPU, memory, and telemetry volume indicators where available.
- If the collector service is unavailable, telemetry from multiple services can be delayed or dropped depending on SDK queue behavior.

### Pros

- Reduces per-application-task CPU and memory overhead.
- Centralizes Groundcover credentials in collector tasks.
- Centralizes telemetry policy, enrichment, filtering, and routing.
- Collector changes can be rolled out independently of application task definitions.
- Scales independently from application services.
- Strong fit for platform-owned observability infrastructure.

### Cons

- Adds a shared runtime dependency for telemetry delivery.
- Requires internal service discovery or load balancing.
- Requires security group rules between app services and collector service.
- Collector availability affects many services.
- Backpressure and dropped telemetry become shared platform concerns.
- More moving pieces than sidecar or direct export for an initial test.

### Tradeoffs

This approach favors **centralized control and lower per-task overhead** over local task isolation.

For Fargate, a central collector can be a strong long-term pattern, but it should be treated like a real internal platform service. It needs multiple tasks, health checks, deployment strategy, autoscaling, observability for the collector itself, and a clear failure-mode story.

### Ideal Use Cases

- Multiple Fargate services sending telemetry to Groundcover.
- Platform teams that want one managed telemetry path.
- Environments where sidecar overhead becomes too expensive.
- Services that need consistent enrichment, filtering, redaction, or routing.
- Mature ECS setups with internal service discovery and production-ready scaling patterns.

### Implementation Overview

1. Create a dedicated ECS Fargate service for the OpenTelemetry Collector.
2. Configure OTLP receivers for traces, metrics, and logs.
3. Configure processors such as `batch`, `memory_limiter`, resource detection, filtering, and enrichment.
4. Configure the OTLP exporter to send to Groundcover.
5. Store Groundcover credentials only in the collector service.
6. Expose the collector internally using ECS Service Connect, Cloud Map, or an internal load balancer.
7. Add security group ingress from application task security groups to the collector port.
8. Add collector egress to Groundcover.
9. Configure applications to export OTLP to the internal collector endpoint.
10. Run at least two collector tasks for production-like testing.
11. Monitor collector health, CPU, memory, queue pressure, exporter failures, and dropped telemetry.
12. Validate traces, logs, and metrics in Groundcover across multiple services.

### Example Flow

```text
Application OTel SDK or agent
        │
        ▼
internal collector endpoint
        │
        ▼
central collector processors
        │
        ▼
Groundcover OTLP exporter
        │
        ▼
Groundcover
```

## Signal-by-Signal Considerations for Fargate

### Traces and APM

All three approaches can support distributed traces if the application is instrumented with OpenTelemetry SDKs, agents, or auto-instrumentation.

Important trace configuration:

- `service.name`
- Deployment environment
- AWS region
- ECS cluster name
- ECS task family and revision
- OTLP endpoint
- Sampling policy
- Trace context propagation

Sidecar and central collector approaches make it easier to standardize resource attributes outside the application.

### Logs

Logs need special attention on Fargate.

Common options are:

- Application emits logs through an OpenTelemetry logging integration.
- Application logs to stdout/stderr and ECS sends logs to CloudWatch through `awslogs`.
- FireLens routes container logs to another destination.
- An OTel collector receives logs only if the application or log router sends logs to it.

The sidecar collector does not automatically read arbitrary container stdout on Fargate. If logs must go through OpenTelemetry, the application or log routing path needs to explicitly send them into the OTel pipeline.

For a first Groundcover test, decide whether "logs" means:

- OTel application logs sent through OTLP
- Container stdout logs routed separately
- Both

That choice matters more on Fargate than on host-based environments.

### Metrics

Application metrics can be sent by the OpenTelemetry SDK in all three approaches.

Fargate infrastructure metrics, such as task CPU and memory, commonly come from ECS and CloudWatch rather than host-level collectors. If you need both application metrics and Fargate task/container metrics in Groundcover, plan how each metric source will be collected and forwarded.

Collector-based approaches are useful for:

- Batching metric export
- Adding resource attributes
- Normalizing metric names and attributes
- Centralizing export settings

## Fargate Networking Checklist

For any approach that exports telemetry to Groundcover:

- Confirm the task subnet has outbound internet access or an approved private egress route.
- Confirm task security group egress allows the Groundcover endpoint and port.
- Confirm DNS resolution works from the task.
- Store credentials in AWS Secrets Manager or SSM Parameter Store rather than hardcoding them.

For the central collector approach:

- Confirm application task security groups can reach the collector service.
- Confirm collector security group ingress allows the selected OTLP port from application tasks.
- Use stable internal discovery through Service Connect, Cloud Map, or an internal load balancer.
- Run collector tasks across multiple availability zones for production-like availability.

## Operational Tradeoff Matrix

| Dimension | Sidecar Collector | Direct OTLP | Central Collector |
|---|---|---|---|
| Initial setup complexity | Medium | Low | Medium-high |
| Fargate task CPU/memory impact | Medium | Low | Low for app tasks, medium for collector tasks |
| Host access required | No | No | No |
| Central infrastructure required | No | No | Yes |
| Local retry and buffering | Strong | Runtime-dependent | Runtime-dependent before collector, strong after collector receives data |
| Config standardization | Good | Weak | Strong |
| Blast radius of collector failure | Single Fargate task | Application runtime only | Multiple services |
| Groundcover credential exposure | Sidecar in each task | Every app task | Collector service only |
| Scaling model | Scales with app tasks | Scales with app tasks | Scales independently |
| Best testing value | High | High for quick smoke test | Medium |
| Best long-term platform fit | High | Medium | High |

## Recommendation

### Recommended First Test

Use **Approach 1: OpenTelemetry Collector sidecar per Fargate task** for the first serious Groundcover test.

It validates the important pieces without introducing a shared collector service too early:

- Application instrumentation
- Local OTLP delivery to the sidecar
- Collector configuration
- Fargate task sizing
- Groundcover authentication
- Subnet routing and security group egress
- Trace, log, and metric visibility in Groundcover

### Suggested Rollout Path

```text
Direct OTLP from one Fargate task
        │
        ▼
Sidecar collector in one staging service
        │
        ▼
Sidecar pattern standardized across priority services
        │
        ▼
Central collector only if shared platform control or sidecar cost justifies it
```

### When to Choose Each Approach

Choose **direct OTLP from the application** when:

- You need the fastest possible smoke test.
- You are validating credentials and connectivity.
- You are testing one service.
- You want minimal ECS task definition changes.

Choose **sidecar collector per Fargate task** when:

- You want a production-like pattern for Fargate.
- You want batching, retry, filtering, and enrichment.
- You want each task to be independently observable.
- You want to avoid a shared telemetry service dependency.

Choose **central collector ECS Fargate service** when:

- You have many Fargate services.
- You want centralized telemetry policy.
- You want Groundcover credentials only in collector tasks.
- You can operate the collector service with high availability, autoscaling, and monitoring.

## Practical Fargate Rollout Plan

1. Start with direct OTLP from one staging Fargate task to prove Groundcover connectivity.
2. Add `service.name`, environment, region, cluster, and task metadata attributes.
3. Move to a sidecar collector in the same service.
4. Reserve enough CPU and memory for the collector sidecar.
5. Configure `batch` and `memory_limiter` processors.
6. Validate traces first, then metrics, then logs.
7. Decide whether logs should flow through OTel, CloudWatch, FireLens, or a combination.
8. Confirm task egress and security group rules are intentionally scoped.
9. Roll the sidecar pattern to additional services.
10. Consider a central collector only after sidecar overhead or centralized policy management becomes a real pressure.

## Bottom Line

For ECS Fargate, the sidecar collector pattern is the strongest default for a meaningful Groundcover test. It fits Fargate's task-based model, avoids host-level assumptions, and gives you collector control without introducing a shared collector service on day one.

Direct OTLP is the quickest way to prove the path. A central collector is a good later option when you have enough services to justify operating telemetry as shared platform infrastructure.
