#!/usr/bin/env python3
"""Publish and reconcile an approved, signed Lucidity NixOS generation."""

import argparse
import base64
import fcntl
import hashlib
import json
import os
from pathlib import Path
import re
import stat
import subprocess
import sys
import tempfile
import time

REGION = "us-east-2"
CHANNEL = "channels/production.json"
ALGORITHM = "RSASSA_PSS_SHA_256"
CACHE = "https://lucidity.cachix.org"
CACHE_KEY = "lucidity.cachix.org-1:EiVuaCjci+zOjSGxHE3nOXVNPVCfXfwfCFzba1vnirA="
DATA = Path("/srv/lucidity")
STATE = DATA / ".gitops/state.json"
LOCK = Path("/run/lock/lucidity-gitops.lock")
CANDIDATE_ROOT = Path("/run/lucidity-gitops-candidate")
COORDINATES = Path("/var/lib/lucidity-bootstrap/environment")
COORDINATE_NAMES = ("AWS_REGION", "LUCIDITY_RELEASE_BUCKET", "LUCIDITY_RELEASE_KEY",
                    "LUCIDITY_BACKUP_BUCKET", "LUCIDITY_DATA_VOLUME")
PROFILE = Path("/nix/var/nix/profiles/system")
CURRENT = Path("/run/current-system")
EFI = Path("/sys/firmware/efi")
ROOTS = Path("/nix/var/nix/gcroots/lucidity")
CANDIDATE_FIELDS = {"revision", "toplevel", "images"}
SIGNED_FIELDS = CANDIDATE_FIELDS | {"channel", "schema", "sequence", "maintenance"}


def require(condition, reason):
    if not condition:
        raise ValueError(reason)


def run(*argv, timeout=60):
    result = subprocess.run(argv, check=True, timeout=timeout, text=True, stdout=subprocess.PIPE)
    return result.stdout.strip()


def aws(*args):
    data = run("aws", "--region", REGION, "--no-cli-pager", "--output", "json", *args)
    return json.loads(data or "{}")


def encode(data):
    return json.dumps(data, sort_keys=True, separators=(",", ":"), allow_nan=False).encode()


def atomic_write(path, data):
    path.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    with tempfile.NamedTemporaryFile(dir=path.parent, delete=False) as file:
        file.write(data)
        file.flush()
        os.fsync(file.fileno())
    os.replace(file.name, path)
    fd = os.open(path.parent, os.O_DIRECTORY)
    try:
        os.fsync(fd)
    finally:
        os.close(fd)


def validate(manifest, *, signed):
    fields = SIGNED_FIELDS if signed else CANDIDATE_FIELDS
    require(isinstance(manifest, dict) and manifest.keys() == fields, "invalid release fields")
    require(re.fullmatch("[0-9a-f]{40}", manifest["revision"]), "invalid Git revision")
    require(re.fullmatch(r"/nix/store/[0-9a-df-np-sv-z]{32}-nixos-system-lucidity-"
                         r"\d{2}\.\d{2}[\w.+-]*", manifest["toplevel"], re.ASCII)
            and not manifest["toplevel"].endswith(".drv"), "invalid system store path")
    images = manifest["images"]
    require(isinstance(images, dict), "images must be an object")
    for name, image in images.items():
        require(re.fullmatch("[a-z0-9-]+", name)
                and re.fullmatch(r"[a-z0-9./:_-]+@sha256:[0-9a-f]{64}", image),
                "expected digest-pinned image")
    if signed:
        require(type(manifest["sequence"]) is int and manifest["sequence"] > 0,
                "invalid release sequence")
        require(type(manifest["maintenance"]) is bool, "invalid maintenance approval")
        require(manifest["channel"] == "lucidity/production" and
                type(manifest["schema"]) is int and manifest["schema"] == 1,
                "wrong release channel or schema")


def kms(manifest, signature=None):
    """Bind the canonical manifest to the locally configured asymmetric KMS key."""
    key = os.environ["LUCIDITY_RELEASE_KEY"]
    with tempfile.TemporaryDirectory() as directory:
        digest = Path(directory, "sha256")
        digest.write_bytes(hashlib.sha256(encode(manifest)).digest())
        args = ["--key-id", key, "--message", f"fileb://{digest}", "--message-type", "DIGEST",
                "--signing-algorithm", ALGORITHM]
        if signature is None:
            response = aws("kms", "sign", *args)
        else:
            blob = Path(directory, "signature")
            blob.write_bytes(base64.b64decode(signature, validate=True))
            response = aws("kms", "verify", *args, "--signature", f"fileb://{blob}")
            require(response["SignatureValid"] is True, "release signature did not verify")
        require(response["KeyId"] == key and response["SigningAlgorithm"] == ALGORITHM,
                "unexpected KMS signing identity")
        return response.get("Signature")


