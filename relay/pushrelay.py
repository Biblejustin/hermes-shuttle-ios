#!/usr/bin/env python3
"""Push relay for the Hermes iOS and Android apps. Runs on a machine that stays on when the Mac
running Hermes sleeps (or on that Mac itself, if it never sleeps).

    phone  --POST /register-->  relay   (APNs device token, or UnifiedPush endpoint, per profile)
    laptop --POST /notify---->  relay   (the push-relay Hermes plugin: answer, approval, failure)
    relay  --HTTP/2---------->  APNs    (alert to each iPhone registered for that profile)
    relay  --HTTP POST------->  ntfy    (Android: encrypted for the phone, RFC 8291, to the endpoint
                                         its UnifiedPush distributor gave it; the NAS ntfy server)
    relay  --GET /health----->  laptop  (every 30 s; when Hermes comes back, a silent push wakes
                                         the app so its outbox sends without being opened)
    phone  --GET /health----->  relay   (with a key: why the Mac is not answering, and since when)
    laptop --POST /post------>  relay   (relay/cronfeed: a scheduled job's output, kept 30 days)
    phone  --GET /feed------->  relay   (the app's Updates tab; readable while the laptop sleeps)

Every request carries a profile's relay key as a bearer token. The relay stores only the SHA-256
of each key, so config.json holds nothing that would let anyone push. The APNs key (.p8) stays in
this folder, mode 600. Without it the relay runs and logs what it would have sent.

Android pushes go only to endpoints under the origins listed in config.json's
"unifiedpush": {"origins": [...]} (the NAS ntfy server), so a relay key cannot make the relay POST
anywhere else. Each one is encrypted for the phone's own key, so ntfy sees only ciphertext.
A deny-all ntfy server needs a login to post: "token_files": {"<origin>": "ntfy.token"} names a
file in this folder (mode 600) holding an ntfy access token with write access to up* topics.

Listens on 127.0.0.1 only; `tailscale serve` publishes it to the tailnet over HTTPS.
"""
from __future__ import annotations

import base64
import hashlib
import hmac
import json
import logging
import os
import re
import sys
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from urllib.parse import urlsplit

import httpx
from cryptography.hazmat.primitives import hashes, serialization
from cryptography.hazmat.primitives.asymmetric import ec
from cryptography.hazmat.primitives.asymmetric.utils import decode_dss_signature
from cryptography.hazmat.primitives.ciphers.aead import AESGCM
from cryptography.hazmat.primitives.kdf.hkdf import HKDF

HOME = Path(os.environ.get("PUSHRELAY_HOME", Path.home() / "pushrelay"))
CONFIG = HOME / "config.json"
TOKENS = HOME / "tokens.json"
FEED = HOME / "feed.json"
MAX_BODY = 64 * 1024
FEED_DAYS = 30
FEED_MAX = 200          # per profile
FEED_TEXT = 48 * 1024   # characters of one update's text
TOKEN_RE = re.compile(r"^[0-9a-f]{64,200}$")
APNS_HOSTS = {"sandbox": "https://api.sandbox.push.apple.com", "production": "https://api.push.apple.com"}
# The app's notification categories (Hermes/NotificationActions.swift): the buttons each kind gets.
CATEGORIES = {"approval": "HERMES_APPROVAL", "question": "HERMES_QUESTION", "answer": "HERMES_ANSWER"}
WAITING_KINDS = {"approval", "question"}  # the person has to act: time-sensitive, one alert per chat
PUSH_TTL = 6 * 3600     # how long APNs or ntfy keeps a push for a phone that is off
WEBPUSH_MAX = 4096      # UnifiedPush: the whole encrypted message, header included

log = logging.getLogger("pushrelay")
_lock = threading.Lock()


def load_json(path: Path, default):
    try:
        return json.loads(path.read_text())
    except FileNotFoundError:
        return default


def save_json(path: Path, value) -> None:
    tmp = path.with_suffix(".tmp")
    tmp.write_text(json.dumps(value, indent=2))
    os.chmod(tmp, 0o600)
    tmp.replace(path)


