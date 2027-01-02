#!/usr/bin/env bash
set -euo pipefail
duration=$(sed -En 's/.*lucidity.duration=(90|300|259200)( |$).*/\1/p' /proc/cmdline)
[[ $duration == 90 || $duration == 300 || $duration == 259200 ]]
export PATH=/run/current-system/sw/bin
finish() {
  local status=$?
  set +e
  if ((status != 0)); then
    echo "VM qualification failed after ${SECONDS}s (exit $status)" >&2
    systemctl --no-pager --failed
    systemctl show -p Id -p ActiveState -p SubState -p Result -p NRestarts \
      openpost.service continuwuity.service ooye.service nginx.service ntfy-sh.service prometheus.service
    # Restrict diagnostics to the disposable VM. Never dump app environments,
    # generated credentials or the contents of application state directories.
    for unit in openpost continuwuity; do
      journalctl -b --no-pager -u "$unit.service" -n 25 -o short-monotonic \
        | sed -E 's/\?[^ ]+/?[redacted]/g; s/[[:alnum:]_-]{32,}/[redacted]/g'
    done
    df -P / /srv/lucidity
  fi
  sync
  systemctl --no-block poweroff
  exit "$status"
}
trap finish EXIT
check() {
  /etc/lucidity/health
}
check_avatars() {
  local path missing status
  local -a request=(curl --noproxy '*' -sS --max-time 8 --cacert /run/lucidity-tls/cert.pem
    --resolve test-apps.heartlandta.org:443:127.0.0.1 -o /dev/null -w '%{http_code} %header{cache-control}')
  [[ $(ss -Hltn 'sport = :6694' | awk '{print $4}') == 127.0.0.1:6694 ]] || {
    echo "Expected a single loopback-only OOYE avatar listener" >&2
    exit 1
  }
  # The offline VM has no avatar records. Both the dedicated proxy and
  # its negative responses must remain uncacheable after a backup restart.
  printf -v missing 'https://test-apps.heartlandta.org/avatars/%064d' 0
  for path in "$missing" "$missing?x=1" "$missing.png" "${missing%0}%30" "${missing%0}" "${missing%0}A"; do
    status=$("${request[@]}" "$path")
    [[ $status == '404 private, no-store' ]] || { echo "OOYE avatar GET isolation failed ($status)" >&2; exit 1; }
  done
  status=$("${request[@]}" --head "$missing")
  [[ $status == '404 private, no-store' ]] || { echo "OOYE avatar HEAD failed ($status)" >&2; exit 1; }
  status=$("${request[@]}" --request POST "$missing")
  [[ $status == '404 private, no-store' ]] || { echo "OOYE avatar method isolation failed ($status)" >&2; exit 1; }
  echo "OOYE loopback avatar listener and public path isolation passed"
}
check_bridge() {
  local pid path method status
  # Use the actual Matrix network path, but keep the test credential in
  # host memory. Only the network namespace changes, never the mount tree.
  pid=$(podman container inspect --format '{{.State.Pid}}' continuwuity)
  [[ $pid =~ ^[1-9][0-9]*$ ]]
  nsenter --target "$pid" --net "$VM_LOAD_PYTHON" - <<'PY'
from http.client import HTTPConnection
import json
from pathlib import Path
from time import time_ns

reg = json.loads(Path("/run/lucidity/secrets/ooye-registration").read_text())
if reg["ooye"]["server_name"] != "test.heartlandta.org" or reg["url"] != "http://10.89.2.1:6693":
    raise SystemExit("Expected the synthetic OOYE registration")
for method, path, payload in [
    ("POST", "ping", {}),
    ("PUT", f"transactions/{time_ns()}", {"events": []}),
]:
    for authenticated in (False, True):
        headers = {"Content-Type": "application/json"}
        if authenticated:
            headers["Authorization"] = "Bearer " + reg["hs_token"]
        client = HTTPConnection("10.89.2.1", 6693, timeout=8)
        try:
            client.request(method, "/_matrix/app/v1/" + path, json.dumps(payload), headers)
            response = client.getresponse()
            if response.status != (200 if authenticated else 401):
                raise SystemExit(f"Unexpected OOYE {method} status {response.status}")
            if authenticated and json.loads(response.read()) != {}:
                raise SystemExit("Unexpected OOYE acknowledgement")
        finally:
            client.close()
PY
  # Even the trusted loopback route must not proxy private AS endpoints.
  for path in /_matrix/app/v1/ping /_matrix/app/v1/transactions/1 /transactions/1; do
    method=PUT
    if [[ $path == */ping ]]; then method=POST; fi
    status=$(curl --noproxy '*' -sS -X "$method" --max-time 8 --cacert /run/lucidity-tls/cert.pem \
      --resolve test-bridge.heartlandta.org:443:127.0.0.1 -o /dev/null -w '%{http_code}' \
      "https://test-bridge.heartlandta.org$path")
    [[ $status == 404 ]] || { echo "OOYE edge isolation failed ($status)" >&2; exit 1; }
  done
  echo "OOYE ping, empty transaction, authentication and edge isolation passed"
  check_avatars
}
# Allow a full Quadlet start (900s) plus time for the first HTTP probes.
deadline=$((SECONDS + 960))
until check 2>/run/lucidity-readiness.log; do
  if ((SECONDS >= deadline)); then
    cat /run/lucidity-readiness.log >&2
    exit 1
  fi
  if ((SECONDS % 60 < 5)); then
    cat /run/lucidity-readiness.log >&2
    systemctl show -p Id -p ActiveState -p SubState -p NRestarts openpost.service continuwuity.service ooye.service
    for unit in openpost continuwuity ooye; do
      if (( $(systemctl show --value -p NRestarts "$unit.service") >= 10 )); then
        echo "$unit repeatedly restarted before becoming ready" >&2
        exit 1
      fi
    done
  fi
  sleep 5
