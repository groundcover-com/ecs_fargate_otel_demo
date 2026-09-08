#!/usr/bin/env bash
# Build the app image and push it to the ECR repository created by Terraform.
#
# The ECR repository must exist first, which is why deploy.sh applies that one
# resource before calling this script.
#
# Usage:
#   ./scripts/build-and-push.sh [tag]     # default tag: latest

source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

require aws
require docker

TAG="${1:-${APP_IMAGE_TAG:-latest}}"

# ARM64 by default to match the fargate_cpu_architecture variable and to build
# natively on Apple Silicon. Override with PLATFORM=linux/amd64 if you flip
# that variable to X86_64.
PLATFORM="${PLATFORM:-linux/arm64}"

setup_docker_host
check_aws_credentials

REPO_URL="$(tf_output ecr_repository_url)" \
    || die "cannot read ecr_repository_url. Run ./scripts/deploy.sh, which creates the repo first."
[[ -n "${REPO_URL}" ]] || die "ecr_repository_url output is empty; has Terraform been applied?"

REGISTRY="${REPO_URL%%/*}"

log "logging Docker in to ${REGISTRY}"
aws ecr get-login-password --region "${AWS_REGION}" --profile "${AWS_PROFILE_NAME}" \
    | docker login --username AWS --password-stdin "${REGISTRY}" >/dev/null

log "building ${REPO_URL}:${TAG} for ${PLATFORM}"
docker buildx build \
    --platform "${PLATFORM}" \
    --file "${REPO_ROOT}/docker/Dockerfile" \
    --tag "${REPO_URL}:${TAG}" \
    --provenance=false \
    --push \
    "${REPO_ROOT}"

log "pushed ${REPO_URL}:${TAG}"
aws ecr describe-images \
    --repository-name "${REPO_URL##*/}" \
    --image-ids imageTag="${TAG}" \
    --region "${AWS_REGION}" \
    --profile "${AWS_PROFILE_NAME}" \
    --query 'imageDetails[0].{pushedAt:imagePushedAt,sizeMB:imageSizeInBytes,digest:imageDigest}' \
    --output table
