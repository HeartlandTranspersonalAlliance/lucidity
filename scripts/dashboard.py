"""Write a bounded, label-free 24-hour dashboard snapshot from local Prometheus."""

from contextlib import closing
from http.client import HTTPConnection
import json
import math
import os
from pathlib import Path
import sys
import tempfile
import time
from urllib.parse import urlencode


WINDOW = 86400
STEP = 120
POINTS = WINDOW // STEP + 1
LIMIT = 1024 * 1024
UNITS = {
    "openpost": "openpost.service",
    "matrix": "continuwuity.service",
    "ntfy": "ntfy-sh.service",
    "ooye": "ooye.service",
    "nginx": "nginx.service",
    "nebula": "nebula@mesh.service",
    "prometheus": "prometheus.service",
    "alertmanager": "alertmanager.service",
    "relay": "lucidity-matrix-alerts.service",
    "backups": "lucidity-backup.timer",
    "gitops": "lucidity-gitops.timer",
}
PROBES = {
    "apps": "https://apps.heartlandta.org/",
    "matrix": "https://matrix.heartlandta.org/_matrix/client/versions",
    "ntfy": "https://ntfy.heartlandta.org/v1/health",
}
# The rules have no severity labels. Assign display priorities locally.
SEVERITY = {
    "TargetDown": "critical",
    "UnitFailed": "critical",
    "ApplicationUnhealthy": "critical",
    "LowMemory": "warning",
    "LowDisk": "warning",
    "HighCPU": "warning",
    "Expiry": "warning",
    "BackupOverdue": "critical",
    "DeploymentDrift": "warning",
    "BackupStagingLowDisk": "warning",
    "BackupProjectionUnavailable": "warning",
}


def query(expression, now, step=STEP):
    """Fixed loopback origin, no redirects, credentials or response text in errors."""
    args = urlencode({"query": expression, "start": now - WINDOW, "end": now,
                      "step": step, "timeout": "3s"})
    with closing(HTTPConnection("127.0.0.1", 9090, timeout=4)) as connection:
        connection.request("GET", "/api/v1/query_range?" + args)
        response = connection.getresponse()
        if response.status != 200:
            raise ValueError
        body = response.read(LIMIT + 1)
        if len(body) > LIMIT:
            raise ValueError
        result = json.loads(body)
    if (result["status"] != "success" or result["data"]["resultType"] != "matrix"
            or not isinstance(result["data"]["result"], list)):
        raise ValueError
    return result["data"]["result"]


