resource "aws_ecs_cluster" "main" {
  name = local.name_prefix

  setting {
    # Gives task-level CPU and memory in CloudWatch, which is the comparison
    # baseline for the ecs.task.* metrics the collector sidecar produces.
    name  = "containerInsights"
    value = "enabled"
  }
}

resource "aws_ecs_cluster_capacity_providers" "main" {
  cluster_name       = aws_ecs_cluster.main.name
  capacity_providers = ["FARGATE"]

  default_capacity_provider_strategy {
    capacity_provider = "FARGATE"
    weight            = 1
  }
}

# Cloud Map private DNS. Each ECS service registers an A record for its task
# IPs, so orders reaches inventory at inventory.ecs-otel-test.local:8000.
# No Envoy proxy sidecar and no load balancer, which keeps the task containing
# only the app and its collector.
resource "aws_service_discovery_private_dns_namespace" "main" {
  name        = local.namespace_name
  description = "Private DNS for ${local.name_prefix} service-to-service calls"
  vpc         = local.vpc_id
}

# --- IAM -------------------------------------------------------------------

data "aws_iam_policy_document" "ecs_task_assume" {
  statement {
    actions = ["sts:AssumeRole"]

    principals {
      type        = "Service"
      identifiers = ["ecs-tasks.amazonaws.com"]
    }
  }
}

# Used by the ECS agent, not by the containers: pulls images, writes log
# streams, and resolves the Secrets Manager value injected into the collector.
resource "aws_iam_role" "task_execution" {
  name               = "${local.name_prefix}-task-execution"
  assume_role_policy = data.aws_iam_policy_document.ecs_task_assume.json
}

resource "aws_iam_role_policy_attachment" "task_execution_managed" {
  role       = aws_iam_role.task_execution.name
  policy_arn = "arn:aws:iam::aws:policy/service-role/AmazonECSTaskExecutionRolePolicy"
}

data "aws_iam_policy_document" "read_groundcover_secret" {
  statement {
    sid     = "ReadGroundcoverIngestionKey"
    actions = ["secretsmanager:GetSecretValue"]
    resources = compact([
      var.groundcover_ingestion_key_secret_arn,
      var.enable_direct_otlp_smoke_test ? var.groundcover_headers_secret_arn : "",
    ])
  }
}

resource "aws_iam_role_policy" "task_execution_secret" {
  name   = "read-groundcover-ingestion-key"
  role   = aws_iam_role.task_execution.id
  policy = data.aws_iam_policy_document.read_groundcover_secret.json
}

# Assumed by the containers themselves. The application calls no AWS APIs and
# the awsecscontainermetrics receiver reads the task metadata endpoint, which
# needs no IAM permissions at all. The only grant here is for ECS Exec.
resource "aws_iam_role" "task" {
  name               = "${local.name_prefix}-task"
  assume_role_policy = data.aws_iam_policy_document.ecs_task_assume.json
}

data "aws_iam_policy_document" "ecs_exec" {
  statement {
    sid = "AllowECSExecSessionChannels"
    actions = [
      "ssmmessages:CreateControlChannel",
      "ssmmessages:CreateDataChannel",
      "ssmmessages:OpenControlChannel",
      "ssmmessages:OpenDataChannel",
    ]
    resources = ["*"]
  }
}

resource "aws_iam_role_policy" "task_exec" {
  name   = "ecs-exec"
  role   = aws_iam_role.task.id
  policy = data.aws_iam_policy_document.ecs_exec.json
}