def channel():
    with tempfile.TemporaryDirectory() as directory:
        path = Path(directory, "release.json")
        response = aws("s3api", "get-object", "--bucket", os.environ["LUCIDITY_RELEASE_BUCKET"],
                       "--key", CHANNEL, "--range", "bytes=0-65535", path)
        envelope = json.loads(path.read_bytes())
        require(envelope.keys() == {"manifest", "signature"} and
                isinstance(envelope["signature"], str), "invalid release envelope")
        manifest = envelope["manifest"]
        validate(manifest, signed=True)
        kms(manifest, envelope["signature"])
        return manifest, response["ETag"]


def publish(args):
    candidate = json.loads(args.artifact.read_bytes())
    validate(candidate, signed=False)
    require(candidate["revision"] == args.revision, "artifact revision mismatch")
    manifest = dict(candidate, schema=1, channel="lucidity/production",
                    sequence=args.sequence, maintenance=args.maintenance)
    validate(manifest, signed=True)
    bucket = os.environ["LUCIDITY_RELEASE_BUCKET"]
    listing = aws("s3api", "list-objects-v2", "--bucket", bucket, "--prefix", CHANNEL,
                  "--no-paginate")
    condition = ["--if-none-match", "*"]
    if listing["KeyCount"]:
        previous, etag = channel()
        require(args.sequence > previous["sequence"], "promotion replay or stale sequence")
        require(args.maintenance or previous["images"] == manifest["images"],
                "image changes require a maintenance approval")
        condition = ["--if-match", etag]
    signature = kms(manifest)
    require(signature, "missing KMS signature")
    kms(manifest, signature)
    with tempfile.TemporaryDirectory() as directory:
        path = Path(directory, "release.json")
        path.write_bytes(encode({"manifest": manifest, "signature": signature}))
        require(path.stat().st_size <= 65536, "release exceeds channel limit")
        args_common = ["s3api", "put-object", "--bucket", bucket,
                       "--content-type", "application/json", "--body", path]
        aws(*args_common, "--key", f"releases/{args.sequence}.json", "--if-none-match", "*")
        aws(*args_common, "--key", CHANNEL, *condition)
    print(f"Promoted {args.revision} at sequence {args.sequence}")


def bootstrap():
    """SSM supplies trusted coordinates and the exact EBS volume ID from OpenTofu."""
    values = {name: os.environ[name] for name in COORDINATE_NAMES}
    require(all(re.fullmatch("[a-zA-Z0-9:._/-]+", value) for value in values.values()),
            "invalid bootstrap coordinates")
    volume = values["LUCIDITY_DATA_VOLUME"]
    require(values["AWS_REGION"] == REGION and re.fullmatch("vol-[0-9a-f]{17}", volume),
            "invalid EC2 region or data volume ID")
    require(re.fullmatch(r"arn:aws:kms:us-east-2:\d{12}:key/[a-f0-9-]{36}",
                         values["LUCIDITY_RELEASE_KEY"]), "expected KMS key ARN")
    content = "".join(f"{k}={v}\n" for k, v in values.items()).encode()
    require(not COORDINATES.exists() or COORDINATES.read_bytes() == content,
            "refusing to change established bootstrap coordinates")
    channel()  # Verify trust before touching a blank volume.
    ensure_data(initialize=True)
    atomic_write(COORDINATES, content)