def series(expression, now, labels=(), step=STEP):
    """Align sparse Prometheus values without filling gaps or carrying forward data."""
    rows = {}
    for result in query(expression, now, step):
        key = tuple(result["metric"].get(label) for label in labels)
        if key in rows:
            raise ValueError  # Ambiguous values would give misleading health data.
        values = rows[key] = [None] * (WINDOW // step + 1)
        for stamp, raw in result["values"]:
            offset = stamp - (now - WINDOW)
            if 0 <= offset <= WINDOW and offset % step == 0:
                value = float(raw)
                if math.isfinite(value):
                    values[int(offset // step)] = value
    return rows


def fresh(expression, job):
    # Suppress the normal 5-minute lookback across a restart or missed scrapes.
    up = f'up{{job="{job}"}}'
    return (f'({expression}) and on(job, instance) '
            f'({up} == 1 and timestamp({up}) > time() - 90)')


def incidents(now):
    # Query at the rule evaluation interval. Multiple targets for one rule
    # become one incident without exposing labels, URLs or annotations.
    names = "|".join((*SEVERITY, "Heartbeat"))
    selector = f'ALERTS{{alertname=~"{names}",alertstate=~"pending|firing"}}'
    expression = (f'max by (alertname, alertstate) '
                  f'({selector} and timestamp({selector}) > time() - 120)')
    rows = series(expression, now, ("alertname", "alertstate"), 60)
    empty = [None] * (WINDOW // 60 + 1)

    def states(name):
        firing = rows.get((name, "firing"), empty)
        pending = rows.get((name, "pending"), empty)
        return ["firing" if f == 1 else "pending" if p == 1 else None
                for f, p in zip(firing, pending)]

    pulse = states("Heartbeat")
    alerts = []
    for name, severity in SEVERITY.items():
        incident = None
        for i, state in enumerate(states(name)):
            stamp = now - WINDOW + i * 60
            if state:
                if incident is None:
                    incident = {"name": name, "severity": severity, "start": stamp, "end": None}
                incident["state"] = state
            elif incident:
                # A gap in rule evaluation is not evidence of recovery. Ignore
                # historical pending periods that never reached firing.
                if pulse[i] and incident["state"] == "firing":
                    alerts.append(dict(incident, state="resolved", end=stamp))
                incident = None
        if incident:
            alerts.append(incident)
    alerts.sort(key=lambda a: (a["end"] is None, a["end"] or a["start"]), reverse=True)
    return (None if pulse[-1] is None else pulse[-1] == "firing"), alerts[:100]


def percent(available, capacity, projected=False):
    if available is None or capacity is None or capacity <= 0 or available > capacity:
        return None
    if available < 0 and not projected:
        return None
    value = 100 * available / capacity
    if math.isfinite(value):
        return round(value if projected else 100 - value, 2)
    return None


def combine(left, right):
    """A known failure wins. Require both observations for a healthy result."""
    if left == 0 or right == 0:
        return 0
    return 1 if left == right == 1 else None


def snapshot(now):
    start = now - WINDOW
    blank = [None] * POINTS
    cpu = series(fresh('100 * (1 - avg by (job, instance) '
                       '(rate(node_cpu_seconds_total{job="node",mode="idle"}[5m])))', "node"), now)
    gauges = series(fresh(
        '{job="node",__name__=~"node_memory_MemAvailable_bytes|node_memory_MemTotal_bytes|'
        'lucidity_backup_timestamp|lucidity_deployed|lucidity_backup_projection_timestamp_seconds|'
        'lucidity_backup_projected_free_bytes|lucidity_backup_size_bytes"} or '
        '{job="node",mountpoint="/srv/lucidity",'
        '__name__=~"node_filesystem_avail_bytes|node_filesystem_size_bytes"}', "node"),
        now, ("__name__",))

    def gauge(name):
        return gauges.get((name,), blank)

    backup = gauge("lucidity_backup_timestamp")
    projection = gauge("lucidity_backup_projection_timestamp_seconds")
    free = gauge("lucidity_backup_projected_free_bytes")
    size = gauge("lucidity_backup_size_bytes")
    metrics = {
        "cpu": [round(v, 2) if v is not None and 0 <= v <= 100 else None
                for v in cpu.get((), blank)],
        "memory": [percent(a, b) for a, b in zip(gauge("node_memory_MemAvailable_bytes"),
                                                gauge("node_memory_MemTotal_bytes"))],
        "disk": [percent(a, b) for a, b in zip(gauge("node_filesystem_avail_bytes"),
                                              gauge("node_filesystem_size_bytes"))],
        "staging": [percent(free[i], size[i], projected=True)
                    if stamp and 0 <= start + i * STEP - stamp <= 10800 else None
                    for i, stamp in enumerate(projection)],
    }

    names = "|".join(UNITS.values()).replace(".", "[.]")
    units = series(fresh(f'node_systemd_unit_state{{job="node",state="active",name=~"{names}"}}',
                         "node"), now, ("name",))
    services = {key: [int(v) if v in (0, 1) else None for v in units.get((name,), blank)]
                for key, name in UNITS.items()}
    services["gitops"] = [combine(a, b) for a, b in zip(services["gitops"], gauge("lucidity_deployed"))]
    services["backups"] = [
        combine(timer, None if stamp is None or stamp > start + i * STEP else
                int(stamp > 0 and start + i * STEP - stamp <= 108000))
        for i, (timer, stamp) in enumerate(zip(services["backups"], backup))
    ]
    probes = series(fresh('{job="public",__name__=~"probe_success|probe_duration_seconds"}',
                          "public"), now, ("__name__", "instance"))
    latency = {}
    for service, url in PROBES.items():
        success = probes.get(("probe_success", url), blank)
        duration = probes.get(("probe_duration_seconds", url), blank)
        local = services.get(service, [1] * POINTS)  # Static apps has only a public probe.
        services[service] = [combine(a, b) for a, b in zip(local, success)]
        latency[service] = [round(d * 1000, 1) if ok == 1 and d is not None and 0 <= d <= 60 else None
                            for ok, d in zip(success, duration)]

    heartbeat, alerts = incidents(now)
    return {
        "generated": now, "start": start, "step": STEP,
        "metrics": metrics, "services": services, "latency": latency,
        "backup": int(backup[-1]) if backup[-1] and 0 < backup[-1] <= now else None,
        "projection": int(projection[-1]) if projection[-1] and 0 < projection[-1] <= now else None,
        "heartbeat": heartbeat, "alerts": alerts,
    }


def publish(path):
    data = snapshot(int(time.time()))
    # Preserve the last complete snapshot on collection or serialization failure.
    with tempfile.NamedTemporaryFile(mode="w", dir=path.parent, delete=False) as output:
        try:
            json.dump(data, output, allow_nan=False, separators=(",", ":"))
            output.flush()
            os.fchmod(output.fileno(), 0o640)
            os.replace(output.name, path)
        finally:
            Path(output.name).unlink(missing_ok=True)


if __name__ == "__main__":
    try:
        publish(Path(sys.argv[1]))
    except Exception:
        sys.exit("Dashboard refresh failed. Check local Prometheus and the snapshot directory.")