def short(token: str) -> str:
    """An APNs token or UnifiedPush endpoint, for the log. An endpoint's path is the ntfy topic,
    which works like a password for pushing to the phone, so only a hash of it is logged."""
    if token.startswith(("http://", "https://")):
        parts = urlsplit(token)
        return f"{parts.scheme}://{parts.netloc}/#{hashlib.sha256(token.encode()).hexdigest()[:8]}"
    return token[:8] + "…"


def device_id(device: dict) -> str:
    """What identifies a registration: the APNs token, or the UnifiedPush endpoint."""
    return device.get("endpoint") or device["token"]


def b64url_decode(text: str) -> bytes:
    return base64.urlsafe_b64decode(text + "=" * (-len(text) % 4))


def webpush_encrypt(plaintext: bytes, ua_public: bytes, auth: bytes, *,
                    as_private: ec.EllipticCurvePrivateKey | None = None, salt: bytes | None = None,
                    record_size: int = 4096) -> bytes:
    """RFC 8291 message encryption (aes128gcm, RFC 8188) in one record. ua_public is the phone's
    65-byte P-256 key and auth its 16-byte secret. as_private and salt are for the RFC's test
    vector only; left out, each message gets a fresh key pair and salt, as the RFC requires."""
    as_private = as_private or ec.generate_private_key(ec.SECP256R1())
    as_public = as_private.public_key().public_bytes(serialization.Encoding.X962,
                                                     serialization.PublicFormat.UncompressedPoint)
    shared = as_private.exchange(ec.ECDH(), ec.EllipticCurvePublicKey.from_encoded_point(ec.SECP256R1(), ua_public))
    ikm = HKDF(hashes.SHA256(), 32, salt=auth, info=b"WebPush: info\x00" + ua_public + as_public).derive(shared)
    salt = salt or os.urandom(16)
    cek = HKDF(hashes.SHA256(), 16, salt=salt, info=b"Content-Encoding: aes128gcm\x00").derive(ikm)
    nonce = HKDF(hashes.SHA256(), 12, salt=salt, info=b"Content-Encoding: nonce\x00").derive(ikm)
    if len(plaintext) + 1 + 16 > record_size:
        raise ValueError("message too long for one record")
    ciphertext = AESGCM(cek).encrypt(nonce, plaintext + b"\x02", None)  # 0x02: the last record
    header = salt + record_size.to_bytes(4, "big") + bytes([len(as_public)]) + as_public
    return header + ciphertext


