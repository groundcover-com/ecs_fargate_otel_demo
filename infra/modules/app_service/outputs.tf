output "service_name" {
  description = "ECS service name."
  value       = aws_ecs_service.this.name
}

output "otel_service_name" {
  description = "service.name resource attribute, which is the groundcover workload name."
  value       = local.otel_service_name
}

output "task_definition_arn" {
  value = aws_ecs_task_definition.this.arn
}

output "log_group_name" {
  value = aws_cloudwatch_log_group.service.name
}

output "discovery_dns_name" {
  description = "Internal DNS name other services use to reach this one."
  value       = "${var.role}.${var.service_discovery_namespace_name}"
}

output "container_count" {
  description = "Containers per task, so the sidecar overhead is visible in outputs."
  value       = local.container_count
}
