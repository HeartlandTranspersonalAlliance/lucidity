"""Exercise the secondary backup using temporary files and synthetic identities."""

from datetime import datetime, timedelta, timezone
import fcntl
from io import BytesIO
import json
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest
from unittest.mock import patch
from urllib.parse import parse_qs

from scripts import backup_drive as drive


class DriveBackupTests(unittest.TestCase):
    def setUp(self):
        self.root = Path(self.enterContext(tempfile.TemporaryDirectory()))
        self.tmp = self.root / "runtime"
        self.tmp.mkdir()
        self.enterContext(patch.multiple(
            drive, STATE=self.root, CONTRACT=self.root / "contract",
            RESTORES=self.root / "restore", GITOPS=self.root / "gitops.lock",
            COORDINATES=self.root / "bootstrap", SOURCE_PASSWORD=self.root / "source-password",
            STAGE=str(self.root / "staging"), CREDENTIAL=self.root / "lucidity-drive"))
        drive.SOURCE_PASSWORD.write_text("synthetic-primary")
        (self.tmp / "password").write_text("synthetic-independent-passphrase")
        self.sid = "a" * 64
        (self.root / "last-backup").write_text(self.sid + "\n")
        self.source = {"id": self.sid, "tree": "b" * 64, "hostname": "lucidity",
                       "paths": [drive.STAGE], "tags": ["application"],
                       "time": datetime.now(timezone.utc).isoformat()}
        self.copy = dict(self.source, id="c" * 64, original=self.sid)
        self.folder = [{"Name": "lucidity-v1", "IsDir": True}]

    def test_real_local_copy_and_restore(self):
        if not (shutil.which("restic") and shutil.which("rclone")):
            self.skipTest("Supply Restic and rclone on PATH for the offline integration test")
        # An alias to a private local directory exercises the real rclone
        # stdio transport. Both repositories use unique disposable keys.
        remote = self.root / "remote"
        remote.mkdir()
        (self.tmp / "rclone.conf").write_text(f"[secondary]\ntype = alias\nremote = {remote}\n")
        src = self.root / "primary"
        stage = Path(drive.STAGE)
        stage.mkdir()
        (stage / "sample").write_bytes(b"synthetic restore drill\n")
        command = ["restic", "--no-cache", "-r", str(src), "-p", drive.SOURCE_PASSWORD]
        env = {"HOME": str(self.tmp), "PATH": os.environ["PATH"]}
        subprocess.run(command + ["init"], env=env, check=True, stdout=subprocess.DEVNULL)
        # Export a relative tree. An unprivileged test cannot restore the
        # ownership of system paths such as /tmp under its private sandbox.
        out = subprocess.check_output(command + ["backup", "--json", "--host", "lucidity",
                                                  "--tag", "application", stage.name], cwd=self.root, env=env)
        snapshot, = [item["snapshot_id"] for item in map(json.loads, out.splitlines())
                     if item["message_type"] == "summary"]
        (self.root / "last-backup").write_text(snapshot + "\n")
        original = {p: p.stat().st_mtime_ns for p in src.rglob("*")}
        with patch.object(drive, "primary", return_value=str(src)):
            drive.execute(self.tmp, "init")
            drive.execute(self.tmp, "run")
            drive.execute(self.tmp, "run")
        self.assertTrue((self.root / "last-drive-backup").exists())
        self.assertEqual(original, {p: p.stat().st_mtime_ns for p in src.rglob("*")})
        self.assertEqual(len(list((remote / "lucidity-v1/snapshots").iterdir())), 1)
        src.rename(self.root / "offline")
        drive.SOURCE_PASSWORD.unlink()
        drive.execute(self.tmp, "check-full")
        target = drive.RESTORES / "test"
        drive.execute(self.tmp, "restore", "latest", target)
        self.assertEqual((target / stage.name / "sample").read_bytes(),
                         (stage / "sample").read_bytes())

    def test_disabled_without_explicit_production_opt_in(self):
        with patch.object(os, "geteuid", return_value=0), patch.object(os, "umask"), \
                patch.object(drive, "resolve") as resolve:
            for contract in ({"environment": "production"},
                             {"environment": "test", "drive_backup_enabled": True},
                             {"environment": "production", "drive_backup_enabled": "true"}):
                drive.CONTRACT.write_text(json.dumps(contract))
                with self.assertRaises(SystemExit):
                    drive.main(["run"])
            resolve.assert_not_called()

    def test_config_restricts_scope_and_rejects_injected_settings(self):
        auth = self.enterContext(patch.object(drive, "authorize", return_value={"access_token": "fake"}))
        fields = dict(folder_id="A_test-folder", client_id="opaque-1.apps.googleusercontent.com",
                      client_secret="fake-client", refresh_token="fake-refresh",
                      password="secondary-disposable-password")
        drive.configure(self.tmp, fields)
        config = (self.tmp / "rclone.conf").read_text().splitlines()
        self.assertIn("scope = drive.file", config)
        self.assertIn("root_folder_id = A_test-folder", config)
        self.assertIn("skip_shortcuts = true", config)
        self.assertFalse(any(fields["password"] in line for line in config))
        for key, invalid in (("folder_id", "../escape"), ("client_id", "other.example"),
                             ("client_secret", "client\nscope = drive"),
                             ("refresh_token", "{{resolve:secretsmanager:placeholder}}"),
                             ("password", "too-short")):
            with self.subTest(key=key), self.assertRaises(ValueError):
                drive.configure(self.tmp, dict(fields, **{key: invalid}))
        auth.assert_called_once_with(fields)

    def test_nonblocking_backup_and_deploy_locks(self):
        with drive.GITOPS.open("a") as fd:
            fcntl.flock(fd, fcntl.LOCK_EX)
            with self.assertRaises(BlockingIOError), drive.exclusive():
                self.fail("active deployment")
        with drive.exclusive():
            with drive.GITOPS.open("a") as fd:
                fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
            with self.assertRaises(BlockingIOError), drive.exclusive():
                self.fail("active backup")

    def test_restore_requires_fresh_direct_child(self):
        target = drive.RESTORES / "good"
        drive.restore_path(target)
        self.assertEqual(target.stat().st_mode & 0o777, 0o700)
        with self.assertRaises(FileExistsError):
            drive.restore_path(target)
        for unsafe in [self.root / "elsewhere", target / "subdir", drive.RESTORES / ".."]:
            with self.assertRaises(ValueError):
                drive.restore_path(unsafe)
        drive.RESTORES.rename(self.root / "other")
        drive.RESTORES.symlink_to(self.tmp)
        with self.assertRaises(ValueError):
            drive.restore_path(target)

    def mock_commands(self, *results):
        self.enterContext(patch.object(drive, "primary", return_value="synthetic-primary"))
        return self.enterContext(patch.object(
            subprocess, "run", side_effect=[
                subprocess.CompletedProcess([], 0, stdout=json.dumps(value).encode())
                for value in results]))

    def test_no_implicit_init_or_overwrite(self):
        for command, entries in (("run", []), ("init", self.folder),
                                 ("run", self.folder * 2), ("init", [{"Name": "unrelated"}])):
            with self.subTest(command=command, entries=entries):
                mock = self.mock_commands(entries)
                with self.assertRaises(ValueError):
                    drive.execute(self.tmp, command)
                self.assertEqual(mock.call_count, 1)
        (self.tmp / "password").write_bytes(drive.SOURCE_PASSWORD.read_bytes())
        self.mock_commands([])
        with self.assertRaises(ValueError):
            drive.execute(self.tmp, "init")

    def test_refuse_stale_unexpected_or_unverified_source(self):
        now = datetime.now(timezone.utc)
        for change in (dict(id="e" * 64), dict(tags=[]), dict(hostname="alternate"),
                       dict(paths=["/other"]), dict(time="2021-01-01T03:00:00"),
                       dict(time=(now - timedelta(days=1)).isoformat()),
                       dict(time=(now + timedelta(days=1)).isoformat())):
            with self.subTest(change=change):
                mock = self.mock_commands(self.folder, [], [dict(self.source, **change)])
                with self.assertRaises(ValueError):
                    drive.execute(self.tmp, "run")
                self.assertEqual(mock.call_count, 3)
        (drive.STATE / "last-backup").write_text("latest")
        self.mock_commands(self.folder, [])
        with self.assertRaises(ValueError):
            drive.execute(self.tmp, "run")
        self.assertFalse((drive.STATE / "last-drive-backup").exists())

    def test_copy_checks_tree_and_uses_read_only_source(self):
        responses = (self.folder, [], [self.source], None)
        self.mock_commands(*responses, [dict(self.copy, tree="f" * 64)])
        with self.assertRaises(ValueError):
            drive.execute(self.tmp, "run")
        self.assertFalse((drive.STATE / "last-drive-backup").exists())
        mock = self.mock_commands(*responses, [self.copy], None)
        drive.execute(self.tmp, "run")
        self.assertTrue((drive.STATE / "last-drive-backup").exists())
        calls = [call.args[0] for call in mock.call_args_list]
        self.assertIn("--no-lock", calls[2])
        self.assertIn("--no-lock", calls[3])
        self.assertIn("copy", calls[3])
        self.assertEqual(calls[3][-1], self.sid)
        self.assertIn("check", calls[-1])
        for call in mock.call_args_list:
            self.assertEqual(call.kwargs["stderr"], subprocess.DEVNULL)
            self.assertNotIn("AWS_TOKEN", call.kwargs["env"])
            self.assertNotIn("CREDENTIALS_DIRECTORY", call.kwargs["env"])
            self.assertNotIn((self.tmp / "password").read_text(), str(call))

    def test_independent_check_and_rejection_of_unknown_restore(self):
        drive.SOURCE_PASSWORD.unlink()
        with patch.object(drive, "primary", side_effect=AssertionError("primary accessed")), \
                patch.object(subprocess, "run") as run:
            def response(command, **kwargs):
                body = self.folder if command[0] == "rclone" else [self.copy]
                return subprocess.CompletedProcess(command, 0, stdout=json.dumps(body).encode())

            run.side_effect = response
            drive.execute(self.tmp, "check-full")
            self.assertIn("--read-data", run.call_args.args[0])
            with self.assertRaises(ValueError):
                drive.execute(self.tmp, "restore", self.sid, drive.RESTORES / "wrong")
            self.assertFalse(drive.RESTORES.exists())