class WebPush:
    """UnifiedPush for the Android app: encrypt for the phone, POST to its endpoint (on the NAS
    ntfy server), which hands it to the ntfy app on the phone."""

    def __init__(self, cfg: dict):
        self.origins = {self.origin(o) for o in cfg.get("origins", [])} - {None}
        self.client = httpx.Client(timeout=15, follow_redirects=False)
        # An ntfy server with auth-default-access deny-all needs a login to post: one ntfy access
        # token per origin, kept in its own file (mode 600), named here and never in config.json.
        self.tokens = {}
        for url, path in (cfg.get("token_files") or {}).items():
            origin = self.origin(url)
            if origin not in self.origins:
                log.warning("UnifiedPush token_files names %s, which is not in origins; ignored", url)
                continue
            self.tokens[origin] = self.read_token(path)

    @staticmethod
    def read_token(path: str) -> str | None:
        file = Path(os.path.expanduser(path))
        if not file.is_absolute():
            file = HOME / file
        try:
            token = file.read_text().strip()
        except OSError as exc:
            log.warning("UnifiedPush token file %s unreadable: %s", file, exc.strerror)
            return None
        if not re.fullmatch(r"tk_[A-Za-z0-9]{20,64}", token):
            log.warning("UnifiedPush token file %s does not hold an ntfy token (tk_...); ignored", file)
            return None
        return token

    @staticmethod
    def origin(url: str) -> str | None:
        try:
            parts = urlsplit(url.strip())
            port = parts.port
        except ValueError:
            return None
        if parts.scheme not in ("http", "https") or not parts.hostname or parts.username or parts.password:
            return None
        port = port or (443 if parts.scheme == "https" else 80)
        return f"{parts.scheme}://{parts.hostname.lower()}:{port}"

    @property
    def ready(self) -> bool:
        return bool(self.origins)

    def check(self, endpoint: str, p256dh: str, auth: str) -> str | None:
        """Why a registration is refused, or None when it is fine."""
        if not self.ready:
            return "this relay takes no Android phones yet (unifiedpush.origins in its config.json is empty)"
        if len(endpoint) > 1024 or self.origin(endpoint) not in self.origins:
            return "the push address is not on this relay's ntfy server; set the ntfy app's default server to it"
        try:
            key, secret = b64url_decode(p256dh), b64url_decode(auth)
            ec.EllipticCurvePublicKey.from_encoded_point(ec.SECP256R1(), key)
        except (ValueError, TypeError):
            return "the phone's push key is not a P-256 public key"
        if len(key) != 65 or len(secret) != 16:
            return "the phone's push key or auth secret has the wrong length"
        return None

    def send(self, device: dict, message: dict, urgency: str = "normal", collapse: str | None = None):
        """Returns (ok, reason). reason 'drop' means the endpoint is gone and should be removed."""
        endpoint = device["endpoint"]
        if self.origin(endpoint) not in self.origins:  # the config changed since it registered
            log.warning("UnifiedPush endpoint %s is no longer allowed; skipped", short(endpoint))
            return False, "not allowed"
        plaintext = json.dumps(message, separators=(",", ":"), ensure_ascii=False).encode()
        body = webpush_encrypt(plaintext, b64url_decode(device["p256dh"]), b64url_decode(device["auth"]))
        if len(body) > WEBPUSH_MAX:
            log.warning("UnifiedPush message too long (%d bytes); not sent", len(body))
            return False, "too long"
        headers = {"Content-Encoding": "aes128gcm", "Content-Type": "application/octet-stream",
                   "TTL": str(PUSH_TTL), "Urgency": urgency}
        if collapse:  # RFC 8030 Topic: at most 32 URL-safe base64 characters
            headers["Topic"] = base64.urlsafe_b64encode(hashlib.sha256(collapse.encode()).digest()).decode()[:32]
        token = self.tokens.get(self.origin(endpoint))
        if token:
            headers["Authorization"] = f"Bearer {token}"
        try:
            resp = self.client.post(endpoint, headers=headers, content=body)
        except httpx.HTTPError as exc:
            log.warning("UnifiedPush server unreachable: %s", exc)
            return False, "unreachable"
        if resp.status_code in (200, 201, 202, 204):
            return True, "sent"
        log.warning("UnifiedPush %s for %s", resp.status_code, short(endpoint))
        if resp.status_code in (401, 403):
            log.warning("ntfy refused the relay: it needs write access to up* topics there "
                        "(a token in unifiedpush.token_files, or an access rule)")
        if resp.status_code in (404, 410):
            return False, "drop"
        return False, str(resp.status_code)


