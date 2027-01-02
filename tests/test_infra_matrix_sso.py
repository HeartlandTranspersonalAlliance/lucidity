"""Synthetic OpenTofu JSON only. Never print a policy or an import ARN."""

import json
from pathlib import Path
import subprocess
import unittest


SCRIPTS = Path(__file__).resolve().parents[1] / "scripts"
ARN = "arn:aws:secretsmanager:us-east-2:123456789012:secret:lucidity/production/matrix-sso-Ab12Cd"
SECRET = 'module.deployment.aws_secretsmanager_secret.runtime["matrix-sso"]'
HOST = "module.deployment.aws_iam_role_policy.host"


def role(extra=()):
    return {
        "role": "lucidity-production-nixos-host",
        "name": "lucidity-runtime",
        "policy": json.dumps({"Version": "2012-10-17", "Statement": [{
            "Effect": "Allow", "Action": ["secretsmanager:GetSecretValue", "secretsmanager:DescribeSecret"],
            "Resource": ["existing", *extra],
            "Condition": {"Bool": {"aws:SecureTransport": "true"}},
        }, {"Effect": "Allow", "Action": "kms:Verify", "Resource": "existing-key"}]}),
    }


class MatrixImport(unittest.TestCase):
    def setUp(self):
        self.secret = {"actions": ["no-op"], "importing": {"id": ARN},
                       "after": {"arn": ARN, "name": "lucidity/production/matrix-sso"}}
        self.host = {"actions": ["update"], "before": role(), "after": role([ARN])}
        self.plan = {"variables": {"stage": {"value": "edge"}}, "resource_changes": [
            {"address": SECRET, "change": self.secret}, {"address": HOST, "change": self.host}]}

    def check(self, expected=None):
        result = subprocess.run(
            ["jq", "-e", "-L", str(SCRIPTS), 'include "infra-matrix-sso"; matrix_sso_import | visible_changes'],
            input=json.dumps(self.plan), text=True, capture_output=True, check=False)
        if expected is None:
            self.assertNotEqual(result.returncode, 0)
        else:
            self.assertEqual(result.returncode, 0)
            self.assertEqual(json.loads(result.stdout), expected)
        self.assertNotIn(ARN, result.stdout + result.stderr)

    def test_exact_import_and_later_noop(self):
        self.check([{"address": SECRET, "actions": ["import"]}, {"address": HOST, "actions": ["update"]}])
        del self.secret["importing"]
        self.host.update(before=role([ARN]), actions=["no-op"])
        self.check([])

    def test_refuse_different_identity_or_extra_access(self):
        self.host["after"] = role([ARN, "*"])
        self.check()
        self.host["after"] = role([ARN])
        self.secret["importing"]["id"] = ARN.replace("matrix-sso", "matrix")
        self.check()

    def test_refuse_metadata_change_and_unrelated_write(self):
        self.secret["actions"] = ["update"]
        self.check()
        self.secret["actions"] = ["no-op"]
        self.plan["resource_changes"].append({"address": "other", "change": {"actions": ["create"]}})
        self.check()

    def test_staged_tag_and_import_defaults_only(self):
        tags = {"Environment": "production", "Project": "lucidity"}
        before = dict(self.secret["after"], tags_all=tags, kms_key_id="unchanged",
                      recovery_window_in_days=None, force_overwrite_replica_secret=None)
        after = dict(before, tags_all=dict(tags, ManagedBy="OpenTofu"),
                     recovery_window_in_days=30, force_overwrite_replica_secret=False)
        self.secret.update(actions=["update"], before=before, after=after, after_unknown={})
        self.check([{"address": SECRET, "actions": ["import", "update"]},
                    {"address": HOST, "actions": ["update"]}])
        for field, value in (("kms_key_id", "different"), ("tags_all", dict(tags, ManagedBy="other")),
                             ("description", "changed"), ("recovery_window_in_days", 7),
                             ("force_overwrite_replica_secret", True)):
            self.secret["after"] = dict(after, **{field: value})
            self.check()
        self.secret["after"] = after
        self.secret["after_unknown"] = {"policy": True}
        self.check()
        self.secret["after_unknown"] = {}
        self.secret["actions"] = ["delete", "create"]
        self.check()

    def test_unrelated_non_import_summaries_keep_actions(self):
        self.plan["resource_changes"] = [{"address": "other", "change": {"actions": ["delete", "create"]}}]
        self.check([{"address": "other", "actions": ["delete", "create"]}])
