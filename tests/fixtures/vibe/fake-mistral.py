#!/usr/bin/env python3
"""A tiny fake Mistral-compatible API for capturing Vibe fixtures (no real key needed).

  fake-mistral.py PORT STATEDIR
Serves GET /v1/models and POST /v1/chat/completions (stream or not). Behaviour:
  * STATEDIR/mode (default "ok"): ok | 401 | 429 | 500 | slow (3 s per chunk-less pause before answering)
  * a request whose last message is a tool result gets the final answer "ok done";
    a user prompt containing NOTOOL (or the smoke test's "Reply with exactly") gets "ok done" at once; any other user prompt makes the model call the
    `bash` tool once (echo hi), the next request (with the tool result) gets "ok done".
  * every request is appended to STATEDIR/requests.jsonl (path, headers without the key value, body).
Usage numbers are fixed per request: prompt 1000 (+500 per message already in the conversation), completion 50,
of which cached = prompt // 2 (as prompt_tokens_details.cached_tokens).
"""
import json, sys, time, os, uuid
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

PORT = int(sys.argv[1]); STATE = sys.argv[2]
os.makedirs(STATE, exist_ok=True)

def mode():
    try:
        return open(os.path.join(STATE, "mode")).read().strip() or "ok"
    except OSError:
        return "ok"

def text_of(m):
    c = m.get("content")
    if isinstance(c, list):
        return "".join(p.get("text", "") for p in c if isinstance(p, dict))
    return c or ""

class H(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    def log_message(self, *a): pass
    def _send(self, code, body, ctype="application/json", extra=None):
        data = body if isinstance(body, bytes) else body.encode()
        self.send_response(code)
        self.send_header("Content-Type", ctype); self.send_header("Content-Length", str(len(data)))
        for k, v in (extra or {}).items(): self.send_header(k, v)
        self.end_headers(); self.wfile.write(data)
    def do_GET(self):
        self._log(None)
        if self.path.startswith("/v1/models"):
            ids = ["mistral-5-flash", "mistral-5-nano", "devstral-2"]
            self._send(200, json.dumps({"object": "list", "data": [
                {"id": i, "object": "model", "capabilities": {"completion_chat": True}, "max_context_length": 262144} for i in ids]}))
        else:
            self._send(404, "{}")
    def _log(self, body):
        h = {k: ("<set>" if k.lower() in ("authorization", "x-api-key") else v) for k, v in self.headers.items()}
        with open(os.path.join(STATE, "requests.jsonl"), "a") as f:
            f.write(json.dumps({"t": time.time(), "method": self.command, "path": self.path, "headers": h, "body": body}) + "\n")
    def do_POST(self):
        n = int(self.headers.get("Content-Length") or 0)
        raw = self.rfile.read(n) if n else b""
        try: body = json.loads(raw or b"{}")
        except ValueError: body = {"_raw": raw.decode("latin1")[:200]}
        self._log(body)
        md = mode()
        if md == "401":
            return self._send(401, json.dumps({"message": "Unauthorized", "request_id": "fake"}))
        if md == "429":
            return self._send(429, json.dumps({"message": "Rate limit exceeded", "type": "rate_limited"}), extra={"Retry-After": "1", "X-Ratelimit-Limit-Req-Minute": "0"})
        if md == "500":
            return self._send(500, json.dumps({"message": "boom"}))
        if not self.path.endswith("/chat/completions"):
            return self._send(404, "{}")
        msgs = body.get("messages", [])
        last = msgs[-1] if msgs else {}
        model = body.get("model", "mistral-5-flash")
        if md == "slow": time.sleep(float(open(os.path.join(STATE, "slow")).read() if os.path.exists(os.path.join(STATE, "slow")) else 3))
        want_tool = last.get("role") == "user" and "NOTOOL" not in text_of(last) and "Reply with exactly" not in text_of(last) and any(t.get("function", {}).get("name") == "bash" for t in body.get("tools") or [])
        pt = 1000 + 500 * len(msgs); ct = 50
        usage = {"prompt_tokens": pt, "completion_tokens": ct, "total_tokens": pt + ct, "prompt_tokens_details": {"cached_tokens": pt // 2}}
        if want_tool:
            delta = {"role": "assistant", "content": "", "tool_calls": [{"id": "call00001", "index": 0, "type": "function", "function": {"name": "bash", "arguments": json.dumps({"command": "echo hi"})}}]}
            fin = "tool_calls"; msg = {"role": "assistant", "content": "", "tool_calls": delta["tool_calls"]}
        else:
            delta = {"role": "assistant", "content": "ok done"}; fin = "stop"; msg = {"role": "assistant", "content": "ok done"}
        cid = uuid.uuid4().hex
        if body.get("stream"):
            self.send_response(200); self.send_header("Content-Type", "text/event-stream"); self.send_header("Transfer-Encoding", "chunked"); self.end_headers()
            def ch(obj):
                d = ("data: " + json.dumps(obj) + "\n\n").encode()
                self.wfile.write(b"%x\r\n" % len(d) + d + b"\r\n"); self.wfile.flush()
            ch({"id": cid, "object": "chat.completion.chunk", "model": model, "choices": [{"index": 0, "delta": delta, "finish_reason": None}]})
            ch({"id": cid, "object": "chat.completion.chunk", "model": model, "choices": [{"index": 0, "delta": {}, "finish_reason": fin}], "usage": usage})
            d = b"data: [DONE]\n\n"; self.wfile.write(b"%x\r\n" % len(d) + d + b"\r\n0\r\n\r\n"); self.wfile.flush()
        else:
            self._send(200, json.dumps({"id": cid, "object": "chat.completion", "model": model, "choices": [{"index": 0, "message": msg, "finish_reason": fin}], "usage": usage}))

ThreadingHTTPServer(("127.0.0.1", PORT), H).serve_forever()
