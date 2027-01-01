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
      openpost.service continuwuity.service nginx.service ntfy-sh.service prometheus.service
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
# Allow a full Quadlet start (900s) plus time for the first HTTP probes.
deadline=$((SECONDS + 960))
until check 2>/run/lucidity-readiness.log; do
  if ((SECONDS >= deadline)); then
    cat /run/lucidity-readiness.log >&2
    exit 1
  fi
  if ((SECONDS % 60 < 5)); then
    cat /run/lucidity-readiness.log >&2
    systemctl show -p Id -p ActiveState -p SubState -p NRestarts openpost.service continuwuity.service
    for unit in openpost continuwuity; do
      if (( $(systemctl show --value -p NRestarts "$unit.service") >= 10 )); then
        echo "$unit repeatedly restarted before becoming ready" >&2
        exit 1
      fi
    done
  fi
  sleep 5
done
echo "Workloads ready after ${SECONDS}s"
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
  fi
  check
  if [[ $duration == 300 ]]; then
    "$VM_LOAD_PYTHON" "$VM_LOAD_SCRIPT"
    check
    break
  fi
  for site in test-openpost test-matrix test-apps; do
    path=/
    case "$site" in
      test-openpost) path=/api/v1/ready ;;
      test-matrix) path=/_matrix/client/versions ;;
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
printf 'Passed %s seconds at %s\n' "$duration" "$(cat /tmp/shared/revision)" > /tmp/shared/passed
