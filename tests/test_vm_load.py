"""Offline checks for the bounded VM load probe. Never request a public host."""

import importlib.util
from pathlib import Path
import unittest
from unittest.mock import patch

spec = importlib.util.spec_from_file_location(
    "vm_load", Path(__file__).resolve().parents[1] / "scripts" / "vm-load.py")
load = importlib.util.module_from_spec(spec)
spec.loader.exec_module(load)


class VmLoadTests(unittest.TestCase):
    def test_percentiles_exclude_errors_but_count_all_requests(self):
        metrics = load.summarize([None, *range(100, 0, -1)])
        self.assertEqual(metrics, {"requests": 101, "errors": 1, "p50_ms": 50,
                                   "p95_ms": 95, "p99_ms": 99})
        self.assertIsNone(load.summarize([None, None])["p95_ms"])

    def test_checks_payload_not_only_status(self):
        self.assertTrue(load.valid("matrix", b'{"versions":["v1.11"]}'))
        self.assertFalse(load.valid("matrix", b'{"versions":[]}'))
        self.assertTrue(load.valid("openpost", b'{"status":"ready","database":"ok"}'))
        self.assertFalse(load.valid("openpost", b'{"status":"ready","database":"down"}'))
        self.assertFalse(load.valid("apps", b'Bad gateway'))

    def test_socket_is_loopback_only_with_test_sni(self):
        with patch.object(load.socket, "create_connection") as dial:
            for site in load.ROUTES:
                hostname = f"test-{site}.heartlandta.org"
                client = load.LocalHTTPS(hostname, timeout=5)
                with patch.object(client._context, "wrap_socket") as tls:
                    client.connect()
                    dial.assert_called_with(("127.0.0.1", 443), 5)
                    tls.assert_called_once_with(dial.return_value.__enter__.return_value,
                                                server_hostname=hostname)

    def test_connection_error_is_measured(self):
        with patch.object(load.socket, "create_connection", side_effect=TimeoutError):
            self.assertIsNone(load.request("openpost", None))
