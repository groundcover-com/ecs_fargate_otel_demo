# One module instance per service role. Every task is identical except for its
# role, its downstreams and its replica count, which is the whole argument for
# the sidecar pattern: the telemetry wiring is a property of the task
# definition, repeated mechanically, not of the application.

module "service" {
  source   = "./modules/app_service"
  for_each = local.services

  role        = each.key
  name_prefix = local.name_prefix
  aws_region  = var.aws_region

  cluster_arn        = aws_ecs_cluster.main.arn
  subnet_ids         = local.subnet_ids
  security_group_id  = aws_security_group.service[each.key].id
  assign_public_ip   = true
  desired_count      = each.value.desired_count
  execution_role_arn = aws_iam_role.task_execution.arn
  task_role_arn      = aws_iam_role.task.arn

  service_discovery_namespace_id   = aws_service_discovery_private_dns_namespace.main.id
  service_discovery_namespace_name = local.namespace_name
  downstreams                      = each.value.downstreams

  app_image        = local.app_image
  app_port         = var.app_port
  app_version      = var.app_image_tag
  collector_image  = var.collector_image
  collector_config = local.sidecar_collector_config

  # Approach 1 everywhere, unless the direct-OTLP smoke test is switched on,
  # which strips the sidecar from the gateway only.
  enable_sidecar = !(var.enable_direct_otlp_smoke_test && each.key == "gateway")

  task_cpu                     = var.task_cpu
  task_memory                  = var.task_memory
  app_memory_reservation       = var.app_container_memory_reservation
  collector_memory_reservation = var.collector_container_memory_reservation
  cpu_architecture             = var.fargate_cpu_architecture

  groundcover_otlp_endpoint      = var.groundcover_otlp_endpoint
  groundcover_key_secret_arn     = var.groundcover_ingestion_key_secret_arn
  groundcover_headers_secret_arn = var.groundcover_headers_secret_arn

  gc_env_name     = var.gc_env_name
  gc_cluster_name = var.gc_cluster_name

  otel_metric_export_interval_ms = var.otel_metric_export_interval_ms
  otel_traces_sampler            = var.otel_traces_sampler
  otel_traces_sampler_arg        = var.otel_traces_sampler_arg
  collector_log_level            = var.collector_log_level
  log_retention_days             = var.log_retention_days

  depends_on = [
    aws_iam_role_policy_attachment.task_execution_managed,
    aws_iam_role_policy.task_execution_secret,
  ]
}
