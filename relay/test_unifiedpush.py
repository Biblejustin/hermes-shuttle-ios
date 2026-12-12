"""Tests for the relay's UnifiedPush (Android) transport. Needs httpx and cryptography, as the relay
does; h2 is not needed (APNs is stubbed out).

    python3 -m unittest relay/test_unifiedpush.py      (from the repo root)
"""
from __future__ import annotations

import base64
import hashlib
import importlib.util
import json
import os
import sys
import tempfile
import threading
import unittest
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

import httpx
from cryptography.hazmat.primitives import hashes, serialization
from cryptography.hazmat.primitives.asymmetric import ec
from cryptography.hazmat.primitives.ciphers.aead import AESGCM
from cryptography.hazmat.primitives.kdf.hkdf import HKDF

HERE = Path(__file__).resolve().parent
HOME = tempfile.mkdtemp(prefix="pushrelay-test-")
os.environ["PUSHRELAY_HOME"] = HOME  # read when the module loads

spec = importlib.util.spec_from_file_location("pushrelay", HERE / "pushrelay.py")
pushrelay = importlib.util.module_from_spec(spec)
sys.modules["pushrelay"] = pushrelay
spec.loader.exec_module(pushrelay)


def b64(data: bytes) -> str:
    return base64.urlsafe_b64encode(data).rstrip(b"=").decode()


def unb64(text: str) -> bytes:
    return pushrelay.b64url_decode(text)


def raw_public(key: ec.EllipticCurvePrivateKey) -> bytes:
    return key.public_key().public_bytes(serialization.Encoding.X962, serialization.PublicFormat.UncompressedPoint)


def decrypt(body: bytes, ua_private: ec.EllipticCurvePrivateKey, auth: bytes) -> bytes:
    """The phone's side of RFC 8291, written from the RFC, to read what the relay sent."""
    salt, record_size, id_len = body[:16], int.from_bytes(body[16:20], "big"), body[20]
    as_public, ciphertext = body[21:21 + id_len], body[21 + id_len:]
    assert record_size == 4096 and id_len == 65
    shared = ua_private.exchange(ec.ECDH(), ec.EllipticCurvePublicKey.from_encoded_point(ec.SECP256R1(), as_public))
    ikm = HKDF(hashes.SHA256(), 32, salt=auth, info=b"WebPush: info\x00" + raw_public(ua_private) + as_public).derive(shared)
    cek = HKDF(hashes.SHA256(), 16, salt=salt, info=b"Content-Encoding: aes128gcm\x00").derive(ikm)
    nonce = HKDF(hashes.SHA256(), 12, salt=salt, info=b"Content-Encoding: nonce\x00").derive(ikm)
    padded = AESGCM(cek).decrypt(nonce, ciphertext, None)
    assert padded.endswith(b"\x02")
    return padded[:-1]


class RFC8291Vector(unittest.TestCase):
    """RFC 8291, Appendix A."""

    def test_matches_the_rfc(self):
        as_private = ec.derive_private_key(int.from_bytes(unb64("yfWPiYE-n46HLnH0KqZOF1fJJU3MYrct3AELtAQ-oRw"), "big"),
                                           ec.SECP256R1())
        self.assertEqual(b64(raw_public(as_private)),
                         "BP4z9KsN6nGRTbVYI_c7VJSPQTBtkgcy27mlmlMoZIIgDll6e3vCYLocInmYWAmS6TlzAC8wEqKK6PBru3jl7A8")
        body = pushrelay.webpush_encrypt(
            b"When I grow up, I want to be a watermelon",
            unb64("BCVxsr7N_eNgVRqvHtD0zTZsEc6-VV-JvLexhqUzORcxaOzi6-AYWXvTBHm4bjyPjs7Vd8pZGH6SRpkNtoIAiw4"),
            unb64("BTBZMqHH6r4Tts7J_aSIgg"),
            as_private=as_private, salt=unb64("DGv6ra1nlYgDCS1FRnbzlw"))
        self.assertEqual(b64(body),
                         "DGv6ra1nlYgDCS1FRnbzlwAAEABBBP4z9KsN6nGRTbVYI_c7VJSPQTBtkgcy27mlmlMoZIIgDll6e3vCYLocInmYWA"
                         "mS6TlzAC8wEqKK6PBru3jl7A_yl95bQpu6cVPTpK4Mqgkf1CXztLVBSt2Ks3oZwbuwXPXLWyouBWLVWGNWQexSgSxsj_Q"
                         "ulcy4a-fN")

    def test_round_trip_with_fresh_keys(self):
        ua = ec.generate_private_key(ec.SECP256R1())
        auth = os.urandom(16)
        message = "Ünïcode answer ✓".encode()
        one = pushrelay.webpush_encrypt(message, raw_public(ua), auth)
        two = pushrelay.webpush_encrypt(message, raw_public(ua), auth)
        self.assertNotEqual(one, two)  # fresh key pair and salt each time
        self.assertEqual(decrypt(one, ua, auth), message)