class APNs:
    """Token-based APNs over HTTP/2. One JWT, refreshed every 50 minutes (Apple allows 20 to 60)."""

    def __init__(self, cfg: dict):
        self.team_id = cfg.get("team_id", "")
        self.key_id = cfg.get("key_id", "")
        self.topic = cfg.get("topic", "com.biblejustin.hermes")
        key_path = Path(os.path.expanduser(cfg.get("key_path", str(HOME / "AuthKey.p8"))))
        self.key = None
        if self.key_id and key_path.exists():
            self.key = serialization.load_pem_private_key(key_path.read_bytes(), password=None)
        self._jwt = ("", 0.0)
        self.client = httpx.Client(http2=True, timeout=15)

    @property
    def ready(self) -> bool:
        return self.key is not None

    def _token(self) -> str:
        jwt, made = self._jwt
        if jwt and time.time() - made < 50 * 60:
            return jwt

        def b64(data: bytes) -> str:
            return base64.urlsafe_b64encode(data).rstrip(b"=").decode()

        header = b64(json.dumps({"alg": "ES256", "kid": self.key_id}).encode())
        claims = b64(json.dumps({"iss": self.team_id, "iat": int(time.time())}).encode())
        signing_input = f"{header}.{claims}".encode()
        r, s = decode_dss_signature(self.key.sign(signing_input, ec.ECDSA(hashes.SHA256())))
        jwt = f"{header}.{claims}.{b64(r.to_bytes(32, 'big') + s.to_bytes(32, 'big'))}"
        self._jwt = (jwt, time.time())
        return jwt

    def send(self, device: dict, payload: dict, push_type: str = "alert", collapse: str | None = None):
        """Returns (ok, reason). reason 'drop' means the token is dead and should be removed."""
        if not self.ready:
            log.info("dry run (no APNs key): %s push to %s", push_type, short(device["token"]))
            return True, "dry-run"
        headers = {
            "authorization": f"bearer {self._token()}",
            "apns-topic": self.topic,
            "apns-push-type": push_type,
            "apns-priority": "10" if push_type == "alert" else "5",
            "apns-expiration": str(int(time.time()) + 6 * 3600),
        }
        if collapse:
            headers["apns-collapse-id"] = collapse[:64]
        url = f"{APNS_HOSTS[device.get('env', 'sandbox')]}/3/device/{device['token']}"
        try:
            resp = self.client.post(url, headers=headers, content=json.dumps(payload).encode())
        except httpx.HTTPError as exc:
            log.warning("APNs unreachable: %s", exc)
            return False, "unreachable"
        if resp.status_code == 200:
            return True, "sent"
        reason = ""
        try:
            reason = resp.json().get("reason", "")
        except ValueError:
            pass
        log.warning("APNs %s %s for %s", resp.status_code, reason, short(device["token"]))
        if resp.status_code == 410 or reason in {"BadDeviceToken", "Unregistered", "DeviceTokenNotForTopic"}:
            return False, "drop"
        if reason == "ExpiredProviderToken":
            self._jwt = ("", 0.0)
        return False, reason or str(resp.status_code)


