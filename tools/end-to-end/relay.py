"""Stands in for the relay and gives the test Gitea an https address. Only for the test, see README.md.

https on 443: `relay.test` and `beside.test` each answer like the relay does (its interface is docs/api.md there), `git.test` passes everything on to
Gitea.
http on 8081, only for the test itself: what has arrived at one of the relays, what the app has stored, and what the notifier there asked
Gitea for.
"""
import base64, hashlib, http.client, json, re, ssl, threading, time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

lock = threading.Lock()
relays = {name: {"messages": [], "states": [], "asked": []} for name in ("relay.test", "beside.test")}
# Which relay each address talked to last, because a request to Gitea does not say whose it is.
callers = {}
settings, gitea = None, None


class Mailboxes:
    """For pairing. The sequences from push-relay say whether they answer like the real ones."""

    def __init__(self):
        self.all = {}

    def answer(self, method, who, body, now):
        self.all = {k: m for k, m in self.all.items() if now < m["ends"] + (30 if m["content"] else 0)}
        m = self.all.get(who)
        gone = 410, {"error": "unknown_pairing"}
        if method == "POST":
            if m is None:
                m = self.all[who] = {"ends": now + 600, "content": b"", "cancelled": False}
            return gone if m["cancelled"] or now >= m["ends"] else (201, {"expires_in": int(m["ends"] - now)})
        if method == "PUT" and not body:
            return 400, {"error": "bad_request"}
        if method == "PUT" and len(body) > 4096:
            return 413, {"error": "too_large"}
        if method == "DELETE":
            if m and m["content"]:
                return 409, {"error": "pairing_used"}
            if m:
                m["cancelled"] = True
            return 204, b""
        if m is None or m["cancelled"]:
            return gone
        if method == "GET":
            return (200, m["content"]) if m["content"] else (204, b"")
        if m["content"] not in (b"", body):
            return 409, {"error": "pairing_used"}
        m["content"] = body
        return 204, b""


def check_mailboxes(path):
    with open(path) as f:
        sample = json.load(f)
    for q in sample["sequences"]:
        boxes, now = Mailboxes(), 0
        for step in q["steps"]:
            now += step.get("after", 0)
            status, content = boxes.answer(step["do"], sample["credential"], step.get("body", "").encode(), now)
            wanted = {k: step[k] for k in ("error", "expires_in") if k in step} or step.get("returns", "").encode()
            assert (status, content) == (step["status"], wanted), (q["name"], step, status, content)


check_mailboxes("/pairing.json")
mailboxes = Mailboxes()


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, *_):
        pass

    def body(self):
        return self.rfile.read(int(self.headers.get("Content-Length") or 0))

    def answer(self, code, body=b"", headers=()):
        self.send_response(code)
        for name, value in headers:
            self.send_header(name, value)
        if code not in (204, 304):
            self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def refuse(self, code, word):
        self.answer(code, json.dumps({"error": word}).encode())


class Outside(Handler):
    def handle_any(self):
        if self.headers.get("Host") == "git.test":
            return self.pass_on()
        return self.relay(self.headers.get("Host"))

    do_GET = do_POST = do_PUT = do_DELETE = do_PATCH = handle_any

    def pass_on(self):
        with lock:
            asked = relays.get(callers.get(self.client_address[0]))
            if asked:
                asked["asked"].append(self.path)
        c = http.client.HTTPConnection("127.0.0.1", gitea, timeout=30)
        c.request(self.command, self.path, self.body(), {k: v for k, v in self.headers.items() if k.lower() in ("authorization", "accept", "range")})
        r = c.getresponse()
        self.answer(r.status, r.read(), [(k, v) for k, v in r.getheaders() if k in ("X-Total-Count", "Content-Type", "Location")])

    def relay(self, name):
        body = self.body()
        if name not in relays:
            return self.refuse(404, "not_found")
        if self.path == "/v1/pairing":
            who = self.headers.get("Authorization") or ""
            if not re.fullmatch(r"Bearer prm_[A-Za-z0-9_-]{43}", who):
                return self.refuse(400, "bad_credentials")
            with lock:
                status, content = mailboxes.answer(self.command, who, body, time.monotonic())
            return self.answer(status, content if isinstance(content, bytes) else json.dumps(content).encode())
        if not re.fullmatch(r"Bearer pra_[A-Za-z0-9_-]{43}", self.headers.get("Authorization") or ""):
            return self.refuse(400, "bad_credentials")
        what = f"{self.command} {self.path}"
        with lock:
            callers[self.client_address[0]] = name
            if what == "GET /v1/slots/settings":
                if settings is None:
                    return self.answer(204)
                tag = '"' + hashlib.sha256(settings).hexdigest()[:32] + '"'
                if tag in (self.headers.get("If-None-Match") or ""):
                    return self.answer(304, headers=[("ETag", tag)])
                return self.answer(200, settings, [("ETag", tag)])
            if what == "PUT /v1/slots/state":
                if not 0 < len(body) <= 16384:
                    return self.refuse(413, "too_large")
                relays[name]["states"].append(base64.b64encode(body).decode())
                return self.answer(204)
            if what == "POST /v1/notification":
                n = json.loads(body)
                if set(n) != {"payload", "ttl", "collapse_id"} or not n["collapse_id"].isascii() or not 0 < len(n["collapse_id"]) <= 64:
                    return self.refuse(400, "bad_request")
                relays[name]["messages"].append(n)
                return self.answer(201, b"{}")
        self.refuse(404, "not_found")


class Inside(Handler):
    def do_GET(self):
        with lock:
            self.answer(200, json.dumps(relays[self.path[1:]]).encode())

    def do_PUT(self):
        global settings, gitea
        body = self.body()
        with lock:
            if self.path == "/settings":
                settings = body
            elif self.path.startswith("/pairing/"):
                status, content = mailboxes.answer("PUT", "Bearer " + self.path.removeprefix("/pairing/"), body, time.monotonic())
                return self.answer(status, content if isinstance(content, bytes) else json.dumps(content).encode())
            else:
                gitea = int(body)
        self.answer(204)


outside = ThreadingHTTPServer(("0.0.0.0", 443), Outside)
context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
context.load_cert_chain("/certs/server.crt", "/certs/server.key")
outside.socket = context.wrap_socket(outside.socket, server_side=True)
threading.Thread(target=outside.serve_forever, daemon=True).start()
ThreadingHTTPServer(("127.0.0.1", 8081), Inside).serve_forever()
