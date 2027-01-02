#!/usr/bin/env bash
# Run as root after the schema gate. This cannot create users or approve a name.
set -euo pipefail
umask 077
db=$1/continuwuity-v22
approval=$2/matrix-recovery-approved
envfile=$3/lucidity-matrix-v22/recovery.env
mode=${4:-prepare}
[[ $mode == fingerprint || $mode == prepare ]] || exit 2
admin='@emergency-admin:heartlandta.org'
subject='1475999a-5ce3-44c8-af13-6953bf8d0ec6'

# A pre-enrollment copy can have the same database UUID. Bind approval to
# the original inodes too. Never carry an approval through a restore.
fingerprint() {
  [[ -d $db && ! -L $db && -f $db/IDENTITY && ! -L $db/IDENTITY ]]
  [[ -f $db/CURRENT && ! -L $db/CURRENT ]]
  local manifest
  manifest=$(<"$db/CURRENT")
  [[ $manifest =~ ^MANIFEST-[0-9]+$ && -f $db/$manifest && -s $db/$manifest && ! -L $db/$manifest ]]
  [[ $(stat -c %s "$db/IDENTITY") == 36 && $(<"$db/IDENTITY") =~ ^[a-f0-9]{8}(-[a-f0-9]{4}){3}-[a-f0-9]{12}$ ]]
  {
    printf '%s\n' "$admin" "$subject"
    stat -c '%i %w' "$db" "$db/IDENTITY"
    cat "$db/IDENTITY"
  } | sha256sum | cut -d' ' -f1
}

if [[ $mode == fingerprint ]]; then
  fingerprint
  exit
fi
rm -f -- "$envfile"
admins='[]'
if [[ -e $approval || -L $approval ]]; then
  [[ -f $approval && ! -L $approval && -O $approval && $(stat -c '%a:%s' "$approval") == 600:65 ]]
  shopt -s inherit_errexit
  expected=$(fingerprint)
  [[ $expected =~ ^[a-f0-9]{64}$ && $(<"$approval") == "$expected" ]] || {
    echo 'Recovery approval does not match this Matrix database. Verify enrollment privately.' >&2
    exit 1
  }
  admins="[\"$admin\"]"
fi
printf 'CONTINUWUITY_ADMINS_FROM_ROOM=true\nCONTINUWUITY_ADMINS_LIST=%s\n' "$admins" >"$envfile"
