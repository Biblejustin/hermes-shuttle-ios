#!/usr/bin/env python3
"""Mock of the Hermes runs API for testing the iOS app without the real key.

Speaks the same frames as gateway/platforms/api_server_runs.py: each SSE frame is
`id: N` + `data: {"event": ..., "run_id": ..., "seq": N, ...}`, with ": keepalive"
comments in between. Listens on 127.0.0.1 only.

    python3 tools/mock_hermes.py --port 8699 --key <test key>

A prompt containing "approve" parks the run on an approval.request until the app
answers; a prompt containing "slow" runs long enough to test Stop. "question" asks a
clarify question with three choices, "pick" a multi-select one, "ask" an open-ended one;
"markdown" answers with headings, lists, a table and a code block.

Each run plays in its own thread from the moment it is posted, streamed or not, as on the
Mac: a run started from a lock-screen Reply or the share sheet still finishes and lands in
/api/sessions. GET /v1/runs/{id}/events replays the run from its first frame.

Like Hermes with its session authority (the default), GET /v1/runs/{id} reports what a run
waits on under `pending_controls`, and the approval and clarify endpoints take exactly
{request_id, execution_generation, choice|answer} with an integer generation.

/api/sessions (list, messages, delete) serves a few fixture sessions shaped like real
Hermes rows (tool calls, stored photo markers, an attached file, a telegram session),
plus every session a mock run touches.
"""
import argparse
import base64
import json
import re
import threading
import time
import uuid
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

RUNS = {}  # run_id -> {"input", "approval": Event, "choice", "clarify": Event, "answer", "stop": Event}
GENERATION = 3

MARKDOWN_SAMPLE = """## Three places to look

Here is what I found, in **order of weight**:

1. The *Septuagint* reading
2. The Targum, which adds `memra`
   - quoted in two commentaries
   - one ~~disagrees~~ hedges
3. The NT quotation

> A quoted line from a commentary.
> Its second line.

| Witness | Reading | Date |
|---|:-:|--:|
| LXX | rider | 3rd c. BC |
| MT | chariotry | 10th c. |

```python
print("verse lines")
```

---
Line one of a verse
line two of the same verse
See https://example.org/notes for more."""


def summarize_input(raw):
    """Text of the message plus what was attached, checked the way Hermes would see it.
    Returns (text, notes) where notes describe each image and attached file."""
    if isinstance(raw, str):
        return raw, []
    parts = raw[-1].get("content", "") if isinstance(raw, list) and raw else ""
    if isinstance(parts, str):
        return parts, []
    text, notes = "", []
    for part in parts:
        if part.get("type") == "text":
            if part["text"].startswith("Attached file: "):
                first = part["text"].split("\n", 1)[0]
                notes.append(f"{first[len('Attached file: '):]} ({len(part['text'])} chars)")
            elif not text:
                text = part["text"]
        elif part.get("type") == "image_url":
            url = part["image_url"]["url"]
            head, _, data = url.partition(",")
            raw_bytes = base64.b64decode(data)
            kind = "JPEG" if raw_bytes[:2] == b"\xff\xd8" else "not a JPEG"
            notes.append(f"image {len(raw_bytes) // 1024} KB {kind}")
        else:
            notes.append(f"unexpected part {part.get('type')!r}")
    return text, notes
LOCK = threading.Lock()


