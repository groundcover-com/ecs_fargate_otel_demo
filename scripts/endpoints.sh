#!/usr/bin/env bash
# Resolve the public IP of each running task.
#
# There is no load balancer in this stack, so the gateway is reached at its
# task ENI address directly. That address changes whenever the task is
# replaced, which is why this is a script rather than a Terraform output.
#
# Usage:
#   ./scripts/endpoints.sh              # table of all services
#   ./scripts/endpoints.sh --gateway    # just the gateway base URL, for scripts

source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

require aws

GATEWAY_ONLY=false
[[ "${1:-}" == "--gateway" ]] && GATEWAY_ONLY=true

CLUSTER="$(tf_output ecs_cluster_name)" || die "no Terraform state; deploy first"
APP_PORT="${APP_PORT:-8000}"

aws_() {
    aws "$@" --region "${AWS_REGION}" --profile "${AWS_PROFILE_NAME}"
}

# Map a task ARN to the public IP of its awsvpc ENI.
task_public_ip() {
    local task_arn="$1"
    local eni_id
    eni_id="$(aws_ ecs describe-tasks --cluster "${CLUSTER}" --tasks "${task_arn}" \
        --query "tasks[0].attachments[0].details[?name=='networkInterfaceId'].value | [0]" \
        --output text)"
    [[ "${eni_id}" == "None" || -z "${eni_id}" ]] && return 1
    aws_ ec2 describe-network-interfaces --network-interface-ids "${eni_id}" \
        --query 'NetworkInterfaces[0].Association.PublicIp' --output text
}

service_names_json="$(tf output -json ecs_service_names)"

if [[ "${GATEWAY_ONLY}" == true ]]; then
    svc="$(printf '%s' "${service_names_json}" | python3 -c 'import json,sys; print(json.load(sys.stdin)["gateway"])')"
    task="$(aws_ ecs list-tasks --cluster "${CLUSTER}" --service-name "${svc}" \
        --desired-status RUNNING --query 'taskArns[0]' --output text)"
    [[ "${task}" == "None" || -z "${task}" ]] && die "no running gateway task"
    ip="$(task_public_ip "${task}")" || die "gateway task has no public IP yet"
    printf 'http://%s:%s\n' "${ip}" "${APP_PORT}"
    exit 0
fi

printf '\n%-12s %-42s %-16s %s\n' "ROLE" "TASK" "PUBLIC IP" "REACHABLE FROM"
printf '%s\n' "----------------------------------------------------------------------------------------------"

while IFS=$'\t' read -r role svc; do
    # Newline-separated, not an array: macOS ships bash 3.2 without mapfile.
    tasks="$(aws_ ecs list-tasks --cluster "${CLUSTER}" --service-name "${svc}" \
        --desired-status RUNNING --query 'taskArns[]' --output text | tr '\t' '\n')"

    if [[ -z "${tasks}" || "${tasks}" == "None" ]]; then
        printf '%-12s %-42s %-16s %s\n' "${role}" "(none running)" "-" "-"
        continue
    fi

    for task in ${tasks}; do
        ip="$(task_public_ip "${task}" || echo "-")"
        if [[ "${role}" == "gateway" ]]; then
            reach="your IP, port ${APP_PORT}"
        else
            reach="upstream service only"
        fi
        printf '%-12s %-42s %-16s %s\n' "${role}" "${task##*/}" "${ip}" "${reach}"
    done
done < <(printf '%s' "${service_names_json}" \
    | python3 -c 'import json,sys; [print(f"{k}\t{v}") for k,v in json.load(sys.stdin).items()]')

echo
GW="$("$0" --gateway 2>/dev/null || true)"
if [[ -n "${GW}" ]]; then
    cat <<EOF
Gateway base URL: ${GW}

    curl -s ${GW}/health | jq
    curl -s ${GW}/checkout | jq
    curl -s "${GW}/checkout?fail=payments" | jq
EOF
fi
