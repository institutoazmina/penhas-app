"""Disposable localhost proxy: block signed uploads while keeping auth reachable.

Usage: python3 e2e/android/upload_gate.py GATE_FILE
Listens on 127.0.0.1:18001 and forwards to the isolated backend on 18000.
Existence of GATE_FILE makes signed-record POSTs return 503.
With --hold, requests wait up to 180 seconds for POST /release and create
GATE_FILE.with_suffix(".held") when a request enters the gate.
No headers, tokens, or bodies are logged.
"""
import http.client
import sys
import threading
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

gate = Path(sys.argv[1])
hold = "--hold" in sys.argv[2:]
released = threading.Event()


class Handler(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def forward(self):
        if hold and self.command == "POST" and self.path == "/release":
            released.set()
            self.send_response(204)
            self.end_headers()
            return
        size = int(self.headers.get("Content-Length", "0"))
        body = self.rfile.read(size)
        if (gate.exists() and self.command == "POST"
                and self.path.split("?")[0].endswith("/records")):
            if hold:
                gate.with_suffix(".held").touch()
            if not hold or not released.wait(timeout=180):
                self.send_response(503)
                self.end_headers()
                self.wfile.write(b'{"error":"disposable_upload_gate"}')
                return
        connection = http.client.HTTPConnection("127.0.0.1", 18000, timeout=20)
        try:
            headers = {k: v for k, v in self.headers.items()
                       if k.lower() not in ("host", "connection", "transfer-encoding")}
            connection.request(self.command, self.path, body, headers)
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


ThreadingHTTPServer(("127.0.0.1", 18001), Handler).serve_forever()