def ensure_data(*, initialize=False, remount=False):
    """Bind the deployment journal to the specific Nitro volume on every run."""
    serial = os.environ["LUCIDITY_DATA_VOLUME"].replace("-", "")
    require(re.fullmatch("vol[0-9a-f]{17}", serial), "invalid volume serial")
    disk = Path("/dev/disk/by-id/nvme-Amazon_Elastic_Block_Store_" + serial)
    require(stat.S_ISBLK(disk.stat().st_mode), "data device must be a block device")
    require(run("lsblk", "-dn", "-o", "SERIAL", disk).replace("-", "") == serial,
            "unexpected data disk serial")
    if not DATA.is_mount():
        require(initialize or remount, "refusing to operate without the data volume")
        if not DATA.parent.exists():
            DATA.parent.mkdir()
            DATA.parent.chmod(0o755)
        DATA.mkdir(mode=0o755, exist_ok=True)
        require(not DATA.is_symlink() and not any(DATA.iterdir()), "mount point is not empty")
        require(run("lsblk", "--noheadings", "--output", "TYPE", disk) == "disk" and
                not run("lsblk", "--noheadings", "--output", "MOUNTPOINTS", disk),
                "expected an unmounted, whole data volume")
        if not run("wipefs", "--noheadings", "--output", "TYPE", disk):
            require(initialize and not COORDINATES.exists(),
                    "refusing to format a previously initialized device")
            run("mkfs.ext4", "-L", "LUCIDITY_DATA", disk, timeout=300)
            run("udevadm", "settle", "--timeout=30")
        require(run("blkid", "-p", "-s", "TYPE", "-o", "value", disk) == "ext4" and
                run("blkid", "-p", "-s", "LABEL", "-o", "value", disk) == "LUCIDITY_DATA",
                "unexpected data filesystem")
        run("mount", "-o", "nodev,nosuid,noatime", disk, DATA)
    require(Path(run("findmnt", "-n", "-o", "SOURCE", "--mountpoint", DATA)).samefile(disk),
            "unexpected mounted data volume")


def realize(manifest):
    target = Path(manifest["toplevel"])
    run("nix-store", "--realise", target, "--add-root", CANDIDATE_ROOT,
        "--option", "require-sigs", "true",
        "--option", "extra-substituters", CACHE, "--option", "extra-trusted-public-keys",
        CACHE_KEY, timeout=1200)
    # --realise can reuse an existing local path. Require Lucidity's signature
    # on the host output itself even in that case, including on local rollback.
    run("nix", "store", "verify", "--sigs-needed", "1",
        "--option", "trusted-public-keys", CACHE_KEY, target)
    require((target / "system").read_text().strip() == "x86_64-linux",
            "closure has the wrong system architecture")
    firmware = "uefi" if EFI.is_dir() else "legacy-bios"
    require((target / "etc/lucidity/firmware-mode").read_text().strip() == firmware,
            "closure firmware differs from the running instance")
    require(json.loads((target / "etc/lucidity/images.json").read_bytes()) == manifest["images"],
            "release does not describe the closure's pinned images")
    return target


def activate(path, action):
    run(path / "bin/switch-to-configuration", action, timeout=120)


def profile(path):
    run("nix-env", "--profile", PROFILE, "--set", path)


def healthy(target, images, deadline):
    require(CURRENT.resolve() == target, "running system differs from release")
    for attempt in range(12):
        require(time.monotonic() < deadline, "health window expired")
        try:
            for unit in ("amazon-ssm-agent", "nginx"):
                run("systemctl", "is-active", "--quiet", unit, timeout=5)
            run("/etc/lucidity/health", timeout=25)
            for name, image in images.items():
                live = run("/run/current-system/sw/bin/podman", "container", "inspect",
                           "--format", "{{.ImageName}}", name, timeout=5)
                require(live == image, f"{name} is running a different image")
            return
        except (subprocess.SubprocessError, OSError):
            if attempt == 11:
                raise
            time.sleep(5)


def protect(paths):
    ROOTS.mkdir(mode=0o755, parents=True, exist_ok=True)
    for index in range(3):
        root = ROOTS / str(index)
        if index < len(paths):
            temp = root.with_suffix(".new")
            temp.unlink(missing_ok=True)
            temp.symlink_to(paths[index]["toplevel"])
            os.replace(temp, root)
        else:
            root.unlink(missing_ok=True)


def save(state):
    ensure_data()
    atomic_write(STATE, encode(state))


def recover(state):
    pending = state.get("pending")
    if not pending:
        return
    previous = Path(pending["previous"])
    validate(pending["candidate"], signed=True)
    check_image_transition(previous, pending["candidate"], pending["maintenance"])
    print(f"Reverting failed activation to {previous}", flush=True)
    profile(previous)
    try:
        activate(previous, "switch")
    finally:
        # Restoring the vendor fstab removes the Lucidity mount. Never put the
        # rollback journal in an empty directory on the disposable root disk.
        ensure_data(remount=True)
    state["quarantined"] = pending["candidate"]
    del state["pending"]
    save(state)


def check_image_transition(previous, manifest, maintenance):
    # Check the actual fallback closure too, including during crash recovery.
    images = previous / "etc/lucidity/images.json"
    if not maintenance and images.exists():
        require(json.loads(images.read_bytes()) == manifest["images"],
                "confirm data compatibility before changing the running images")


