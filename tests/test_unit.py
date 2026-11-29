"""Fast checks that need no root, network or WireGuard: CLI validation and the helper's pure logic."""

import asyncio
import base64
import http.server
import importlib.util
import os
from pathlib import Path
import shutil
import socket
import struct
import subprocess
import sys
import tempfile
import threading
import time
import unittest

ROOT = Path(__file__).resolve().parents[1]
SOURCE = ROOT / "install.sh"
BASH = shutil.which("bash")


def extract_helper(directory):
    """Write the embedded Python helper to DIRECTORY and import it."""
    text = SOURCE.read_text(encoding="utf-8")
    start = text.index("    cat <<'PY'\n") + len("    cat <<'PY'\n")
    end = text.index("\nPY\n", start)
    path = Path(directory) / "wgpair.py"
    path.write_text(text[start:end] + "\n", encoding="utf-8")
    spec = importlib.util.spec_from_file_location("wgpair", path)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


class HelperTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.temp = tempfile.TemporaryDirectory(prefix="wg-pair-test-")
        cls.wg = extract_helper(cls.temp.name)

    @classmethod
    def tearDownClass(cls):
        cls.temp.cleanup()

    def test_seal_round_trip(self):
        box = self.wg.seal("token123", {"a": 1}, b"ctx")
        nonce, payload = self.wg.unseal("token123", box, b"ctx")
        self.assertEqual(payload, {"a": 1})
        self.assertEqual(len(nonce), 16)

    def test_wrong_token_or_context_is_rejected(self):
        box = self.wg.seal("token123", {"a": 1}, b"ctx")
        for token, context in (("other", b"ctx"), ("token123", b"other")):
            with self.assertRaises(self.wg.PairError) as caught:
                self.wg.unseal(token, box, context)
            self.assertEqual(caught.exception.status, 403)

    def test_tampered_ciphertext_is_rejected(self):
        box = self.wg.seal("token123", {"a": 1}, b"ctx")
        data = bytearray(self.wg.b64d(box["data"]))
        data[0] ^= 1
        box["data"] = self.wg.b64e(bytes(data))
        with self.assertRaises(self.wg.PairError):
            self.wg.unseal("token123", box, b"ctx")

    def test_token_is_not_sent_in_clear(self):
        box = self.wg.seal("SecretToken42", {"name": "n"}, b"ctx")
        self.assertNotIn("SecretToken42", repr(box))

    def test_server_conf_round_trip_keeps_header(self):
        head = ["# wg-pair managed: server", "[Interface]", "PrivateKey = x"]
        peers = [{"name": "a", "pubkey": "K1=", "ip": "10.0.0.2"},
                 {"name": "b", "pubkey": "K2=", "ip": "10.0.0.3"}]
        text = self.wg.render_server_conf(head, peers)
        self.assertEqual(self.wg.parse_server_conf(text), (head, peers))

    def test_wg_key_pattern(self):
        self.assertTrue(self.wg.WGKEY_RE.match("xGHpd3CWZlnkdqvOtbfRc8A5uv4y6zKrvKP+d40sey8="))
        self.assertFalse(self.wg.WGKEY_RE.match("xGHpd3CWZlnkdqvOtbfRc8A5uv4y6zKrvKP+d40sey8"))
        self.assertFalse(self.wg.WGKEY_RE.match("bad\nkey"))

    def test_rand_token_alphabet(self):
        token = self.wg.rand_token(24)
        self.assertEqual(len(token), 24)
        self.assertTrue(token.isalnum())


def free_port():
    with socket.socket() as tcp, socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as udp:
        tcp.bind(("127.0.0.1", 0))
        port = tcp.getsockname()[1]
        udp.bind(("127.0.0.1", port))
        return port


class EchoHeaders(http.server.BaseHTTPRequestHandler):
    """Target server: answers with the request line and headers it received."""

    def do_GET(self):
        body = ("%s\n%s" % (self.requestline, self.headers)).encode()
        self.send_response(200)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, *args):
        pass


