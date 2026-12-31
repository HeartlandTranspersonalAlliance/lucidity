#!/usr/bin/env bash
set -euo pipefail
duration=$(sed -En 's/.*lucidity.duration=(90|259200)( |$).*/\1/p' /proc/cmdline)
[[ $duration == 90 || $duration == 259200 ]]
trap 'sync; systemctl --no-block poweroff' EXIT
export PATH=/run/current-system/sw/bin
check() {
  /etc/lucidity/health
}
for ((attempt=0; attempt<120; attempt++)); do
  if check; then break; fi
  sleep 5
done
check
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
