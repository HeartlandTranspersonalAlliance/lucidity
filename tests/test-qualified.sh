#!/usr/bin/env bash
set -euo pipefail
unset LUCIDITY_QUALIFIED_REVISION LUCIDITY_OOYE_WAIVER_REVISION
root=$PWD
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT
cd "$work"
export GIT_AUTHOR_NAME=Fixture GIT_COMMITTER_NAME=Fixture
export GIT_AUTHOR_EMAIL=fixture@example.invalid GIT_COMMITTER_EMAIL=fixture@example.invalid
git init -q
mkdir deployments
jq '.ami.id = "ami-0123456789abcdef0" | .ami.efi = false |
  .instance_type = "t3a.medium" | .root_gib = 40 | .data_gib = 60 |
  .workloads = {openpost:{},continuwuity:{}} | .ecr_apps = {} |
  .ooye_enabled = false | .extended_monitoring = false | .openbao = false' \
  "$root/deployments/production.json" > deployments/production.json
git add deployments/
git commit -qm initial
target=$(git rev-parse HEAD)
qualify() { bash "$root/scripts/qualified.sh" "$1"; }
LUCIDITY_QUALIFIED_REVISION="" qualify "$target"
if LUCIDITY_QUALIFIED_REVISION="bogus" qualify "$target"; then exit 1; fi
for override in '.ami.id = null' 'del(.ami.efi)' '.data_gib = 61' '.root_gib = 41' \
  '.workloads.extra = {}' '.ooye_enabled = true' '.extended_monitoring = true' '.openbao = true'; do
  git show "$target:deployments/production.json" | jq "$override" > deployments/production.json
  git commit -qam "$override"
  if LUCIDITY_QUALIFIED_REVISION="" qualify "$(git rev-parse HEAD)"; then exit 1; fi
done
git show "$target:deployments/production.json" | jq '.ami.efi = true' > deployments/production.json
git commit -qam firmware
if LUCIDITY_QUALIFIED_REVISION="" qualify "$target"; then exit 1; fi
git show "$target:deployments/production.json" > deployments/production.json
git commit -qam "restore launch profile"

# Only one exact, previously unqualified launch-sized commit with OOYE enabled.
if LUCIDITY_OOYE_WAIVER_REVISION="$target" qualify "$target"; then exit 1; fi
git show "$target:deployments/production.json" | jq '.ooye_enabled = true' > deployments/production.json
git commit -qam "enable OOYE"
ooye=$(git rev-parse HEAD)
if qualify "$ooye"; then exit 1; fi
for invalid in bogus "${ooye:0:12}" "$target"; do
  if LUCIDITY_OOYE_WAIVER_REVISION="$invalid" qualify "$ooye"; then exit 1; fi
done
if LUCIDITY_QUALIFIED_REVISION="$target" LUCIDITY_OOYE_WAIVER_REVISION="$ooye" qualify "$ooye"; then exit 1; fi
warning=$(LUCIDITY_OOYE_WAIVER_REVISION="$ooye" qualify "$ooye")
[[ $warning == *"72-hour soak SKIPPED for $ooye"* && $warning == *"No soak attestation recorded."* ]]
git commit --allow-empty -qm "same profile, new candidate"
if LUCIDITY_OOYE_WAIVER_REVISION="$ooye" qualify "$(git rev-parse HEAD)"; then exit 1; fi
if qualify "$(git rev-parse HEAD)"; then exit 1; fi
LUCIDITY_QUALIFIED_REVISION="$ooye" qualify "$(git rev-parse HEAD)"
for override in '.instance_type = "t3a.large"' '.data_gib = 61' '.root_gib = 41' \
  '.workloads.extra = {}' 'del(.workloads.openpost)' 'del(.workloads.continuwuity)' \
  '.extended_monitoring = true' '.openbao = true' '.ami.id = null' \
  '.ecr_apps.extra = {}' '.ecr_apps = []' '.ecr_apps = null' 'del(.ecr_apps)'; do
  git show "$ooye:deployments/production.json" | jq "$override" > deployments/production.json
  git commit -qam "$override"
  candidate=$(git rev-parse HEAD)
  if LUCIDITY_OOYE_WAIVER_REVISION="$candidate" qualify "$candidate"; then exit 1; fi
done
git show "$ooye:deployments/production.json" | jq '.ami.efi = true' > deployments/production.json
git commit -qam "incompatible waiver firmware"
if LUCIDITY_OOYE_WAIVER_REVISION="$ooye" qualify "$ooye"; then exit 1; fi
git show "$target:deployments/production.json" > deployments/production.json
git commit -qam "restore launch profile after waiver"

export LUCIDITY_QUALIFIED_REVISION="$target"
qualify "$target"
git commit --allow-empty -qm compatible
qualify "$(git rev-parse HEAD)"
jq '.instance_type = "different-size"' deployments/production.json > resized
mv resized deployments/production.json
git commit -qam resize
if LUCIDITY_QUALIFIED_REVISION="" qualify "$(git rev-parse HEAD)"; then exit 1; fi
if qualify "$(git rev-parse HEAD)"; then exit 1; fi
LUCIDITY_QUALIFIED_REVISION=$(git rev-parse HEAD)
if qualify "$target"; then exit 1; fi
qualify "$(git rev-parse HEAD)"
