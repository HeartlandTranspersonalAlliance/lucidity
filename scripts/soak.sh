#!/usr/bin/env bash
set -euo pipefail
case "${1:-soak}" in
  smoke) seconds=90 ;;
  load) seconds=300 ;;
  soak)
    seconds=259200
    if [[ -n $(git status --porcelain) ]]; then
      echo "Qualify a clean checkout of the reviewed revision" >&2
      exit 1
    fi ;;
  *) echo "usage: soak.sh [smoke|load|soak]" >&2; exit 2 ;;
esac
mkdir -p .lucidity
umask 077
work=$(mktemp -d "$PWD/.lucidity/qualification-XXXXXXXX")
export SHARED_DIR="$work/report"
mkdir "$SHARED_DIR"
git rev-parse HEAD > "$SHARED_DIR/revision"
export QEMU_KERNEL_PARAMS="lucidity.duration=$seconds"
export NIX_DISK_IMAGE="$work/local.qcow2"
vm=$(nix build --no-link --print-out-paths .#nixosConfigurations.lucidity-test.config.system.build.vm)
printf 'Qualification data in %s\n' "$SHARED_DIR"
timeout "$((seconds + 2400))" "$vm/bin/run-lucidity-test-vm"
if [[ $seconds == 300 ]]; then
  cat "$SHARED_DIR/load.json"
fi
test -s "$SHARED_DIR/passed"
cat "$SHARED_DIR/passed"
