"""Phone notifications for chats started in the Hermes iOS or Android app.

Observer hooks only; nothing here changes a turn. When a chat whose session id starts with "ios-"
or "android-" gets an answer, waits for an approval or a question, or fails, this posts a short
notice to the push relay (relay/pushrelay.py), which sends it to every phone registered for this profile.

Settings live in the profile's own home (hermes_constants.get_hermes_home() follows the profile a
turn runs in): <profile home>/push_relay.json, mode 600:

    {"url": "https://<relay host>.<tailnet>.ts.net:8650", "key": "<this profile's relay key>",
     "previews": true}

No file, no notifications. "previews": false sends "Hermes answered." without the answer's
opening words, and an approval or question without its command or question text (APNs
payloads pass through Apple). Hermes redacts credentials out of both before plugins see them. Posting happens on a short-lived thread with a
5 s timeout, so an unreachable relay never holds up a turn. Source: relay/hermes-plugin in the hermes-shuttle-ios repo.
"""
import json
import logging
import re
import threading
import urllib.request

logger = logging.getLogger(__name__)

APP_PREFIXES = ("ios-", "android-")
PREVIEW_CHARS = 180
QUESTION_CHARS = 300


def _settings():
    try:
        from hermes_constants import get_hermes_home
        with open(get_hermes_home() / "push_relay.json", encoding="utf-8") as f:
            cfg = json.load(f)
        if cfg.get("url") and cfg.get("key"):
            return cfg
    except FileNotFoundError:
        pass
    except Exception:
        logger.debug("push-relay: unreadable push_relay.json", exc_info=True)
    return None


def _post(cfg, payload):
    def send():
        req = urllib.request.Request(
            cfg["url"].rstrip("/") + "/notify", data=json.dumps(payload).encode(), method="POST",
            headers={"Authorization": f"Bearer {cfg['key']}", "Content-Type": "application/json"})
        try:
            with urllib.request.urlopen(req, timeout=5) as resp:
                resp.read()
        except Exception as exc:  # relay asleep or unreachable: the phone still sees it on open
            logger.info("push-relay: notify failed: %s", exc)

    threading.Thread(target=send, daemon=True, name="push-relay").start()


def _from_app(session_id, platform=None):
    return isinstance(session_id, str) and session_id.startswith(APP_PREFIXES) and platform in (None, "api_server")


def _preview(text, limit=PREVIEW_CHARS, markdown=True):
    text = str(text or "")
    if markdown:  # Markdown marks read badly on a lock screen; a command keeps every character
        text = re.sub(r"[#*_`>|]+", "", text)
    text = re.sub(r"\s+", " ", text).strip()
    return text if len(text) <= limit else text[:limit - 1].rstrip() + "…"


def register(ctx):
    def on_answer(session_id=None, platform=None, assistant_response=None, **kwargs):
        del kwargs
        if not _from_app(session_id, platform):
            return
        cfg = _settings()
        if not cfg:
            return
        body = _preview(assistant_response) if cfg.get("previews", True) else ""
        _post(cfg, {"kind": "answer", "session_id": session_id, "title": "Hermes",
                    "body": body or "Hermes answered."})

    def on_input(kind=None, session_id=None, platform=None, prompt=None, **kwargs):
        # The relay gives "approval" notifications Allow once / Deny buttons and "question" ones
        # an Answer field; the app finds the waiting request from the chat. "input" (a sudo
        # password, an MCP form) has no buttons: those are answered on the Mac.
        del kwargs
        if not _from_app(session_id, platform):
            return
        cfg = _settings()
        if not cfg:
            return
        previews = cfg.get("previews", True)
        if kind == "approval":
            detail = _preview(prompt, QUESTION_CHARS, markdown=False) if previews else ""
            body = f"Needs your OK: {detail}" if detail else "Hermes needs your OK to continue."
            _post(cfg, {"kind": "approval", "session_id": session_id, "title": "Hermes", "body": body})
        elif kind == "clarify":
            detail = _preview(prompt, QUESTION_CHARS) if previews else ""
            _post(cfg, {"kind": "question", "session_id": session_id, "title": "Hermes asks",
                        "body": detail or "Hermes has a question for you."})
        else:
            what = {"sudo": "Hermes is asking for a password on the Mac."}.get(kind, "Hermes is waiting for you.")
            _post(cfg, {"kind": "input", "session_id": session_id, "title": "Hermes", "body": what})

    def on_end(session_id=None, platform=None, completed=None, failed=None, interrupted=None, **kwargs):
        del kwargs
        # Only real failures: a finished turn already notified through post_llm_call, and a
        # stop the person pressed needs no notice.
        if not failed or interrupted or not _from_app(session_id, platform):
            return
        cfg = _settings()
        if not cfg:
            return
        _post(cfg, {"kind": "failed", "session_id": session_id, "title": "Hermes",
                    "body": "Hermes couldn't finish that. Open the chat to see what happened."})

    ctx.register_hook("post_llm_call", on_answer)
    ctx.register_hook("on_human_input_request", on_input)
    ctx.register_hook("on_session_end", on_end)