def _fixture_sessions():
    now = time.time()
    def msg(role, content=None, **extra):
        return {"role": role, "content": content, "tool_call_id": None, "tool_calls": None,
                "tool_name": None, "timestamp": now, **extra}
    call = lambda cid, name, args: {"id": cid, "type": "function",
                                    "function": {"name": name, "arguments": json.dumps(args)}}
    return {
        "ios-fixture-tools": {"source": "api_server", "title": "Weather and the printer", "last_active": now - 300,
            "messages": [
                msg("user", "What's the weather, and is the office printer on?"),
                msg("assistant", "", tool_calls=[call("c1", "web_search", {"query": "weather today"}),
                                                 call("c2", "printer_status", {})]),
                msg("tool", '{"ok": true, "results": [{"title": "Forecast: 41F, clear"}]}',
                    tool_call_id="c1", tool_name="web_search"),
                msg("tool", '{"ok": false, "error": "printer offline"}', tool_call_id="c2", tool_name="printer_status"),
                msg("assistant", "It's **41F and clear**. The office printer is offline right now."),
                msg("session_meta")]},
        "ios-fixture-attach": {"source": "api_server", "title": None, "last_active": now - 7200,
            "messages": [
                msg("user", "Compare these two photos with my notes.\n\n[Image attached at: /x/cache/a.jpg]\n"
                            "[Image attached at: /x/cache/b.jpg]\n\nAttached file: notes.txt (3 lines)\n-----\n"
                            "milk\neggs\nbread\n----- end of notes.txt"),
                msg("assistant", "Both photos show the pantry; bread is the only thing from your notes on the shelf.")]},
        "20261029_152037_fixture": {"source": "telegram", "title": "Reading notes", "last_active": now - 86400 * 3,
            "messages": [msg("user", "What do my reading notes say about chapter 9?"),
                         msg("assistant", "Three notes mention it; here is what each says.")]},
    }


SESSIONS = _fixture_sessions()


