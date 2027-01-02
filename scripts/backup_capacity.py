"""Estimate the next local backup copy without opening media or stopping writers."""

import fcntl
import json
import os
from pathlib import Path
import re
import subprocess
import tempfile
import time


def allocated(path):
    # backup.sh calls cp -a separately for each source. Count hard links once
    # within each tree and resolve only the top-level path (ntfy and images).
    result = subprocess.run(
        ["du", "-s", "-B1", "--", str(path.resolve(strict=True))],
        check=True, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
    )
    return int(result.stdout.split(b"\t", 1)[0])


def measure(contract, mount, images, lock=None):
    sources = contract["sources"]
    # A future pg_dumpall needs its own estimate. Refuse to silently omit it.
    if not sources or contract["postgres"] is not False:
        raise ValueError
    staging = allocated(images)
    for source in sources:
        path = Path(source["statePath"])
        if not path.is_dir():
            raise ValueError
        staging += allocated(path)

    # A backup could have started during du. Take the free-space snapshot
    # under the same outer lock as backup.sh, never its fail-fast inner lock.
    if lock is not None:
        fcntl.flock(lock, fcntl.LOCK_SH | fcntl.LOCK_NB)
    fs = os.statvfs(mount)
    available = fs.f_bavail * fs.f_frsize
    size = fs.f_blocks * fs.f_frsize
    if size <= 0:
        raise ValueError
    return {
        "size_bytes": size,
        "available_bytes": available,
        "staging_bytes": staging,
        "projected_free_bytes": available - staging,
    }


def collect(contract_path, mount, images, lock_path, output):
    try:
        with os.fdopen(os.open(lock_path, os.O_RDONLY | os.O_CREAT | os.O_NOFOLLOW, 0o600)) as lock:
            fcntl.flock(lock, fcntl.LOCK_SH | fcntl.LOCK_NB)
            if not os.path.ismount(mount):
                raise ValueError
            contract = json.loads(contract_path.read_text())
            if contract["environment"] != "production":
                raise ValueError
            for source in contract["sources"]:
                path = Path(source["statePath"])
                if path == Path("/var/lib/ntfy-sh"):
                    if path.resolve(strict=True) not in {path, Path("/var/lib/private/ntfy-sh")}:
                        raise ValueError
                elif path.parent != mount or not re.fullmatch("[a-z0-9-]+", path.name) or path.is_symlink():
                    raise ValueError
            # Avoid delaying backups or deployment during the directory walk.
            fcntl.flock(lock, fcntl.LOCK_UN)
            sample = measure(contract, mount, images, lock)
            sample["projection_timestamp_seconds"] = int(time.time())
        with tempfile.NamedTemporaryFile(mode="w", dir=output.parent, delete=False) as tmp:
            try:
                for name, value in sample.items():
                    tmp.write(f"lucidity_backup_{name} {value}\n")
                tmp.flush()
                os.fchmod(tmp.fileno(), 0o644)
                os.replace(tmp.name, output)
            finally:
                Path(tmp.name).unlink(missing_ok=True)
        return True
    except BlockingIOError:
        return False
    except (OSError, ValueError, KeyError, TypeError, RuntimeError, subprocess.CalledProcessError):
        # Keep the previous complete observation. Prometheus tracks its age.
        print("Backup capacity unavailable. Retaining the previous observation.")
        return False


if __name__ == "__main__":
    collect(Path("/etc/lucidity/backup.json"), Path("/srv/lucidity"),
            Path("/etc/lucidity/images.json"), Path("/run/lock/lucidity-gitops.lock"),
            Path("/var/lib/lucidity-metrics/backup-capacity.prom"))
