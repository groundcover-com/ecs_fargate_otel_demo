#!/usr/bin/env bash
# Drive traffic through the gateway so there is telemetry to look at.
#
# Mix per iteration: mostly successful three-hop checkouts, plus a share of
# injected downstream failures and local-only /work and /error calls. The
# failures rotate between orders, inventory and payments so every service
# produces both error traces and error logs.
#
# Usage:
#   ./scripts/loadgen.sh                       # 60 iterations against the gateway
#   ./scripts/loadgen.sh 200                   # 200 iterations
#   ./scripts/loadgen.sh 200 http://1.2.3.4:8000
#   ERROR_RATE=0 ./scripts/loadgen.sh 50       # success only

source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

ITERATIONS="${1:-60}"
BASE_URL="${2:-}"
# One in every ERROR_RATE iterations injects a downstream failure.
ERROR_RATE="${ERROR_RATE:-5}"
SLEEP_BETWEEN="${SLEEP_BETWEEN:-0.2}"

if [[ -z "${BASE_URL}" ]]; then
    require aws
    BASE_URL="$("${REPO_ROOT}/scripts/endpoints.sh" --gateway)"
fi
BASE_URL="${BASE_URL%/}"

log "target ${BASE_URL}, ${ITERATIONS} iterations, 1-in-${ERROR_RATE} error injection"

if ! curl -sf --max-time 10 "${BASE_URL}/health" >/dev/null; then
    die "gateway not reachable at ${BASE_URL}/health.
Check that your public IP still matches allowed_ingress_cidrs, and that the
gateway task is running: ./scripts/endpoints.sh"
fi

FAIL_TARGETS="orders inventory payments"
FAIL_TARGET_COUNT=3

# Plain counters rather than an associative array: macOS ships bash 3.2.
count_checkout_ok=0
count_checkout_fail=0
count_work=0
count_error=0
count_unreachable=0
first_trace=""

# Sets LAST_MATCHED to 1 when the response code was the expected one, so the
# caller can bump its own counter without needing name indirection.
hit() {
    path="$1"
    expect="$2"
    LAST_MATCHED=0

    if ! response="$(curl -s --max-time 20 -w '\n%{http_code}' "${BASE_URL}${path}" 2>/dev/null)"; then
        count_unreachable=$((count_unreachable + 1))
        return
    fi

    status="${response##*$'\n'}"
    body="${response%$'\n'*}"

    if [ "${status}" = "${expect}" ]; then
        LAST_MATCHED=1
    else
        warn "${path} returned ${status}, expected ${expect}"
    fi

    if [ -z "${first_trace}" ]; then
        first_trace="$(printf '%s' "${body}" | python3 -c \
            'import json,sys
try:
    print(json.load(sys.stdin).get("trace_id") or "")
except Exception:
    print("")' 2>/dev/null)"
    fi
}

i=1
while [ "${i}" -le "${ITERATIONS}" ]; do
    hit "/checkout" 200
    count_checkout_ok=$((count_checkout_ok + LAST_MATCHED))

    if [ "${ERROR_RATE}" -gt 0 ] && [ $((i % ERROR_RATE)) -eq 0 ]; then
        set -- ${FAIL_TARGETS}
        eval "target=\${$(((RANDOM % FAIL_TARGET_COUNT) + 1))}"
        hit "/checkout?fail=${target}" 500
        count_checkout_fail=$((count_checkout_fail + LAST_MATCHED))
    fi

    if [ $((i % 3)) -eq 0 ]; then
        hit "/work" 200
        count_work=$((count_work + LAST_MATCHED))
    fi

    if [ $((i % 10)) -eq 0 ]; then
        hit "/error" 500
        count_error=$((count_error + LAST_MATCHED))
        printf '\r    %d/%d iterations' "${i}" "${ITERATIONS}"
    fi

    sleep "${SLEEP_BETWEEN}"
    i=$((i + 1))
done

printf '\r%-60s\n' " "
log "done"
cat <<EOF
    successful checkouts (3 hops each) : ${count_checkout_ok}
    failed checkouts (injected)        : ${count_checkout_fail}
    local /work calls                  : ${count_work}
    local /error calls                 : ${count_error}
    unreachable                        : ${count_unreachable}

Sample trace_id: ${first_trace:-<none captured>}

Allow 30-60s for the collector's batch processor and the SDK's metric export
interval to flush, then look in groundcover for workloads:
    fargate-python-gateway, fargate-python-orders,
    fargate-python-inventory, fargate-python-payments
EOF