def session_row(sid, s):
    first_user = next((m["content"] for m in s["messages"] if m["role"] == "user"), "") or ""
    return {"id": sid, "source": s["source"], "title": s["title"], "last_active": s["last_active"],
            "started_at": s["last_active"], "message_count": len(s["messages"]), "preview": first_user[:60],
            "pinned": False, "archived": False, "hidden": False}


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    key = ""

    def log_message(self, fmt, *args):
        print("mock:", fmt % args, flush=True)

    def _authed(self):
        if self.headers.get("Authorization") == f"Bearer {self.key}":
            return True
        self._json(401, {"error": {"message": "Invalid API key", "code": "invalid_api_key"}})
        return False

    def _json(self, code, obj):
        body = json.dumps(obj).encode()
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def _body(self):
        n = int(self.headers.get("Content-Length") or 0)
        return json.loads(self.rfile.read(n) or b"{}")

    def do_GET(self):
        if self.path == "/health":  # no key, like Hermes; what the push relay watches
            return self._json(200, {"status": "ok"})
        if not self._authed():
            return
        if self.path == "/v1/capabilities":
            return self._json(200, {"object": "hermes.capabilities",
                                    "features": {"run_events_sse": True, "run_stop": True, "run_approval": True}})
        path, _, query = self.path.partition("?")
        if path == "/api/sessions":
            params = dict(p.split("=", 1) for p in query.split("&") if "=" in p)
            with LOCK:
                rows = [session_row(k, v) for k, v in SESSIONS.items()
                        if params.get("source") in (None, v["source"])]
            rows.sort(key=lambda r: -r["last_active"])
            return self._json(200, {"object": "list", "data": rows, "limit": 100, "offset": 0, "has_more": False})
        m = re.fullmatch(r"/api/sessions/([\w-]+)/messages", path)
        if m:
            if m.group(1) not in SESSIONS:
                return self._json(404, {"error": {"message": "Session not found"}})
            return self._json(200, {"object": "list", "session_id": m.group(1),
                                    "data": SESSIONS[m.group(1)]["messages"]})
        m = re.fullmatch(r"/v1/runs/([\w-]+)/events", self.path)
        if m and m.group(1) in RUNS:
            return self._stream(m.group(1))
        m = re.fullmatch(r"/v1/runs/([\w-]+)", self.path)
        if m and m.group(1) in RUNS:
            run = RUNS[m.group(1)]
            reply = {"object": "hermes.run", "run_id": m.group(1), "status": run["status"],
                     "execution_generation": GENERATION, "pending_controls": list(run["pending"].values())}
            if run.get("output"):
                reply["output"] = run["output"]
            return self._json(200, reply)
        self._json(404, {"error": "not found"})

    def do_DELETE(self):
        if not self._authed():
            return
        m = re.fullmatch(r"/api/sessions/([\w-]+)", self.path)
        with LOCK:
            if m and SESSIONS.pop(m.group(1), None) is not None:
                print(f"mock: deleted session {m.group(1)}", flush=True)
                return self._json(200, {"deleted": True})
        self._json(404, {"error": {"message": "Session not found"}})

    def do_POST(self):
        if not self._authed():
            return
        body = self._body()
        if self.path == "/v1/runs":
            run_id = "run_" + uuid.uuid4().hex[:12]
            text, notes = summarize_input(body.get("input", ""))
            with LOCK:
                RUNS[run_id] = {"input": text, "notes": notes, "session_id": body.get("session_id"),
                                "approval": threading.Event(), "choice": None, "stop": threading.Event(),
                                "clarify": threading.Event(), "answer": None, "pending": {},
                                "status": "running", "output": None,
                                "events": [], "cond": threading.Condition()}
            print(f"mock: run {run_id} session={body.get('session_id')} input={text!r} attachments={notes}", flush=True)
            threading.Thread(target=play, args=(run_id,), daemon=True).start()
            return self._json(202, {"run_id": run_id, "status": "started"})
        m = re.fullmatch(r"/v1/runs/([\w-]+)/(stop|approval|clarify)", self.path)
        if m and m.group(1) in RUNS:
            run = RUNS[m.group(1)]
            what = m.group(2)
            if what == "stop":
                run["stop"].set()
                return self._json(200, {"status": "stopping"})
            print(f"mock: {what} body {body}", flush=True)
            kind, field = ("approval", "choice") if what == "approval" else ("clarify", "answer")
            if set(body) != {"request_id", "execution_generation", field}:
                return self._json(400, {"error": {"code": "invalid_params"}})
            if type(body["execution_generation"]) is not int or body["execution_generation"] != GENERATION:
                return self._json(409, {"error": {"code": "stale_generation"}})
            prompt = run["pending"].get(body["request_id"])
            if not prompt or prompt["kind"] != kind:
                return self._json(409, {"error": {"code": "approval_not_pending"}})
            if kind == "approval":
                if body["choice"] not in prompt["choices"]:
                    return self._json(400, {"error": {"code": "invalid_params"}})
                run["choice"] = body["choice"]
                run["approval"].set()
            else:
                run["answer"] = body["answer"]
                run["clarify"].set()
            return self._json(200, {"run_id": m.group(1), "status": "resolved", "prompt_id": body["request_id"]})
        self._json(404, {"error": "not found"})

    def _stream(self, run_id):
        """Replays what the run has emitted so far, then follows it. Like real Hermes, the run
        goes on in its own thread whether or not anyone is reading (iOS suspends the app)."""
        run = RUNS[run_id]
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream")
        self.send_header("Cache-Control", "no-cache")
        self.send_header("Connection", "close")
        self.end_headers()
        self.close_connection = True
        seen = 0
        try:
            self.wfile.write(b": open\n\n")
            while True:
                with run["cond"]:
                    if seen >= len(run["events"]):
                        run["cond"].wait(1.0)
                    batch = run["events"][seen:]
                if not batch:
                    self.wfile.write(b": keepalive\n\n")
                for payload in batch:
                    self.wfile.write(f"id: {payload['seq']}\ndata: {json.dumps(payload)}\n\n".encode())
                self.wfile.flush()
                seen += len(batch)
                if batch and batch[-1]["event"] in TERMINAL:
                    return
        except (BrokenPipeError, ConnectionResetError):
            print(f"mock: stream for {run_id} closed; run continues", flush=True)


TERMINAL = ("run.completed", "run.cancelled", "run.failed")