def deploy(state, manifest, *, rollback=False, maintenance=False, first_boot=False):
    validate(manifest, signed=True)
    previous = CURRENT.resolve(strict=True)
    check_image_transition(previous, manifest, maintenance)
    if state["history"] and not maintenance:
        require(state["history"][0]["images"] == manifest["images"],
                "stateful image changes require a maintenance approval")
    target = realize(manifest)
    vendor_boot = first_boot and not (previous / "etc/lucidity/images.json").exists()
    if state["history"] and not maintenance and not vendor_boot:
        for path in ("kernel", "initrd"):
            require((previous / path).resolve() == (target / path).resolve(),
                    "boot changes require a maintenance approval")
    token = os.urandom(12).hex()
    timer = "lucidity-rollback-" + token
    run("systemd-run", "--quiet", "--unit=" + timer, "--on-active=8m",
        "--timer-property=AccuracySec=1s", "--setenv=PATH=" + os.environ["PATH"],
        sys.executable, "-I", Path(__file__).resolve(), "guard", token)
    staged = dict(state, floor=max(state["floor"], manifest["sequence"]),
                  pending={"previous": str(previous), "candidate": manifest, "token": token,
                           "maintenance": maintenance})
    save(staged)
    try:
        deadline = time.monotonic() + 240
        activate(target, "test")
        healthy(target, manifest["images"], deadline)
        profile(target)
        activate(target, "boot")
        history = [manifest] + [item for item in state["history"]
                                if item["toplevel"] != manifest["toplevel"]]
        if rollback:
            history = state["history"][1:]
        protect(history[:3])
        save({"floor": staged["floor"], "history": history[:3],
              "quarantined": state["history"][0] if rollback else None})
    except Exception:
        recover(staged)
        raise
    run("systemctl", "stop", timer + ".timer")
    print(f"Activated {manifest['revision']} at sequence {manifest['sequence']}")


def reconcile(state, *, first_boot=False):
    manifest, _ = channel()
    require(manifest["sequence"] >= state["floor"], "stale release")
    if manifest["sequence"] == state["floor"]:
        require(state["history"] and manifest == state["history"][0],
                "quarantined or conflicting release, publish a fresh approval")
        if str(CURRENT.resolve()) == manifest["toplevel"]:
            return
        require(first_boot, "running generation drift, investigate before reactivation")
    deploy(state, manifest, first_boot=first_boot, maintenance=manifest["maintenance"])


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(dest="command", required=True)
    promotion = commands.add_parser("publish")
    promotion.add_argument("artifact", type=Path)
    promotion.add_argument("revision")
    promotion.add_argument("sequence", type=int)
    promotion.add_argument("--maintenance", action="store_true")
    commands.add_parser("guard").add_argument("token")
    commands.add_parser("rollback").add_argument("--maintenance", action="store_true")
    for name in ("status", "bootstrap", "reconcile"):
        commands.add_parser(name)
    args = parser.parse_args()
    if args.command == "publish":
        publish(args)
        return
    # A lock on the data filesystem itself would prevent a vendor rollback
    # from unmounting it. Restic uses the same host-local lock.
    with LOCK.open("a") as lock:
        if args.command == "reconcile":
            try:
                fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
            except BlockingIOError:
                print("Deployment or backup in progress. Deferring reconciliation.")
                return
        elif args.command != "status":
            fcntl.flock(lock, fcntl.LOCK_EX)
        if args.command == "bootstrap":
            bootstrap()
        else:
            values = dict(line.split("=", 1) for line in COORDINATES.read_text().splitlines())
            require(values.keys() == set(COORDINATE_NAMES), "invalid bootstrap coordinates")
            os.environ.update(values)
            ensure_data(remount=args.command == "guard")
        require(STATE.exists() or args.command == "bootstrap", "bootstrap state missing")
        state = json.loads(STATE.read_bytes()) if STATE.exists() else {"floor": 0, "history": []}
        if args.command == "status":
            print(json.dumps(state, indent=2))
        elif args.command == "guard":
            if state.get("pending", {}).get("token") == args.token:
                recover(state)
        elif state.get("pending"):
            recover(state)
            raise ValueError("interrupted deployment rolled back, inspect status")
        elif args.command == "rollback":
            require(len(state["history"]) > 1, "no previous healthy generation")
            deploy(state, state["history"][1], rollback=True, maintenance=args.maintenance)
        else:
            reconcile(state, first_boot=args.command == "bootstrap")
        if args.command != "status":
            CANDIDATE_ROOT.unlink(missing_ok=True)


if __name__ == "__main__":
    try:
        main()
    except (OSError, ValueError, KeyError, TypeError, subprocess.SubprocessError) as exc:
        sys.exit(f"lucidity-gitops: {exc}")
