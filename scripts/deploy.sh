#!/usr/bin/env bash
# End-to-end deploy of the four-service sidecar-collector stack.
#
# Order matters. The task definitions reference an image in the ECR repository
# that Terraform itself creates, so the repository has to exist and hold an
# image before the ECS services are created, or every task fails to pull.
#
#   1. terraform init
#   2. apply only the ECR repository
#   3. build and push the app image
#   4. apply everything else
#   5. wait for all services to reach steady state
#
# Usage:
#   export TF_VAR_groundcover_otlp_endpoint='https://<byoc-endpoint>'
#   ./scripts/store-groundcover-secret.sh
#   ./scripts/deploy.sh [tag]

source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

require terraform
require aws
require docker

TAG="${1:-${APP_IMAGE_TAG:-latest}}"
export TF_VAR_app_image_tag="${TAG}"

check_aws_credentials
require_groundcover_env

# Persist the selected image tag so a later `terraform plan` does not fall back
# to "latest" and propose replacing every task definition. JSON encoding avoids
# HCL injection if a tag contains punctuation.
python3 - "${TAG}" "${INFRA_DIR}/deployment.auto.tfvars.json" <<'PY'
import json
import sys

with open(sys.argv[2], "w", encoding="utf-8") as f:
    json.dump({"app_image_tag": sys.argv[1]}, f)
    f.write("\n")
PY

log "terraform init"
tf init -input=false

log "creating the ECR repository first, so the image exists before any task starts"
tf apply -input=false -auto-approve -target=aws_ecr_repository.app

log "building and pushing the app image"
"${REPO_ROOT}/scripts/build-and-push.sh" "${TAG}"

log "applying the full stack"
tf apply -input=false -auto-approve

CLUSTER="$(tf_output ecs_cluster_name)"
# Newline-separated rather than an array: macOS ships bash 3.2, which has
# neither mapfile nor associative arrays. Service names contain no whitespace,
# so plain word splitting is safe here.
SERVICES="$(tf output -json ecs_service_names \
    | python3 -c 'import json,sys; [print(v) for v in json.load(sys.stdin).values()]')"
SERVICE_COUNT="$(printf '%s\n' "${SERVICES}" | grep -c .)"

log "waiting for ${SERVICE_COUNT} services to reach steady state (this takes a few minutes)"
for svc in ${SERVICES}; do
    printf '    %-40s' "${svc}"
    if aws ecs wait services-stable \
        --cluster "${CLUSTER}" \
        --services "${svc}" \
        --region "${AWS_REGION}" \
        --profile "${AWS_PROFILE_NAME}" 2>/dev/null; then
        printf 'steady\n'
    else
        printf 'NOT STEADY\n'
        warn "service ${svc} did not stabilise; recent events:"
        aws ecs describe-services \
            --cluster "${CLUSTER}" --services "${svc}" \
            --region "${AWS_REGION}" --profile "${AWS_PROFILE_NAME}" \
            --query 'services[0].events[:5].message' --output table
    fi
done

echo
terraform -chdir="${INFRA_DIR}" output

echo
log "next steps"
cat <<EOF
    ./scripts/endpoints.sh            # resolve the gateway URL
    ./scripts/loadgen.sh              # generate traces, logs and metrics
    ./scripts/destroy.sh              # tear everything down
EOF
