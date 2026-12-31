"""Offline release, replay, maintenance and recovery tests with synthetic stores."""

import base64
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
from types import SimpleNamespace
import unittest
from unittest.mock import Mock, patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "scripts"))
import gitops  # noqa: E402


def candidate(number, image="a"):
    return {
        "revision": str(number) * 40,
        "toplevel": f"/nix/store/{str(number) * 32}-nixos-system-lucidity-26.05",
        "images": {"openpost": "ghcr.io/getopenpost/openpost@sha256:" + image * 64},
    }


def manifest(number):
    return dict(candidate(number), sequence=number, schema=1, maintenance=False,
                channel="lucidity/production")


class ReleaseTests(unittest.TestCase):
    def setUp(self):
        self.tmp = self.enterContext(tempfile.TemporaryDirectory())
        self.path = Path(self.tmp, "release.json")
        self.objects = {}
        self.enterContext(patch.dict(os.environ, LUCIDITY_RELEASE_BUCKET="fixture",
                                     LUCIDITY_RELEASE_KEY="arn:fixture"))
        self.enterContext(patch.object(gitops, "aws", side_effect=self.mock_aws))

    def mock_aws(self, service, operation, *args):
        def arg(name):
            return args[args.index("--" + name) + 1]

        if service == "kms":
            self.assertEqual(arg("message-type"), "DIGEST")
            self.assertEqual(arg("signing-algorithm"), "RSASSA_PSS_SHA_256")
            digest = Path(arg("message").removeprefix("fileb://")).read_bytes()
            self.assertEqual(len(digest), 32)
            # Simulate KMS binding the signature to the bytes of the digest.
            response = dict(SigningAlgorithm=gitops.ALGORITHM, KeyId="arn:fixture")
            if operation == "sign":
                return dict(response, Signature=base64.b64encode(digest).decode())
            self.assertEqual(operation, "verify")
            actual = Path(arg("signature").removeprefix("fileb://")).read_bytes()
            return dict(response, SignatureValid=actual == digest)

        self.assertEqual(service, "s3api")
        self.assertEqual(arg("bucket"), "fixture")
        if operation == "list-objects-v2":
            self.assertEqual(arg("prefix"), gitops.CHANNEL)
            return {"KeyCount": int(gitops.CHANNEL in self.objects)}
        key = arg("key")
        if operation == "get-object":
            args[-1].write_bytes(self.objects[key])
            return {"ETag": '"previous"'}
        self.assertEqual(operation, "put-object")
        if key in self.objects:
            self.assertEqual(key, gitops.CHANNEL)
            self.assertEqual(arg("if-match"), '"previous"')
        else:
            self.assertEqual(arg("if-none-match"), "*")
        self.objects[key] = arg("body").read_bytes()
        return {}

    def publish(self, data, sequence, maintenance=False):
        self.path.write_bytes(gitops.encode(data))
        gitops.publish(SimpleNamespace(artifact=self.path, revision=data["revision"],
                                       sequence=sequence, maintenance=maintenance))

    def test_publish_verify_and_replay(self):
        self.publish(candidate(1), 1)
        self.assertEqual(gitops.channel()[0], manifest(1))
        self.assertEqual(self.objects["releases/1.json"], self.objects[gitops.CHANNEL])
        self.publish(candidate(2), 2)
        self.assertEqual(gitops.channel()[0], manifest(2))
        with self.assertRaisesRegex(ValueError, "replay"):
            self.publish(candidate(1), 1)
        self.assertEqual(gitops.channel()[0], manifest(2))

    def test_signature_and_identity(self):
        self.publish(candidate(1), 1)
        with patch.dict(os.environ, LUCIDITY_RELEASE_KEY="arn:wrong"):
            with self.assertRaisesRegex(ValueError, "identity"):
                gitops.channel()
        forged = json.loads(self.objects[gitops.CHANNEL])
        forged["manifest"]["maintenance"] = True
        self.objects[gitops.CHANNEL] = gitops.encode(forged)
        with self.assertRaisesRegex(ValueError, "signature"):
            gitops.channel()

    def test_invalid_artifacts_fail_before_signing(self):
        for change in ({"revision": "main"}, {"images": {"app": "registry/app:latest"}},
                       {"toplevel": "/bin/sh"}, {"toplevel": candidate(1)["toplevel"] + "/.."},
                       {"toplevel": candidate(1)["toplevel"].replace("lucidity", "lucidity-test")},
                       {"toplevel": candidate(1)["toplevel"] + ".drv"},
                       {"channel": "test"}):
            with self.subTest(change=change), self.assertRaises(ValueError):
                self.publish(dict(candidate(1), **change), 1)
        self.path.write_bytes(gitops.encode(candidate(1)))
        with self.assertRaisesRegex(ValueError, "revision mismatch"):
            gitops.publish(SimpleNamespace(artifact=self.path, revision=candidate(2)["revision"]))
        self.assertFalse(self.objects)

    def test_maintenance_is_signed(self):
        self.publish(candidate(1), 1)
        changed = candidate(2, image="c")
        with self.assertRaisesRegex(ValueError, "maintenance"):
            self.publish(changed, 2)
        self.publish(changed, 3, maintenance=True)
        self.assertIs(gitops.channel()[0]["maintenance"], True)


