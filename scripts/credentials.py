"""Resolve each reference in a separate exec. The parent only sees metadata."""

import json
import os
from pathlib import Path
import re
import secrets
import shutil
import subprocess
import sys
import tempfile
import time


ROOT = Path("/run/lucidity/secrets")
PROVIDER_TOKEN = Path("/run/lucidity-provider/token")
TEST_KEYS = Path("/var/lib/lucidity/test-keys")


def test_bridge_registration():
    """Private, non-production appservice registration for the offline VM."""
    server = "test.heartlandta.org"
    return json.dumps({
        "id": "ooye", "sender_localpart": "_ooye_bot",
        "as_token": secrets.token_hex(32), "hs_token": secrets.token_hex(32),
        "receive_ephemeral": True, "rate_limited": False, "protocols": ["discord"],
        "url": "http://10.89.2.1:6693", "socket": 6693,
        "namespaces": {key: [{"exclusive": True, "regex": f"^{prefix}_ooye_.*:{re.escape(server)}$"}]
                       for key, prefix in [("users", "@"), ("aliases", "#")]},
        "ooye": {
            "server_name": server, "namespace_prefix": "_ooye_",
            "bridge_origin": "https://test-bridge.heartlandta.org",
            "server_origin": "http://127.0.0.1:8008",
            "discord_token": "MTIzNDU2Nzg5MDEyMzQ1Njc4.test.offline",
            "discord_client_secret": secrets.token_hex(32), "web_password": secrets.token_hex(32),
            "invite": [], "max_file_size": 5000000, "receive_presences": False,
            "content_length_workaround": False, "include_user_id_in_mxid": False,
        },
    })


def write_one(directory, name, spec, value):
    if not value or value.startswith("{{resolve:"):
        raise ValueError("unresolved credential")
    if name == "alertmanager-ntfy":
        import bcrypt
        token = value.strip()
        if not re.fullmatch(r"tk_[A-Za-z0-9]{29}", token):
            raise ValueError("invalid monitoring credential")
        # An ephemeral, discarded password makes the publisher token-only.
        hashed = bcrypt.hashpw(secrets.token_bytes(32), bcrypt.gensalt()).decode()
        write_one(directory, "ntfy-publisher", spec,
                  f"NTFY_AUTH_USERS='publisher:{hashed}:user'\n"
                  "NTFY_AUTH_ACCESS='publisher:lucidity-alerts:write-only'\n"
                  f"NTFY_AUTH_TOKENS='publisher:{token}:alerts'\n")
        value = json.dumps({"ntfy": {"auth": {"token": token}}})
    with tempfile.NamedTemporaryFile(dir=directory, mode="w", delete=False) as out:
        out.write(value)
        out.flush()
        os.fchmod(out.fileno(), int(spec["mode"], 8))
        shutil.chown(out.name, user=spec["owner"], group=spec["group"])
    os.replace(out.name, directory / name)


def main():
    environment, metadata = sys.argv[1:3]
    values = json.loads(Path(metadata).read_text())
    root = ROOT
    for name, spec in values.items():
        if (environment not in {"production", "test"} or not re.fullmatch(r"[a-z][a-z0-9-]+", name)
                or name == "ntfy-publisher"
                or not re.fullmatch(r"lucidity/" + environment + r"/[a-z0-9-]+", spec["secretId"])
                or not re.fullmatch(r"[a-zA-Z0-9_-]+", spec["key"])):
            raise ValueError("invalid credential metadata")
    if len(sys.argv) == 4:
        name = sys.argv[3]
        os.environ.pop("AWS_TOKEN", None)
        write_one(root, name, values[name], os.environ.pop("LUCIDITY_VALUE"))
        return
    for name, spec in values.items():
        if environment == "test":
            # Reuse synthetic keys across reboots of the local test disk.
            keydir = TEST_KEYS
            keydir.mkdir(mode=0o700, exist_ok=True)
            path = keydir / name
            if not path.exists():
                if name == "ooye-registration":
                    path.write_text(test_bridge_registration())
                elif name == "ooye-policy":
                    path.write_text(json.dumps({
                        "guild_id": "100000000000000001", "space_id": "!space:test.heartlandta.org",
                        "channels": {}, "rooms": {},
                    }))
                else:
                    path.write_text("tk_" + secrets.token_hex(15)[:29] if name == "alertmanager-ntfy" else secrets.token_hex(32))
            write_one(root, name, spec, path.read_text())
            continue
        reference = "{{resolve:secretsmanager:" + spec["secretId"] + ":SecretString:" + spec["key"] + "}}"
        token = PROVIDER_TOKEN.read_text().strip()
        if not token:
            raise ValueError("missing provider token")
        for attempt in range(4):
            result = subprocess.run(
                ["asm-exec", "--", sys.executable, __file__, environment, metadata, name],
                env={**os.environ, "LUCIDITY_VALUE": reference, "AWS_TOKEN": token},
                stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=60,
            )
            if result.returncode == 0:
                break
            time.sleep(2 ** attempt)
        else:
            raise RuntimeError("provider unavailable")


if __name__ == "__main__":
    try:
        main()
    except Exception:
        sys.exit("Runtime credentials unavailable. Check reference metadata and IAM grants.")
