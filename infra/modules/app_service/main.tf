terraform {
  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 6.0"
    }
  }
}

locals {
  service_name = "${var.name_prefix}-${var.role}"

  # groundcover reads its workload field from service.name.
  otel_service_name = "fargate-python-${var.role}"

  # In the sidecar approach the app never learns the groundcover endpoint or
  # key; it only knows about loopback. That containment is the main security
  # argument for Approach 1.
  otlp_endpoint = var.enable_sidecar ? "http://localhost:4318" : var.groundcover_otlp_endpoint

  # groundcover maps env_name, cluster, source and gc_env_type onto its env,
  # cluster and source fields. Set as ordinary resource attributes rather than
  # as x-groundcover-* headers, because headers override resource attributes
  # and would collapse all four services into a single workload.
  resource_attributes = join(",", [
    "env_name=${var.gc_env_name}",
    "cluster=${var.gc_cluster_name}",
    "source=aws-ecs-fargate",
    "gc_env_type=ecs",
    "deployment.environment=${var.gc_env_name}",
    "cloud.provider=aws",
    "cloud.platform=aws_ecs",
    "aws.ecs.launchtype=fargate",
    "app.otel.approach=${var.enable_sidecar ? "sidecar-collector" : "direct-otlp"}",
    "app.service.role=${var.role}",
  ])

  app_environment = concat(
    [
      { name = "SERVICE_ROLE", value = var.role },
      { name = "OTEL_SERVICE_NAME", value = local.otel_service_name },
      { name = "SERVICE_VERSION", value = var.app_version },
      { name = "APP_PORT", value = tostring(var.app_port) },
      { name = "SERVICE_DISCOVERY_NAMESPACE", value = var.service_discovery_namespace_name },
      { name = "OTEL_EXPORTER_OTLP_ENDPOINT", value = local.otlp_endpoint },
      { name = "OTEL_EXPORTER_OTLP_PROTOCOL", value = "http/protobuf" },
      { name = "OTEL_RESOURCE_ATTRIBUTES", value = local.resource_attributes },
      { name = "OTEL_METRIC_EXPORT_INTERVAL", value = tostring(var.otel_metric_export_interval_ms) },
      { name = "OTEL_TRACES_SAMPLER", value = var.otel_traces_sampler },
      # Conservative batch settings so that a stalled exporter cannot build an
      # unbounded backlog inside a 1 GiB task.
      { name = "OTEL_BSP_SCHEDULE_DELAY", value = "2000" },
      { name = "OTEL_BSP_MAX_EXPORT_BATCH_SIZE", value = "512" },
      { name = "OTEL_BSP_MAX_QUEUE_SIZE", value = "2048" },
      { name = "LOG_LEVEL", value = "INFO" },
      { name = "GRACEFUL_SHUTDOWN_SECONDS", value = tostring(var.app_stop_timeout_seconds - 10) },
    ],
    var.otel_traces_sampler_arg != "" ? [
      { name = "OTEL_TRACES_SAMPLER_ARG", value = var.otel_traces_sampler_arg }
    ] : [],
    # Block start-up until the sidecar's OTLP receiver answers. The contrib
    # collector image is distroless, so it cannot run an ECS healthCheck
    # command and `condition = "HEALTHY"` is unavailable.
    var.enable_sidecar ? [
      { name = "OTEL_WAIT_FOR_HOSTPORT", value = "localhost:4318" },
      { name = "OTEL_WAIT_TIMEOUT_SECONDS", value = "30" },
    ] : [],
    [
      for d in var.downstreams : {
        name  = "DOWNSTREAM_${upper(d)}_URL"
        value = "http://${d}.${var.service_discovery_namespace_name}:${var.app_port}"
      }
    ],
  )

  app_container = merge(
    {
      name              = "app"
      image             = var.app_image
      essential         = true
      memoryReservation = var.app_memory_reservation
      stopTimeout       = var.app_stop_timeout_seconds
      environment       = local.app_environment

      portMappings = [{
        containerPort = var.app_port
        protocol      = "tcp"
      }]

      logConfiguration = {
        logDriver = "awslogs"
        options = {
          # Structured stdout goes to CloudWatch, not through the OTel
          # pipeline. A sidecar cannot read another container's stdout on
          # Fargate; the app sends OTLP logs separately for groundcover.
          "awslogs-group"         = aws_cloudwatch_log_group.service.name
          "awslogs-region"        = var.aws_region
          "awslogs-stream-prefix" = "app"
        }
      }
    },
    # Declaring the dependency also fixes shutdown order: ECS reverses
    # dependsOn when stopping a task, so the app gets SIGTERM first and the
    # collector is still alive to receive the final flush.
    var.enable_sidecar ? {
      dependsOn = [{
        containerName = "otel-collector"
        condition     = "START"
      }]
    } : {},
    # Approach 2 only: the app itself needs the credential.
    !var.enable_sidecar && var.groundcover_headers_secret_arn != "" ? {
      secrets = [{
        name      = "OTEL_EXPORTER_OTLP_HEADERS"
        valueFrom = var.groundcover_headers_secret_arn
      }]
    } : {},
  )

  collector_container = {
    name      = "otel-collector"
    image     = var.collector_image
    essential = var.collector_essential

    # The env confmap provider reads the whole YAML document out of an
    # environment variable, so the upstream image needs no modification and no
    # config file has to be baked in or mounted.
    command = ["--config=env:OTEL_CONFIG"]

    memoryReservation = var.collector_memory_reservation
    stopTimeout       = var.collector_stop_timeout_seconds

    environment = [
      { name = "OTEL_CONFIG", value = var.collector_config },
      { name = "GROUNDCOVER_OTLP_ENDPOINT", value = var.groundcover_otlp_endpoint },
      { name = "GC_SERVICE_NAME", value = local.otel_service_name },
      { name = "GC_ENV_NAME", value = var.gc_env_name },
      { name = "GC_CLUSTER", value = var.gc_cluster_name },
      { name = "COLLECTOR_LOG_LEVEL", value = var.collector_log_level },
      # memory_limiter thresholds derived from the container's own reservation
      # so the two cannot drift apart.
      { name = "COLLECTOR_MEMORY_LIMIT_MIB", value = tostring(floor(var.collector_memory_reservation * 0.7)) },
      { name = "COLLECTOR_MEMORY_SPIKE_MIB", value = tostring(floor(var.collector_memory_reservation * 0.2)) },
    ]

    secrets = [{
      name      = "GROUNDCOVER_API_KEY"
      valueFrom = var.groundcover_key_secret_arn
    }]

    logConfiguration = {
      logDriver = "awslogs"
      options = {
        "awslogs-group"         = aws_cloudwatch_log_group.service.name
        "awslogs-region"        = var.aws_region
        "awslogs-stream-prefix" = "collector"
      }
    }
  }

  # Branching on the encoded string rather than on the list: the app and
  # collector container objects have different attribute sets, so a conditional
  # returning tuples of different lengths is not a consistent type in HCL.
  container_definitions_json = var.enable_sidecar ? jsonencode([
    local.app_container, local.collector_container
  ]) : jsonencode([local.app_container])

  container_count = var.enable_sidecar ? 2 : 1
}