class BootstrapTests(unittest.TestCase):
    def setUp(self):
        tmp = Path(self.enterContext(tempfile.TemporaryDirectory()))
        self.enterContext(patch.dict(os.environ, AWS_REGION="us-east-2",
            LUCIDITY_RELEASE_BUCKET="release", LUCIDITY_BACKUP_BUCKET="restic",
            LUCIDITY_DATA_VOLUME="vol-0123456789abcdef0",
            LUCIDITY_RELEASE_KEY="arn:aws:kms:us-east-2:000000000000:key/" + "0" * 36))
        self.disk = Mock()
        self.disk.stat.return_value.st_mode = 0o060000
        self.disk.samefile.return_value = True
        self.channel = self.enterContext(patch.object(gitops, "channel"))
        self.enterContext(patch.multiple(gitops, DATA=tmp / "data", COORDINATES=tmp / "env",
                                         Path=Mock(return_value=self.disk)))
        self.command = self.enterContext(patch.object(gitops, "run", side_effect=self.run_disk))
        self.kind = ""
        self.formats = 0

    def run_disk(self, command, *args, **kwargs):
        if command == "wipefs":
            return self.kind
        if command == "lsblk":
            if "SERIAL" in args:
                return "vol0123456789abcdef0"
            return "disk" if "TYPE" in args else ""
        if command == "mkfs.ext4":
            self.formats += 1
            self.kind = "ext4"
        if command == "blkid":
            return self.kind if "TYPE" in args else "LUCIDITY_DATA"
        return ""

    def test_format_once_and_preserve_coordinates(self):
        gitops.bootstrap()
        gitops.bootstrap()
        self.assertEqual(self.formats, 1)
        self.assertIn("LUCIDITY_BACKUP_BUCKET=restic", gitops.COORDINATES.read_text())
        self.assertEqual(gitops.COORDINATES.stat().st_mode & 0o777, 0o600)
        with patch.dict(os.environ, LUCIDITY_RELEASE_BUCKET="changed"):
            with self.assertRaisesRegex(ValueError, "coordinates"):
                gitops.bootstrap()

    def test_bad_signature_or_existing_data_never_formats(self):
        self.channel.side_effect = ValueError("bad signature")
        with self.assertRaisesRegex(ValueError, "signature"):
            gitops.bootstrap()
        self.command.assert_not_called()
        self.channel.side_effect = None
        self.kind = "xfs"
        with self.assertRaisesRegex(ValueError, "filesystem"):
            gitops.bootstrap()
        self.assertEqual(self.formats, 0)
        self.assertFalse(gitops.COORDINATES.exists())

    def test_wrong_disk_or_missing_mount_stops_before_write(self):
        with patch.dict(os.environ, LUCIDITY_DATA_VOLUME="vol-0123456789abcdef1"):
            with self.assertRaisesRegex(ValueError, "disk serial"):
                gitops.bootstrap()
        with self.assertRaisesRegex(ValueError, "without the data volume"):
            gitops.save({})
        with self.assertRaisesRegex(ValueError, "refusing to format"):
            gitops.ensure_data(remount=True)
        self.assertEqual(self.formats, 0)

    def test_remount_after_vendor_rollback_never_reformats(self):
        self.kind = "ext4"
        gitops.ensure_data(remount=True)
        self.command.assert_any_call("mount", "-o", "nodev,nosuid,noatime", self.disk, gitops.DATA)
        self.assertEqual(self.formats, 0)


class RealizationTests(unittest.TestCase):
    def test_cache_signature_and_architecture_gate(self):
        path = Path(self.enterContext(tempfile.TemporaryDirectory()))
        release = dict(manifest(1), toplevel=str(path))
        gitops.atomic_write(path / "etc/lucidity/images.json", gitops.encode(release["images"]))
        (path / "etc/lucidity/firmware-mode").write_text("legacy-bios")
        (path / "system").write_text("x86_64-linux")
        with patch.object(gitops, "run") as command, patch.object(gitops, "EFI", path / "efi"):
            self.assertEqual(gitops.realize(release), path)
            realize, verify = command.call_args_list
            self.assertIn("--add-root", realize.args)
            self.assertIn(gitops.CACHE_KEY, realize.args)
            self.assertEqual(verify.args[:3], ("nix", "store", "verify"))
            self.assertIn(gitops.CACHE_KEY, verify.args)
            gitops.EFI.mkdir()
            with self.assertRaisesRegex(ValueError, "firmware"):
                gitops.realize(release)
            (path / "system").write_text("aarch64-linux")
            with self.assertRaisesRegex(ValueError, "architecture"):
                gitops.realize(release)


