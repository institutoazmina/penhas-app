"""Disposable localhost proxy: block signed uploads while keeping auth reachable.

Usage: python3 e2e/android/upload_gate.py GATE_FILE
Listens on 127.0.0.1:18001 and forwards to the isolated backend on 18000.
Existence of GATE_FILE makes signed-record POSTs return 503.
With --hold, requests wait up to 180 seconds for POST /release and create
GATE_FILE.with_suffix(".held") when a request enters the gate.
No headers, tokens, or bodies are logged.
"""
import argparse
import http.client
import threading
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from urllib.parse import unquote, urlsplit


def origin_target(target):
    """Accept an origin-form path, never a URL, authority or ambiguous separator."""
    decoded = unquote(target)
    if (not decoded.startswith("/") or decoded.startswith("//")
            or "\\" in decoded or "#" in decoded
            or any(ord(char) <= 32 or ord(char) == 127 for char in decoded)):
        raise ValueError("Invalid request target")
    parts = urlsplit(target)
    if parts.scheme or parts.netloc:
        raise ValueError("Only origin-form request targets are allowed")
    return target


class GateServer(ThreadingHTTPServer):
    def __init__(self, gate, hold=False, port=18001):
        self.gate = gate
        self.hold = hold
        self.released = threading.Event()
        # Intentional HTTP on literal loopback only: disposable test credentials
        # over local ADB reverse, never a LAN/public listener (see README).
        super().__init__(("127.0.0.1", port), Handler)


class Handler(BaseHTTPRequestHandler):
    def log_message(self, *args):
        # Base logging includes request URLs, which may contain test credentials.
        return

    def forward(self):
        try:
            target = origin_target(self.path)
            size = self.body_size()
        except ValueError:
            self.send_error(400, "Invalid request")
            return
        if self.server.hold and self.command == "POST" and target == "/release":
            self.server.released.set()
            self.send_response(204)
            self.end_headers()
            return
        body = self.rfile.read(size)
        if self.blocked(target):
            self.send_response(503)
            self.end_headers()
            self.wfile.write(b'{"error":"disposable_upload_gate"}')
            return
        self.proxy(target, body)

    def body_size(self):
        sizes = self.headers.get_all("Content-Length", [])
        if self.headers.get("Transfer-Encoding") or len(sizes) > 1:
            raise ValueError("Ambiguous request framing")
        value = sizes[0] if sizes else "0"
        if not value.isascii() or not value.isdecimal() or not 0 <= int(value) <= 64 * 1024 * 1024:
            raise ValueError("Invalid body size")
        return int(value)

    def blocked(self, target):
        if not (self.server.gate.exists() and self.command == "POST"
                and target.split("?")[0].endswith(("/records", "/records/upload"))):
            return False
        if not self.server.hold:
            return True
        self.server.gate.with_suffix(".held").touch()
        return not self.server.released.wait(timeout=180)

    def proxy(self, target, body):
        # Fixed numeric destination; no DNS, environment proxies or redirect following.
        connection = http.client.HTTPConnection("127.0.0.1", 18000, timeout=20)
        try:
            headers = {k: v for k, v in self.headers.items()
                       if k.lower() not in ("host", "connection", "transfer-encoding")}
            connection.request(self.command, target, body, headers)
            response = connection.getresponse()
            data = response.read()
            self.send_response(response.status)
            for name, value in response.getheaders():
                if name.lower() not in ("transfer-encoding", "connection", "content-length"):
                    self.send_header(name, value)
            self.send_header("Content-Length", str(len(data)))
            self.end_headers()
            self.wfile.write(data)
        finally:
            connection.close()

    do_GET = forward
    do_POST = forward


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("gate", type=Path)
    parser.add_argument("--hold", action="store_true")
    args = parser.parse_args()
    with GateServer(args.gate, args.hold) as server:
        server.serve_forever()


if __name__ == "__main__":
    main()
