"""Bounded HTTPS load inside the disposable Lucidity guest. Never resolve public DNS."""

from concurrent.futures import ThreadPoolExecutor
import http.client
import json
import math
from pathlib import Path
import shutil
import socket
import ssl
import subprocess
import time


ROUTES = {
    "openpost": "/api/v1/ready",
    "matrix": "/_matrix/client/versions",
    "apps": "/",
}
REPORT = Path("/tmp/shared")


class LocalHTTPS(http.client.HTTPSConnection):
    def connect(self):
        with socket.create_connection(("127.0.0.1", 443), self.timeout) as tcp:
            self.sock = self._context.wrap_socket(tcp, server_hostname=self.host)


def valid(site, body):
    if site == "apps":
        return b"Heartland Transpersonal Alliance" in body
    data = json.loads(body)
    if not isinstance(data, dict):
        return False
    if site == "openpost":
        return data.get("status") == "ready" and data.get("database") == "ok"
    return isinstance(data.get("versions"), list) and bool(data["versions"])


def request(site, context):
    conn = LocalHTTPS(f"test-{site}.heartlandta.org", context=context, timeout=5)
    start = time.monotonic()
    try:
        conn.request("GET", ROUTES[site], headers={"Connection": "close"})
        with conn.getresponse() as response:
            ok = response.status == 200 and valid(site, response.read(1024 * 1024))
        return (time.monotonic() - start) * 1000 if ok else None
    except (OSError, ValueError, http.client.HTTPException):
        return None
    finally:
        conn.close()


def summarize(samples):
    good = sorted(t for t in samples if t is not None)
    return {
        "requests": len(samples),
        "errors": len(samples) - len(good),
        **{f"p{n}_ms": round(good[math.ceil(len(good) * n / 100) - 1], 2) if good else None
           for n in (50, 95, 99)},
    }


def resources():
    mem = {line.split(":")[0]: int(line.split()[1])
           for line in Path("/proc/meminfo").read_text().splitlines()}
    disks = [shutil.disk_usage(path) for path in ("/", "/srv/lucidity")]
    return (mem["MemAvailable"] / mem["MemTotal"] * 100,
            (mem["SwapTotal"] - mem["SwapFree"]) / 1024,
            max(d.used / d.total for d in disks) * 100)


def main():
    context = ssl.create_default_context(cafile="/run/lucidity-tls/cert.pem")
    result = {"revision": (REPORT / "revision").read_text().strip(), "stages": []}
    with ThreadPoolExecutor(max_workers=24) as pool:
        for clients in (1, 4, 8):
            start = time.monotonic()
            samples = {name: [] for name in ROUTES}
            usage = []
            while time.monotonic() - start < 100:
                tick = time.monotonic()
                batch = [(site, pool.submit(request, site, context))
                         for _ in range(clients) for site in ROUTES]
                usage.append(resources())
                for site, future in batch:
                    samples[site].append(future.result())
                # One simultaneous burst per second. Never queue overdue work.
                time.sleep(max(0, 1 - (time.monotonic() - tick)))
            free, swap, disk = zip(*usage)
            stats = {
                "clients_per_site": clients, "seconds": round(time.monotonic() - start, 1),
                "min_available_pct": round(min(free), 2), "max_swap_mib": round(max(swap), 2),
                "max_disk_pct": round(max(disk), 2),
                "sites": {site: summarize(values) for site, values in samples.items()},
            }
            print("Load sample", json.dumps(stats), flush=True)
            result["stages"].append(stats)
            (REPORT / "load.json").write_text(json.dumps(result, indent=2) + "\n")
    kernel = subprocess.check_output(["journalctl", "-k", "-b", "-q"], text=True)
    result["oom"] = "Out of memory" in kernel or "Killed process" in kernel
    (REPORT / "load.json").write_text(json.dumps(result, indent=2) + "\n")
    if result["oom"] or any(
        s["min_available_pct"] <= 15 or s["max_disk_pct"] >= 80 or
        any(v["errors"] or not v["requests"] for v in s["sites"].values())
        for s in result["stages"]
    ):
        raise SystemExit("Load run found request errors or resource pressure. Review load.json.")


if __name__ == "__main__":
    main()
