"""Copy one successful application snapshot into an independent Drive repository."""

from contextlib import contextmanager
from datetime import datetime, timedelta, timezone
import fcntl
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile
from urllib.parse import urlencode
from urllib.request import HTTPRedirectHandler, Request, build_opener


STATE = Path("/var/lib/lucidity")
GITOPS = Path("/run/lock/lucidity-gitops.lock")
CONTRACT = Path("/etc/lucidity/backup.json")
COORDINATES = Path("/var/lib/lucidity-bootstrap/environment")
SOURCE_PASSWORD = Path("/run/lucidity/secrets/restic")
CREDENTIAL = Path("/etc/credstore.encrypted/lucidity-drive")
RESTORES = Path("/var/lib/lucidity-restore")
STAGE = "/srv/lucidity/.backup-stage"
TARGET = "rclone:secondary:lucidity-v1"
ID = re.compile("[a-f0-9]{64}")
FIELDS = ("folder_id", "client_id", "client_secret", "refresh_token", "password")


class Direct(HTTPRedirectHandler):
    def redirect_request(self, *args):
        raise ValueError


def authorize(fields):
    # A refresh-only rclone token can be parsed as a legacy empty token.
    # Exchange it in memory, then verify access before any repository writes.
    http = build_opener(Direct())
    params = {k: fields[k] for k in ("client_id", "client_secret", "refresh_token")}
    params["grant_type"] = "refresh_token"
    with http.open("https://oauth2.googleapis.com/token", urlencode(params).encode(), timeout=20) as res:
        grant = json.load(res)
    if (grant["scope"].split() != ["https://www.googleapis.com/auth/drive.file"]
            or grant["token_type"] != "Bearer" or not grant["access_token"]):
        raise ValueError
    url = ("https://www.googleapis.com/drive/v3/files/" + fields["folder_id"]
           + "?fields=id,mimeType,ownedByMe,shared,trashed,isAppAuthorized,capabilities(canAddChildren)")
    req = Request(url, headers={"Authorization": "Bearer " + grant["access_token"]})
    with http.open(req, timeout=20) as res:
        folder = json.load(res)
    if (folder["id"] != fields["folder_id"] or folder["mimeType"] != "application/vnd.google-apps.folder"
            or not folder["ownedByMe"] or folder["shared"] or folder["trashed"]
            or not folder["isAppAuthorized"] or not folder["capabilities"]["canAddChildren"]):
        raise ValueError
    expires = datetime.now(timezone.utc) + timedelta(seconds=grant["expires_in"])
    return dict(access_token=grant["access_token"], refresh_token=fields["refresh_token"],
                token_type="Bearer", expiry=expires.isoformat())


def configure(directory, fields):
    # No user-provided config, remote name, command, destination path or scope.
    for key, value in fields.items():
        if not re.fullmatch(r"[!-~]+", value) or value.startswith("{{resolve:"):
            raise ValueError
    if (not re.fullmatch(r"[A-Za-z0-9_-]{10,128}", fields["folder_id"])
            or not re.fullmatch(r"[a-zA-Z0-9-]+\.apps\.googleusercontent\.com", fields["client_id"])
            or len(fields["password"]) < 24):
        raise ValueError
    token = json.dumps(authorize(fields))
    (directory / "rclone.conf").write_text(
        "[secondary]\ntype = drive\nscope = drive.file\nskip_shortcuts = true\n"
        f"root_folder_id = {fields['folder_id']}\nclient_id = {fields['client_id']}\n"
        f"client_secret = {fields['client_secret']}\ntoken = {token}\n")
    (directory / "password").write_text(fields["password"])


def resolve(directory):
    # A failed secondary credential must never affect application startup.
    # systemd decrypts for the unit. Manual recovery uses the same bound file.
    runtime = os.environ.get("CREDENTIALS_DIRECTORY")
    if runtime:
        raw = (Path(runtime) / "lucidity-drive").read_bytes()
    else:
        raw = subprocess.run(
            ["systemd-creds", "decrypt", "--refuse-null", "--name=lucidity-drive", CREDENTIAL, "-"],
            stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
            env={"PATH": os.environ["PATH"]}, check=True, timeout=15).stdout
    bundle = json.loads(raw)
    if set(bundle) != set(FIELDS):
        raise ValueError
    configure(directory, bundle)


@contextmanager
def exclusive():
    # Check deployment status once. Keep only the backup lock across I/O.
    with GITOPS.open("a") as gitops, (STATE / "backup.lock").open("a") as backup:
        fcntl.flock(gitops, fcntl.LOCK_SH | fcntl.LOCK_NB)
        fcntl.flock(backup, fcntl.LOCK_EX | fcntl.LOCK_NB)
        fcntl.flock(gitops, fcntl.LOCK_UN)
        yield


def primary():
    names = re.findall(r"^LUCIDITY_BACKUP_BUCKET=(.+)$", COORDINATES.read_text(), re.M)
    if len(names) != 1 or not re.fullmatch(r"lucidity-production-restic-[0-9]{12}-us-east-2", names[0]):
        raise ValueError
    return f"s3:s3.us-east-2.amazonaws.com/{names[0]}/lucidity"


