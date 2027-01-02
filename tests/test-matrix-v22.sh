#!/usr/bin/env bash
# Exercise the production server rewrite rules over TLS with synthetic state.
set -euo pipefail
root=$PWD/data
run=$PWD/run
flag=$run/lucidity-matrix-v22/public
envfile=$run/lucidity-matrix-v22/federation.env
db=$root/continuwuity-v22
old=$root/continuwuity
script=$1
mkdir -p "$db" "$run/lucidity-matrix-v22"
prepare() { bash "$script" "$root" "$run"; }
reject() {
  touch "$flag"
  if prepare; then exit 1; fi
  [[ ! -e $flag && ! -e $envfile ]]
}

# An empty host can bootstrap. A host with legacy data must have its own copy.
prepare
[[ -f $flag ]]
mkdir "$old"
echo MANIFEST-000001 > "$old/CURRENT"
echo synthetic > "$old/MANIFEST-000001"
reject
ln -s "$old/CURRENT" "$db/CURRENT"
reject
rm "$db/CURRENT"
cp "$old/CURRENT" "$db/"
reject
cp "$old/MANIFEST-000001" "$db/"
prepare
grep -qx CONTINUWUITY_ALLOW_FEDERATION=false "$envfile"
grep -qx CONTINUWUITY_STARTUP_NETBURST=false "$envfile"
[[ ! -e $flag ]]

cat > matrix.conf <<EOF
daemon off;
master_process off;
pid matrix.pid;
events {}
http {
  access_log off;
  client_body_temp_path body;
  proxy_temp_path proxy;
  fastcgi_temp_path fastcgi;
  uwsgi_temp_path uwsgi;
  scgi_temp_path scgi;
  server {
    listen 127.0.0.1:18443 ssl;
    ssl_certificate cert.pem;
    ssl_certificate_key key.pem;
    set_real_ip_from 127.0.0.2;
    real_ip_header CF-Connecting-IP;
    $(sed "s|/run/lucidity-matrix-v22/public|$flag|g" "$2")
    location / { return 204; }
  }
}
EOF
nginx -e stderr -p "$PWD" -c "$PWD/matrix.conf" &
pid=$!
trap 'kill "$pid" 2>/dev/null || true; wait "$pid" || true' EXIT
check() {
  local status
  for _ in {1..30}; do
    status=$(curl -qks --noproxy '*' --max-time 3 \
      --interface "127.0.0.$1" -H 'CF-Connecting-IP: 127.0.0.1' -X "$2" \
      -o /dev/null -w '%{http_code}' "https://127.0.0.1:18443/${5:-_matrix}/$3") && break
    sleep 0.1
  done
  [[ $status == "$4" ]]
}
for path in client/versions federation/v1/version key/v2/server; do
  check 1 GET "$path" 204
  check 2 GET "$path" 503
done
if grep -q '/_auth/' "$2"; then
  for path in .well-known/openid-configuration keys; do
    check 1 GET "$path" 204 _auth
    check 2 GET "$path" 503 _auth
    check 1 POST "$path" 503 _auth
  done
  check 1 GET auth 503 _auth
fi
check 1 POST client/versions 503
check 1 GET client/v3/sync 503
touch "$run/lucidity-matrix-v22-probe"
prepare
grep -qx CONTINUWUITY_ALLOW_FEDERATION=true "$envfile"
check 2 GET client/versions 503
rm "$run/lucidity-matrix-v22-probe"
touch "$root/.matrix-v22-public"
prepare
[[ $(wc -l < "$envfile") == 1 ]]
grep -qx CONTINUWUITY_ALLOW_FEDERATION=true "$envfile"
check 2 GET client/versions 204
rm "$root/.matrix-v22-public"
prepare
check 2 GET client/versions 503
echo 'Matrix v22 migration guard and TLS gate checks passed'