class ActivationTests(unittest.TestCase):
    def setUp(self):
        self.base = Path(self.enterContext(tempfile.TemporaryDirectory()))
        self.current = self.base / "running"
        self.current.symlink_to(self.base)
        self.calls = []
        self.channel = self.enterContext(patch.object(gitops, "channel"))
        self.ensure_data = self.enterContext(patch.object(gitops, "ensure_data"))
        self.enterContext(patch.multiple(gitops, ROOTS=self.base / "roots",
                                         STATE=self.base / "state.json", CURRENT=self.current))
        self.run = self.enterContext(patch.object(gitops, "run", side_effect=self.command))
        self.realize = self.enterContext(patch.object(gitops, "realize", side_effect=self.closure))
        self.enterContext(patch("time.sleep"))
        self.fault = None

    def closure(self, release):
        root = self.base / str(release["sequence"])
        if not root.exists():
            root.mkdir()
            for path in ("initrd", "kernel"):
                (root / path).symlink_to(self.base / path)
        return root

    def command(self, command, *args, **kwargs):
        self.calls.append((command, *args))
        if command == "/etc/lucidity/health" and self.fault:
            raise self.fault
        if Path(command).name == "switch-to-configuration" and args[0] != "boot":
            self.current.unlink()
            self.current.symlink_to(Path(command).parent.parent)
        if Path(command).name == "podman":
            return self.state()["pending"]["candidate"]["images"][args[-1]]
        return ""

    def state(self):
        return json.loads(gitops.STATE.read_bytes())

    def deploy(self, number):
        self.channel.return_value = (manifest(number), "etag")
        gitops.reconcile(self.state() if gitops.STATE.exists() else {"floor": 0, "history": []})

    def test_keep_three_and_reject_stale(self):
        for number in range(1, 5):
            self.deploy(number)
        self.assertEqual(self.state()["history"], [manifest(i) for i in (4, 3, 2)])
        self.assertEqual(len(list(gitops.ROOTS.iterdir())), 3)
        commands = [Path(c[0]).name for c in self.calls]
        self.assertLess(commands.index("health"), commands.index("nix-env"))
        self.assertLess(commands.index("systemd-run"), commands.index("switch-to-configuration"))
        with self.assertRaisesRegex(ValueError, "stale"):
            self.deploy(3)
        with patch.object(gitops, "CURRENT", Path(manifest(4)["toplevel"])):
            self.deploy(4)
        self.assertEqual(self.realize.call_count, 4)

    def test_bad_health_quarantines_without_adopting_boot_default(self):
        self.deploy(1)
        self.fault = subprocess.CalledProcessError(1, "fixture")
        with self.assertRaises(subprocess.CalledProcessError):
            self.deploy(2)
        self.assertEqual(self.current.resolve(), self.closure(manifest(1)))
        self.assertEqual(self.state()["quarantined"], manifest(2))
        self.assertNotIn((self.closure(manifest(2)) / "bin/switch-to-configuration", "boot"),
                         self.calls)
        with self.assertRaisesRegex(ValueError, "quarantined"):
            self.deploy(2)
        self.fault = None
        self.deploy(3)
        self.assertIsNone(self.state()["quarantined"])

    def test_interrupted_activation_and_manual_rollback(self):
        self.deploy(1)
        self.fault = KeyboardInterrupt()
        with self.assertRaises(KeyboardInterrupt):
            self.deploy(2)
        self.assertIn("pending", self.state())
        gitops.recover(self.state())
        self.ensure_data.assert_any_call(remount=True)
        self.assertNotIn("pending", self.state())
        self.assertEqual(self.current.resolve(), self.closure(manifest(1)))
        self.fault = None
        self.deploy(3)
        gitops.deploy(self.state(), manifest(1), rollback=True)
        self.assertEqual(self.state()["history"], [manifest(1)])
        self.assertEqual(self.state()["floor"], 3)
        with self.assertRaisesRegex(ValueError, "quarantined"):
            self.deploy(3)

    def test_boot_and_state_changes_need_maintenance(self):
        self.deploy(1)
        changed = dict(manifest(2), images=candidate(2, image="b")["images"])
        with self.assertRaisesRegex(ValueError, "maintenance"):
            gitops.deploy(self.state(), changed)
        (self.closure(manifest(2)) / "initrd").unlink()
        with self.assertRaisesRegex(ValueError, "maintenance"):
            self.deploy(2)
        self.channel.return_value = (dict(changed, maintenance=True), "etag")
        gitops.reconcile(self.state())
        self.assertEqual(self.state()["floor"], 2)

    def test_detect_drift_before_trial_and_before_recovery(self):
        self.deploy(1)
        actual_images = self.current / "etc/lucidity/images.json"
        gitops.atomic_write(actual_images, gitops.encode(candidate(1, image="c")["images"]))
        with self.assertRaisesRegex(ValueError, "data compatibility"):
            self.deploy(2)
        unsafe = dict(self.state(), pending={
            "candidate": manifest(2), "previous": str(self.current), "maintenance": False,
        })
        with self.assertRaisesRegex(ValueError, "data compatibility"):
            gitops.recover(unsafe)


if __name__ == "__main__":
    unittest.main()
