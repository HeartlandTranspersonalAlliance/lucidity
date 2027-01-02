"""Offline checks for the operator rule and the public discovery verifier."""

import contextlib
from email.message import Message
import io
import json
from pathlib import Path
import sys
import unittest
from unittest.mock import patch
from urllib.error import HTTPError

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts"))
import verify_matrix_discovery as discovery  # noqa: E402

CLIENT = "/.well-known/matrix/client"
SERVER = "/.well-known/matrix/server"
BODIES = {
    CLIENT: b'{"m.homeserver":{"base_url":"https://matrix.heartlandta.org"}}\n',
    SERVER: b'{"m.server":"matrix.heartlandta.org:443"}\n',
    "/": b"<!doctype html><html><title>Heartland Transpersonal Alliance</title></html>",
}


def fixture(path, *, media=None, cors=("*",), status=200, body=None):
    headers = Message()
    if media is None:
        media = "text/html; charset=utf-8" if path == "/" else "application/json"
    headers["Content-Type"] = media
    if path != "/":
        for origin in cors:
            headers["Access-Control-Allow-Origin"] = origin
    return status, headers, BODIES[path] if body is None else body


class MatrixDiscovery(unittest.TestCase):
    def test_one_rule_scoped_to_the_production_apex(self):
        deployment = json.loads((ROOT / "deployments/production.json").read_text())
        self.assertEqual(deployment["matrix"]["server_name"], "heartlandta.org")
        self.assertEqual(deployment["dns"]["matrix"], "matrix.heartlandta.org")
        rule = ROOT / "deployments/cloudflare/matrix-discovery-rule.json"
        self.assertEqual(json.loads(rule.read_text(), object_pairs_hook=discovery.unique_keys), {
            "ref": "lucidity_matrix_discovery_json",
            "description": "Serve Heartland Matrix discovery documents as JSON",
            "enabled": True,
            "expression": '(http.host eq "heartlandta.org" and http.request.uri.path in '
                          '{"/.well-known/matrix/client" "/.well-known/matrix/server"} '
                          'and http.request.method in {"GET" "HEAD"} and http.response.code eq 200)',
            "action": "rewrite",
            "action_parameters": {"headers": {"content-type": {"operation": "set", "value": "application/json"}}},
        })

    def test_discovery_and_homepage(self):
        for path in BODIES:
            discovery.verify(path, *fixture(path))
        discovery.verify(CLIENT, *fixture(CLIENT, media='Application/JSON; charset="UTF-8"'))

    def test_rejects_status_media_cors_and_homepage_failures(self):
        for path, changes in [
            (CLIENT, {"status": 301}), (SERVER, {"status": 404}), ("/", {"status": 503}),
            (CLIENT, {"media": "application/octet-stream"}), (SERVER, {"media": "text/html"}),
            (CLIENT, {"media": "application/json; charset=iso-8859-1"}),
            (SERVER, {"cors": ()}), (CLIENT, {"cors": ("*", "*")}),
            (CLIENT, {"cors": ("https://app.element.io",)}),
            ("/", {"media": "application/json"}), ("/", {"body": b"<title>Challenge</title>"}),
        ]:
            with self.subTest(path=path, changes=changes), self.assertRaises(ValueError):
                discovery.verify(path, *fixture(path, **changes))
        status, headers, body = fixture(SERVER)
        headers["Content-Type"] = "application/json"
        with self.assertRaises(ValueError):
            discovery.verify(SERVER, status, headers, body)

    def test_baseline_still_requires_correct_discovery(self):
        pages = "application/octet-stream"
        discovery.verify(SERVER, *fixture(SERVER, media=pages), baseline=True)
        for path, body in [
            (CLIENT, b'{"m.homeserver":{"base_url":"http://matrix.heartlandta.org"}}'),
            (SERVER, b'{"m.server":"matrix.heartlandta.org:8448"}'),
            (SERVER, b'{"m.server":"other","m.server":"matrix.heartlandta.org:443"}'),
            (SERVER, b'{"m.server":"matrix.heartlandta.org:443","extra":true}'),
            (CLIENT, b"not JSON"), (CLIENT, b"\xff"),
        ]:
            with self.subTest(path=path, body=body), self.assertRaises(ValueError):
                discovery.verify(path, *fixture(path, media=pages, body=body), baseline=True)

    def test_cli_checks_every_url_without_following_redirects(self):
        self.assertIsNone(discovery.NoRedirect().redirect_request(None, None, 302, "", {}, "https://example.org"))
        with patch.object(discovery, "fetch") as fetch, contextlib.redirect_stdout(io.StringIO()), \
                contextlib.redirect_stderr(io.StringIO()):
            fetch.side_effect = fixture
            self.assertEqual(discovery.main([]), 0)
            self.assertEqual([c.args[0] for c in fetch.call_args_list], list(BODIES))
            fetch.side_effect = [fixture(CLIENT, media="application/octet-stream"), fixture(SERVER), fixture("/")]
            self.assertEqual(discovery.main(["--baseline"]), 0)
            redirect = HTTPError(CLIENT, 302, "", {}, None)
            self.addCleanup(redirect.close)
            fetch.side_effect = [redirect, fixture(SERVER), TimeoutError()]
            self.assertEqual(discovery.main([]), 1)


if __name__ == "__main__":
    unittest.main()
