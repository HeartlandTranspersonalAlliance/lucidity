#!/usr/bin/env bash
set -euo pipefail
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
  .workloads = {openpost:{},continuwuity:{}} |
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
