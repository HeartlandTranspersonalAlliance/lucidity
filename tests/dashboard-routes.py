"""Exercise the generated dashboard routes and real verifier using local signing keys."""

from contextlib import closing
from http.client import HTTPConnection
import importlib.util
from pathlib import Path
import socket
import subprocess
import sys
import tempfile
import threading
import time

from cryptography.hazmat.primitives.asymmetric import rsa
import jwt


def run(nginx, source, root, verifier):
    spec = importlib.util.spec_from_file_location("access", verifier)
    access = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(access)
    key = rsa.generate_private_key(public_exponent=65537, key_size=2048)
    now = int(time.time())

    def token(audience):
        return jwt.encode({
            "iss": "https://test-team.cloudflareaccess.com", "aud": [audience],
            "iat": now - 1, "nbf": now - 1, "exp": now + 300, "sub": "test-user",
            "type": "app", "email": "test@psychedelickc.org",
        }, key, algorithm="RS256", headers={"kid": "test"})

    valid = token("d" * 64)
    other_app = token("a" * 64)
    with tempfile.TemporaryDirectory() as tmp:
        sock = str(Path(tmp) / "access.sock")
        snapshot = Path(tmp) / "snapshot.json"
        snapshot.write_bytes(b'{"synthetic":true}')
        files = {"/": Path(root) / "index.html", "/snapshot.json": snapshot,
                 "/dashboard.css": Path(root) / "dashboard.css", "/dashboard.js": Path(root) / "dashboard.js"}
        with socket.socket() as reserved:
            reserved.bind(("127.0.0.1", 0))
            port = reserved.getsockname()[1]
            conf = Path(tmp) / "nginx.conf"
            config = Path(source).read_text().replace("/run/nginx/nginx.pid", "nginx.pid")
            config = config.replace("127.0.0.1:18190", f"127.0.0.1:{port}")
            config = config.replace("/run/lucidity-dashboard-access.sock", sock)
            config = config.replace("/run/lucidity-dashboard/snapshot.json", str(snapshot))
            conf.write_text("master_process off;\n" + config)

        def check(path, status, assertion=None, method="GET"):
            headers = {"Host": "dashboard.heartlandta.org", "X-Forwarded-For": "100.96.0.1",
                       "Cf-Access-Authenticated-User-Email": "test@psychedelickc.org"}
            if assertion:
                headers["Cf-Access-Jwt-Assertion"] = assertion
            with closing(HTTPConnection("127.0.0.1", port, timeout=3)) as conn:
                conn.request(method, path, headers=headers)
                res = conn.getresponse()
                body = res.read()
            assert res.status == status, (method, path, status, res.status)
            assert res.getheader("Cache-Control") == "private, no-store"
            assert res.getheader("X-Content-Type-Options") == "nosniff"
            assert res.getheader("Referrer-Policy") == "no-referrer"
            csp = res.getheader("Content-Security-Policy")
            assert "default-src 'none'" in csp and "frame-ancestors 'none'" in csp and "unsafe-" not in csp
            if status == 200:
                assert body == (b"" if method == "HEAD" else files[path.split("?", 1)[0]].read_bytes())
                if path.split("?", 1)[0] == "/snapshot.json":
                    assert res.getheader("Content-Type") == "application/json"
            else:
                assert b"synthetic" not in body

        with access.Server(sock, access.Check) as server:
            server.verifier = access.Verifier("test-team", "d" * 64)
            server.verifier.fetch = lambda: {"test": key.public_key()}
            thread = threading.Thread(target=server.serve_forever, daemon=True)
            thread.start()
            try:
                with subprocess.Popen([nginx, "-p", tmp, "-e", "stderr", "-c", str(conf)]) as proc:
                    try:
                        for _ in range(100):
                            if proc.poll() is not None:
                                raise RuntimeError("nginx failed to start")
                            try:
                                with socket.create_connection(("127.0.0.1", port), timeout=1):
                                    break
                            except ConnectionRefusedError:
                                time.sleep(.02)
                        else:
                            raise RuntimeError("nginx did not become ready")
                        for path in files:
                            check(path, 403)
                            check(path, 403, other_app)
                            check(path, 200, valid)
                            check(path, 200, valid, "HEAD")
                            check(path + "?query=ignored", 200, valid)
                            check(path + "?query=ignored", 403)
                            check(path, 404, valid, "POST")
                        for path in ("/index.html", "/_lucidity_dashboard_access", "/api/v1/query",
                                     "/snapshot%2ejson", "//snapshot.json",
                                     "/.temp", "/snapshot.json/"):
                            check(path, 404, valid)
                        snapshot.unlink()
                        check("/snapshot.json", 404, valid)
                        check("/snapshot.json", 403)
                        snapshot.symlink_to(files["/"])
                        check("/snapshot.json", 403, valid)
                        Path(sock).unlink()
                        check("/", 500, valid)
                    finally:
                        proc.terminate()
                        proc.wait(timeout=3)
            finally:
                server.shutdown()
                thread.join()


if __name__ == "__main__":
    run(*sys.argv[1:])