class ProxyTests(unittest.TestCase):
    """Runs the real SOCKS5/HTTP proxy on 127.0.0.1 against local target servers."""

    USER, PASS = "user1", "pass1"

    @classmethod
    def setUpClass(cls):
        cls.temp = tempfile.TemporaryDirectory(prefix="wg-pair-test-")
        cls.wg = extract_helper(cls.temp.name)
        cls.target = http.server.ThreadingHTTPServer(("127.0.0.1", 0), EchoHeaders)
        threading.Thread(target=cls.target.serve_forever, daemon=True).start()
        cls.tport = cls.target.server_address[1]
        cls.udp_echo = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        cls.udp_echo.bind(("127.0.0.1", 0))
        threading.Thread(target=cls._udp_echo, daemon=True).start()
        cls.port = free_port()
        cfg = cls.wg.proxy_config({
            "WGP_WG_IP": "127.0.0.1", "WGP_SOCKS_PORT": str(cls.port),
            "WGP_SOCKS_USER": cls.USER, "WGP_SOCKS_PASS": cls.PASS,
        })
        cls.cfg = cfg
        cls.loop = asyncio.new_event_loop()
        cls.server = cls.wg.start_proxy(cls.loop, cfg)
        threading.Thread(target=cls.loop.run_forever, daemon=True).start()

    @classmethod
    def _udp_echo(cls):
        while True:
            try:
                data, addr = cls.udp_echo.recvfrom(2048)
            except OSError:
                return
            cls.udp_echo.sendto(b"echo:" + data, addr)

    @classmethod
    def tearDownClass(cls):
        cls.loop.call_soon_threadsafe(cls.loop.stop)
        cls.target.shutdown()
        cls.udp_echo.close()
        cls.temp.cleanup()

    def connect(self):
        sock = socket.create_connection(("127.0.0.1", self.port), timeout=5)
        self.addCleanup(sock.close)
        return sock

    def recv_all(self, sock):
        chunks = []
        while True:
            data = sock.recv(65536)
            if not data:
                return b"".join(chunks)
            chunks.append(data)

    def socks_auth(self, sock, user=USER, password=PASS):
        sock.sendall(b"\x05\x01\x02")
        self.assertEqual(sock.recv(2), b"\x05\x02")
        sock.sendall(bytes([1, len(user)]) + user.encode() + bytes([len(password)]) + password.encode())
        return sock.recv(2)

    def socks_request(self, sock, command, host, port):
        sock.sendall(bytes([5, command, 0, 1]) + socket.inet_aton(host) + struct.pack(">H", port))
        reply = sock.recv(10)
        return reply[1], reply

    def basic(self, user=USER, password=PASS):
        return "Basic " + base64.b64encode(("%s:%s" % (user, password)).encode()).decode()

    def test_socks5_connect(self):
        sock = self.connect()
        self.assertEqual(self.socks_auth(sock), b"\x01\x00")
        code, _ = self.socks_request(sock, 1, "127.0.0.1", self.tport)
        self.assertEqual(code, 0)
        sock.sendall(b"GET /s HTTP/1.0\r\n\r\n")
        self.assertIn(b"GET /s HTTP/1.0", self.recv_all(sock))

    def test_socks5_wrong_password(self):
        self.assertEqual(self.socks_auth(self.connect(), password="bad"), b"\x01\x01")

    def test_socks5_refused_target(self):
        sock = self.connect()
        self.socks_auth(sock)
        code, _ = self.socks_request(sock, 1, "127.0.0.1", free_port())
        self.assertIn(code, (4, 5))

    def test_socks5_udp_associate(self):
        sock = self.connect()
        self.socks_auth(sock)
        code, reply = self.socks_request(sock, 3, "0.0.0.0", 0)
        self.assertEqual(code, 0)
        relay = (socket.inet_ntoa(reply[4:8]), struct.unpack(">H", reply[8:10])[0])
        udp = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        self.addCleanup(udp.close)
        udp.settimeout(5)
        target = self.udp_echo.getsockname()
        udp.sendto(b"\0\0\0\x01" + socket.inet_aton(target[0]) + struct.pack(">H", target[1]) + b"ping",
                   relay)
        data, _ = udp.recvfrom(2048)
        self.assertEqual(data[:4], b"\0\0\0\x01")
        self.assertEqual(struct.unpack(">H", data[8:10])[0], target[1])
        self.assertEqual(data[10:], b"echo:ping")

    def test_http_forward_strips_identifying_headers(self):
        sock = self.connect()
        sock.sendall(("GET http://127.0.0.1:%d/h?q=1 HTTP/1.1\r\nHost: 127.0.0.1:%d\r\n"
                      "Proxy-Authorization: %s\r\nX-Forwarded-For: 192.0.2.7\r\nVia: 1.1 x\r\n"
                      "X-Keep: yes\r\n\r\n" % (self.tport, self.tport, self.basic())).encode())
        body = self.recv_all(sock).decode()
        self.assertIn("200", body.splitlines()[0])
        self.assertIn("GET /h?q=1 HTTP/1.1", body)
        self.assertIn("X-Keep: yes", body)
        for leaked in ("Proxy-Authorization", "X-Forwarded-For", "192.0.2.7", "Via:", self.PASS):
            self.assertNotIn(leaked, body)

    def test_http_requires_auth(self):
        for header in ("", "Proxy-Authorization: %s\r\n" % self.basic(password="bad")):
            sock = self.connect()
            sock.sendall(("GET http://127.0.0.1:%d/ HTTP/1.1\r\n%s\r\n" % (self.tport, header)).encode())
            reply = self.recv_all(sock).decode()
            self.assertTrue(reply.startswith("HTTP/1.1 407"), reply)
            self.assertIn("Proxy-Authenticate: Basic", reply)

    def test_http_connect_tunnel(self):
        sock = self.connect()
        sock.sendall(("CONNECT 127.0.0.1:%d HTTP/1.1\r\nHost: 127.0.0.1:%d\r\nProxy-Authorization: %s\r\n\r\n"
                      % (self.tport, self.tport, self.basic())).encode())
        head = b""
        while not head.endswith(b"\r\n\r\n"):
            head += sock.recv(1)
        self.assertTrue(head.startswith(b"HTTP/1.1 200"))
        sock.sendall(b"GET /t HTTP/1.0\r\n\r\n")
        self.assertIn(b"GET /t HTTP/1.0", self.recv_all(sock))

    def test_http_connect_bad_gateway(self):
        sock = self.connect()
        sock.sendall(("CONNECT 127.0.0.1:%d HTTP/1.1\r\nProxy-Authorization: %s\r\n\r\n"
                      % (free_port(), self.basic())).encode())
        self.assertTrue(self.recv_all(sock).startswith(b"HTTP/1.1 502"))

    def test_garbage_is_dropped(self):
        sock = self.connect()
        sock.sendall(b"\x16\x03\x01garbage\r\n\r\n")
        self.assertTrue(self.recv_all(sock).startswith(b"HTTP/1.1 400"))

    def test_sessions_are_released(self):
        for _ in range(5):
            self.socks_auth(self.connect(), password="bad")
        deadline = time.time() + 5
        while self.cfg["active"][0] and time.time() < deadline:
            time.sleep(0.05)
        self.assertEqual(self.cfg["active"][0], 0)


