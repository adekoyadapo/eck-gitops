#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/common.sh disable=SC1091
source "$SCRIPT_DIR/common.sh"

RUN_ID="${RUN_ID:-$(date +%Y%m%d-%H%M%S)}"
RUNS_DIR="${REPO_ROOT}/docs/runs/${RUN_ID}"
ES_NAME="${ES_NAME:-es01}"
STACK_NS="${STACK_NAMESPACE:-elastic-stack}"
REPO_NAME="${SNAPSHOT_REPO:-minio-s3}"
POLICY_NAME="${SLM_POLICY:-eck-gitops-critical}"

wait_for_es "$ES_NAME" "$STACK_NS"

checks_pass=true

log "Verifying Gate 0 prerequisites and snapshot state (RUN_ID=${RUN_ID})…"

if ! es_api GET "/_snapshot/${REPO_NAME}" | jq -e --arg r "$REPO_NAME" '.[$r].type == "s3"' >/dev/null; then
  warn "Repository ${REPO_NAME} missing or not type s3"
  checks_pass=false
else
  ok "Repository ${REPO_NAME} present"
fi

if ! es_api GET "/_slm/policy/${POLICY_NAME}" | jq -e --arg p "$POLICY_NAME" '.[$p].policy // .policy' >/dev/null 2>&1; then
  warn "SLM policy ${POLICY_NAME} not found"
  checks_pass=false
else
  ok "SLM policy ${POLICY_NAME} present"
fi

verify_out=""
if verify_out=$(bash "$SCRIPT_DIR/snapshot_verify.sh" 2>&1); then
  ok "Latest snapshot verified"
else
  warn "Snapshot verify failed: ${verify_out}"
  checks_pass=false
fi

mkdir -p "$RUNS_DIR"
if [[ -n "$verify_out" ]]; then
  echo "$verify_out" > "${RUNS_DIR}/verify-gate0-snapshot.json"
fi

result=$([[ "$checks_pass" == true ]] && echo PASS || echo FAIL)
jq -n --arg run_id "$RUN_ID" --arg result "$result" \
  '{run_id: $run_id, result: $result, checked_at: (now | todateiso8601)}' \
  > "${RUNS_DIR}/verify-gate0.json"

[[ "$checks_pass" == true ]] || die "verify-gate0: FAIL"
ok "verify-gate0: PASS"