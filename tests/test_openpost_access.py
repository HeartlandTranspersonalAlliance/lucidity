"""Local keys, synthetic identities and a fake HTTPS endpoint only."""

from contextlib import redirect_stderr
import io
import json
from pathlib import Path
import sys
import time
import unittest
from unittest.mock import Mock, patch

from cryptography.hazmat.primitives.asymmetric import rsa
import jwt

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "scripts"))
import openpost_access as access


AUD = "a" * 64


def jwks(key, kid):
    public = json.loads(jwt.algorithms.RSAAlgorithm.to_jwk(key.public_key()))
    return json.dumps({"keys": [dict(public, kid=kid, alg="RS256", use="sig")]}).encode()


class AccessTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.key = rsa.generate_private_key(public_exponent=65537, key_size=2048)
        cls.next_key = rsa.generate_private_key(public_exponent=65537, key_size=2048)

    def setUp(self):
        self.verifier = access.Verifier("test-team", AUD)
        now = int(time.time())
        self.claims = {
            "iss": "https://test-team.cloudflareaccess.com", "aud": [AUD],
            "iat": now - 1, "nbf": now - 1, "exp": now + 300, "sub": "test-person",
            "type": "app", "email": "test@psychedelickc.org",
        }
        self.https = self.enterContext(patch.object(access, "HTTPSConnection"))
        self.response = self.https.return_value.getresponse.return_value
        self.response.status = 200
        self.response.read.return_value = jwks(self.key, "first")

    def sign(self, key=None, kid="first", **claims):
        return jwt.encode(self.claims | claims, key or self.key, algorithm="RS256", headers={"kid": kid})

    def test_signed_identity_and_fixed_jwks_endpoint(self):
        self.assertTrue(self.verifier.allows(self.sign()))
        self.assertTrue(self.verifier.allows(self.sign(email="A.B@PSYCHEDELICKC.ORG")))
        self.https.assert_called_once_with("test-team.cloudflareaccess.com", timeout=3)
        self.https.return_value.request.assert_called_once_with("GET", "/cdn-cgi/access/certs")

    def test_rejects_wrong_identity_or_invalid_dates(self):
        for claim, value in [
            ("iss", "https://wrong.cloudflareaccess.com"), ("aud", ["b" * 64]),
            ("exp", 1), ("iat", 9000000000), ("nbf", 9000000000), ("type", "org"),
            ("sub", ""), ("common_name", "service"), ("email_verified", False),
            ("email", "fake@sub.psychedelickc.org"), ("email", "fake@psychedelickc.org.example"),
            ("email", "fake@heartlandta.org"), ("email", "user@other@psychedelickc.org"),
            ("email", "@psychedelickc.org"), ("email", None),
        ]:
            with self.subTest(claim=claim, value=value):
                self.assertFalse(self.verifier.allows(self.sign(**{claim: value})))
        for claim in self.claims:
            data = self.claims.copy()
            del data[claim]
            token = jwt.encode(data, self.key, algorithm="RS256", headers={"kid": "first"})
            self.assertFalse(self.verifier.allows(token))

    def test_malformed_or_unsigned_input_and_wrong_key(self):
        for token in [None, "", "bad", "x" * 16385, "a,b",
                      jwt.encode(self.claims, None, algorithm="none", headers={"kid": "first"}),
                      jwt.encode(self.claims, self.key, algorithm="RS256")]:
            self.assertFalse(self.verifier.allows(token))
        self.https.assert_not_called()
        self.assertFalse(self.verifier.allows(self.sign(key=self.next_key)))

    def test_rotating_keys_and_expired_cache(self):
        with patch.object(access.time, "monotonic") as clock:
            clock.return_value = 1
            initial = self.sign()
            rotated = self.sign(key=self.next_key, kid="second")
            self.assertTrue(self.verifier.allows(initial))
            self.assertFalse(self.verifier.allows(rotated))
            self.assertEqual(self.https.call_count, 1)
            clock.return_value = 20
            self.response.read.return_value = jwks(self.next_key, "second")
            self.assertTrue(self.verifier.allows(rotated))
            self.assertFalse(self.verifier.allows(initial))
            clock.return_value = 321
            self.https.side_effect = TimeoutError
            self.assertFalse(self.verifier.allows(rotated))
            self.assertFalse(self.verifier.allows(rotated))
            self.assertEqual(self.https.call_count, 3)

    def test_bad_configuration_or_redirect_is_denied(self):
        for team, aud in [("", AUD), ("team.example", AUD), ("test-team", ""), ("test-team", "x" * 64)]:
            with self.assertRaises(ValueError):
                access.Verifier(team, aud)
        self.response.status = 302
        self.assertFalse(self.verifier.allows(self.sign()))
        self.https.assert_called_once()

    def test_http_response_is_empty_and_errors_are_private(self):
        token = self.sign()
        header = b"Cf-Access-Jwt-Assertion: " + token.encode() + b"\r\n"
        for path, headers, status in [
                (b"/verify", header, b"204"), (b"/verify", header * 2, b"403"),
                (b"/verify", b"", b"403"), (b"/verify?private=1", header, b"403")]:
            request = Mock()
            request.makefile.return_value = io.BytesIO(b"GET " + path + b" HTTP/1.0\r\n" + headers + b"\r\n")
            output = io.BytesIO()
            request.sendall.side_effect = output.write
            logs = io.StringIO()
            with redirect_stderr(logs):
                access.Check(request, "", Mock(verifier=self.verifier))
            self.assertEqual(logs.getvalue(), "")
            self.assertEqual(output.getvalue().split()[1], status)
            self.assertTrue(output.getvalue().endswith(b"\r\n\r\n"))
            self.assertNotIn(token.encode(), output.getvalue())


if __name__ == "__main__":
    unittest.main()