def play(run_id):
    """One run's scenario, chosen by words in its input."""
    run = RUNS[run_id]

    def emit(name, **fields):
        with run["cond"]:
            payload = {"event": name, "run_id": run_id, "timestamp": time.time(), **fields,
                       "seq": len(run["events"])}
            if name in ("approval.request", "clarify.request"):
                run["pending"][fields["prompt_id"]] = {k: v for k, v in fields.items()}
                if name == "approval.request":
                    run["status"] = "waiting_for_approval"
            elif name in ("approval.settled", "clarify.settled"):
                run["pending"].pop(fields.get("prompt_id"), None)
                run["status"] = "running"
            elif name in TERMINAL:
                run["status"] = {"run.completed": "completed", "run.cancelled": "cancelled",
                                 "run.failed": "failed"}[name]
                run["output"] = fields.get("output")
            run["events"].append(payload)
            run["cond"].notify_all()

    def wait(seconds):
        """Sleep; True if the app asked to stop."""
        return run["stop"].wait(seconds)

    def until(event):
        """Wait for an answer; True if the app asked to stop first."""
        while not event.wait(1.0):
            if run["stop"].is_set():
                return True
        return False

    text = run["input"].lower()
    emit("run.started")
    emit("tool.started", tool="search_hybrid", preview={"query": run["input"][:60], "k": 8})
    if wait(1.2):
        return emit("run.cancelled")
    emit("tool.completed", tool="search_hybrid", duration=1.2, error=False,
         preview='[{"title": "mock result 1"}, {"title": "mock result 2"}]')
    if "approve" in text:
        emit("tool.started", tool="terminal", preview={"command": "ls ~/Downloads"})
        emit("approval.request", kind="approval", prompt_id="req_" + uuid.uuid4().hex[:6],
             execution_generation=GENERATION, command="ls ~/Downloads",
             description="Run a shell command on the Mac.", choices=["once", "deny", "session", "always"])
        pid = next(iter(run["pending"]))
        if until(run["approval"]):
            return emit("run.cancelled")
        emit("approval.settled", prompt_id=pid, execution_generation=GENERATION)
        denied = run["choice"] == "deny"
        emit("tool.completed", tool="terminal", duration=0.1, error=denied,
             preview="BLOCKED: denied by user" if denied else "notes.txt\nslides.pdf")
    asked = None
    if "question" in text or "pick" in text or "ask" in text:
        multi = "pick" in text
        choices = [] if ("ask" in text and "question" not in text and not multi) else \
            ["Downloads (Recommended)", "Desktop", "Both"]
        question = ("Which folders should I tidy?" if multi else
                    "Which folder should I tidy?" if choices else "What should I call the new folder?")
        emit("clarify.request", kind="clarify", prompt_id="clr_" + uuid.uuid4().hex[:6],
             execution_generation=GENERATION, question=question, choices=choices, multi_select=multi)
        pid = next(p for p, v in run["pending"].items() if v["kind"] == "clarify")
        if until(run["clarify"]):
            return emit("run.cancelled")
        emit("clarify.settled", prompt_id=pid, execution_generation=GENERATION)
        asked = run["answer"]
    if "slow" in text and wait(30):
        return emit("run.cancelled")
    answer = f"Mock reply to: **{run['input'][:80]}**. Two results came back from the search."
    if asked is not None:
        answer += f" You answered: {asked!r}." if asked else " You skipped the question."
    if "markdown" in text:
        answer = MARKDOWN_SAMPLE
    if run["notes"]:
        answer += " Attachments: " + "; ".join(run["notes"]) + "."
    for i in range(0, len(answer), 6):
        emit("message.delta", delta=answer[i:i + 6])
        time.sleep(0.04)
    emit("run.completed", output=answer, usage={"input_tokens": 10, "output_tokens": 20, "total_tokens": 30})
    sid = run.get("session_id")
    if sid:
        with LOCK:
            entry = SESSIONS.setdefault(sid, {"source": "api_server", "title": None, "messages": []})
            entry["last_active"] = time.time()
            entry["messages"] += [{"role": "user", "content": run["input"]},
                                  {"role": "assistant", "content": answer}]
    print(f"mock: run {run_id} {run['status']}", flush=True)

def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--port", type=int, default=8699)
    ap.add_argument("--key", required=True)
    args = ap.parse_args()
    Handler.key = args.key
    print(f"mock hermes on http://127.0.0.1:{args.port}", flush=True)
    ThreadingHTTPServer(("127.0.0.1", args.port), Handler).serve_forever()


if __name__ == "__main__":
    main()