@unittest.skipUnless(BASH, "bash not found")
class CliTests(unittest.TestCase):
    def invoke(self, *args, expected):
        result = subprocess.run([BASH, str(SOURCE), *args], input="", capture_output=True,
                                text=True, encoding="utf-8", timeout=15)
        self.assertEqual(result.returncode, expected, result.stdout + result.stderr)
        return result

    def test_help_and_version(self):
        self.assertIn("install.sh server", self.invoke("--help", expected=0).stdout)
        self.assertIn("wg-pair ", self.invoke("--version", expected=0).stdout)

    def test_unknown_command(self):
        self.assertIn("未知命令", self.invoke("bogus", expected=2).stderr)

    def test_argument_validation_happens_before_any_change(self):
        cases = [
            ("server", "--pair-port", "99999"),
            ("server", "--subnet", "10.0.0.0/16"),
            ("server", "--socks-pass", "has space"),
            ("server", "--timeout", "0"),
            ("server", "--proxy-port", "0"),
            ("server", "--proxy-user", "a b"),
            ("set",),
            ("set", "--proxy-port", "70000"),
            ("set", "--wg-port", "x"),
            ("set", "--ipv4-only", "maybe"),
            ("bbr", "on", "extra"),
            ("join", "203.0.113.10"),
            ("join", "203.0.113.10:51821", "short"),
            ("join", "203.0.113.10:51821", "A" * 24, "--name", "-bad"),
        ]
        for args in cases:
            with self.subTest(args=args):
                self.invoke(*args, expected=1)

    def test_entrypoint_marker_on_line_two(self):
        self.assertEqual(SOURCE.read_text(encoding="utf-8").splitlines()[1],
                         "# wg-pair managed-entrypoint: v1")


if __name__ == "__main__":
    unittest.main()
