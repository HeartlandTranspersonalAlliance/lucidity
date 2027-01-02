#!/usr/bin/env bash
set -euo pipefail
exec unshare --user --map-current-user --net --keep-caps -- bash -euc '
  ip link set lo up
  exec python3 -I -B "$@"
' bash "$(dirname "$0")/verify.py" "$@"