def validate(snapshot):
    # Restic ignores --host and --tag for explicit IDs.
    if (not ID.fullmatch(snapshot["id"]) or snapshot["hostname"] != "lucidity"
            or snapshot["tags"] != ["application"] or snapshot["paths"] != [STAGE]):
        raise ValueError
    when = datetime.fromisoformat(snapshot["time"])
    if not when.tzinfo:
        raise ValueError
    return when.astimezone(timezone.utc)


def restore_path(target):
    path = Path(target)
    if (path.parent != RESTORES or not re.fullmatch("[A-Za-z0-9][A-Za-z0-9_-]*", path.name)
            or RESTORES.is_symlink()):
        raise ValueError
    RESTORES.mkdir(mode=0o700, exist_ok=True)
    path.mkdir(mode=0o700)
    return path


def execute(directory, action, *args):
    env = dict(PATH=os.environ["PATH"], HOME=str(directory), AWS_DEFAULT_REGION="us-east-2",
               RCLONE_CONFIG=str(directory / "rclone.conf"))
    password = directory / "password"

    def run(*command, read=False):
        result = subprocess.run(command, env=env, check=True, stdin=subprocess.DEVNULL,
                                stdout=subprocess.PIPE if read else subprocess.DEVNULL,
                                stderr=subprocess.DEVNULL)
        if read:
            return json.loads(result.stdout)

    dest = ["restic", "--no-cache", "-r", TARGET, "-p", password]
    listing = run("rclone", "lsjson", "secondary:", "--max-depth", "1", read=True)
    if action in {"init", "run"} and password.read_bytes() == SOURCE_PASSWORD.read_bytes().rstrip(b"\r\n"):
        raise ValueError
    if action == "init":
        if listing != []:
            raise ValueError
        run(*dest, "init")
        return
    if len(listing) != 1 or listing[0]["Name"] != "lucidity-v1" or listing[0]["IsDir"] is not True:
        raise ValueError

    def snapshots():
        items = run(*dest, "snapshots", "--json", read=True)
        for item in items:
            validate(item)
            if not ID.fullmatch(item["original"]):
                raise ValueError
        return sorted(items, key=validate)

    items = snapshots()
    if action == "run":
        source = primary()
        sid = (STATE / "last-backup").read_text().strip()
        if not ID.fullmatch(sid):
            raise ValueError
        snapshot, = run("restic", "--no-cache", "-r", source, "-p", SOURCE_PASSWORD,
                        "--no-lock", "snapshots", "--json", sid, read=True)
        when = validate(snapshot)
        now = datetime.now(timezone.utc)
        if snapshot["id"] != sid or when.date() != now.date() or when > now:
            raise ValueError
        # With Restic 0.19 --no-lock keeps the source read-only. The
        # destination still takes its own writer lock. No forget or prune.
        if not any(item["original"] == sid for item in items):
            run(*dest, "copy", "--no-lock", "--from-repo", source,
                "--from-password-file", SOURCE_PASSWORD, sid)
            items = snapshots()
        if not any(item["original"] == sid and item["tree"] == snapshot["tree"] for item in items):
            raise ValueError
        run(*dest, "check", f"--read-data-subset={now.toordinal() % 30 + 1}/30")
        (STATE / "last-drive-backup").touch()
    elif not items:
        raise ValueError
    elif action == "snapshots":
        for item in items:
            print(item["id"], validate(item).isoformat())
    elif action in {"check", "check-full"}:
        run(*dest, "check", "--read-data" if action == "check-full" else "--read-data-subset=5%")
    elif action == "restore":
        sid, target = args
        if sid == "latest":
            sid = items[-1]["id"]
        if not any(item["id"] == sid for item in items):
            raise ValueError
        run(*dest, "restore", sid, "--target", restore_path(target), "--verify")
    else:
        raise ValueError


def main(args):
    if os.geteuid() != 0:
        sys.exit("Run as root")
    os.umask(0o077)
    if not ((len(args) == 1 and args[0] in {"init", "run", "snapshots", "check", "check-full"})
            or (len(args) == 3 and args[0] == "restore")):
        sys.exit("Usage: lucidity-drive-backup init | run | snapshots | check | check-full | restore SNAPSHOT NEW_DIRECTORY")
    contract = json.loads(CONTRACT.read_text())
    if contract["environment"] != "production" or contract.get("drive_backup_enabled") is not True:
        sys.exit("Drive backup disabled")
    with exclusive(), tempfile.TemporaryDirectory(dir=os.environ.get("RUNTIME_DIRECTORY", "/run")) as tmp:
        directory = Path(tmp)
        resolve(directory)
        execute(directory, *args)
    print("Drive backup operation completed")


if __name__ == "__main__":
    try:
        main(sys.argv[1:])
    except BlockingIOError:
        sys.exit("Drive backup deferred. Deployment, backup or restore in progress.")
    except Exception:
        sys.exit("Drive backup failed. Check the approved folder, credentials, snapshot and repository.")
