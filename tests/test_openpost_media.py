"""Exercise the NixOS-generated media proxy entirely on loopback with synthetic data."""

from contextlib import closing
from http.client import HTTPConnection
from http.server import BaseHTTPRequestHandler, HTTPServer
from pathlib import Path
import socket
import subprocess
import sys
import tempfile
import threading
import time

HOST = "127.0.0.1"
TYPES = {"jpg": "image/jpeg", "png": "image/png", "webp": "image/webp",
         "mp4": "video/mp4", "mov": "video/quicktime", "svg": "image/svg+xml"}
FILES = {f"/media/00000000-0000-4000-8000-{i:012x}": ext for i, ext in enumerate(TYPES)}
QUERY = "?exp=2000000000&sig=" + "a" * 64
DATA = b"synthetic media"
CALLS = []


class Origin(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def do_GET(self):
        CALLS.append((self.command, self.path, dict(self.headers)))
        path, _, query = self.path.partition("?")
        kind = FILES.get(path.rsplit(".", 1)[0])
        if not kind or "?" + query != QUERY:
            self.send_error(401 if kind else 404)
            return
        partial = self.headers.get("Range") == "bytes=0-2"
        data = DATA[:3] if partial else DATA
        self.send_response(206 if partial else 200)
        self.send_header("Content-Type", TYPES[kind])
        self.send_header("Content-Length", str(len(data)))
        self.send_header("Cache-Control", "public, max-age=900")
        self.send_header("Set-Cookie", "fake=1")
        if partial:
            self.send_header("Content-Range", f"bytes 0-2/{len(DATA)}")
        self.end_headers()
        if self.command == "GET":
            self.wfile.write(data)

    do_HEAD = do_GET


def exercise(port):
    def check(url, status, method="GET", byte_range=None, calls=(), anonymous=False):
        CALLS.clear()
        headers = {} if anonymous else {
            "Cookie": "openpost_session=fake", "Authorization": "Bearer fake",
            "Cf-Access-Jwt-Assertion": "fake", "X-Forwarded-For": "192.0.2.1",
        }
        if byte_range:
            headers["Range"] = byte_range
        with closing(HTTPConnection(HOST, port, timeout=3)) as conn:
            conn.request(method, url, headers=headers)
            res = conn.getresponse()
            body = res.read()
        assert res.status == status, (method, url, res.status, status)
        assert [m for m, _, _ in CALLS] == list(calls), CALLS
        for verb, target, sent in CALLS:
            assert target == url and sent["Host"] == "openpost.example.org"
            assert set(sent) <= {"Host", "Connection", "X-Forwarded-Proto", "Range"}, sent
            assert sent.get("Range") == (byte_range if verb == "GET" else None)
        if url.startswith("/media/"):
            assert res.getheader("Cache-Control") == "private, no-store"
            assert res.getheader("X-Content-Type-Options") == "nosniff"
            assert "sandbox" in res.getheader("Content-Security-Policy")
            assert res.getheader("Set-Cookie") is None
        if status == 206:
            assert body == DATA[:3] and res.getheader("Content-Range") == f"bytes 0-2/{len(DATA)}"
        elif status == 200:
            assert body == (b"" if method == "HEAD" else DATA)
        else:
            assert DATA not in body

    for path, ext in FILES.items():
        if ext != "svg":
            check(path + "." + ext + QUERY, 200, calls=("HEAD", "GET"))
    base = next(iter(FILES))
    link = base + ".jpg" + QUERY
    check(link, 200, "HEAD", calls=("HEAD", "HEAD"), anonymous=True)
    check(link, 200, calls=("HEAD", "GET"), anonymous=True)
    check(base + ".jpg", 404, anonymous=True)
    check(link[:-1] + "b", 404, "HEAD", calls=("HEAD",), anonymous=True)
    check(link, 206, byte_range="bytes=0-2", calls=("HEAD", "GET"))
    check(link, 416, byte_range="bytes=0-2,5-9")
    for method in ("POST", "PUT", "DELETE", "OPTIONS"):
        check(link, 404, method)
    for bad in (link[:-1] + "b", link.replace("2000000000", "1000000000"),
                link.replace("4000", "4100"), link.replace(".jpg", ".png"),
                list(FILES)[-1] + ".jpg" + QUERY):
        check(bad, 404, calls=("HEAD",))
    for bad in (base, base + ".jpg", base + ".svg" + QUERY, base + "/thumb/sm" + QUERY,
                link + "&token=fake", link + "&exp=2000000000", link + "&sig=fake",
                link[:-1], link.replace(".jpg", "%2ejpg"), "/_lucidity_media_check",
                "/@lucidity_media_read", "/api/v1/ready"):
        check(bad, 404)


def run(nginx, source):
    with tempfile.TemporaryDirectory() as tmp, HTTPServer((HOST, 0), Origin) as origin:
        with socket.socket() as reserved:
            reserved.bind((HOST, 0))
            port = reserved.getsockname()[1]
            config = Path(source).read_text().replace("/run/nginx/nginx.pid", "nginx.pid")
            config = config.replace("127.0.0.1:18189", f"{HOST}:{port}")
            config = config.replace("127.0.0.1:8090", f"{HOST}:{origin.server_port}")
            conf = Path(tmp) / "nginx.conf"
            conf.write_text("master_process off;\n" + config)
        thread = threading.Thread(target=origin.serve_forever, daemon=True)
        thread.start()
        try:
            with subprocess.Popen([nginx, "-p", tmp, "-e", "stderr", "-c", str(conf)]) as proc:
                try:
                    for _ in range(100):
                        if proc.poll() is not None:
                            raise RuntimeError("nginx failed to start")
                        try:
                            with socket.create_connection((HOST, port), timeout=1):
                                break
                        except ConnectionRefusedError:
                            time.sleep(.02)
                    else:
                        raise RuntimeError("nginx did not become ready")
                    exercise(port)
                finally:
                    proc.terminate()
                    try:
                        proc.wait(timeout=3)
                    except subprocess.TimeoutExpired:
                        proc.kill()
        finally:
            origin.shutdown()
            thread.join()
        log = (Path(tmp) / "probe.log").read_text()
        assert "/api/v1/ready" in log and "/media/" not in log and "sig=" not in log
    print("Signed media proxy loopback checks passed")


if __name__ == "__main__":
    run(*sys.argv[1:])
