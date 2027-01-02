"""Authenticated loopback Alertmanager webhook for a single private Matrix room."""

from contextlib import closing
import hmac
from http.client import HTTPConnection
from http.server import BaseHTTPRequestHandler, HTTPServer
import json
import os
from pathlib import Path
import re
import sys
from urllib.parse import quote
import uuid


LISTEN = ("127.0.0.1", 9386)
MATRIX_PUBLIC = Path("/run/lucidity-matrix-v22/public")
SENDER = "@lucidity-alerts:heartlandta.org"
OWNER = "@dale:heartlandta.org"
NAMES = {
    "Heartbeat", "TargetDown", "UnitFailed", "LowMemory", "LowDisk", "HighCPU",
    "Expiry", "ApplicationUnhealthy", "BackupOverdue", "DeploymentDrift", "TestAlert",
    "BackupStagingLowDisk", "BackupProjectionUnavailable", "TestBackupStagingLowDisk",
}
STATUSES = {"firing", "resolved"}
LIMIT = 256 * 1024


def notice(name, status):
    # Never interpolate arbitrary labels, annotations, hostnames or links.
    if name not in NAMES or status not in STATUSES:
        raise ValueError
    if name == "Heartbeat" and status == "firing":
        return "Lucidity daily heartbeat received. This confirms the notification path only."
    if name in {"BackupStagingLowDisk", "TestBackupStagingLowDisk"}:
        prefix = "TEST · Simulated disk space · " if name == "TestBackupStagingLowDisk" else ""
        if status == "firing":
            return (prefix + "Lucidity WARNING · Backup staging would leave less than 20% free "
                    "on the data disk. Check Matrix media growth and revisit Cloudflare R2.")
        return prefix + "Lucidity RESOLVED · The backup staging warning for less than 20% free has cleared."
    if name == "BackupProjectionUnavailable":
        if status == "firing":
            return "Lucidity WARNING · Backup disk projection missing or stale. Check lucidity-backup-capacity."
        return "Lucidity RESOLVED · Backup disk projections are available again."
    return f"Lucidity {status.upper()} · {name}"


class Matrix:
    def __init__(self, token, room_id):
        if not re.fullmatch(r"[!-~]+", token) or not re.fullmatch(
                r"![A-Za-z0-9_+/-]+(:heartlandta\.org)?", room_id):
            raise ValueError
        self.token = token
        self.room = "/rooms/" + quote(room_id, safe="")

    def request(self, path, payload=None):
        # Direct loopback only. Never follow redirects or use proxy settings.
        headers = {"Authorization": "Bearer " + self.token}
        body = None
        if payload is not None:
            headers["Content-Type"] = "application/json"
            body = json.dumps(payload).encode()
        with closing(HTTPConnection("127.0.0.1", 8008, timeout=5)) as connection:
            connection.request("GET" if body is None else "PUT",
                               "/_matrix/client/v3" + path, body, headers)
            response = connection.getresponse()
            if response.status != 200:
                raise ValueError
            data = response.read(LIMIT + 1)
            if len(data) > LIMIT:
                raise ValueError
            return json.loads(data)

    def verify(self):
        if self.request("/account/whoami")["user_id"] != SENDER:
            raise ValueError
        state = self.request(self.room + "/state")
        settings = {e["type"]: e["content"] for e in state if e["state_key"] == ""}
        members = {e["state_key"]: e["content"]["membership"] for e in state
                   if e["type"] == "m.room.member" and e["content"]["membership"] in {"join", "invite"}}
        if (settings["m.room.create"].get("m.federate") is not False
                or settings["m.room.join_rules"]["join_rule"] != "invite"
                or "m.room.encryption" in settings
                or members != {SENDER: "join", OWNER: "join"}):
            raise ValueError

    def send(self, name, status):
        message = notice(name, status)
        self.verify()
        # Each repeat, including tomorrow's heartbeat, is a new notification.
        result = self.request(self.room + "/send/m.room.message/" + uuid.uuid4().hex,
                              {"msgtype": "m.notice", "body": message, "m.mentions": {}})
        if not result["event_id"].startswith("$"):
            raise ValueError


class Hook(BaseHTTPRequestHandler):
    timeout = 5

    def log_message(self, *_):
        pass  # The default logger echoes request data.

    def do_POST(self):
        if self.path != "/hook" or not hmac.compare_digest(
                self.headers.get("Authorization", "").encode("latin1"), self.server.bearer):
            self.send_error(403)
            return
        try:
            size = int(self.headers["Content-Length"])
            if (self.headers.get_content_type() != "application/json"
                    or "Transfer-Encoding" in self.headers or not 0 < size <= LIMIT):
                raise ValueError
            payload = json.loads(self.rfile.read(size))
            name, status = payload["groupLabels"]["alertname"], payload["status"]
            if payload["version"] != "4" or name not in NAMES or status not in STATUSES:
                raise ValueError
        except (KeyError, TypeError, ValueError, RecursionError):
            self.send_error(400)
            return
        if not MATRIX_PUBLIC.is_file():
            # Keep the webhook available for health checks. Alertmanager retries.
            self.send_error(503)
            return
        try:
            self.server.matrix.send(name, status)
        except Exception:
            # Alertmanager retries 5xx. Never log exception text or response bodies.
            print("Matrix alert destination verification or delivery failed.", file=sys.stderr)
            self.send_error(503)
            return
        self.send_response(204)
        self.end_headers()


class Relay(HTTPServer):
    def handle_error(self, *_):
        print("Matrix alert request failed.", file=sys.stderr)


def main():
    directory = Path(os.environ["CREDENTIALS_DIRECTORY"])
    matrix = Matrix((directory / "token").read_text(), (directory / "room").read_text())
    key = (directory / "hook").read_bytes().strip()
    if not re.fullmatch(b"[0-9a-f]{64}", key):
        raise ValueError
    with Relay(LISTEN, Hook) as server:
        server.matrix = matrix
        server.bearer = b"Bearer " + key
        server.serve_forever()


if __name__ == "__main__":
    try:
        main()
    except Exception:
        sys.exit("Matrix alert relay startup failed. Check runtime credentials and listener.")