class Relay:
    def __init__(self):
        self.cfg = load_json(CONFIG, {})
        self.apns = APNs(self.cfg.get("apns", {}))
        self.webpush = WebPush(self.cfg.get("unifiedpush", {}))
        self.devices: list[dict] = load_json(TOKENS, {"devices": []})["devices"]
        self.feed: list[dict] = load_json(FEED, {"items": []})["items"]
        self.mac_up: bool | None = None
        # Why the last check failed: "asleep" (no answer at all: asleep, off, or off the tailnet)
        # or "hermes" (tailscale serve answered for the Mac, but Hermes behind it did not).
        self.mac_reason: str | None = None
        # Start of the current absence, kept through maintenance wakes (a sleeping Mac answers for
        # a few seconds every 15-60 min). None when unknown, e.g. the relay started while it slept.
        self.away_since: float | None = None
        self.last_wake_push = 0.0

    # --- auth -------------------------------------------------------------------------------
    def profile_for(self, bearer: str) -> str | None:
        digest = hashlib.sha256(bearer.encode()).hexdigest()
        for name, prof in self.cfg.get("profiles", {}).items():
            if hmac.compare_digest(digest, prof.get("key_sha256", "")):
                return name
        return None

    # --- devices ----------------------------------------------------------------------------
    def register(self, profile: str, token: str, env: str, device: str) -> None:
        self._add({"token": token, "env": env}, profile, device)
        log.info("registered %s for %s (%s, %s)", short(token), profile, env, device[:60])

    def register_unifiedpush(self, profile: str, endpoint: str, p256dh: str, auth: str, device: str) -> None:
        self._add({"transport": "unifiedpush", "endpoint": endpoint, "p256dh": p256dh, "auth": auth}, profile, device)
        log.info("registered %s for %s (UnifiedPush, %s)", short(endpoint), profile, device[:60])

    def _add(self, record: dict, profile: str, device: str) -> None:
        key = device_id(record)
        with _lock:
            # One token or endpoint belongs to one profile: a phone switched to another profile moves over.
            self.devices = [d for d in self.devices if device_id(d) != key]
            self.devices.append({**record, "profile": profile, "device": device[:60], "updated": int(time.time())})
            save_json(TOKENS, {"devices": self.devices})

    def unregister(self, profile: str, key: str) -> bool:
        with _lock:
            before = len(self.devices)
            self.devices = [d for d in self.devices if not (device_id(d) == key and d["profile"] == profile)]
            save_json(TOKENS, {"devices": self.devices})
            return len(self.devices) < before

    def _drop(self, key: str) -> None:
        with _lock:
            self.devices = [d for d in self.devices if device_id(d) != key]
            save_json(TOKENS, {"devices": self.devices})
        log.info("dropped dead registration %s", short(key))

    def fan_out(self, devices: list[dict], payload: dict, push_type: str, collapse: str | None = None,
                plain: dict | None = None) -> dict:
        """payload is what an iPhone gets (APNs); plain is the same notice as plain JSON, for
        Android phones: kind, title, body, session_id or item_id."""
        counts = {"sent": 0, "failed": 0}
        plain = plain or {"kind": payload.get("kind", "answer")}
        urgency = "high" if plain.get("kind") in WAITING_KINDS else "normal"
        for device in devices:
            if device.get("transport") == "unifiedpush":
                ok, reason = self.webpush.send(device, plain, urgency, collapse)
            else:
                ok, reason = self.apns.send(device, payload, push_type, collapse)
            if reason == "drop":
                self._drop(device_id(device))
            counts["sent" if ok else "failed"] += 1
        return counts

    # --- what the laptop sends --------------------------------------------------------------
    def notify(self, profile: str, body: dict) -> dict:
        kind = str(body.get("kind") or "answer")[:20]
        title = str(body.get("title") or "Hermes")[:80]
        text = str(body.get("body") or "")[:400]
        session_id = str(body.get("session_id") or "")[:120]
        aps = {"alert": {"title": title, "body": text}, "sound": "default",
               "thread-id": session_id or "hermes",
               "interruption-level": "time-sensitive" if kind in WAITING_KINDS else "active"}
        if kind in CATEGORIES and session_id:
            aps["category"] = CATEGORIES[kind]
        payload = {"aps": aps, "kind": kind, "session_id": session_id}
        devices = [d for d in self.devices if d["profile"] == profile]
        plain = {"kind": kind, "session_id": session_id, "title": title, "body": text}
        counts = self.fan_out(devices, payload, "alert",
                              collapse=f"{kind}-{session_id}" if kind in WAITING_KINDS else None, plain=plain)
        log.info("notify %s/%s -> %s", profile, kind, counts)
        return counts

    # --- updates from scheduled jobs ------------------------------------------------------------
    def post(self, profile: str, body: dict) -> dict:
        """Store one scheduled job's output for this profile and, unless quiet, notify its phones.
        Idempotent by id: the laptop resends until it gets a 200."""
        item_id = str(body.get("id") or "")[:160]
        text = str(body.get("body") or "")
        if not item_id or not text.strip():
            return {"ok": False, "error": "id and body are required"}
        now = time.time()
        item = {
            "id": item_id,
            "profile": profile,
            "job": str(body.get("job") or "")[:80],
            "title": str(body.get("title") or "Update")[:120],
            "body": text[:FEED_TEXT],
            "ran_at": float(body.get("ran_at") or now),
            "posted": now,
        }
        cutoff = now - FEED_DAYS * 86400
        if item["ran_at"] < cutoff:
            return {"ok": True, "expired": True}  # older than the feed keeps: nothing to store or send
        with _lock:
            if any(i["id"] == item_id and i["profile"] == profile for i in self.feed):
                return {"ok": True, "duplicate": True}
            self.feed = [i for i in self.feed if i["ran_at"] >= cutoff] + [item]
            mine = sorted((i for i in self.feed if i["profile"] == profile), key=lambda i: i["ran_at"])
            drop = {i["id"] for i in mine[:-FEED_MAX]}
            self.feed = [i for i in self.feed if not (i["profile"] == profile and i["id"] in drop)]
            save_json(FEED, {"items": self.feed})
        counts = {"sent": 0, "failed": 0}
        if not body.get("quiet"):
            payload = {
                "aps": {"alert": {"title": item["title"], "body": preview_line(text)}, "sound": "default",
                        "thread-id": "updates"},
                "kind": "update",
                "item_id": item_id,
            }
            plain = {"kind": "update", "item_id": item_id, "title": item["title"], "body": preview_line(text)}
            counts = self.fan_out([d for d in self.devices if d["profile"] == profile], payload, "alert",
                                  plain=plain)
        log.info("post %s/%s%s -> %s", profile, item["job"] or item["title"], " (quiet)" if body.get("quiet") else "", counts)
        return {"ok": True, **counts}

    def feed_for(self, profile: str) -> list[dict]:
        cutoff = time.time() - FEED_DAYS * 86400
        items = [i for i in self.feed if i["profile"] == profile and i["ran_at"] >= cutoff]
        return [{k: v for k, v in i.items() if k != "profile"}
                for i in sorted(items, key=lambda i: i["ran_at"], reverse=True)]

    # --- watching the laptop ----------------------------------------------------------------
    def watch(self) -> None:
        watch = self.cfg.get("watch", {})
        url = watch.get("url")
        if not url:
            log.info("no watch url; not watching the Mac")
            return
        interval = float(watch.get("interval", 30))
        min_gap = float(watch.get("min_gap", 600))
        # Up this long in a row counts as really awake; a maintenance wake lasts about 10 s.
        steady = float(watch.get("steady", 3 * interval))
        client = httpx.Client(timeout=8)
        down_since: float | None = None
        up_since: float | None = None
        awake = False  # up for `steady` seconds since the last absence began
        while True:
            try:
                up = client.get(url).status_code == 200
                reason = None if up else "hermes"
            except httpx.HTTPError:
                up, reason = False, "asleep"
            now = time.time()
            if up:
                up_since = up_since or now
                if now - up_since >= steady:
                    awake, self.away_since = True, None
            else:
                up_since = None
                if awake:  # it was really awake until now; this starts a new absence
                    awake, self.away_since = False, now
            self.mac_reason = reason
            if not up and down_since is None:
                down_since = now
            if up and self.mac_up is False and down_since and now - down_since >= 2 * interval:
                # Hermes is back after a real absence (not one missed poll). Wake every phone so a
                # queued message goes out without the app being opened. iOS may hold or drop
                # background pushes; the app also retries whenever it is opened.
                if now - self.last_wake_push >= min_gap:
                    self.last_wake_push = now
                    counts = self.fan_out(list(self.devices), {"aps": {"content-available": 1},
                                                               "kind": "mac-online"}, "background")
                    log.info("Mac back after %.0f s; wake push %s", now - down_since, counts)
            if up:
                down_since = None
            if up != self.mac_up:
                log.info("Mac %s", "up" if up else "down")
            self.mac_up = up
            time.sleep(interval)