class DriveAuthorizationTests(unittest.TestCase):
    def setUp(self):
        self.root = Path(self.enterContext(tempfile.TemporaryDirectory()))
        self.tmp = self.root / "runtime"
        self.tmp.mkdir()
        self.enterContext(patch.object(drive, "CREDENTIAL", self.root / "encrypted"))
        self.enterContext(patch.dict(os.environ, {"PATH": "/test/bin"}, clear=True))
        self.opener = self.enterContext(patch.object(drive, "build_opener"))
        self.http = self.opener.return_value.open
        self.run = self.enterContext(patch.object(subprocess, "run"))
        self.fields = dict(folder_id="A_test-folder", client_id="fake-1.apps.googleusercontent.com",
                           client_secret="fake-client", refresh_token="fake+refresh/token",
                           password="synthetic-independent-passphrase")
        self.grant = dict(scope="https://www.googleapis.com/auth/drive.file", token_type="Bearer",
                          access_token="synthetic-access", expires_in=3600)
        self.folder = dict(id=self.fields["folder_id"], mimeType="application/vnd.google-apps.folder",
                           ownedByMe=True, shared=False, trashed=False, isAppAuthorized=True,
                           capabilities={"canAddChildren": True})

    def respond(self, *items):
        self.http.reset_mock()
        self.http.side_effect = [BytesIO(json.dumps(item).encode()) for item in items]

    def test_refresh_and_confirm_folder_before_writing(self):
        self.respond(self.grant, self.folder)
        os.environ["CREDENTIALS_DIRECTORY"] = str(self.root)
        (self.root / "lucidity-drive").write_text(json.dumps(self.fields))
        before = datetime.now(timezone.utc)
        drive.resolve(self.tmp)
        self.run.assert_not_called()
        with self.assertRaises(ValueError):
            self.opener.call_args.args[0].redirect_request()
        refresh, check = self.http.call_args_list
        self.assertEqual(refresh.args[0], "https://oauth2.googleapis.com/token")
        self.assertEqual(parse_qs(refresh.args[1].decode()), {
            "grant_type": ["refresh_token"], "client_id": [self.fields["client_id"]],
            "client_secret": [self.fields["client_secret"]], "refresh_token": [self.fields["refresh_token"]]})
        req = check.args[0]
        self.assertEqual(req.full_url.split("?")[0],
                         "https://www.googleapis.com/drive/v3/files/" + self.fields["folder_id"])
        self.assertEqual(req.get_header("Authorization"), "Bearer synthetic-access")
        self.assertNotIn("synthetic-access", req.full_url)
        self.assertEqual((self.tmp / "password").read_text(), self.fields["password"])
        config = (self.tmp / "rclone.conf").read_text().splitlines()
        token, = [json.loads(line.removeprefix("token = ")) for line in config if line.startswith("token = ")]
        expiry = datetime.fromisoformat(token.pop("expiry"))
        self.assertLessEqual(before + timedelta(hours=1), expiry)
        self.assertLessEqual(expiry, datetime.now(timezone.utc) + timedelta(hours=1))
        self.assertEqual(token, dict(access_token="synthetic-access", token_type="Bearer",
                                     refresh_token=self.fields["refresh_token"]))

    def test_reject_unexpected_grant_before_folder_access(self):
        for change in (dict(scope=self.grant["scope"] + " openid"),
                       dict(scope="https://www.googleapis.com/auth/drive"),
                       dict(scope=""), dict(token_type="Basic"), dict(access_token="")):
            with self.subTest(change=change):
                self.respond(dict(self.grant, **change))
                with self.assertRaises(ValueError):
                    drive.configure(self.tmp, self.fields)
                self.assertEqual(self.http.call_count, 1)
                self.assertEqual(list(self.tmp.iterdir()), [])

    def test_reject_wrong_shared_unowned_or_unwritable_folder(self):
        for change in (dict(id="another-folder"), dict(mimeType="application/octet-stream"),
                       dict(ownedByMe=False), dict(shared=True), dict(trashed=True),
                       dict(isAppAuthorized=False), dict(capabilities={"canAddChildren": False})):
            with self.subTest(change=change):
                self.respond(self.grant, dict(self.folder, **change))
                with self.assertRaises(ValueError):
                    drive.configure(self.tmp, self.fields)
                self.assertEqual(self.http.call_count, 2)
                self.assertEqual(list(self.tmp.iterdir()), [])

    def test_manual_decryption_pins_name_and_excludes_ambient_credentials(self):
        os.environ["UNRELATED"] = "synthetic"
        self.run.return_value.stdout = json.dumps(self.fields).encode()
        self.respond(self.grant, self.folder)
        drive.resolve(self.tmp)
        self.run.assert_called_once_with(
            ["systemd-creds", "decrypt", "--refuse-null", "--name=lucidity-drive", drive.CREDENTIAL, "-"],
            stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
            check=True, timeout=15, env={"PATH": os.environ["PATH"]})
        self.assertTrue((self.tmp / "rclone.conf").is_file())

    def test_incomplete_or_unexpected_credential_fails_before_network(self):
        os.environ["CREDENTIALS_DIRECTORY"] = str(self.root)
        for bundle in ({}, dict(self.fields, extra="bad"), b"malformed"):
            (self.root / "lucidity-drive").write_bytes(
                bundle if isinstance(bundle, bytes) else json.dumps(bundle).encode())
            with self.assertRaises(ValueError):
                drive.resolve(self.tmp)
        self.http.assert_not_called()
        self.run.assert_not_called()
        self.assertEqual(list(self.tmp.iterdir()), [])
