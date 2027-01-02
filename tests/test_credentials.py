"""Exercise runtime credential isolation with synthetic values only."""

import json
import os
from pathlib import Path
import sys
import tempfile
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "scripts"))
import credentials


class CredentialTests(unittest.TestCase):
    def setUp(self):
        self.root = Path(self.enterContext(tempfile.TemporaryDirectory()))
        self.spec = dict(mode="0400", owner=os.getuid(), group=os.getgid(),
                         secretId="lucidity/test/monitoring", key="ntfy_alertmanager_token")
        self.meta = self.root / "metadata"
        self.meta.write_text(json.dumps({"alertmanager-ntfy": self.spec}))
        self.enterContext(patch.object(credentials, "ROOT", self.root))
        self.enterContext(patch.object(credentials, "TEST_KEYS", self.root / "synthetic"))
        self.enterContext(patch.object(credentials, "PROVIDER_TOKEN", self.root / "fixture"))
        self.runner = self.enterContext(patch.object(credentials.subprocess, "run"))
        self.enterContext(patch.object(sys, "argv", ["resolver", "test", str(self.meta)]))

    def test_vm_keys_are_stable_and_provision_a_write_only_publisher(self):
        credentials.main()
        config = self.root / "alertmanager-ntfy"
        token = json.loads(config.read_text())["ntfy"]["auth"]["token"]
        server = self.root / "ntfy-publisher"
        self.assertIn("publisher:lucidity-alerts:write-only", server.read_text())
        self.assertIn(f"publisher:{token}:alerts", server.read_text())
        credentials.main()
        self.assertEqual(json.loads(config.read_text())["ntfy"]["auth"]["token"], token)
        for path in (config, server):
            self.assertEqual(path.stat().st_mode & 0o777, 0o400)
        self.runner.assert_not_called()

    def test_cross_environment_and_path_references_fail_before_exec(self):
        for name, secret in (("valid", "lucidity/production/monitoring"), ("../escape", "lucidity/test/mock")):
            self.meta.write_text(json.dumps({name: dict(self.spec, secretId=secret)}))
            with self.assertRaises(ValueError):
                credentials.main()
        self.runner.assert_not_called()

    def test_vm_bridge_registration_is_scoped_and_stable(self):
        self.meta.write_text(json.dumps({
            "ooye-" + key: dict(self.spec, secretId="lucidity/test/ooye", key=key)
            for key in ("registration", "policy")
        }))
        credentials.main()
        policy = self.root / "ooye-policy"
        self.assertEqual(policy.stat().st_mode & 0o777, 0o400)
        self.assertEqual(json.loads(policy.read_text())["channels"], {})
        self.assertEqual(json.loads(policy.read_text())["rooms"], {})
        path = self.root / "ooye-registration"
        reg = json.loads(path.read_text())
        self.assertNotEqual(reg["hs_token"], reg["as_token"])
        self.assertEqual(reg["sender_localpart"], "_ooye_bot")
        self.assertEqual(reg["ooye"]["invite"], [])
        self.assertEqual(reg["ooye"]["server_name"], "test.heartlandta.org")
        self.assertEqual(reg["ooye"]["bridge_origin"], "https://test-bridge.heartlandta.org")
        self.assertEqual(reg["namespaces"]["users"], [
            {"exclusive": True, "regex": r"^@_ooye_.*:test\.heartlandta\.org$"}])
        credentials.main()
        self.assertEqual(json.loads(path.read_text()), reg)
        self.assertEqual(path.stat().st_mode & 0o777, 0o400)
        self.runner.assert_not_called()

    def test_rejects_unresolved_and_malformed_values(self):
        for value in ("", "{{resolve:unresolved}}", "invalid\nNTFY_ENABLE_SIGNUP=true"):
            with self.assertRaises(ValueError):
                credentials.write_one(self.root, "alertmanager-ntfy", self.spec, value)
        self.assertFalse((self.root / "ntfy-publisher").exists())

    def test_production_passes_a_reference_only_to_the_exec_wrapper(self):
        self.meta.write_text(json.dumps({"restic": dict(self.spec, secretId="lucidity/production/restic",
                                                        key="password")}))
        credentials.PROVIDER_TOKEN.write_text("synthetic")
        sys.argv[1] = "production"
        self.runner.return_value.returncode = 0
        credentials.main()
        self.runner.assert_called_once()
        args, options = self.runner.call_args
        self.assertEqual(args[0][:2], ["asm-exec", "--"])
        self.assertEqual(options["env"]["LUCIDITY_VALUE"],
                         "{{resolve:secretsmanager:lucidity/production/restic:SecretString:password}}")
        self.assertNotIn("synthetic", args[0])
        self.assertFalse((self.root / "restic").exists())


if __name__ == "__main__":
    unittest.main()
