#!/usr/bin/env bash
# A protected reviewer records a successful, archived full-load run. Neither
# an ordinary repository change nor the CI smoke test can grant this approval.
set -euo pipefail
tested=${LUCIDITY_QUALIFIED_REVISION:-}
target=${1:-}
fail() { echo "Qualification required: $*" >&2; exit 1; }
[[ $tested =~ ^[a-f0-9]{40}$ && $target =~ ^[a-f0-9]{40}$ ]] ||
  fail "set LUCIDITY_QUALIFIED_REVISION after reviewing a 72-hour VM report"
git merge-base --is-ancestor "$tested" "$target" ||
  fail "the candidate must descend from the approved load test"
profile() {
  git show "$1:deployments/production.json" | jq -ceS '
    select(.environment == "production" and .schema_version == 2) |
    {instance_type,root_gib,data_gib,workloads:(.workloads | keys),ooye_enabled,extended_monitoring,openbao}'
}
baseline=$(profile "$tested")
candidate=$(profile "$target")
[[ -n $baseline && $baseline == "$candidate" ]] || fail "capacity or workload set changed"
echo "Qualified against $tested"
