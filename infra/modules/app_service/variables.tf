variable "role" {
  description = "Service role: gateway, orders, inventory or payments."
  type        = string
}

variable "name_prefix" {
  description = "Resource name prefix shared with the rest of the stack."
  type        = string
}

variable "aws_region" {
  description = "Region, needed for the awslogs driver configuration."
  type        = string
}

# --- placement -------------------------------------------------------------

variable "cluster_arn" {
  type = string
}

variable "subnet_ids" {
  type = list(string)
}

variable "security_group_id" {
  type = string
}

variable "assign_public_ip" {
  description = "Required here because there is no NAT gateway; tasks pull images over the internet gateway."
  type        = bool
  default     = true
}

variable "desired_count" {
  type    = number
  default = 1
}

variable "execution_role_arn" {
  type = string
}

variable "task_role_arn" {
  type = string
}

# --- service discovery -----------------------------------------------------

variable "service_discovery_namespace_id" {
  type = string
}

variable "service_discovery_namespace_name" {
  type = string
}

variable "downstreams" {
  description = "Roles this service calls, used to build DOWNSTREAM_<ROLE>_URL env vars."
  type        = list(string)
  default     = []
}

# --- containers ------------------------------------------------------------

variable "app_image" {
  type = string
}

variable "app_port" {
  type    = number
  default = 8000
}

variable "app_version" {
  description = "Reported as service.version."
  type        = string
  default     = "0.1.0"
}

variable "collector_image" {
  type = string
}

variable "collector_config" {
  description = "Contents of otel/sidecar-collector.yaml, passed to the collector as OTEL_CONFIG."
  type        = string
}

variable "enable_sidecar" {
  description = <<-EOT
    True for Approach 1: add a collector sidecar and point the app at
    localhost. False for Approach 2: no sidecar, app exports straight to
    groundcover.
  EOT
  type        = bool
  default     = true
}

variable "collector_essential" {
  description = <<-EOT
    When true, a collector crash replaces the whole task, so telemetry
    self-heals at the cost of a brief app restart. When false, the app keeps
    serving but that task stops reporting telemetry until it is replaced for
    some other reason.
  EOT
  type        = bool
  default     = true
}

variable "task_cpu" {
  type = number
}

variable "task_memory" {
  type = number
}

variable "app_memory_reservation" {
  type = number
}

variable "collector_memory_reservation" {
  type = number
}

variable "cpu_architecture" {
  type    = string
  default = "ARM64"
}

# --- telemetry configuration ----------------------------------------------

variable "groundcover_otlp_endpoint" {
  type = string
}

variable "groundcover_key_secret_arn" {
  description = "Secrets Manager ARN holding the raw ingestion key, for the collector."
  type        = string
}

variable "groundcover_headers_secret_arn" {
  description = <<-EOT
    Secrets Manager ARN holding the literal string "apikey=<key>", used only
    when enable_sidecar is false, because OTEL_EXPORTER_OTLP_HEADERS needs the
    whole header expression and ECS cannot concatenate a secret into a value.
  EOT
  type        = string
  default     = ""
}

variable "gc_env_name" {
  type = string
}

variable "gc_cluster_name" {
  type = string
}

variable "otel_metric_export_interval_ms" {
  type    = number
  default = 15000
}

variable "otel_traces_sampler" {
  type    = string
  default = "always_on"
}

variable "otel_traces_sampler_arg" {
  type    = string
  default = ""
}

variable "collector_log_level" {
  type    = string
  default = "info"
}

variable "log_retention_days" {
  type    = number
  default = 7
}

variable "app_stop_timeout_seconds" {
  description = "Fargate allows up to 120. Must exceed the app's graceful shutdown window."
  type        = number
  default     = 30
}

variable "collector_stop_timeout_seconds" {
  description = "Longer than the app's, so the sidecar is still accepting OTLP while the app flushes."
  type        = number
  default     = 60
}