resource "aws_cloudwatch_log_group" "service" {
  name              = "/ecs/${local.service_name}"
  retention_in_days = var.log_retention_days
}

resource "aws_ecs_task_definition" "this" {
  family                   = local.service_name
  requires_compatibilities = ["FARGATE"]
  network_mode             = "awsvpc"
  cpu                      = var.task_cpu
  memory                   = var.task_memory
  execution_role_arn       = var.execution_role_arn
  task_role_arn            = var.task_role_arn

  runtime_platform {
    operating_system_family = "LINUX"
    cpu_architecture        = var.cpu_architecture
  }

  container_definitions = local.container_definitions_json
}

resource "aws_service_discovery_service" "this" {
  # Registers <role>.<namespace>, e.g. inventory.ecs-otel-test.local
  name = var.role

  dns_config {
    namespace_id = var.service_discovery_namespace_id

    dns_records {
      # A records pointing at task ENI addresses. MULTIVALUE returns every
      # healthy task, which is how the two orders replicas share traffic.
      ttl  = 15
      type = "A"
    }

    routing_policy = "MULTIVALUE"
  }

  # ECS registers and deregisters task IPs itself, so Cloud Map must not run
  # its own health checks. failure_threshold is deliberately omitted: AWS no
  # longer supports the argument and always treats it as 1.
  health_check_custom_config {}

  lifecycle {
    # AWS fixes the custom-health failure threshold at 1 and no longer returns
    # the empty block through the API. Provider v6 therefore sees the declared
    # block as perpetually new and proposes replacing every discovery service.
    # ECS still owns instance health; ignore only this normalized API field.
    ignore_changes = [health_check_custom_config]
  }
}

resource "aws_ecs_service" "this" {
  name            = local.service_name
  cluster         = var.cluster_arn
  task_definition = aws_ecs_task_definition.this.arn
  desired_count   = var.desired_count
  launch_type     = "FARGATE"

  # Pinned rather than LATEST: the awsecscontainermetrics receiver requires the
  # task metadata endpoint v4, which needs platform version 1.4.0 or later.
  platform_version = "1.4.0"

  # Lets `aws ecs execute-command` open a shell in a task, which is how the
  # failure drills inspect the sidecar from the inside.
  enable_execute_command = true

  network_configuration {
    subnets          = var.subnet_ids
    security_groups  = [var.security_group_id]
    assign_public_ip = var.assign_public_ip
  }

  service_registries {
    registry_arn = aws_service_discovery_service.this.arn
  }

  deployment_minimum_healthy_percent = 100
  deployment_maximum_percent         = 200

  # Task definition revisions change on every image push; ignoring desired
  # count avoids fighting with manual scaling during the failure drills.
  lifecycle {
    ignore_changes = [desired_count]
  }
}
