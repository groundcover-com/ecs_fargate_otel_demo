#!/usr/bin/env bash
# Tear down everything this project created.
#
# Terraform owns the runtime stack. The two groundcover secrets are deliberately
# created out of band so their values never enter Terraform state; this script
# deletes those by ARN after the task services are gone. The ECR repository
# uses force_delete so it can go away with images still in it.
#
# CloudWatch log groups are Terraform-managed too and go with the rest.
#
# Usage:
#   ./scripts/destroy.sh          # prompts for confirmation
#   ./scripts/destroy.sh --yes    # no prompt

source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

require terraform
require aws

AUTO_APPROVE=false
[[ "${1:-}" == "--yes" ]] && AUTO_APPROVE=true

check_aws_credentials

if [[ ! -f "${INFRA_DIR}/terraform.tfstate" ]] && [[ ! -d "${INFRA_DIR}/.terraform" ]]; then
    warn "no Terraform state found in ${INFRA_DIR}; nothing to destroy"
    exit 0
fi

log "resources scheduled for destruction"
tf state list 2>/dev/null | sed 's/^/    /' || true

if [[ "${AUTO_APPROVE}" != true ]]; then
    echo
    read -r -p "Destroy all of the above? [y/N] " reply
    [[ "${reply}" =~ ^[Yy]$ ]] || die "aborted"
fi

# The endpoint is a required variable even for destroy. A placeholder is fine;
# no remaining resource contacts it.
export TF_VAR_groundcover_otlp_endpoint="${TF_VAR_groundcover_otlp_endpoint:-https://placeholder.invalid}"

log "terraform destroy"
tf destroy -input=false -auto-approve

if [[ -f "${INFRA_DIR}/secret.auto.tfvars" ]]; then
    log "deleting out-of-band groundcover secrets"
    while IFS= read -r secret_arn; do
        [[ -z "${secret_arn}" ]] && continue
        aws secretsmanager delete-secret \
            --secret-id "${secret_arn}" \
            --force-delete-without-recovery \
            --region "${AWS_REGION}" \
            --profile "${AWS_PROFILE_NAME}" >/dev/null
    done < <(
        awk -F'"' \
            '/groundcover_(ingestion_key|headers)_secret_arn/ { print $2 }' \
            "${INFRA_DIR}/secret.auto.tfvars"
    )
    rm -f "${INFRA_DIR}/secret.auto.tfvars"
fi

log "verifying nothing is left behind"
CLUSTER_LEFT="$(aws ecs list-clusters --region "${AWS_REGION}" --profile "${AWS_PROFILE_NAME}" \
    --query "clusterArns[?contains(@, 'ecs-otel-test')]" --output text 2>/dev/null || true)"
SECRETS_LEFT="$(aws secretsmanager list-secrets --region "${AWS_REGION}" --profile "${AWS_PROFILE_NAME}" \
    --query "SecretList[?contains(Name, 'ecs-otel-test')].Name" --output text 2>/dev/null || true)"
LOGS_LEFT="$(aws logs describe-log-groups --region "${AWS_REGION}" --profile "${AWS_PROFILE_NAME}" \
    --log-group-name-prefix "/ecs/ecs-otel-test" \
    --query 'logGroups[].logGroupName' --output text 2>/dev/null || true)"

for label in "clusters:${CLUSTER_LEFT}" "secrets:${SECRETS_LEFT}" "log groups:${LOGS_LEFT}"; do
    name="${label%%:*}"
    value="${label#*:}"
    if [[ -n "${value}" ]]; then
        warn "${name} still present: ${value}"
    else
        log "${name}: clean"
    fi
done

log "teardown complete"
