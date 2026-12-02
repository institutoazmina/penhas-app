import http.client
import importlib
import io
from pathlib import Path
import sys
import tempfile
import threading
import unittest
from unittest.mock import Mock, patch


class UploadGateTests(unittest.TestCase):
    def test_fixture_routes_rebuild_uuid_and_bounded_queries(self):
        gate, _ = self.load_gate()
        session = "ABCDEF12-1111-4111-8111-111111111111"
        prefix = "/me/audio-capture/v1/sessions/"
        for method, path in (
                ("POST", "/login"), ("GET", "/me"), ("GET", "/me/guardioes"),
                ("GET", "/me/audios"), ("GET", "/me/unread-notif-count"),
                ("GET", "/me/audio-capture/v1/identity"),
                ("POST", "/me/audio-capture/v1/keys")):
            with self.subTest(method=method, path=path):
                self.assertEqual(gate.fixture_target(method, path), path)
        for method, suffix in (
                ("POST", "records"), ("POST", "records/upload"), ("GET", "records"),
                ("POST", "events"), ("GET", "events"), ("POST", "export")):
            with self.subTest(method=method, suffix=suffix):
                self.assertEqual(gate.fixture_target(method, prefix + session + "/" + suffix),
                                 prefix + session.lower() + "/" + suffix)
        self.assertEqual(
            gate.fixture_target("POST", "/login?app_version=Android%2016%2FGoogle%20Pixel%2F1.0"),
            "/login?app_version=Android+16%2FGoogle+Pixel%2F1.0")
        self.assertEqual(gate.fixture_target("GET", "/timeline?rows=100"), "/timeline?rows=100")
        self.assertEqual(gate.fixture_target("GET", prefix + session + "/records?after=12"),
                         prefix + session.lower() + "/records?after=12")
        for target in (prefix + "invalid/records", prefix + session + "/records/../export",
                       prefix + session + "/records%2fupload", "/%256cogin",
                       "/login?app_version=%252e%252e", "/login?app_version=a%0db",
                       "/login?app_version=x&redirect=http://evil.test",
                       "/login?app_version=" + "a" * 201,
                       prefix + session + "/records?retry=-1",
                       prefix + session + "/records?retry=1000",
                       prefix + session + "/records?retry=%D9%A1"):
            with self.subTest(target=target), self.assertRaises(ValueError):
                gate.fixture_target("POST", target)

    def test_signed_routes_gate_both_record_formats_with_queries(self):
        gate, _ = self.load_gate()
        handler = object.__new__(gate.Handler)
        handler.server = Mock(hold=False)
        handler.server.gate.exists.return_value = True
        handler.command = "POST"
        prefix = "/me/audio-capture/v1/sessions/11111111-1111-4111-8111-111111111111"
        for route in ("/records", "/records/upload"):
            for query in ("", "?retry=1"):
                target = prefix + route + query
                with self.subTest(target=target):
                    self.assertTrue(handler.blocked(target))
                    handler.server.hold = True
                    handler.server.released.wait.return_value = False
                    self.assertTrue(handler.blocked(target))
                    handler.server.released.wait.assert_called_with(timeout=180)
                    handler.server.released.wait.return_value = True
                    self.assertFalse(handler.blocked(target))
                    handler.server.hold = False
        for target in ("/login", "/login?next=/records/upload", prefix,
                       prefix + "/records/upload/status", prefix + "/records/uploads"):
            with self.subTest(target=target):
                self.assertFalse(handler.blocked(target))
        handler.command = "GET"
        self.assertFalse(handler.blocked(prefix + "/records/upload"))
        handler.command = "POST"
        handler.server.gate.exists.return_value = False
        self.assertFalse(handler.blocked(prefix + "/records/upload"))

    def load_gate(self):
        # Also permits the old import-time server to be tested without listening.
        sys.modules.pop("upload_gate", None)
        with patch.object(sys, "argv", ["upload_gate.py", "unused"]), \
                patch("http.server.ThreadingHTTPServer") as server:
            module = importlib.import_module("upload_gate")
        # Restore the real base class after the import-side-effect check.
        if not server.called:
            module = importlib.reload(module)
        return module, server

    def test_import_does_not_start_server(self):
        _, server = self.load_gate()
        server.assert_not_called()

    def test_only_origin_form_targets_can_reach_fixed_backend(self):
        gate, _ = self.load_gate()
        for target in ("http://evil.test/records", "//evil.test/records",
                       "/\\evil.test/records", "/%2f%2fevil.test", "/records#fragment",
                       "/records\r\nHost: evil.test", "evil.test:443"):
            with self.subTest(target=target), self.assertRaises(ValueError):
                gate.origin_target(target)
        self.assertEqual(gate.origin_target("/sessions/123/records?retry=1"),
                         "/sessions/123/records?retry=1")

    def test_invalid_requests_and_blocked_uploads_never_reach_backend(self):
        gate, _ = self.load_gate()
        with tempfile.TemporaryDirectory() as directory:
            marker = Path(directory, "blocked")
            marker.touch()
            server = gate.GateServer(marker, port=0)
            thread = threading.Thread(target=server.serve_forever, daemon=True)
            thread.start()
            try:
                cases = [
                    ("GET", "http://evil.test/private", {}, 400),
                    ("GET", "/%2f%2fevil.test", {}, 400),
                    ("GET", "/maintenance/housekeeping", {}, 400),
                    ("POST", "/me", {}, 400),
                    ("POST", "/me/audio-capture/v1/identity", {}, 400),
                    ("GET", "/me/audio-capture/v1/sessions/11111111-1111-4111-8111-111111111111/records/upload", {}, 400),
                    ("POST", "/release", {}, 404),
                    ("GET", "/me/../maintenance/housekeeping", {}, 400),
                    ("GET", "/me/%2e%2e/maintenance/housekeeping", {}, 400),
                    ("GET", "/me/%252e%252e/maintenance/housekeeping", {}, 400),
                    ("GET", "/me?redirect=/maintenance/housekeeping", {}, 400),
                    ("POST", "/login?app_version=a&app_version=b", {}, 400),
                    ("POST", "/records", {"Content-Length": "-1"}, 400),
                    ("POST", "/records", {"Transfer-Encoding": "chunked"}, 400),
                    ("POST", "/me/audio-capture/v1/sessions/11111111-1111-4111-8111-111111111111/records", {}, 503),
                    ("POST", "/me/audio-capture/v1/sessions/11111111-1111-4111-8111-111111111111/records?retry=1", {}, 503),
                    ("POST", "/me/audio-capture/v1/sessions/11111111-1111-4111-8111-111111111111/records/upload",
                     {"Content-Type": "multipart/form-data; boundary=test"}, 503),
                    ("POST", "/me/audio-capture/v1/sessions/11111111-1111-4111-8111-111111111111/records/upload?retry=1",
                     {"Content-Type": "multipart/form-data; boundary=test"}, 503),
                ]
                with patch.object(gate.http.client, "HTTPConnection") as upstream:
                    response = upstream.return_value.getresponse.return_value
                    response.status = 200
                    response.read.return_value = b"unexpected forwarding"
                    response.getheaders.return_value = []
                    for method, target, headers, expected in cases:
                        with self.subTest(target=target, headers=headers):
                            client = REAL_HTTP_CONNECTION("127.0.0.1", server.server_port, timeout=3)
                            client.request(method, target, body=b"", headers=headers)
                            response = client.getresponse()
                            self.assertEqual(response.status, expected)
                            response.read()
                            client.close()
                    upstream.assert_not_called()
            finally:
                server.shutdown()
                server.server_close()
                thread.join()

    def test_auth_and_redirect_responses_stay_on_fixed_backend(self):
        gate, _ = self.load_gate()
        with tempfile.TemporaryDirectory() as directory:
            marker = Path(directory, "blocked")
            marker.touch()
            server = gate.GateServer(marker, port=0)
            thread = threading.Thread(target=server.serve_forever, daemon=True)
            thread.start()
            try:
                with patch.object(gate.http.client, "HTTPConnection") as upstream:
                    response = upstream.return_value.getresponse.return_value
                    response.status = 302
                    response.read.return_value = b""
                    response.getheaders.return_value = [("Location", "http://evil.test/")]
                    client = REAL_HTTP_CONNECTION("127.0.0.1", server.server_port, timeout=3)
                    client.request("POST", "/login?app_version=Android%2016%2FPixel%2F1.0", body=b"test-only",
                                   headers={"Host": "evil.test"})
                    result = client.getresponse()
                    self.assertEqual(result.status, 302)
                    result.read()
                    client.close()
                    upstream.assert_called_once_with("127.0.0.1", 18000, timeout=20)
                    request = upstream.return_value.request.call_args
                    self.assertEqual(request.args[:3], (
                        "POST", "/login?app_version=Android+16%2FPixel%2F1.0", b"test-only"))
                    self.assertNotIn("Host", request.args[3])
            finally:
                server.shutdown()
                server.server_close()
                thread.join()

    def test_gate_blocks_upload_releases_and_forwards_without_secrets_in_logs(self):
        gate, _ = self.load_gate()
        with tempfile.TemporaryDirectory() as directory:
            marker = Path(directory, "blocked")
            marker.touch()
            server = gate.GateServer(marker, hold=True, port=0)
            thread = threading.Thread(target=server.serve_forever, daemon=True)
            thread.start()
            try:
                with patch.object(gate.http.client, "HTTPConnection") as upstream, \
                        patch("sys.stderr", new_callable=io.StringIO) as logs:
                    response = upstream.return_value.getresponse.return_value
                    response.status = 201
                    response.read.return_value = b'{}'
                    response.getheaders.return_value = []
                    # The shared module is patched; use the original client saved below.
                    client = REAL_HTTP_CONNECTION("127.0.0.1", server.server_port, timeout=3)
                    client.request("POST", "/release", body=b"")
                    self.assertEqual(client.getresponse().status, 204)
                    client.close()
                    client = REAL_HTTP_CONNECTION("127.0.0.1", server.server_port, timeout=3)
                    client.request("POST", "/me/audio-capture/v1/sessions/11111111-1111-4111-8111-111111111111/records",
                                   body=b"audio",
                                   headers={"Authorization": "secret"})
                    result = client.getresponse()
                    self.assertEqual(result.status, 201)
                    result.read()
                    client.close()
                    self.assertTrue(marker.with_suffix(".held").exists())
                    upstream.assert_called_once_with("127.0.0.1", 18000, timeout=20)
                    self.assertEqual(logs.getvalue(), "")
            finally:
                server.shutdown()
                server.server_close()
                thread.join()


REAL_HTTP_CONNECTION = http.client.HTTPConnection


if __name__ == "__main__":
    unittest.main()
