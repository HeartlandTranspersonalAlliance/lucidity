"""Check the two public Matrix discovery documents and the apex homepage."""

import argparse
import json
import re
import sys
from http.client import HTTPException
from urllib.error import HTTPError
from urllib.request import HTTPRedirectHandler, Request, build_opener

APEX = "https://heartlandta.org"
EXPECTED = {
    "/.well-known/matrix/client": {"m.homeserver": {"base_url": "https://matrix.heartlandta.org"}},
    "/.well-known/matrix/server": {"m.server": "matrix.heartlandta.org:443"},
}


class NoRedirect(HTTPRedirectHandler):
    def redirect_request(self, req, fp, code, msg, headers, newurl):
        # Let urllib report the original status as an HTTPError.
        return None


def fetch(path):
    headers = {"User-Agent": "Lucidity-Matrix-Discovery/1"}
    if path in EXPECTED:
        headers.update({"Accept": "application/json", "Origin": "https://app.element.io"})
    request = Request(APEX + path, headers=headers)
    limit = 16384 if path in EXPECTED else 2 * 1024 * 1024
    with build_opener(NoRedirect()).open(request, timeout=15) as response:
        body = response.read(limit + 1)
        if len(body) > limit:
            raise ValueError("response exceeds size limit")
        return response.status, response.headers, body


def unique_keys(pairs):
    obj = dict(pairs)
    if len(obj) != len(pairs):
        raise ValueError("duplicate JSON key")
    return obj


def verify(path, status, headers, body, *, baseline=False):
    if status != 200:
        raise ValueError(f"expected HTTP 200, got {status}")
    types = headers.get_all("Content-Type", [])
    if len(types) != 1:
        raise ValueError("expected one Content-Type header")
    media = types[0].strip().lower()
    utf8 = r'(?:\s*;\s*charset\s*=\s*(?:"utf-8"|utf-8))?'
    text = body.decode("utf-8")
    if path == "/":
        if not re.fullmatch("text/html" + utf8, media):
            raise ValueError("expected an HTML homepage")
        if not re.search(r"<title[^>]*>[^<]*Heartland Transpersonal Alliance", text, re.I):
            raise ValueError("missing Heartland homepage title")
    else:
        allowed = ["application/json"]
        if baseline:
            allowed.append("application/octet-stream")
        if not any(re.fullmatch(kind + utf8, media) for kind in allowed):
            raise ValueError(f"expected {' or '.join(allowed)}, got {media!r}")
        if headers.get_all("Access-Control-Allow-Origin") != ["*"]:
            raise ValueError("expected exactly one Access-Control-Allow-Origin: *")
        if json.loads(text, object_pairs_hook=unique_keys) != EXPECTED[path]:
            raise ValueError("unexpected Matrix discovery document")
    return media


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--baseline", action="store_true",
                        help="allow GitHub Pages' octet-stream MIME type for preflight or rollback only")
    args = parser.parse_args(argv)
    if args.baseline:
        print("Baseline only. This check permits application/octet-stream.")
    failed = False
    for path in (*EXPECTED, "/"):
        try:
            media = verify(path, *fetch(path), baseline=args.baseline)
            print(f"OK {APEX}{path} 200 {media}")
        except HTTPError as error:
            failed = True
            print(f"FAIL {APEX}{path} HTTP {error.code}", file=sys.stderr)
        except (OSError, HTTPException, ValueError, RecursionError) as error:
            failed = True
            print(f"FAIL {APEX}{path} {error}", file=sys.stderr)
    return int(failed)


if __name__ == "__main__":
    sys.exit(main())
