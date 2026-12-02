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
import re
import threading
import uuid
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from urllib.parse import parse_qsl, unquote, urlencode, urlsplit


# Fixture login/profile setup and read-only mainboard/help-center dependencies.
# Configuration is returned by GET /me; there is no wildcard /config proxy.
STATIC_ROUTES = {
    ("POST", "/login"): {"app_version": r"[A-Za-z0-9 ._()/+-]{1,200}"},
    ("GET", "/me"): {},
    ("GET", "/me/guardioes"): {},
    ("GET", "/me/audios"): {},
    ("GET", "/me/unread-notif-count"): {},
    ("GET", "/me/preferences"): {},
    ("GET", "/filter-tags"): {},
    ("GET", "/filter-skills"): {},
    ("GET", "/timeline"): {"rows": r"(?:[1-9]\d?|100)"},
    ("GET", "/me/audio-capture/v1/identity"): {},
    ("POST", "/me/audio-capture/v1/keys"): {},
    ("POST", "/release"): {},
}
SESSION_ROUTES = {
    ("POST", "records"): {"retry": r"\d{1,3}"},
    ("POST", "records/upload"): {"retry": r"\d{1,3}"},
    ("GET", "records"): {"after": r"\d{1,9}"},
    ("POST", "events"): {},
    ("GET", "events"): {},
    ("POST", "export"): {},
}


def origin_target(target):
    """Accept an origin-form path, never a URL, authority or ambiguous separator."""
    decoded = unquote(target)
    if (not decoded.startswith("/") or decoded.startswith("//")
            or "\\" in decoded or "#" in decoded
            or any(ord(char) < 32 or ord(char) == 127 for char in decoded)
            or any(ord(char) <= 32 for char in target)):
        raise ValueError("Invalid request target")
    parts = urlsplit(target)
    if parts.scheme or parts.netloc:
        raise ValueError("Only origin-form request targets are allowed")
    return target


def fixture_query(query, allowed):
    pairs = parse_qsl(query, keep_blank_values=True, strict_parsing=True, max_num_fields=4)
    result = {}
    for key, value in pairs:
        if (key not in allowed or key in result
                or not re.fullmatch(allowed[key], value, flags=re.ASCII)
                or ".." in value):
            raise ValueError("Query not allowed for fixture route")
        result[key] = value
    return "?" + urlencode(result) if result else ""


def fixture_target(method, target):
    """Rebuild a bounded fixture endpoint, never forward caller-selected API paths."""
    if len(target) > 1024:
        raise ValueError("Request target too long")
    parts = urlsplit(origin_target(target))
    # No fixture path requires escapes. Reject even double-encoded traversal
    # instead of relying on how many times the backend decodes a request.
    if "%" in parts.path or any(part in (".", "..") for part in parts.path.split("/")):
        raise ValueError("Encoded paths and dot segments are not allowed")
    for (verb, path), query in STATIC_ROUTES.items():
        if method == verb and parts.path == path:
            return path + fixture_query(parts.query, query)
    match = re.fullmatch(
        r"/me/audio-capture/v1/sessions/([0-9a-fA-F-]{36})/(records/upload|records|events|export)",
        parts.path)
    if not match:
        raise ValueError("Route not allowed for fixture")
    session = str(uuid.UUID(match[1]))
    for (verb, suffix), query in SESSION_ROUTES.items():
        if method == verb and match[2] == suffix:
            return ("/me/audio-capture/v1/sessions/" + session + "/" + suffix
                    + fixture_query(parts.query, query))
    raise ValueError("Method not allowed for fixture route")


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
            target = fixture_target(self.command, self.path)
            size = self.body_size()
        except ValueError:
            self.send_error(400, "Invalid request")
            return
        if target == "/release":
            if not self.server.hold:
                self.send_error(404, "Hold mode is disabled")
                return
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
