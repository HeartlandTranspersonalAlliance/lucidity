#!/usr/bin/env bash
# Quadlet ExecStartPre. The production wrapper verifies the data mount.
set -euo pipefail
legacy=$1/continuwuity
db=$1/continuwuity-v22
approved=$1/.matrix-v22-public
probe=$2/lucidity-matrix-v22-probe
run=$2/lucidity-matrix-v22
rm -f -- "$run/public" "$run/federation.env"

invalid() {
  echo "Invalid Matrix v22 state. Check the offline copy before startup." >&2
  exit 1
}
[[ -d $db && ! -L $db && ! -L $legacy && ! -L $approved && ! -L $probe && ! -L $db/CURRENT ]] || invalid
[[ ! -e $approved || ( -f $approved && -O $approved ) ]] || invalid
[[ ! -e $probe || ( -f $probe && -O $probe ) ]] || invalid
if [[ -e $legacy || -e $approved || -e $db/CURRENT ]]; then
  [[ -f $db/CURRENT && -s $db/CURRENT ]] || invalid
  manifest=$(<"$db/CURRENT")
  [[ $manifest =~ ^MANIFEST-[0-9]+$ && -f $db/$manifest && -s $db/$manifest && ! -L $db/$manifest ]] || invalid
  [[ ! $db -ef $legacy && ! $db/CURRENT -ef $legacy/CURRENT ]] || invalid
fi

# Closed until explicitly approved on upgraded hosts. A fresh host has no
# legacy tree. Probe mode enables the federation routes behind the HTTP gate.
federation=true
if [[ ! -e $legacy || -f $approved ]]; then
  touch "$run/public"
elif [[ ! -f $probe ]]; then
  federation=false
fi
printf 'CONTINUWUITY_ALLOW_FEDERATION=%s\n' "$federation" > "$run/federation.env"
if [[ ! -f $run/public ]]; then
  # Avoid startup bursts and long external retries while exercising a copy.
  # Remove these limits at the approved restart that reopens the server.
  cat >> "$run/federation.env" <<'EOF'
CONTINUWUITY_ALLOW_ANNOUNCEMENTS_CHECK=false
CONTINUWUITY_STARTUP_NETBURST=false
CONTINUWUITY_DNS_ATTEMPTS=1
CONTINUWUITY_DNS_TIMEOUT=1
CONTINUWUITY_REQUEST_TOTAL_TIMEOUT=5
CONTINUWUITY_REQUEST_TIMEOUT=4
CONTINUWUITY_REQUEST_CONN_TIMEOUT=2
EOF
fi
