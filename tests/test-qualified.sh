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
cp "$root/deployments/production.json" deployments/
git add deployments/
git commit -qm initial
target=$(git rev-parse HEAD)
qualify() { bash "$root/scripts/qualified.sh" "$1"; }
if LUCIDITY_QUALIFIED_REVISION="" qualify "$target"; then exit 1; fi
export LUCIDITY_QUALIFIED_REVISION="$target"
qualify "$target"
git commit --allow-empty -qm compatible
qualify "$(git rev-parse HEAD)"
jq '.instance_type = "different-size"' deployments/production.json > resized
mv resized deployments/production.json
git commit -qam resize
if qualify "$(git rev-parse HEAD)"; then exit 1; fi
LUCIDITY_QUALIFIED_REVISION=$(git rev-parse HEAD)
if qualify "$target"; then exit 1; fi
qualify "$(git rev-parse HEAD)"