def preview_line(text: str) -> str:
    """The first line worth reading, for a lock-screen notification."""
    for line in text.splitlines():
        line = re.sub(r"[#*_`>|]+", "", line).strip()
        if line and not line.startswith("---"):
            return line[:178] + ("…" if len(line) > 178 else "")
    return "New update."


RELAY: Relay


class Handler(BaseHTTPRequestHandler):
    server_version = "pushrelay/1"

    def log_message(self, fmt, *args):  # quieter than the default; no tokens or bodies
        log.debug("%s %s", self.address_string(), fmt % args)

    def _reply(self, status: int, value: dict) -> None:
        data = json.dumps(value).encode()
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def _profile(self) -> str | None:
        auth = self.headers.get("Authorization", "")
        if not auth.startswith("Bearer "):
            return None
        return RELAY.profile_for(auth[7:].strip())

    def _body(self) -> dict | None:
        length = int(self.headers.get("Content-Length") or 0)
        if length <= 0 or length > MAX_BODY:
            return None
        try:
            value = json.loads(self.rfile.read(length))
        except ValueError:
            return None
        return value if isinstance(value, dict) else None

    def do_GET(self):
        if self.path == "/feed":
            profile = self._profile()
            if not profile:
                log.warning("refused %s: unknown relay key", self.path)
                return self._reply(401, {"error": "unauthorized"})
            return self._reply(200, {"items": RELAY.feed_for(profile)})
        if self.path != "/health":
            return self._reply(404, {"error": "not found"})
        reply = {"ok": True, "apns": "ready" if RELAY.apns.ready else "no key (dry run)",
                 "unifiedpush": "ready" if RELAY.webpush.ready else "off (no origins)",
                 "mac": {True: "up", False: "down", None: "unknown"}[RELAY.mac_up]}
        profile = self._profile()
        if profile:  # counts only for a caller with a key, and only its own profile
            reply["profile"] = profile
            reply["devices"] = sum(1 for d in RELAY.devices if d["profile"] == profile)
            if RELAY.mac_up is False:  # why, and since when, for the app's "Mac is asleep" note
                reply["mac_reason"] = RELAY.mac_reason
                if RELAY.away_since:
                    reply["mac_away_since"] = round(RELAY.away_since)
        self._reply(200, reply)

    def do_POST(self):
        profile = self._profile()
        if not profile:
            log.warning("refused %s: unknown relay key", self.path)
            return self._reply(401, {"error": "unauthorized"})
        body = self._body()
        if body is None:
            return self._reply(400, {"error": "bad body"})
        if self.path == "/register" and body.get("transport") == "unifiedpush":
            endpoint, p256dh, auth = (str(body.get(k, "")).strip() for k in ("endpoint", "p256dh", "auth"))
            error = RELAY.webpush.check(endpoint, p256dh, auth)
            if error:
                log.warning("refused a UnifiedPush registration for %s: %s", profile, error)
                return self._reply(400, {"error": error})
            RELAY.register_unifiedpush(profile, endpoint, p256dh, auth, str(body.get("device", "")))
            return self._reply(200, {"ok": True, "profile": profile, "transport": "unifiedpush"})
        if self.path == "/register":
            token = str(body.get("token", "")).lower()
            env = body.get("environment", "sandbox")
            if not TOKEN_RE.match(token) or env not in APNS_HOSTS:
                return self._reply(400, {"error": "bad token or environment"})
            RELAY.register(profile, token, env, str(body.get("device", "")))
            return self._reply(200, {"ok": True, "profile": profile, "apns": RELAY.apns.ready})
        if self.path == "/unregister":
            key = str(body.get("endpoint") or "").strip() or str(body.get("token", "")).lower()
            return self._reply(200, {"ok": RELAY.unregister(profile, key)})
        if self.path == "/notify":
            return self._reply(200, RELAY.notify(profile, body))
        if self.path == "/post":
            reply = RELAY.post(profile, body)
            return self._reply(200 if reply.get("ok") else 400, reply)
        if self.path == "/test":
            return self._reply(200, RELAY.notify(profile, {
                "kind": "test", "title": "Hermes", "body": "Test notification from the push relay."}))
        self._reply(404, {"error": "not found"})


def main() -> None:
    global RELAY
    logging.basicConfig(level=logging.INFO, format="%(asctime)s %(levelname)s %(message)s", stream=sys.stdout)
    logging.getLogger("httpx").setLevel(logging.WARNING)
    RELAY = Relay()
    host, port = RELAY.cfg.get("listen", "127.0.0.1:8650").rsplit(":", 1)
    threading.Thread(target=RELAY.watch, daemon=True, name="watch").start()
    server = ThreadingHTTPServer((host, int(port)), Handler)
    log.info("listening on %s:%s, APNs %s, UnifiedPush %s, %d devices, %d updates", host, port,
             "ready" if RELAY.apns.ready else "dry run",
             ", ".join(o + (" (token)" if RELAY.webpush.tokens.get(o) else "")
                       for o in sorted(RELAY.webpush.origins)) or "off",
             len(RELAY.devices), len(RELAY.feed))
    server.serve_forever()


if __name__ == "__main__":
    main()
