"""Disposable single-node Raft recovery drill. Use a loopback-only network namespace."""

from contextlib import contextmanager
import hashlib
import http.client
import json
import os
from pathlib import Path
import resource
import secrets
import socket
import subprocess
import sys
import tempfile
import time


FIXTURE = Path(__file__).with_name("secretspec.toml")
SERVICES = {"alerts": "ALERTS_TOKEN", "matrix": "MATRIX_CLIENT_SECRET"}
SNAPSHOT = "sys/storage/raft/snapshot"
PREFIX = "secret/data/secretspec/lucidity-rehearsal/production/"
KV_CONFIG = "secret/config"
KV_UPGRADING = (
    "Upgrading from non-versioned to versioned data. "
    "This backend will be unavailable for a brief period and will resume service shortly."
)
LO = "127.0.0.1"


def settings(port, cluster, data):
    return {
        "api_addr": f"http://{LO}:{port}",
        "cluster_addr": f"https://{LO}:{cluster}",
        "listener": {"tcp": {
            "type": "tcp", "address": f"{LO}:{port}",
            "cluster_address": f"{LO}:{cluster}", "tls_disable": True,
        }},
        "storage": {"raft": {"path": str(data), "node_id": "lucidity-1"}},
        "ui": False, "raw_storage_endpoint": False,
    }


def check(ok, problem):
    if not ok:
        raise RuntimeError(problem)


def request(port, route, token=None, data=None, *, denied=False):
    # Only local sockets, no proxy or redirects. Keep all credentials in memory.
    headers = {}
    if token:
        headers["X-Vault-Token"] = token
    if data is not None and not isinstance(data, bytes):
        headers["Content-Type"] = "application/json"
        data = json.dumps(data).encode()
    conn = http.client.HTTPConnection(LO, port, timeout=30)
    try:
        conn.request("GET" if data is None else "POST", f"/v1/{route}", data, headers)
        response = conn.getresponse()
        body = response.read()
        if route == "sys/health":
            return response.status == 200
        if denied:
            check(response.status == 403, f"{route} expected denial, received {response.status}")
            return
        # KV v2 initializes asynchronously, even on a new mount. Only retry
        # this read-only probe for the specific upgrade response.
        if route == KV_CONFIG and data is None and response.status == 400:
            if json.loads(body).get("errors") == [KV_UPGRADING]:
                return None
        check(200 <= response.status < 300, f"{route} failed with status {response.status}")
        if route == SNAPSHOT:
            return body
        return json.loads(body) if body else None
    finally:
        conn.close()


def wait_until(probe, process):
    for _ in range(300):
        check(process.poll() is None, "OpenBao exited during initialization")
        try:
            if probe():
                return
        except ConnectionError:
            pass
        time.sleep(0.1)
    raise RuntimeError("OpenBao did not reach expected state")


def unseal(port, process, init):
    first, second, _ = init["keys_base64"]
    partial = request(port, "sys/unseal", data={"key": first})
    check(partial["sealed"] and partial["progress"] == 1, "Quorum was not enforced")
    check(not request(port, "sys/unseal", data={"key": second})["sealed"], "Unseal failed")
    wait_until(lambda: request(port, "sys/health"), process)


def wait_for_kv(port, process, root):
    def ready():
        config = request(port, KV_CONFIG, root)
        if config is None:
            return False
        check("max_versions" in config["data"], "Expected a KV v2 configuration")
        return True

    wait_until(ready, process)


def mount_kv(port, process, root):
    request(port, "sys/mounts/secret", root, {"type": "kv", "options": {"version": "2"}})
    wait_for_kv(port, process, root)


@contextmanager
def server(work, env):
    data = work / "raft"
    data.mkdir(parents=True)
    with socket.socket() as first, socket.socket() as second:
        first.bind((LO, 0))
        second.bind((LO, 0))
        port, cluster = first.getsockname()[1], second.getsockname()[1]
    config = work / "server.json"
    config.write_text(json.dumps(settings(port, cluster, data)))
    with subprocess.Popen(["bao", "server", "-config", config], cwd=work, env=env,
                          stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL,
                          stderr=subprocess.DEVNULL) as process:
        try:
            wait_until(lambda: not request(port, "sys/init")["initialized"], process)
            init = request(port, "sys/init", data={"secret_shares": 3, "secret_threshold": 2})
            unseal(port, process, init)
            yield port, process, init
        finally:
            process.terminate()
            try:
                process.wait(timeout=10)
            except subprocess.TimeoutExpired:
                process.kill()
                process.wait()


