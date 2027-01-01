"""Verify Cloudflare Access application JWTs for Nginx over a systemd socket."""

from contextlib import closing
from http.client import HTTPSConnection
from http.server import BaseHTTPRequestHandler
import json
import os
import re
import socket
from socketserver import UnixStreamServer
import sys
import time

import jwt


class Verifier:
    def __init__(self, team, audience):
        if (not re.fullmatch(r"[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?", team)
                or not re.fullmatch(r"[a-f0-9]{64}", audience)):
            raise ValueError
        self.host = team + ".cloudflareaccess.com"
        self.audience = audience
        self.keys = {}
        self.expires = self.refresh_after = 0

    def fetch(self):
        # Only the provisioned HTTPS endpoint is trusted. No redirects, proxy
        # environment, inbound tokens, or URLs supplied by JWT headers.
        with closing(HTTPSConnection(self.host, timeout=3)) as connection:
            connection.request("GET", "/cdn-cgi/access/certs")
            response = connection.getresponse()
            if response.status != 200:
                raise ValueError
            data = response.read(65537)
            if len(data) > 65536:
                raise ValueError
        keys = jwt.PyJWKSet.from_dict(json.loads(data)).keys
        return {k.key_id: k.key for k in keys if k.key_type == "RSA"
                and k.algorithm_name == "RS256" and k.public_key_use in (None, "sig")}

    def key(self, kid):
        now = time.monotonic()
        if (now >= self.expires or kid not in self.keys) and now >= self.refresh_after:
            # Throttle unknown key IDs and failed refreshes. Never use stale keys.
            self.refresh_after = now + 15
            self.keys = self.fetch()
            self.expires = now + 300
        if now >= self.expires:
            raise ValueError
        return self.keys[kid]

    def allows(self, token):
        if not token or len(token) > 16384 or "," in token:
            return False
        try:
            header = jwt.get_unverified_header(token)
            kid = header.get("kid")
            if header["alg"] != "RS256" or not isinstance(kid, str) or not kid:
                return False
            claims = jwt.decode(
                token, self.key(kid), algorithms=["RS256"],
                issuer="https://" + self.host, audience=self.audience,
                options={"require": ["iss", "aud", "exp", "nbf", "iat", "type", "sub", "email"]},
            )
            # Access signs the IdP-verified email. Require Google as the only
            # sign-in method in the Access app. A service token has no user.
            return (claims["type"] == "app" and isinstance(claims["sub"], str)
                    and bool(claims["sub"].strip()) and "common_name" not in claims
                    and claims.get("email_verified", True) is True
                    and re.fullmatch(r"[a-z0-9._%+-]+@psychedelickc\.org", claims["email"],
                                     re.ASCII | re.IGNORECASE) is not None)
        except Exception:
            # Validation, malformed data, and JWKS errors all deny the request.
            return False


class Check(BaseHTTPRequestHandler):
    timeout = 5

    def log_message(self, *_):
        pass

    def do_GET(self):
        tokens = self.headers.get_all("Cf-Access-Jwt-Assertion", [])
        allowed = self.path == "/verify" and len(tokens) == 1 and self.server.verifier.allows(tokens[0])
        self.send_response_only(204 if allowed else 403)
        self.end_headers()


class Server(UnixStreamServer):
    def handle_error(self, *_):
        # Suppress socketserver's default traceback, which can include inputs.
        pass


def main():
    if os.environ.get("LISTEN_PID") != str(os.getpid()) or os.environ.get("LISTEN_FDS") != "1":
        raise ValueError
    verifier = Verifier(os.environ["ACCESS_TEAM"], os.environ["ACCESS_AUDIENCE"])
    with Server(None, Check, bind_and_activate=False) as server:
        server.socket.close()
        server.socket = socket.socket(fileno=3)
        server.verifier = verifier
        server.serve_forever()


if __name__ == "__main__":
    try:
        main()
    except Exception:
        sys.exit("OpenPost Access verifier unavailable. Check service settings.")