done
echo "Workloads ready after ${SECONDS}s"
sites=(test-openpost test-matrix test-apps)
if jq -e 'has("ooye")' /etc/lucidity/apps.json >/dev/null; then
  sites+=(test-bridge)
  check_bridge
fi
# An eventual HTTP success alone can hide a failed Podman startup unit.
# Even a transient unit failure can abort a live switch-to-configuration.
openpost_id=$(podman container inspect --format '{{.ID}}' openpost)
[[ $openpost_id =~ ^[a-f0-9]{64}$ ]]
for ((i=0; i<30; i++)); do
  [[ $(podman container inspect --format '{{.State.Health.Status}}' openpost) == healthy ]] && break
  sleep 1
done
[[ $(podman container inspect --format '{{.State.Health.Status}}' openpost) == healthy ]]
if journalctl -b -q --grep="^${openpost_id}(-[a-f0-9]+)?[.]service: Failed with result" --no-pager; then
  echo "OpenPost failed a transient health unit during startup" >&2
  exit 1
fi
lucidity backup init
echo synthetic > /srv/lucidity/openpost/restore-probe
start=$SECONDS
next_backup=$SECONDS
while ((SECONDS - start < duration)); do
  if ((SECONDS >= next_backup)); then
    lucidity backup run
    lucidity backup check
    next_backup=$((SECONDS+86400))
    for ((i=0; i<90; i++)); do if check; then break; fi; sleep 2; done
    if jq -e 'has("ooye")' /etc/lucidity/apps.json >/dev/null; then check_bridge; fi
  fi
  check
  if [[ $duration == 300 ]]; then
    "$VM_LOAD_PYTHON" "$VM_LOAD_SCRIPT"
    check
    break
  fi
  for site in "${sites[@]}"; do
    path=/
    case "$site" in
      test-openpost) path=/api/v1/ready ;;
      test-matrix) path=/_matrix/client/versions ;;
      test-bridge) path=/static/htmx.js ;;
    esac
    seq 12 | xargs -P 4 -I% curl --noproxy '*' --max-time 10 --cacert /run/lucidity-tls/cert.pem \
      -fsS --resolve "$site.heartlandta.org:443:127.0.0.1" "https://$site.heartlandta.org$path" -o /dev/null
  done
  awk '/MemTotal:/{m=$2} /MemAvailable:/{exit !($2>0.15*m)}' /proc/meminfo
  df -P / /srv/lucidity | awk 'NR>1 && $5+0>=80 {exit 1}'
  if journalctl -k -b --grep='Out of memory|Killed process' -q | grep -q .; then exit 1; fi
  date -u +%FT%TZ >> /tmp/shared/healthy
  sleep 15
done
lucidity backup restore latest /var/lib/lucidity-restore/drill
grep -qx synthetic /var/lib/lucidity-restore/drill/srv/lucidity/.backup-stage/openpost/restore-probe
if jq -e 'has("ooye")' /etc/lucidity/apps.json >/dev/null; then
  "$VM_LOAD_PYTHON" - <<'PY'
from pathlib import Path
import sqlite3

root = Path("/var/lib/lucidity-restore/drill/srv/lucidity/.backup-stage/ooye")
if (root / "registration.yaml").readlink() != Path("/run/ooye/registration"):
    raise SystemExit("OOYE registration was not backed up as a runtime link")
db = sqlite3.connect((root / "ooye.db").as_uri() + "?mode=ro", uri=True)
if db.execute("PRAGMA quick_check").fetchall() != [("ok",)]:
    raise SystemExit("Restored OOYE database failed integrity checks")
if db.execute("SELECT user_id, sim_name, mxid FROM sim").fetchall() != [
    ("123456789012345678", "bot", "@_ooye_bot:test.heartlandta.org")
]:
    raise SystemExit("Restored OOYE sender mismatch")
if db.execute("SELECT 1 FROM channel_room UNION ALL SELECT 1 FROM message_room LIMIT 1").fetchone():
    raise SystemExit("Unexpected OOYE room or message in synthetic backup")
db.close()
print("Restored OOYE database, sender and runtime link passed")
PY
fi
printf 'Passed %s seconds at %s\n' "$duration" "$(cat /tmp/shared/revision)" > /tmp/shared/passed
