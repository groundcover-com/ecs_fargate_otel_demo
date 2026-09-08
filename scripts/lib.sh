#!/usr/bin/env bash
# Shared helpers. Sourced by the other scripts, not run directly.

set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
INFRA_DIR="${REPO_ROOT}/infra"

AWS_PROFILE_NAME="${AWS_PROFILE_NAME:-default}"
AWS_REGION="${AWS_REGION:-us-east-1}"
export AWS_REGION
export AWS_DEFAULT_REGION="${AWS_REGION}"

log()  { printf '\033[1;34m==>\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m warn\033[0m %s\n' "$*" >&2; }
die()  { printf '\033[1;31merror\033[0m %s\n' "$*" >&2; exit 1; }

require() {
    command -v "$1" >/dev/null 2>&1 || die "$1 is required but not on PATH"
}

# Locate a usable Docker endpoint. Rancher Desktop and Colima put their socket
# somewhere other than /var/run/docker.sock, and the docker CLI does not look
# for it on its own.
setup_docker_host() {
    if docker info >/dev/null 2>&1; then
        return 0
    fi

    local candidate
    for candidate in \
        "${HOME}/.rd/docker.sock" \
        "${HOME}/.colima/default/docker.sock" \
        "${HOME}/.docker/run/docker.sock"; do
        if [[ -S "${candidate}" ]]; then
            export DOCKER_HOST="unix://${candidate}"
            if docker info >/dev/null 2>&1; then
                log "using DOCKER_HOST=${DOCKER_HOST}"
                return 0
            fi
        fi
    done

    die "cannot reach a Docker daemon. Start Docker Desktop, or 'rdctl start' for Rancher Desktop."
}

# Fail early and loudly rather than letting Terraform or the AWS CLI emit a
# confusing ExpiredToken error part way through a deploy.
check_aws_credentials() {
    if ! aws sts get-caller-identity --profile "${AWS_PROFILE_NAME}" >/dev/null 2>&1; then
        die "AWS credentials for profile '${AWS_PROFILE_NAME}' are missing or expired. Run: ./scripts/aws-login.sh"
    fi
    local account
    account="$(aws sts get-caller-identity --profile "${AWS_PROFILE_NAME}" --query Account --output text)"
    log "authenticated to AWS account ${account} in ${AWS_REGION}"
}

tf() {
    terraform -chdir="${INFRA_DIR}" "$@"
}

tf_output() {
    terraform -chdir="${INFRA_DIR}" output -raw "$1" 2>/dev/null
}

require_groundcover_env() {
    if [[ -z "${TF_VAR_groundcover_ingestion_key_secret_arn:-}" ]] \
        && ! grep -qs '^[[:space:]]*groundcover_ingestion_key_secret_arn' "${INFRA_DIR}"/*.tfvars "${INFRA_DIR}"/*.auto.tfvars 2>/dev/null; then
        die "groundcover secret ARN not set. Create the secret securely:
  ./scripts/store-groundcover-secret.sh
This writes only the ARN to infra/secret.auto.tfvars; Terraform never receives the key."
    fi
    if [[ -z "${TF_VAR_groundcover_otlp_endpoint:-}" ]] \
        && ! grep -qs '^[[:space:]]*groundcover_otlp_endpoint' "${INFRA_DIR}"/*.tfvars "${INFRA_DIR}"/*.auto.tfvars 2>/dev/null; then
        die "groundcover OTLP endpoint not set. Either:
  export TF_VAR_groundcover_otlp_endpoint='https://<your-byoc-endpoint>'
  or add groundcover_otlp_endpoint to infra/terraform.tfvars"
    fi
}
