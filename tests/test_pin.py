"""Offline image update checks. No registry credentials, Git or network required."""

import json
from pathlib import Path
import sys
import tempfile
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "scripts"))
import pin  # noqa: E402


OLD = "sha256:" + "1" * 64
NEW = "sha256:" + "2" * 64
CHILD = "sha256:" + "3" * 64
SHA = "d" * 40
ACCOUNT = "123456789012"


class PinTests(unittest.TestCase):
    def setUp(self):
        root = Path(self.enterContext(tempfile.TemporaryDirectory()))
        self.enterContext(patch.object(pin, "DEPLOYMENTS", root))
        self.query = self.enterContext(patch.object(pin, "query"))
        self.paths = [root / f"{env}.json" for env in ("production", "test")]
        for p in self.paths:
            p.write_text(json.dumps({
                "environment": p.stem,
                "region": "us-east-2",
                "keep": {"unrelated": True},
                "ecr_apps": {"blog": "owner/blog"},
                "workloads": {
                    "site": {"repository": "ghcr.io/org/site", "version": "v1.0.0",
                             "digest": OLD, "platform": "linux/amd64"},
                    "blog": {"repository": f"{ACCOUNT}.dkr.ecr.us-east-2.amazonaws.com/lucidity/apps/blog",
                             "version": "a" * 40, "digest": OLD, "platform": "linux/amd64"},
                }
            }))

    def test_multiarch_update_and_rerun(self):
        self.query.return_value = {
            "digest": NEW, "manifests": [
                {"digest": CHILD, "platform": {"os": "linux", "architecture": "amd64"}},
                {"digest": OLD, "platform": {"os": "linux", "architecture": "arm64"}},
            ],
        }
        self.assertEqual(pin.update("registry", "site", "v1.1.0"), "public")
        resolved = pin.update("resolve", "site", "v1.1.0")
        self.assertEqual(resolved, NEW)
        self.assertEqual(self.query.call_args.args[-1], "ghcr.io/org/site:v1.1.0")
        before = [json.loads(p.read_text()) for p in self.paths]
        pin.update("write", "site", "v1.1.0", resolved)
        for p, doc in zip(self.paths, before):
            doc["workloads"]["site"].update(version="v1.1.0", digest=NEW)
            self.assertEqual(json.loads(p.read_text()), doc)
        first = [p.read_bytes() for p in self.paths]
        pin.update("write", "site", "v1.1.0", resolved)
        self.assertEqual(first, [p.read_bytes() for p in self.paths])

    def test_stale_or_malformed_input_fails_before_lookup(self):
        for name, version in [("unknown", SHA), ("site", "latest"), ("site", "v1.2.3\ncommand"),
                              ("../site", "v1.0.0"), ("blog", "main")]:
            with self.assertRaises(ValueError):
                pin.update("resolve", name, version)
        self.paths[1].write_text(self.paths[1].read_text().replace("ghcr.io/org/site", "ghcr.io/other/app"))
        with self.assertRaises(ValueError):
            pin.update("resolve", "site", "v1.2.0")
        self.query.assert_not_called()

    def test_existing_platform_pin_is_unchanged(self):
        self.query.return_value = {"digest": NEW, "manifests": [
            {"digest": OLD, "platform": {"os": "linux", "architecture": "amd64"}}
        ]}
        self.assertEqual(pin.update("resolve", "site", "v1.0.0"), OLD)

    def test_untrusted_digest_or_platform(self):
        for response in ({"digest": "latest"}, {"digest": NEW, "manifests": []},
                         {"digest": NEW, "manifests": [{"digest": CHILD, "platform": {
                             "os": "linux", "architecture": "arm64"}}]}):
            self.query.return_value = response
            with self.assertRaises(ValueError):
                pin.update("resolve", "site", "v2.0.0")
        self.query.side_effect = [{"digest": NEW}, {"architecture": "amd64", "os": "linux"}]
        self.assertEqual(pin.update("resolve", "site", "v2.0.0"), NEW)
        self.assertEqual(self.query.call_args.args[-1], f"ghcr.io/org/site${NEW}")

    def test_retagged_release_and_digest_injection_do_not_write(self):
        before = [p.read_bytes() for p in self.paths]
        for digest in [NEW, "", "sha256:abc", NEW + "\nname=value"]:
            with self.assertRaises(ValueError):
                pin.update("write", "site", "v1.0.0", digest)
        self.assertEqual(before, [p.read_bytes() for p in self.paths])

    def test_private_ecr_confirmation(self):
        self.query.return_value = {"imageDetails": [{
            "registryId": ACCOUNT, "repositoryName": "lucidity/apps/blog",
            "imageTags": [SHA], "imageDigest": NEW,
        }]}
        self.assertEqual(pin.update("registry", "blog", SHA), ACCOUNT)
        self.assertEqual(pin.update("resolve", "blog", SHA, NEW), NEW)
        self.assertIn("imageTag=" + SHA, self.query.call_args.args)
        with self.assertRaises(ValueError):
            pin.update("resolve", "blog", SHA, OLD)
        self.query.return_value["imageDetails"][0]["repositoryName"] = "lucidity/apps/other"
        with self.assertRaises(ValueError):
            pin.update("resolve", "blog", SHA, NEW)
