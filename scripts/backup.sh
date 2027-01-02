#!/usr/bin/env bash
set -Eeuo pipefail
umask 077
die() { echo "backup: $*" >&2; exit 1; }
[[ $EUID == 0 ]] || die "run as root"
# systemd runs the backup and qualification services without a login home.
# Keep the Restic cache private and outside the backed-up application data.
export XDG_CACHE_HOME=/var/cache/lucidity
install -d -m 0700 "$XDG_CACHE_HOME"
contract=/etc/lucidity/backup.json
export RESTIC_PASSWORD_FILE=/run/lucidity/secrets/restic
[[ -s $RESTIC_PASSWORD_FILE ]] || die "missing recovery credential"
case $(jq -er '.environment' "$contract") in
  production)
    mountpoint -q /srv/lucidity || die "persistent data volume is missing"
    exec 8>/run/lock/lucidity-gitops.lock
    flock -w 1800 8 || die "deployment in progress"
    bucket=$(sed -n 's/^LUCIDITY_BACKUP_BUCKET=//p' /var/lib/lucidity-bootstrap/environment)
    [[ $bucket =~ ^lucidity-production-restic-[0-9]{12}-us-east-2$ ]] || die "invalid recovery bucket"
    export RESTIC_REPOSITORY="s3:s3.us-east-2.amazonaws.com/$bucket/lucidity"
    export AWS_DEFAULT_REGION=us-east-2
    ;;
  test) export RESTIC_REPOSITORY=/var/lib/lucidity/test-restic ;;
  *) die "unknown environment" ;;
esac
exec 9>/var/lib/lucidity/backup.lock
flock -n 9 || die "another backup or restore is in progress"
case "${1:-}" in
  init) exec restic init ;;
  snapshots) exec restic snapshots --host lucidity --tag application ;;
  check) exec restic check --read-data-subset=5% ;;
  check-full) exec restic check --read-data ;;
  restore)
    [[ $# == 3 && $2 =~ ^(latest|[0-9a-f]{8,64})$ ]] || die "restore SNAPSHOT NEW_DIRECTORY"
    [[ $3 =~ ^/var/lib/lucidity-restore/[a-zA-Z0-9][a-zA-Z0-9_-]*$ ]] || die "restore into a new directory under /var/lib/lucidity-restore"
    [[ ! -L /var/lib/lucidity-restore ]] || die "symlinked recovery root"
    install -d -m 0700 /var/lib/lucidity-restore
    mkdir -m 0700 -- "$3"
    exec restic restore "$2" --host lucidity --tag application --target "$3" --verify ;;
  run) ;;
  *) die "init | run | snapshots | check | check-full | restore SNAPSHOT NEW_DIRECTORY" ;;
esac

# Staging on the data filesystem keeps the service outage independent of S3.
stage=/srv/lucidity/.backup-stage
[[ ! -L $stage ]] || die "invalid staging path"
install -d -m 0700 "$stage"
find "$stage" -mindepth 1 -delete
stopped=()
resume_services() {
  local i failed=0
  for ((i=${#stopped[@]}-1; i>=0; i--)); do
    systemctl start "${stopped[i]}" || failed=1
  done
  stopped=()
  return "$failed"
}
trap 'resume_services; find "$stage" -mindepth 1 -delete' EXIT
trap 'exit 1' TERM INT
jq -e '.sources | length > 0' "$contract" >/dev/null
while read -r unit directory; do
  [[ $directory =~ ^/srv/lucidity/[a-z0-9-]+$ || $directory == /var/lib/ntfy-sh ]] || die "unexpected source"
  [[ -d $directory ]] || die "missing state for $unit"
  if systemctl is-active --quiet "$unit"; then
    stopped+=("$unit")
    systemctl stop "$unit"
  fi
  # ntfy-sh's DynamicUser state may be a systemd /var/lib/private symlink.
  cp -a --reflink=auto -- "$(realpath -e "$directory")" "$stage/${directory##*/}"
done < <(jq -r '.sources[] | [.unit, .statePath] | @tsv' "$contract")
if jq -e .postgres "$contract" >/dev/null; then
  runuser -u postgres -- /run/current-system/sw/bin/pg_dumpall > "$stage/postgres.sql"
fi
cp /etc/lucidity/images.json "$stage/"
resume_services || die "service restart failed"
snapshot=
if jq -e '.drive_backup_enabled == true' "$contract" >/dev/null; then
  snapshot=$(restic backup --host lucidity --tag application --json "$stage" |
    jq -er 'select(.message_type == "summary") | .snapshot_id')
  [[ $snapshot =~ ^[0-9a-f]{64}$ ]] || die "missing application snapshot ID"
else
  restic backup --host lucidity --tag application "$stage"
fi
restic forget --host lucidity --tag application --keep-daily 7 --keep-weekly 4 --keep-monthly 6 --prune
# Never select the latest snapshot blindly. Restic can save partial backups.
if [[ -n $snapshot ]]; then
  printf '%s\n' "$snapshot" > /var/lib/lucidity/.last-backup
  mv /var/lib/lucidity/{.last-backup,last-backup}
else
  touch /var/lib/lucidity/last-backup
fi
