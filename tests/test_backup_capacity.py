"""Offline checks for staging a copy of each configured backup source."""

import fcntl
import json
import os
from pathlib import Path
import subprocess
import tempfile
from types import SimpleNamespace
import unittest
from unittest.mock import patch

from scripts import backup_capacity as capacity


def contract(*sources):
    return {
        "environment": "production", "postgres": False,
        "sources": [{"unit": path.name + ".service", "statePath": str(path)} for path in sources],
    }


class BackupCapacityTests(unittest.TestCase):
    def setUp(self):
        self.root = Path(self.enterContext(tempfile.TemporaryDirectory()))
        self.mount = self.root / "data"
        self.mount.mkdir()
        self.images = self.root / "images.json"
        self.images.write_bytes(b"{}" + b" " * 8190)
        self.fs = SimpleNamespace(f_blocks=500, f_bavail=40, f_bfree=90, f_frsize=4096, f_bsize=8192)
        self.enterContext(patch("os.statvfs", return_value=self.fs))

    def test_staging_matches_separate_copies_of_configured_trees(self):
        app = self.mount / "openpost"
        private = self.root / "private" / "ntfy-sh"
        app.mkdir()
        private.mkdir(parents=True)
        ntfy = self.root / "ntfy-sh"
        ntfy.symlink_to(private)
        unrelated = self.mount / "unrelated"
        unrelated.mkdir()
        (unrelated / "large").write_bytes(b"x" * 200_000)
        nested = app / "link"
        nested.symlink_to(unrelated)
        data = app / "data"
        data.write_bytes(b"a" * 16384)
        (app / "alias").hardlink_to(data)
        copy = private / "copy"
        copy.hardlink_to(data)

        # cp -a preserves hardlinks within a single invocation only. The
        # ntfy root is dereferenced, while a nested link stays a link.
        staged = sum(path.lstat().st_blocks * 512 for path in
                     (app, nested, data, private, copy, self.images))
        with patch.object(subprocess, "run", wraps=subprocess.run) as du:
            result = capacity.measure(contract(app, ntfy), self.mount, self.images)
        self.assertCountEqual([call.args[0] for call in du.call_args_list], [
            ["du", "-s", "-B1", "--", str(path.resolve())] for path in (app, private, self.images)
        ])
        expected = {
            "size_bytes": 500 * 4096, "available_bytes": 40 * 4096,
            "staging_bytes": staged, "projected_free_bytes": 40 * 4096 - staged,
        }
        for key, value in expected.items():
            self.assertIs(type(result[key]), int)
            self.assertEqual(result[key], value, key)

    def test_missing_or_unsupported_inputs_do_not_underestimate_staging(self):
        app = self.mount / "openpost"
        app.mkdir()
        for settings in (contract(), dict(contract(app), postgres=True),
                         contract(app, self.mount / "missing")):
            with self.subTest(settings=settings), self.assertRaises((OSError, subprocess.CalledProcessError, ValueError)):
                capacity.measure(settings, self.mount, self.images)

    @unittest.skipIf(os.geteuid() == 0, "root can read mode 000 directories")
    def test_unreadable_source_fails(self):
        blocked = self.mount / "blocked"
        blocked.mkdir()
        (blocked / "data").write_text("synthetic")
        self.addCleanup(blocked.chmod, 0o700)
        blocked.chmod(0)
        with self.assertRaises((OSError, subprocess.CalledProcessError, ValueError)):
            capacity.measure(contract(blocked), self.mount, self.images)

    def test_backup_starting_during_scan_blocks_free_space_sample(self):
        app = self.mount / "openpost"
        app.mkdir()
        lock = self.root / "gitops.lock"
        with lock.open("a") as held, lock.open() as reader:
            def allocate(path):
                if path == app:
                    fcntl.flock(held, fcntl.LOCK_EX | fcntl.LOCK_NB)
                return 4096

            with patch.object(capacity, "allocated", side_effect=allocate), self.assertRaises(BlockingIOError):
                capacity.measure(contract(app), self.mount, self.images, reader)
            os.statvfs.assert_not_called()

    def test_collection_does_not_refresh_stale_output_on_lock_or_error(self):
        app = self.mount / "openpost"
        app.mkdir()
        settings = contract(app)
        source = self.root / "backup.json"
        source.write_text(json.dumps(settings))
        lock = self.root / "gitops.lock"
        output = self.root / "capacity.prom"
        args = (source, self.mount, self.images, lock, output)
        metrics = dict(size_bytes=100000, available_bytes=32100,
                       staging_bytes=12300, projected_free_bytes=19800)
        self.enterContext(patch("os.path.ismount", return_value=True))
        measure = self.enterContext(patch.object(capacity, "measure", return_value=metrics.copy()))
        self.assertIs(capacity.collect(*args), True)
        measure.assert_called_once()
        self.assertEqual(measure.call_args.args[:3], (settings, self.mount, self.images))
        previous = output.read_text()
        for key, value in metrics.items():
            self.assertIn(f"lucidity_backup_{key} {value}", previous.splitlines())
        self.assertRegex(previous, r"(?m)^lucidity_backup_projection_timestamp_seconds [1-9][0-9]*(?:\.[0-9]+)?$")
        os.utime(output, (1, 1))
        measure.reset_mock()
        with lock.open("a") as held:
            fcntl.flock(held, fcntl.LOCK_EX)
            self.assertIs(capacity.collect(*args), False)
            measure.assert_not_called()
        self.assertEqual(output.read_text(), previous)
        self.assertEqual(output.stat().st_mtime, 1)
        measure.side_effect = OSError("synthetic read failure")
        self.assertIs(capacity.collect(*args), False)
        measure.assert_called_once()
        self.assertEqual(output.read_text(), previous)
        self.assertEqual(output.stat().st_mtime, 1)
