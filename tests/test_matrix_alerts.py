"""Exercise the relay with synthetic credentials and no network access."""

from contextlib import redirect_stderr
import io
import json
import os
from pathlib import Path
import sys
import tempfile
import unittest
from unittest.mock import Mock, patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "scripts"))
import matrix_alerts as relay


def event(kind, key="", **content):
    return {"type": "m.room." + kind, "state_key": key, "content": content}


def private_room():
    return [
        event("create", **{"m.federate": False}),
        event("join_rules", join_rule="invite"),
        event("member", relay.OWNER, membership="join"),
        event("member", relay.SENDER, membership="join"),
    ]


def response(data, status=200):
    connection = Mock()
    result = connection.getresponse.return_value
    result.status = status
    result.read.return_value = json.dumps(data).encode()
    return connection


class MatrixAlerts(unittest.TestCase):
    def setUp(self):
        self.matrix = relay.Matrix("fake-token", "!fake/room:heartlandta.org")
        self.server = Mock(bearer=b"Bearer fake-webhook", matrix=self.matrix)
        self.payload = {
            "version": "4", "status": "firing",
            "groupLabels": {"alertname": "LowDisk", "instance": "private-host"},
            "alerts": [{"annotations": {"summary": "private-content"}}],
        }
        self.http = self.enterContext(patch.object(relay, "HTTPConnection"))
        self.public = self.enterContext(patch.object(relay, "MATRIX_PUBLIC"))
        self.public.is_file.return_value = True

    def test_cutover_defers_delivery(self):
        self.public.is_file.return_value = False
        self.assertEqual(self.post(self.payload), 503)
        self.http.assert_not_called()

    def post(self, payload, auth=b"Bearer fake-webhook", size=None):
        data = json.dumps(payload).encode()
        sock = Mock()
        sock.makefile.return_value = io.BytesIO(
            b"POST /hook HTTP/1.1\r\nAuthorization: " + auth +
            b"\r\nContent-Type: application/json\r\nContent-Length: " +
            str(size or len(data)).encode() + b"\r\n\r\n" + data)
        output = io.BytesIO()
        sock.sendall.side_effect = output.write
        logs = io.StringIO()
        with redirect_stderr(logs):
            relay.Hook(sock, ("127.0.0.1", 1234), self.server)
        for value in ["fake-token", "fake-webhook", "fake/room", "private-content", "private-host"]:
            self.assertNotIn(value, logs.getvalue() + output.getvalue().decode())
        return int(output.getvalue().split()[1])

    def test_sanitized_webhook_delivery(self):
        for status in ["firing", "resolved"]:
            with self.subTest(status=status):
                self.payload["status"] = status
                requests = [response({"user_id": relay.SENDER}), response(private_room()),
                            response({"event_id": "$fake"})]
                self.http.side_effect = requests
                self.assertEqual(self.post(self.payload), 204)
                root = "/_matrix/client/v3"
                room = root + "/rooms/%21fake%2Froom%3Aheartlandta.org"
                who, state, send = (req.request.call_args.args for req in requests)
                self.assertEqual(who[:2], ("GET", root + "/account/whoami"))
                self.assertEqual(state[:2], ("GET", room + "/state"))
                self.assertEqual(send[0], "PUT")
                self.assertTrue(send[1].startswith(room + "/send/m.room.message/"))
                self.assertEqual(json.loads(send[2]), {
                    "msgtype": "m.notice", "m.mentions": {},
                    "body": f"Lucidity {status.upper()} · LowDisk",
                })
                for req in (who, state, send):
                    self.assertEqual(req[3]["Authorization"], "Bearer fake-token")
                self.assertTrue(all(c.args == ("127.0.0.1", 8008) for c in self.http.call_args_list))

    def test_capacity_warning_recovery_and_simulation(self):
        for name in ("BackupStagingLowDisk", "TestBackupStagingLowDisk", "BackupProjectionUnavailable"):
            for status in ("firing", "resolved"):
                with self.subTest(name=name, status=status):
                    self.payload["groupLabels"]["alertname"] = name
                    self.payload["status"] = status
                    send = response({"event_id": "$fake"})
                    self.http.side_effect = [response({"user_id": relay.SENDER}), response(private_room()), send]
                    self.assertEqual(self.post(self.payload), 204)
                    body = json.loads(send.request.call_args.args[2])["body"]
                    self.assertEqual(body.startswith("TEST"), name.startswith("Test"))
                    self.assertNotIn("private-", body)
                    self.assertIn("WARNING" if status == "firing" else "RESOLVED", body)
                    if status == "firing" and name.endswith("LowDisk"):
                        self.assertIn("less than 20%", body)
                        self.assertIn("Cloudflare R2", body)

    def test_repeated_heartbeat_and_recovery(self):
        with patch.object(self.matrix, "verify"), patch.object(
                self.matrix, "request", return_value={"event_id": "$fake"}) as send:
            for status in ("firing", "firing", "resolved"):
                self.matrix.send("Heartbeat", status)
            first, repeat, recovery = send.call_args_list
            self.assertNotEqual(first.args[0], repeat.args[0])
            self.assertIn("daily heartbeat", first.args[1]["body"])
            self.assertIn("RESOLVED", recovery.args[1]["body"])

    def test_invalid_input_never_contacts_matrix(self):
        self.assertEqual(self.post(self.payload, auth=b""), 403)
        self.assertEqual(self.post(self.payload, auth=b"Bearer fake-token"), 403)
        self.assertEqual(self.post(self.payload, size=relay.LIMIT + 1), 400)
        for payload in [{}, {"version": "3"}, {"status": "unrecognized"},
                        {"groupLabels": {"alertname": "disclose-private-content"}}]:
            self.assertEqual(self.post(self.payload | payload if payload else {}), 400)
        self.http.assert_not_called()

    def test_destination_must_be_private_and_expected(self):
        for change in ["public", "encrypted", "federated", "invite", "join", "absent"]:
            with self.subTest(change=change):
                state = private_room()
                if change == "public":
                    state[1]["content"]["join_rule"] = "public"
                elif change == "encrypted":
                    state.append(event("encryption"))
                elif change == "federated":
                    state[0]["content"].clear()
                elif change == "absent":
                    state.pop(2)
                else:
                    state.append(event("member", "@unknown:example.org", membership=change))
                self.http.reset_mock()
                self.http.side_effect = [response({"user_id": relay.SENDER}), response(state)]
                self.assertEqual(self.post(self.payload), 503)
                self.assertEqual(self.http.call_count, 2)

    def test_no_redirects_wrong_identity_or_unconfirmed_delivery(self):
        for responses in [
            [response({"user_id": relay.OWNER})],
            [response({}, 302)],
            [OSError("private-content fake-token fake/room")],
            [response({"user_id": relay.SENDER}), response(private_room()), response({})],
        ]:
            self.http.reset_mock()
            self.http.side_effect = responses
            self.assertEqual(self.post(self.payload), 503)
            self.assertEqual(self.http.call_count, len(responses))

    def test_invalid_credentials_do_not_bind(self):
        with tempfile.TemporaryDirectory() as path, patch.dict(
                os.environ, CREDENTIALS_DIRECTORY=path), patch.object(relay, "Relay") as listener:
            for token, room, hook in [
                ("", "!fake", "a" * 64),
                ("bad\ntoken", "!fake", "a" * 64),
                ("fake", "#alias:heartlandta.org", "a" * 64),
                ("fake", "!wrong:example.org", "a" * 64),
                ("fake", "!fake", ""),
            ]:
                for key, value in {"token": token, "room": room, "hook": hook}.items():
                    (Path(path) / key).write_text(value)
                with self.assertRaises(ValueError):
                    relay.main()
            listener.assert_not_called()


if __name__ == "__main__":
    unittest.main()
