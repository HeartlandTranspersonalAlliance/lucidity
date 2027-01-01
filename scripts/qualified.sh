#!/usr/bin/env bash
# The initial host profile has advisory load testing. Changes to capacity or
# services require a protected reviewer to attest a full run at the new size.
set -euo pipefail
tested=${LUCIDITY_QUALIFIED_REVISION:-}
target=${1:-}
fail() { echo "Qualification required: $*" >&2; exit 1; }
[[ $target =~ ^[a-f0-9]{40}$ ]] || fail "expected an exact candidate commit"
firmware() {
  git show "$1:deployments/production.json" | jq -er '
    select(.region == "us-east-2" and .ami.owner == "535002876703"
      and .ami.epoch == 1 and .ami.architecture == "x86_64"
      and (.ami.id | test("^ami-[0-9a-f]{17}$")) and (.ami.efi | type == "boolean"))
    | if .ami.efi then "uefi" else "legacy-bios" end'
}
boot=$(firmware "$target") || fail "missing or invalid regional AMI pin"
current=$(firmware HEAD) || fail "missing or invalid checkout AMI pin"
[[ $boot == "$current" ]] || fail "candidate and checkout firmware differ"
profile() {
  git show "$1:deployments/production.json" | jq -ceS '
    select(.environment == "production" and .schema_version == 2) |
    {instance_type,root_gib,data_gib,workloads:(.workloads | keys),ooye_enabled,extended_monitoring,openbao}'
}
candidate=$(profile "$target")
if [[ -z $tested ]]; then
  jq -e '. == {
    instance_type: "t3a.medium", root_gib: 40, data_gib: 60,
    workloads: ["continuwuity", "openpost"],
    ooye_enabled: false, extended_monitoring: false, openbao: false
  }' <<<"$candidate" >/dev/null ||
    fail "review a 72-hour report and set LUCIDITY_QUALIFIED_REVISION for a different profile"
  echo "Initial t3a.medium profile. Load testing is advisory. No soak attestation recorded."
  exit 0
fi
[[ $tested =~ ^[a-f0-9]{40}$ ]] || fail "invalid LUCIDITY_QUALIFIED_REVISION"
git merge-base --is-ancestor "$tested" "$target" ||
  fail "the candidate must descend from the approved load test"
baseline=$(profile "$tested")
[[ -n $baseline && $baseline == "$candidate" ]] || fail "capacity or workload set changed"
echo "Qualified against $tested"
