terraform {
  required_version = ">= 1.5"

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 6.0"
    }
    http = {
      source  = "hashicorp/http"
      version = "~> 3.4"
    }
  }
}

provider "aws" {
  region  = var.aws_region
  profile = var.aws_profile

  default_tags {
    tags = {
      Project   = var.project_name
      ManagedBy = "terraform"
      Purpose   = "otel-sidecar-collector-test"
    }
  }
}

# Used only to scope the gateway security group to the machine running the
# test. Set allowed_ingress_cidrs explicitly to skip this lookup.
data "http" "my_ip" {
  count = length(var.allowed_ingress_cidrs) == 0 ? 1 : 0
  url   = "https://checkip.amazonaws.com"
}

data "aws_caller_identity" "current" {}

data "aws_vpc" "selected" {
  default = true
}

data "aws_subnets" "selected" {
  filter {
    name   = "vpc-id"
    values = [data.aws_vpc.selected.id]
  }
}

locals {
  name_prefix = var.project_name

  ingress_cidrs = length(var.allowed_ingress_cidrs) > 0 ? var.allowed_ingress_cidrs : [
    "${chomp(data.http.my_ip[0].response_body)}/32"
  ]

  # The account is already at its regional VPC quota, so the test uses two
  # subnets from the default VPC. All isolation remains in dedicated security
  # groups, and Terraform never modifies or owns the existing VPC/subnets.
  vpc_id     = data.aws_vpc.selected.id
  subnet_ids = slice(sort(data.aws_subnets.selected.ids), 0, 2)

  # Cloud Map private DNS namespace. Each ECS service registers <role>.<this>,
  # which is how orders resolves inventory and payments.
  namespace_name = "${var.project_name}.local"

  # Read verbatim: the file contains ${env:...} placeholders that the collector
  # expands at start-up, and Terraform must not touch them.
  sidecar_collector_config = file("${path.module}/../otel/sidecar-collector.yaml")

  app_image = var.app_image != "" ? var.app_image : "${aws_ecr_repository.app.repository_url}:${var.app_image_tag}"

  # The service topology. Kept here so the graph and the wiring cannot drift.
  # `upstream` names the only service allowed to call this one, which drives
  # the security group rules.
  services = {
    gateway = {
      desired_count = 1
      upstream      = null # reached from allowed_ingress_cidrs instead
      public_facing = true
      downstreams   = ["orders"]
    }
    orders = {
      desired_count = 2 # two tasks, to prove traces survive replica fan-out
      upstream      = "gateway"
      public_facing = false
      downstreams   = ["inventory", "payments"]
    }
    inventory = {
      desired_count = 1
      upstream      = "orders"
      public_facing = false
      downstreams   = []
    }
    payments = {
      desired_count = 1
      upstream      = "orders"
      public_facing = false
      downstreams   = []
    }
  }
}
