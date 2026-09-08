output "aws_region" {
  value = var.aws_region
}

output "aws_account_id" {
  value = data.aws_caller_identity.current.account_id
}

output "ecr_repository_url" {
  description = "Push the app image here before the first deploy."
  value       = aws_ecr_repository.app.repository_url
}

output "app_image" {
  description = "Image reference the task definitions actually reference."
  value       = local.app_image
}

output "ecs_cluster_name" {
  value = aws_ecs_cluster.main.name
}

output "service_discovery_namespace" {
  value = local.namespace_name
}

output "allowed_ingress_cidrs" {
  description = "CIDRs permitted to reach the gateway. Auto-detected unless overridden."
  value       = local.ingress_cidrs
}

output "ecs_service_names" {
  value = { for k, m in module.service : k => m.service_name }
}

output "groundcover_workloads" {
  description = "service.name values to look for in groundcover."
  value       = { for k, m in module.service : k => m.otel_service_name }
}

output "internal_dns_names" {
  value = { for k, m in module.service : k => m.discovery_dns_name }
}

output "containers_per_task" {
  description = "Two means app plus collector sidecar; one means direct OTLP."
  value       = { for k, m in module.service : k => m.container_count }
}

output "log_groups" {
  value = { for k, m in module.service : k => m.log_group_name }
}

output "gateway_url_command" {
  description = "Resolve the gateway task's public IP and build its base URL."
  value       = "./scripts/endpoints.sh"
}
