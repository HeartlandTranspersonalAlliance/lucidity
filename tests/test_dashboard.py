"""Exercise dashboard collection with synthetic Prometheus responses only."""

import json
from pathlib import Path
import sys
import tempfile
import unittest
from unittest.mock import patch
from urllib.parse import parse_qs, urlsplit

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "scripts"))
import dashboard as dash


NOW = 1800000000


def row(*values, **labels):
    return {
        "metric": dict(labels, extra="private-label"),
        "values": [[NOW + offset, str(value)] for offset, value in values],
    }


def gauge(name, *values, **labels):
    return row(*values, __name__=name, **labels)


def alert(name, state, *offsets):
    return row(*[(offset, 1) for offset in offsets], alertname=name, alertstate=state)


def response(rows):
    return json.dumps({
        "status": "success", "data": {"resultType": "matrix", "result": rows}
    }).encode()


class Dashboard(unittest.TestCase):
    def setUp(self):
        self.http = self.enterContext(patch.object(dash, "HTTPConnection"))
        self.connection = self.http.return_value
        self.response = self.connection.getresponse.return_value
        self.response.status = 200
        self.response.read.return_value = response([])
        self.enterContext(patch.object(dash.time, "time", return_value=NOW))

    def collect(self, cpu=(), gauges=(), units=(), probes=(), alerts=()):
        self.response.read.side_effect = map(response, (cpu, gauges, units, probes, alerts))
        return dash.snapshot(NOW)

    def test_fixed_queries_sparse_grid_and_no_labels(self):
        data = self.collect(cpu=[
            row((-86400, 20.246), (-86399, 40), (-240, "NaN"), (-120, "+Inf"), (0, 0))
        ])
        self.assertEqual(data["generated"], NOW)
        self.assertEqual(data["start"], NOW - 86400)
        self.assertEqual(data["step"], 120)
        self.assertEqual(data["metrics"]["cpu"], [20.25] + [None] * 719 + [0])
        for group in ("services", "latency", "metrics"):
            for name, values in data[group].items():
                if name != "cpu":
                    self.assertEqual(values, [None] * 721)
        self.assertIsNone(data["heartbeat"])
        self.assertIsNone(data["backup"])
        self.assertIsNone(data["projection"])
        self.assertNotIn("private-label", json.dumps(data, allow_nan=False))
        self.assertEqual(self.http.call_count, 5)
        for call in self.http.call_args_list:
            self.assertEqual(call.args, ("127.0.0.1", 9090))
            self.assertEqual(call.kwargs, {"timeout": 4})
        for call in self.connection.request.call_args_list:
            method, uri = call.args
            self.assertEqual(method, "GET")
            url = urlsplit(uri)
            self.assertEqual(url.path, "/api/v1/query_range")
            self.assertFalse(url.netloc)
            params = parse_qs(url.query)
            self.assertEqual(params["start"], [str(NOW - 86400)])
            self.assertEqual(params["end"], [str(NOW)])
            self.assertEqual(params["timeout"], ["3s"])
            self.assertIn("timestamp(", params["query"][0])
        self.response.read.assert_called_with(dash.LIMIT + 1)

    def test_capacity_percentages_and_projection_age(self):
        stamps = [(-360, NOW - 361), (-240, NOW - 11040), (-120, NOW - 10921), (0, NOW - 12000)]
        data = self.collect(gauges=[
            gauge("node_memory_MemAvailable_bytes", (0, 25)),
            gauge("node_memory_MemTotal_bytes", (0, 100)),
            gauge("node_filesystem_avail_bytes", (-120, 20), (0, 50)),
            gauge("node_filesystem_size_bytes", (-120, 0), (0, 80)),
            gauge("lucidity_backup_size_bytes", *((t, 100) for t, _ in stamps)),
            gauge("lucidity_backup_projected_free_bytes", (-360, -8), (-240, 20), (-120, 0), (0, 100)),
            gauge("lucidity_backup_projection_timestamp_seconds", *stamps),
        ])
        self.assertEqual(data["metrics"]["memory"][-1], 75)
        self.assertEqual(data["metrics"]["disk"][-2:], [None, 37.5])
        self.assertEqual(data["metrics"]["staging"][-4:], [-8, 20, None, None])
        self.assertEqual(data["projection"], NOW - 12000)

    def test_services_require_successful_checks(self):
        units = [row((-240, 1), (-120, 1), (0, 1), name=unit)
                 for unit in dash.UNITS.values() if unit != "ntfy-sh.service"]
        data = self.collect(units=units + [row((0, 0), name="private-service")], gauges=[
            gauge("lucidity_backup_timestamp", (-240, 0), (-120, NOW - 108121), (0, NOW - 108000)),
            gauge("lucidity_deployed", (-120, 1), (0, 0)),
        ], probes=[
            gauge("probe_success", (-120, 0), (0, 1), instance=dash.PROBES["matrix"]),
            gauge("probe_duration_seconds", (-120, 8), (0, 0.02035), instance=dash.PROBES["matrix"]),
            gauge("probe_success", (0, 1), instance=dash.PROBES["ntfy"]),
            gauge("probe_success", (0, 1), instance=dash.PROBES["apps"]),
            gauge("probe_success", (0, 0), instance="https://private-host/"),
        ])
        services = data["services"]
        self.assertEqual(len(services), 12)
        self.assertEqual(services["matrix"][-3:], [None, 0, 1])
        self.assertEqual(services["apps"][-1], 1)
        self.assertIsNone(services["ntfy"][-1])
        self.assertEqual(services["openpost"][-1], 1)
        self.assertEqual(services["backups"][-3:], [0, 0, 1])
        self.assertEqual(services["gitops"][-3:], [None, 1, 0])
        self.assertEqual(data["latency"]["matrix"][-2:], [None, 20.4])
        self.assertEqual(data["backup"], NOW - 108000)
        self.assertNotIn("private", json.dumps(data))

    def test_incidents_exclude_tests_pending_flaps_and_unknowns(self):
        data = self.collect(alerts=[
            alert("Heartbeat", "firing", -180, -120, -60, 0),
            alert("TargetDown", "pending", -180),
            alert("TargetDown", "firing", -120, -60),
            alert("Expiry", "pending", -60),
            alert("BackupStagingLowDisk", "firing", -120, -60, 0),
            alert("UnitFailed", "pending", 0),
            alert("TestAlert", "firing", 0),
            alert("TestBackupStagingLowDisk", "firing", 0),
            alert("private-rule", "firing", 0),
        ])
        self.assertIs(data["heartbeat"], True)
        self.assertEqual(data["alerts"], [
            {"name": "UnitFailed", "severity": "critical", "state": "pending",
             "start": NOW, "end": None},
            {"name": "BackupStagingLowDisk", "severity": "warning", "state": "firing",
             "start": NOW - 120, "end": None},
            {"name": "TargetDown", "severity": "critical", "state": "resolved",
             "start": NOW - 180, "end": NOW},
        ])

    def test_monitoring_gap_does_not_fabricate_recovery(self):
        data = self.collect(alerts=[
            alert("Heartbeat", "firing", -60), alert("LowDisk", "firing", -60),
        ])
        self.assertIsNone(data["heartbeat"])
        self.assertEqual(data["alerts"], [])

    def test_atomic_file_and_failed_refresh(self):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "snapshot.json"
            dash.publish(path)
            before = path.read_bytes()
            self.assertEqual(json.loads(before)["generated"], NOW)
            self.assertEqual(path.stat().st_mode & 0o777, 0o640)
            for status, body in [(302, response([])), (200, b" " * (dash.LIMIT + 1)),
                                 (200, b'{"status":"error"}'), (200, b"not json")]:
                self.response.status = status
                self.response.read.return_value = body
                with self.assertRaises(ValueError):
                    dash.publish(path)
                self.assertEqual(path.read_bytes(), before)
            with patch.object(dash, "snapshot", return_value={"bad": float("inf")}):
                with self.assertRaises(ValueError):
                    dash.publish(path)
            self.assertEqual(path.read_bytes(), before)
            self.assertEqual(list(path.parent.iterdir()), [path])
