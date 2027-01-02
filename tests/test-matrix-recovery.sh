#!/usr/bin/env bash
set -euo pipefail
umask 077
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT
db=$work/continuwuity-v22
file=$work/lucidity-matrix-v22/recovery.env
approval=$work/matrix-recovery-approved
mkdir -p "$db" "${file%/*}"
check() { bash "$1" "$work" "$work" "$work" "${2:-prepare}"; }
reject() {
  if check "$1"; then echo "Unsafe approval accepted"; exit 1; fi
  test ! -e "$file"
}
check "$1"
grep -Fx 'CONTINUWUITY_ADMINS_LIST=[]' "$file"
if check "$1" fingerprint; then exit 1; fi
printf '%s' 11111111-2222-3333-4444-555555555555 > "$db/IDENTITY"
echo MANIFEST-123 > "$db/CURRENT"
echo data > "$db/MANIFEST-123"
check "$1" fingerprint > "$approval"
check "$1"
grep -Fx 'CONTINUWUITY_ADMINS_LIST=["@emergency-admin:heartlandta.org"]' "$file"
grep -Fx 'CONTINUWUITY_ADMINS_FROM_ROOM=true' "$file"
chmod 644 "$approval"
reject "$1"
chmod 600 "$approval"
mv "$approval" "$approval.bak"
ln -s "$approval.bak" "$approval"
reject "$1"
mv -Tf "$approval.bak" "$approval"
mv "$db" "$db-old"
cp -a "$db-old" "$db"
reject "$1"
rm "$approval"
check "$1"
grep -Fx 'CONTINUWUITY_ADMINS_LIST=[]' "$file"
ln -sf "$db-old/IDENTITY" "$db/IDENTITY"
if check "$1" fingerprint; then exit 1; fi
