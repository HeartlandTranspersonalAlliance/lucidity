"""Validate the complete migration map and run SecretSpec with fake inputs."""
import json
import os
import runpy
import socket
import tempfile
from pathlib import Path
import subprocess
import sys
import tomllib

root = Path(sys.argv[1])
spec = tomllib.loads((root / "secretspec.toml").read_text())
mapping = json.loads((root / "mapping.json").read_text())
declared = set(spec["profiles"]["production"])
assert {e["field"] for e in mapping.values()} == declared
assert len(mapping) == len(declared)
assert all(set(v) == {"required", "description"} and v["required"] is True and v["description"] for v in spec["profiles"]["production"].values())
assert all(v["mode"] == "0400" for v in mapping.values())
assert set(spec["scopes"]) == {"acme", "alerts", "dex", "matrix", "bridge", "ntfy", "openpost"}
assert spec["scopes"]["matrix"]["secrets"] == ["CONTINUWUITY_OIDC"]
assert set(spec["scopes"]["alerts"]["secrets"]) == {"MATRIX_ALERTS_ROOM", "MATRIX_ALERTS_TOKEN"}
assert set(spec["scopes"]["dex"]["secrets"]) == {
    "CONTINUWUITY_OIDC", "MATRIX_SSO_GOOGLE_ID", "MATRIX_SSO_GOOGLE_SECRET", "MATRIX_SSO_RECOVERY"}
assert (root / "policies/snapshot.hcl").read_text().strip() == (
    'path "sys/storage/raft/snapshot" { capabilities = ["read"] }')
env = dict(HOME=os.getcwd(), PATH=os.environ["PATH"])
for scope, rule in spec["scopes"].items():
    keys = rule["secrets"]
    policy = (root / "policies" / (scope + ".hcl")).read_text()
    expected = "".join(f'path "secret/data/secretspec/lucidity/production/{key}" '
                       '{ capabilities = ["read"] } ' for key in keys)
    assert policy.split() == expected.split()
    child = """import os,sys,json
names, expected = map(json.loads, sys.argv[1:])
assert {name for name in names if name in os.environ} == set(expected)
assert all(os.environ[name] == 'fake-' + name for name in expected)"""
    command = ["secretspec", "run", "--file", str(root / "secretspec.toml"),
               "--profile", "production", "--provider", "env", "--scope", scope, "--",
               sys.executable, "-I", "-B", "-c", child, json.dumps(sorted(declared)), json.dumps(keys)]
    fake = {k: "fake-" + k for k in declared}
    subprocess.run(command, env={**env, **fake}, check=True, timeout=15)
print(f"PASS {len(mapping)} declarations and {len(spec['scopes'])} scoped readers")

# Apply the exact generated policies to disposable KV v2 data. A SecretSpec
# scope alone does not restrict what a compromised reader token can fetch.

assert os.geteuid() != 0 and {s for _, s in socket.if_nameindex()} == {"lo"}
os.umask(0o077)
lab = runpy.run_path(sys.argv[2])
request = lab["request"]
prefix = "secret/data/secretspec/lucidity/production/"
with tempfile.TemporaryDirectory() as tmp:
    private = dict(PATH=os.environ["PATH"], HOME=tmp, TMPDIR=tmp)
    with lab["server"](Path(tmp) / "node", private) as (port, _, keys):
        owner = keys["root_token"]
        request(port, "sys/mounts/secret", owner, {"type": "kv", "options": {"version": "2"}})
        for item in mapping.values():
            key = item["field"]
            assert item["target"] == prefix + key
            request(port, item["target"], owner, {"data": {"value": "fake-" + key}})
        for scope, rule in spec["scopes"].items():
            policy = (root / "policies" / (scope + ".hcl")).read_text()
            request(port, "sys/policies/acl/" + scope, owner, {"policy": policy})
            grant = request(port, "auth/token/create", owner,
                            {"policies": [scope], "no_default_policy": True, "ttl": "2m"})
            reader = grant["auth"]["client_token"]
            allowed = rule["secrets"]
            for key in declared - set(allowed):
                request(port, prefix + key, reader, denied=True)
            for key in allowed:
                request(port, prefix + key, reader, {"data": {"value": "wrong"}}, denied=True)
            request(port, lab["SNAPSHOT"], reader, denied=True)
            proof = Path(tmp) / "reader"
            proof.write_text(reader)
            result = subprocess.run(
                ["secretspec", "run", "--file", str(root / "secretspec.toml"),
                 "--profile", "production", "--provider", f"openbao://127.0.0.1:{port}/secret?tls=false",
                 "--scope", scope, "--", sys.executable, "-I", "-B", "-c", child,
                 json.dumps(sorted(declared)), json.dumps(allowed)],
                cwd=tmp, env={**private, "BAO_TOKEN_PATH": str(proof)}, timeout=20,
                stdin=subprocess.DEVNULL, capture_output=True)
            proof.unlink()
            assert result.returncode == 0, f"OpenBao scope failed for {scope}"
print("PASS Seven scoped policies on the local Raft server denied all unrelated reads, writes and snapshots")
