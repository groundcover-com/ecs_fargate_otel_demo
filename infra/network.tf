# Existing default VPC with two public subnets and no NAT gateway.
#
# Every task gets a public IP because it must pull from ECR and reach the
# groundcover ingestion endpoint, and a NAT gateway would cost more than the
# rest of this test combined. Isolation is enforced by security groups instead
# of by subnet placement: only the gateway accepts traffic from outside, and
# each internal service accepts traffic only from its single upstream.
#
# The account is already at its regional VPC quota. Terraform reads but never
# modifies the default VPC and subnets; all resources it creates are prefixed
# ecs-otel-test and remain removable with one destroy.
#
# The production shape is private subnets plus either a NAT gateway or VPC
# endpoints for ECR, S3, CloudWatch Logs and Secrets Manager. See the README.

# --- security groups -------------------------------------------------------

resource "aws_security_group" "service" {
  for_each = local.services

  name        = "${local.name_prefix}-${each.key}"
  description = "ECS task security group for the ${each.key} service"
  vpc_id      = local.vpc_id

  tags = { Name = "${local.name_prefix}-${each.key}" }

  lifecycle {
    create_before_destroy = true
  }
}

# The gateway is the only service reachable from outside the VPC, and only
# from the operator's own address.
resource "aws_vpc_security_group_ingress_rule" "gateway_from_operator" {
  for_each = toset(local.ingress_cidrs)

  security_group_id = aws_security_group.service["gateway"].id
  description       = "Smoke-test access to the gateway from ${each.value}"
  cidr_ipv4         = each.value
  from_port         = var.app_port
  to_port           = var.app_port
  ip_protocol       = "tcp"
}

# Each internal service accepts the app port from exactly one upstream service.
# Nothing accepts OTLP from the network: the collector sidecar binds loopback
# only, inside the task's own network namespace.
resource "aws_vpc_security_group_ingress_rule" "from_upstream" {
  for_each = { for k, v in local.services : k => v if v.upstream != null }

  security_group_id            = aws_security_group.service[each.key].id
  description                  = "App port from the ${each.value.upstream} service only"
  referenced_security_group_id = aws_security_group.service[each.value.upstream].id
  from_port                    = var.app_port
  to_port                      = var.app_port
  ip_protocol                  = "tcp"
}

# Egress is open because tasks need ECR, CloudWatch Logs, Secrets Manager and
# the groundcover endpoint, all of which are public AWS or SaaS endpoints
# without stable published CIDRs.
resource "aws_vpc_security_group_egress_rule" "all" {
  for_each = local.services

  security_group_id = aws_security_group.service[each.key].id
  description       = "Outbound to ECR, CloudWatch, Secrets Manager and groundcover"
  cidr_ipv4         = "0.0.0.0/0"
  ip_protocol       = "-1"
}
