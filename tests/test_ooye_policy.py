"""Run the same pairing validator as the service pre-start check."""
import json
import subprocess
import unittest


class PairingPolicy(unittest.TestCase):
    def accepts(self, *modes, **extra):
        keys = [str(10**17 + i) for i in range(len(modes))]
        policy = {
            "guild_id": "1000000000000000000", "space_id": "!space",
            "rooms": {k: f"!room{i}" for i, k in enumerate(keys)},
            "channels": dict(zip(keys, modes)), **extra,
        }
        check = subprocess.run(
            ["jq", "-ef", "scripts/ooye-policy.jq"], input=json.dumps(policy),
            capture_output=True, text=True, check=False,
        )
        self.assertIn(check.returncode, (0, 1), check.stderr)
        return check.returncode == 0

    def test_normal_modes(self):
        self.assertTrue(self.accepts())
        self.assertTrue(self.accepts("private_test"))
        self.assertTrue(self.accepts("chat", "read_only"))
        self.assertFalse(self.accepts("public"))
        self.assertFalse(self.accepts("chat", retain_private_test=True))

    def test_one_explicit_announcement(self):
        self.assertTrue(self.accepts("announcement"))
        self.assertTrue(self.accepts("announcement", "read_only", "chat"))
        self.assertFalse(self.accepts("announcements"))
        self.assertFalse(self.accepts("announcement", "chat", "announcement"))
        modes = ["private_test", "read_only", "announcement"] + ["chat"] * 11
        self.assertFalse(self.accepts(*modes))
        self.assertTrue(self.accepts(*modes, retain_private_test=True))
        self.assertFalse(self.accepts(*modes, "announcement", retain_private_test=True))

    def test_keep_one_locked_pair(self):
        modes = ["private_test", "read_only", "read_only"] + ["chat"] * 11
        self.assertTrue(self.accepts(*modes, retain_private_test=True))
        self.assertFalse(self.accepts(*modes))
        self.assertFalse(self.accepts(*modes, retain_private_test="true"))
        self.assertFalse(self.accepts(*modes, "private_test", retain_private_test=True))
        self.assertFalse(self.accepts("private_test", "private_test"))
        self.assertFalse(self.accepts("private_test", "chat", retain_private_test=True,
                         rooms={"100000000000000000": "!same", "100000000000000001": "!same"}))