def grant(port, root, policy, path):
    request(port, "sys/policies/acl/" + policy, root, {
        "policy": f'path "{path}" {{ capabilities = ["read"] }}',
    })
    return request(port, "auth/token/create", root, {
        "policies": [policy], "no_default_policy": True, "ttl": "5m",
    })["auth"]["client_token"]


def verify_clients(port, tokens, expected, env):
    for role, key in SERVICES.items():
        path = PREFIX + key
        other = next(name for name in SERVICES.values() if name != key)
        token = tokens[role]
        request(port, PREFIX + other, token, denied=True)
        request(port, path, token, {"data": {"value": "forbidden"}}, denied=True)
        request(port, SNAPSHOT, token, denied=True)
        check(request(port, path, token)["data"]["data"]["value"] == expected[key],
              "Wrong value at the authorized path")
        # Only a throwaway restricted reader is passed to this resolver.
        child = ('import hashlib, os, sys; key, other, digest = sys.argv[1:]; '
                 'sys.exit(other in os.environ or "BAO_TOKEN" in os.environ or '
                 'hashlib.sha256(os.environ[key].encode()).hexdigest() != digest)')
        proof = Path(env["HOME"]) / "reader"
        proof.write_text(token)
        result = subprocess.run(
            ["secretspec", "run", "--file", "secretspec.toml", "--provider",
             f"openbao://{LO}:{port}/secret?tls=false", "--profile", "production",
             "--scope", role, "--", sys.executable, "-I", "-B", "-c", child, key, other,
             hashlib.sha256(expected[key].encode()).hexdigest()],
            cwd=env["HOME"], env={**env, "BAO_TOKEN_PATH": str(proof)}, capture_output=True,
            stdin=subprocess.DEVNULL, timeout=20)
        proof.unlink()
        check(result.returncode == 0,
              f"SecretSpec scope {role} failed, status {result.returncode}")


def rehearse(work):
    env = {"HOME": str(work), "PATH": os.environ["PATH"], "TMPDIR": str(work)}
    (work / "secretspec.toml").write_bytes(FIXTURE.read_bytes())
    expected = {key: secrets.token_hex(32) for key in SERVICES.values()}
    with server(work / "source", env) as (port, process, original):
        root = original["root_token"]
        mount_kv(port, process, root)
        for key, value in expected.items():
            request(port, PREFIX + key, root, {"data": {"value": value}})
        tokens = {role: grant(port, root, role, PREFIX + key) for role, key in SERVICES.items()}
        verify_clients(port, tokens, expected, env)
        print("PASS Two scoped readers resolved only their own values and denied writes and snapshots")
        reader = grant(port, root, "snapshot", SNAPSHOT)
        for key in expected:
            request(port, PREFIX + key, reader, denied=True)
        snapshot = work / "fixture.snap"
        check(snapshot.write_bytes(request(port, SNAPSHOT, reader)) > 0, "Empty snapshot")
        print("PASS Snapshot reader cannot read application secrets")
    with server(work / "target", env) as (port, process, temporary):
        check(original["keys_base64"] != temporary["keys_base64"], "Unseal keys unexpectedly reused")
        request(port, SNAPSHOT + "-force", temporary["root_token"], snapshot.read_bytes())
        wait_until(lambda: request(port, "sys/seal-status")["sealed"], process)
        unseal(port, process, original)
        wait_for_kv(port, process, root)
        print("PASS Restored a fresh Raft node and required two original unseal shares")
        verify_clients(port, tokens, expected, env)
        print("PASS Restored service values match and remain isolated")


if __name__ == "__main__":
    os.umask(0o077)
    resource.setrlimit(resource.RLIMIT_CORE, (0, 0))
    check(os.geteuid() != 0, "Use an unprivileged test account")
    check({name for _, name in socket.if_nameindex()} == {"lo"}, "Isolate networking before this drill")
    if len(sys.argv) == 2:
        check(json.loads(Path(sys.argv[1]).read_bytes()) == settings(8200, 8201, "/var/lib/openbao/raft"),
              "Unexpected service settings")
    with tempfile.TemporaryDirectory() as directory:
        rehearse(Path(directory))