class FakeNtfy(BaseHTTPRequestHandler):
    received: list[tuple[str, dict, bytes]] = []
    gone: set[str] = set()
    require: str | None = None  # an ntfy token, as on a deny-all server

    def log_message(self, *args):
        pass

    def do_POST(self):
        body = self.rfile.read(int(self.headers["Content-Length"]))
        FakeNtfy.received.append((self.path, dict(self.headers), body))
        status = 404 if self.path in FakeNtfy.gone else 200
        if FakeNtfy.require and self.headers.get("Authorization") != f"Bearer {FakeNtfy.require}":
            status = 403
        self.send_response(status)
        self.send_header("Content-Length", "2")
        self.end_headers()
        self.wfile.write(b"{}")


class StubAPNs:
    ready = False

    def __init__(self, cfg):
        pass

    def send(self, device, payload, push_type="alert", collapse=None):
        return True, "dry-run"


class RelayOverHTTP(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.ntfy = ThreadingHTTPServer(("127.0.0.1", 0), FakeNtfy)
        threading.Thread(target=cls.ntfy.serve_forever, daemon=True).start()
        cls.ntfy_origin = f"http://127.0.0.1:{cls.ntfy.server_port}"
        cls.key = "test-relay-key"
        Path(HOME, "config.json").write_text(json.dumps({
            "profiles": {"default": {"key_sha256": hashlib.sha256(cls.key.encode()).hexdigest()}},
            "unifiedpush": {"origins": [cls.ntfy_origin + "/"]},
        }))
        pushrelay.APNs = StubAPNs
        pushrelay.RELAY = pushrelay.Relay()
        cls.relay = ThreadingHTTPServer(("127.0.0.1", 0), pushrelay.Handler)
        threading.Thread(target=cls.relay.serve_forever, daemon=True).start()
        cls.http = httpx.Client(base_url=f"http://127.0.0.1:{cls.relay.server_port}",
                                headers={"Authorization": f"Bearer {cls.key}"})

    @classmethod
    def tearDownClass(cls):
        cls.relay.shutdown()
        cls.ntfy.shutdown()

    def setUp(self):
        FakeNtfy.received.clear()
        FakeNtfy.gone.clear()
        FakeNtfy.require = None
        pushrelay.RELAY.devices = []
        self.ua = ec.generate_private_key(ec.SECP256R1())
        self.auth = os.urandom(16)

    def register(self, endpoint: str):
        return self.http.post("/register", json={"transport": "unifiedpush", "endpoint": endpoint,
                                                  "p256dh": b64(raw_public(self.ua)), "auth": b64(self.auth),
                                                  "device": "Google Pixel 7"})

    def test_health_says_ready(self):
        self.assertEqual(self.http.get("/health").json()["unifiedpush"], "ready")

    def test_notify_reaches_the_phone_encrypted(self):
        endpoint = f"{self.ntfy_origin}/upAbCdEf123?up=1"
        reply = self.register(endpoint)
        self.assertEqual(reply.status_code, 200, reply.text)
        self.assertEqual(reply.json()["transport"], "unifiedpush")
        counts = self.http.post("/notify", json={"kind": "approval", "session_id": "android-1",
                                                  "title": "Hermes needs your OK", "body": "rm -rf build"}).json()
        self.assertEqual(counts, {"sent": 1, "failed": 0})
        path, headers, body = FakeNtfy.received[-1]
        self.assertEqual(path, "/upAbCdEf123?up=1")
        self.assertEqual(headers["Content-Encoding"], "aes128gcm")
        self.assertEqual(headers["Urgency"], "high")
        self.assertEqual(len(headers["Topic"]), 32)
        self.assertNotIn("Authorization", headers)  # no token_files in this config
        self.assertNotIn(b"rm -rf", body)
        self.assertEqual(json.loads(decrypt(body, self.ua, self.auth)),
                         {"kind": "approval", "session_id": "android-1", "title": "Hermes needs your OK",
                          "body": "rm -rf build"})

    def test_update_and_mac_online(self):
        self.register(f"{self.ntfy_origin}/upXyz?up=1")
        self.http.post("/post", json={"id": "soi-1", "job": "soi", "title": "Morning digest",
                                      "body": "# Digest\nFirst line\nSecond"})
        update = json.loads(decrypt(FakeNtfy.received[-1][2], self.ua, self.auth))
        self.assertEqual(update, {"kind": "update", "item_id": "soi-1", "title": "Morning digest", "body": "Digest"})
        pushrelay.RELAY.fan_out(list(pushrelay.RELAY.devices), {"aps": {"content-available": 1}, "kind": "mac-online"},
                                "background")
        self.assertEqual(json.loads(decrypt(FakeNtfy.received[-1][2], self.ua, self.auth)), {"kind": "mac-online"})
        self.assertEqual(FakeNtfy.received[-1][1]["Urgency"], "normal")

    def test_refuses_other_servers(self):
        for endpoint in ("https://evil.example/up1", "http://127.0.0.1:1/up1", f"{self.ntfy_origin.replace('http', 'https')}/up1",
                         f"http://user@127.0.0.1:{self.ntfy.server_port}/up1"):
            reply = self.register(endpoint)
            self.assertEqual(reply.status_code, 400, endpoint)
        self.assertEqual(pushrelay.RELAY.devices, [])

    def test_refuses_a_bad_key(self):
        reply = self.http.post("/register", json={"transport": "unifiedpush", "endpoint": f"{self.ntfy_origin}/up1",
                                                   "p256dh": b64(b"\x04" + b"\x01" * 64), "auth": b64(self.auth)})
        self.assertEqual(reply.status_code, 400)

    def test_gone_endpoint_is_dropped(self):
        self.register(f"{self.ntfy_origin}/upGone")
        FakeNtfy.gone.add("/upGone")
        counts = self.http.post("/test", json={}).json()
        self.assertEqual(counts, {"sent": 0, "failed": 1})
        self.assertEqual(pushrelay.RELAY.devices, [])

    def test_unregister_by_endpoint(self):
        endpoint = f"{self.ntfy_origin}/upBye"
        self.register(endpoint)
        self.assertTrue(self.http.post("/unregister", json={"endpoint": endpoint}).json()["ok"])
        self.assertEqual(pushrelay.RELAY.devices, [])

    def test_apns_registration_still_works(self):
        reply = self.http.post("/register", json={"token": "ab" * 32, "environment": "sandbox", "device": "iPhone"})
        self.assertEqual(reply.status_code, 200)
        self.register(f"{self.ntfy_origin}/upBoth")
        counts = self.http.post("/notify", json={"kind": "answer", "session_id": "ios-1", "title": "Hermes",
                                                  "body": "Done."}).json()
        self.assertEqual(counts, {"sent": 2, "failed": 0})
        self.assertTrue(self.http.post("/unregister", json={"token": "AB" * 32}).json()["ok"])
        self.assertEqual(len(pushrelay.RELAY.devices), 1)



class NtfyToken(unittest.TestCase):
    """A deny-all ntfy server takes posts only with a token: unifiedpush.token_files."""

    TOKEN = "tk_" + "a1B2c3D4e5" * 3

    @classmethod
    def setUpClass(cls):
        cls.ntfy = ThreadingHTTPServer(("127.0.0.1", 0), FakeNtfy)
        threading.Thread(target=cls.ntfy.serve_forever, daemon=True).start()
        cls.origin = f"http://127.0.0.1:{cls.ntfy.server_port}"

    @classmethod
    def tearDownClass(cls):
        cls.ntfy.shutdown()

    def setUp(self):
        FakeNtfy.received.clear()
        FakeNtfy.gone.clear()
        FakeNtfy.require = self.TOKEN
        ua = ec.generate_private_key(ec.SECP256R1())
        self.device = {"transport": "unifiedpush", "endpoint": f"{self.origin}/upTok?up=1",
                       "p256dh": b64(raw_public(ua)), "auth": b64(os.urandom(16))}

    def webpush(self, content: str | None, name: str = "ntfy.token", listed: bool = True):
        if content is not None:
            Path(HOME, name).write_text(content)
        token_origin = self.origin if listed else "http://192.0.2.1:8090"
        return pushrelay.WebPush({"origins": [self.origin], "token_files": {token_origin: name}})

    def test_token_is_sent_as_bearer(self):
        ok, reason = self.webpush(self.TOKEN + "\n").send(self.device, {"kind": "answer"})
        self.assertEqual((ok, reason), (True, "sent"))
        self.assertEqual(FakeNtfy.received[-1][1]["Authorization"], f"Bearer {self.TOKEN}")

    def test_refused_without_a_token_but_not_dropped(self):
        ok, reason = self.webpush(None, name="missing.token").send(self.device, {"kind": "answer"})
        self.assertEqual((ok, reason), (False, "403"))
        self.assertNotIn("Authorization", FakeNtfy.received[-1][1])

    def test_malformed_token_is_ignored(self):
        wp = self.webpush("not a token", name="bad.token")
        self.assertEqual(wp.tokens, {pushrelay.WebPush.origin(self.origin): None})
        self.assertEqual(wp.send(self.device, {"kind": "answer"}), (False, "403"))

    def test_token_for_an_unlisted_origin_is_ignored(self):
        self.assertEqual(self.webpush(self.TOKEN, listed=False).tokens, {})

if __name__ == "__main__":
    unittest.main()
