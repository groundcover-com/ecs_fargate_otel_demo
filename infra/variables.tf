variable "aws_region" {
  description = "AWS region for the test deployment."
  type        = string
  default     = "us-east-1"
}

variable "aws_profile" {
  description = "AWS CLI profile. saml2aws writes credentials into 'default' by default."
  type        = string
  default     = "default"
}

variable "project_name" {
  description = "Name prefix for every resource, and the Cloud Map namespace stem."
  type        = string
  default     = "ecs-otel-test"

  validation {
    condition     = can(regex("^[a-z0-9-]{3,24}$", var.project_name))
    error_message = "project_name must be 3-24 characters of lowercase letters, digits or hyphens."
  }
}

# --- groundcover -----------------------------------------------------------

variable "groundcover_otlp_endpoint" {
  description = <<-EOT
    groundcover BYOC ingestion endpoint, including scheme and no trailing path.
    Example: https://your-tenant.ingest.groundcover.com
    Find it under Settings > Ingestion Keys in the groundcover UI.
  EOT
  type        = string

  validation {
    condition     = can(regex("^https://", var.groundcover_otlp_endpoint))
    error_message = "groundcover_otlp_endpoint must start with https://."
  }
}

variable "groundcover_ingestion_key_secret_arn" {
  description = <<-EOT
    ARN of an existing AWS Secrets Manager secret containing only the
    groundcover Third Party ingestion key. Create it with
    scripts/store-groundcover-secret.sh. Terraform never receives the key.
  EOT
  type        = string
  default     = ""
}

variable "groundcover_headers_secret_arn" {
  description = <<-EOT
    ARN of a secret containing "apikey=<key>". Created by
    scripts/store-groundcover-secret.sh and used only by the optional
    direct-OTLP smoke test.
  EOT
  type        = string
  default     = ""
}

variable "gc_env_name" {
  description = "Value for the env_name resource attribute, shown as env in groundcover."
  type        = string
  default     = "ecs-otel-test"
}

variable "gc_cluster_name" {
  description = "Value for the cluster resource attribute, shown as cluster in groundcover."
  type        = string
  default     = "ecs-fargate-otel-test"
}

# --- networking ------------------------------------------------------------

variable "allowed_ingress_cidrs" {
  description = <<-EOT
    CIDRs allowed to reach the gateway service on the app port. Leave empty to
    auto-detect the public IP of the machine running Terraform and lock ingress
    to that /32.
  EOT
  type        = list(string)
  default     = []
}

# --- images and task sizing ------------------------------------------------

variable "app_image" {
  description = <<-EOT
    Fully qualified app image reference, e.g. <acct>.dkr.ecr.<region>.amazonaws.com/ecs-otel-test-app:v1.
    Leave empty to use the ECR repository created by this stack with app_image_tag.
  EOT
  type        = string
  default     = ""
}

variable "app_image_tag" {
  description = "Tag to deploy from the ECR repository created by this stack."
  type        = string
  default     = "latest"
}

variable "collector_image" {
  description = "OpenTelemetry Collector image. Must be the contrib distribution for the awsecscontainermetrics receiver."
  type        = string
  default     = "otel/opentelemetry-collector-contrib:0.154.0"
}

variable "fargate_cpu_architecture" {
  description = "ARM64 or X86_64. ARM64 is cheaper and matches Apple Silicon build hosts."
  type        = string
  default     = "ARM64"

  validation {
    condition     = contains(["ARM64", "X86_64"], var.fargate_cpu_architecture)
    error_message = "fargate_cpu_architecture must be ARM64 or X86_64."
  }
}

variable "task_cpu" {
  description = "Task-level CPU units. 512 = 0.5 vCPU, shared by the app and the collector sidecar."
  type        = number
  default     = 512
}

variable "task_memory" {
  description = "Task-level memory in MiB, shared by the app and the collector sidecar."
  type        = number
  default     = 1024
}

variable "app_container_memory_reservation" {
  description = "Soft memory reservation for the app container, in MiB."
  type        = number
  default     = 640
}

variable "collector_container_memory_reservation" {
  description = "Soft memory reservation for the collector sidecar, in MiB. Drives the memory_limiter settings."
  type        = number
  default     = 256
}

variable "app_port" {
  description = "Port the Python app listens on."
  type        = number
  default     = 8000
}

# --- behaviour -------------------------------------------------------------

variable "log_retention_days" {
  description = "CloudWatch Logs retention for app and collector stdout."
  type        = number
  default     = 7
}

variable "collector_log_level" {
  description = "Collector internal log level. Use debug when diagnosing export failures."
  type        = string
  default     = "info"
}

variable "otel_metric_export_interval_ms" {
  description = "How often the app's SDK pushes metrics to the sidecar."
  type        = number
  default     = 15000
}

variable "otel_traces_sampler" {
  description = <<-EOT
    OTEL_TRACES_SAMPLER value. always_on keeps every trace, which is what you
    want while validating. Switch to parentbased_traceidratio plus
    otel_traces_sampler_arg for volume testing.
  EOT
  type        = string
  default     = "always_on"
}

variable "otel_traces_sampler_arg" {
  description = "OTEL_TRACES_SAMPLER_ARG, e.g. 0.1 when using parentbased_traceidratio."
  type        = string
  default     = ""
}

variable "enable_direct_otlp_smoke_test" {
  description = <<-EOT
    When true the gateway service drops its collector sidecar and exports OTLP
    straight to groundcover (Approach 2). Useful as a connectivity smoke test
    or fallback. Leave false for the sidecar test this project is about.
  EOT
  type        = bool
  default     = false
}
