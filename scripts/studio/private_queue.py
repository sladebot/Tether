#!/usr/bin/env python3
"""Loopback-only durable run admission for a dedicated, local-only Hermes gateway."""
import fcntl
import hmac
import json
import os
import re
import sqlite3
import subprocess
import threading
import time
import uuid
from contextlib import closing
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from urllib.error import HTTPError
from urllib.parse import urlsplit
from urllib.request import HTTPRedirectHandler, ProxyHandler, Request, build_opener

TERMINAL = {"completed", "failed", "cancelled", "interrupted"}


class RefuseRedirect(HTTPRedirectHandler):
    def redirect_request(self, *args, **kwargs):
        return None


def loopback_url(value):
    url = urlsplit(value)
    if (url.scheme != "http" or url.hostname != "127.0.0.1" or
            url.username or url.password or url.query or url.fragment):
        raise ValueError("Upstreams must use explicit HTTP loopback URLs")
    return value.rstrip("/")


def upstream(base, token, path, body=None, headers=None):
    request = Request(base + path, data=body, headers={
        "Authorization": "Bearer " + token,
        "Content-Type": "application/json",
        **(headers or {}),
    })
    return build_opener(ProxyHandler({}), RefuseRedirect()).open(request, timeout=20)


def json_request(base, token, path, body=None, headers=None):
    with upstream(base, token, path, body, headers) as response:
        return json.load(response)


class Queue:
    def __init__(self, path, capacity, submit, status, readiness):
        self.path = path
        self.capacity = capacity
        self.submit = submit
        self.status = status
        self.readiness = readiness
        with closing(self.connect()) as db, db:
            db.execute("""CREATE TABLE IF NOT EXISTS jobs (
                id TEXT PRIMARY KEY, idem TEXT UNIQUE, payload TEXT, state TEXT,
                upstream_id TEXT, started REAL, result TEXT, reason TEXT)""")

    def connect(self):
        db = sqlite3.connect(self.path)
        db.row_factory = sqlite3.Row
        return db

    def enqueue(self, key, payload):
        with closing(self.connect()) as db, db:
            db.execute("BEGIN IMMEDIATE")
            existing = db.execute("SELECT * FROM jobs WHERE idem = ?", (key,)).fetchone()
            if existing:
                if existing["payload"] != payload:
                    raise RequestError(409, "Submission ID already belongs to a different request.")
                return existing["id"], existing["state"]
            count = db.execute("SELECT count(*) FROM jobs WHERE state = 'queued'").fetchone()[0]
            if count >= self.capacity:
                raise RequestError(429, "The Studio queue is full. Try again after a job finishes.")
            job = uuid.uuid4().hex
            db.execute("INSERT INTO jobs VALUES (?, ?, ?, 'queued', NULL, NULL, NULL, NULL)",
                       (job, key, payload))
            return job, "queued"

    def lookup(self, job):
        with closing(self.connect()) as db:
            row = db.execute("SELECT * FROM jobs WHERE id = ?", (job,)).fetchone()
        if row is None:
            raise RequestError(404, "Private run not found.")
        return row

    def cancel_queued(self, job):
        with closing(self.connect()) as db, db:
            return bool(db.execute(
                "UPDATE jobs SET state = 'cancelled' WHERE id = ? AND state = 'queued'", (job,)
            ).rowcount)

    def tick(self):
        with closing(self.connect()) as db:
            row = db.execute("SELECT * FROM jobs WHERE state = 'running' ORDER BY rowid LIMIT 1").fetchone()
        if row is None:
            reason = self.readiness()
        with closing(self.connect()) as db, db:
            db.execute("BEGIN IMMEDIATE")
            if row is None:
                row = db.execute("SELECT * FROM jobs WHERE state = 'queued' ORDER BY rowid LIMIT 1").fetchone()
                if row is None:
                    return
                if reason:
                    db.execute("UPDATE jobs SET reason = ? WHERE id = ?", (reason, row["id"]))
                    return
                db.execute("UPDATE jobs SET state = 'running', started = ?, reason = NULL WHERE id = ?",
                           (time.time(), row["id"]))
        row = self.lookup(row["id"])
        remote = row["upstream_id"]
        if not remote:
            try:
                result = self.submit(row)
            except HTTPError as error:
                if error.code not in {400, 413, 422}:
                    raise
                with closing(self.connect()) as db, db:
                    db.execute("UPDATE jobs SET state = 'failed', result = ? WHERE id = ?",
                               (json.dumps({"error": "Hermes rejected the private request."}), row["id"]))
                return
            remote = result["run_id"]
            if not isinstance(remote, str) or not re.fullmatch(r"[A-Za-z0-9_-]{1,128}", remote):
                raise ValueError("Invalid Hermes run ID")
            with closing(self.connect()) as db, db:
                db.execute("UPDATE jobs SET upstream_id = ? WHERE id = ?", (remote, row["id"]))
        result = self.status(remote)
        state = result.get("status")
        with closing(self.connect()) as db, db:
            db.execute("UPDATE jobs SET state = ?, result = ? WHERE id = ?",
                       (state if state in TERMINAL else "running", json.dumps(result), row["id"]))

    def work(self):
        delay = 1
        while True:
            try:
                self.tick()
                delay = 1
            except (OSError, ValueError, KeyError, sqlite3.Error, RequestError):
                # Leave uncertain submissions and runs reserved until Hermes reconciles.
                delay = min(delay * 2, 15)
            time.sleep(delay)


class RequestError(Exception):
    def __init__(self, status, message):
        super().__init__(message)
        self.status = status


class Studio:
    def __init__(self, directory):
        self.hermes = loopback_url(os.environ["TETHER_PRIVATE_HERMES_URL"])
        self.omlx = loopback_url(os.environ["TETHER_OMLX_URL"])
        self.api_token = os.environ["TETHER_QUEUE_TOKEN"]
        self.hermes_token = os.environ["TETHER_PRIVATE_HERMES_TOKEN"]
        self.omlx_token = os.environ["TETHER_OMLX_TOKEN"]
        self.inference_token = os.environ["TETHER_INFERENCE_TOKEN"]
        self.model = os.environ["TETHER_INKLING_MODEL"]
        self.input_bytes = int(os.environ["TETHER_INPUT_BYTES"])
        self.output_tokens = int(os.environ["TETHER_OUTPUT_TOKENS"])
        self.swap_limit_mb = int(os.environ["TETHER_SWAP_LIMIT_MB"])
        self.capacity = int(os.environ.get("TETHER_QUEUE_CAPACITY", "8"))
        if min(self.input_bytes, self.output_tokens, self.capacity) < 1 or self.swap_limit_mb < 0:
            raise ValueError("Queue and context budgets must be positive and swap limit nonnegative")
        tokens = {self.api_token, self.hermes_token, self.omlx_token, self.inference_token}
        if len(tokens) != 4 or any(len(token) < 16 for token in tokens):
            raise ValueError("Use separate credentials for each service")
        self.inference_lock = threading.Lock()
        self.inference_marker = directory / "inference-in-flight"
        self.queue = Queue(directory / "jobs.sqlite3", self.capacity,
                           self.submit, self.status, self.readiness)

    def readiness(self):
        if self.inference_marker.exists():
            return "Waiting for the previous inference to be reconciled"
        try:
            pressure = subprocess.check_output(
                ["/usr/sbin/sysctl", "-n", "kern.memorystatus_vm_pressure_level"], text=True, timeout=3
            ).strip()
            swap = subprocess.check_output(
                ["/usr/sbin/sysctl", "-n", "vm.swapusage"], text=True, timeout=3
            )
            used = re.search(r"used\s*=\s*([\d.]+)\s*([KMG])", swap)
            if not used:
                return "Studio memory status is unavailable"
            swap_mb = float(used[1]) * {"K": 1 / 1024, "M": 1, "G": 1024}[used[2]]
            if pressure != "1" or swap_mb > self.swap_limit_mb:
                return "Paused to protect Studio memory"
            models = json_request(self.omlx, self.omlx_token, "/v1/models")
            if any(item.get("id") == self.model for item in models.get("data", [])):
                return None
        except (OSError, ValueError, subprocess.SubprocessError):
            pass
        return "Waiting for Inkling on the Studio"

    def capabilities(self):
        return json_request(self.hermes, self.hermes_token, "/v1/capabilities")

    def submit(self, row):
        capabilities = self.capabilities()
        idem = capabilities.get("features", {}).get("runs_idempotency", {})
        retention = idem.get("retention_seconds", 0)
        if idem.get("durable") is not True or time.time() - row["started"] >= retention:
            raise RequestError(503, "Hermes could not guarantee safe submission replay.")
        return json_request(self.hermes, self.hermes_token, "/v1/runs", row["payload"].encode(), {
            "Idempotency-Key": row["id"],
            "X-Hermes-Session-Id": json.loads(row["payload"])["session_id"],
        })

    def status(self, remote):
        return json_request(self.hermes, self.hermes_token, "/v1/runs/" + remote)


class Handler(BaseHTTPRequestHandler):
    studio = None
    inference = False
    timeout = 25

    def log_message(self, *_):
        pass

    def send_json(self, status, data):
        raw = json.dumps(data).encode()
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(raw)))
        self.end_headers()
        self.wfile.write(raw)

    def read_json(self):
        length = int(self.headers.get("Content-Length", "0"))
        if length < 1 or length > self.studio.input_bytes:
            raise RequestError(413, "This request exceeds the Studio input budget. Shorten its context.")
        value = json.loads(self.rfile.read(length))
        if not isinstance(value, dict):
            raise RequestError(400, "Expected a JSON object.")
        return value

    def do_GET(self):
        self.handle_request(False)

    def do_POST(self):
        self.handle_request(True)

    def handle_request(self, post):
        studio = self.studio
        token = studio.inference_token if self.inference else studio.api_token
        try:
            if not hmac.compare_digest(self.headers.get("Authorization", "").encode(),
                                       ("Bearer " + token).encode()):
                raise RequestError(401, "Invalid endpoint token.")
            if self.inference:
                if not post and self.path == "/v1/models":
                    self.send_json(200, {"object": "list", "data": [{"id": studio.model, "object": "model"}]})
                    return
                if not post or self.path != "/v1/chat/completions":
                    raise RequestError(404, "Inference route not found.")
                self.forward_inference(self.read_json())
            else:
                event_request = re.fullmatch(r"/v1/runs/([a-f0-9]{32})/events", self.path)
                if not post and event_request:
                    self.send_event_snapshot(event_request[1])
                else:
                    status, result = self.route(post)
                    self.send_json(status, result)
        except RequestError as error:
            self.send_json(error.status, {"error": {"message": str(error)}})
        except (BrokenPipeError, ConnectionResetError):
            pass
        except HTTPError as error:
            self.send_json(error.code, {"error": {"message": "The local backend rejected this request."}})
        except (ValueError, OSError, sqlite3.Error):
            self.send_json(503, {"error": {"message": "The Studio service is unavailable."}})

    def send_event_snapshot(self, job):
        row = self.studio.queue.lookup(job)
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream")
        self.end_headers()
        # A short snapshot lets a disconnected client fall back to run polling.
        if row["state"] in TERMINAL:
            event = json.loads(row["result"] or "{}")
            event["event"] = "run." + row["state"]
            self.wfile.write(f"data: {json.dumps(event)}\n\n".encode())

    def route(self, post):
        studio = self.studio
        queue = studio.queue
        if not post and self.path == "/v1/capabilities":
            return 200, {
                "platform": "hermes-agent", "auth": {"type": "bearer", "required": True},
                "features": dict.fromkeys(("private_queue", "run_submission", "run_status",
                                            "run_events_sse", "run_stop"), True) |
                {"runs_idempotency": {"supported": True, "durable": True, "retention_seconds": 86400}},
            }
        if not post and self.path == "/v1/models":
            return 200, {"data": [{"id": studio.model}]}
        if not post and self.path == "/api/model/options":
            return 200, {"model": studio.model, "providers": []}
        if post and self.path == "/v1/runs":
            data = self.read_json()
            key = self.headers.get("Idempotency-Key", "")
            if not re.fullmatch(r"[A-Za-z0-9_-]{1,128}", key):
                raise RequestError(422, "A stable submission ID is required.")
            if data.get("model") or data.get("provider"):
                raise RequestError(422, "Private uses the Studio's pinned Inkling model.")
            session = data.get("session_id")
            if not isinstance(session, str) or not re.fullmatch(r"[0-9a-f-]{36}", session):
                raise RequestError(422, "A valid private conversation ID is required.")
            payload = {key: data[key] for key in ("input", "session_id", "conversation_history") if key in data}
            if not isinstance(payload.get("input"), str) or not payload["input"].strip():
                raise RequestError(422, "A private message is required.")
            job, state = queue.enqueue(key, json.dumps(payload, sort_keys=True))
            return 202, {"run_id": job, "status": state}
        match = re.fullmatch(r"/v1/runs/([a-f0-9]{32})(?:/(stop|approval|steer|events))?", self.path)
        if not match:
            raise RequestError(404, "Queue route not found.")
        job, action = match.groups()
        row = queue.lookup(job)
        if not post and not action:
            result = json.loads(row["result"] or "{}")
            reason = row["reason"]
            if not reason and row["state"] == "queued":
                reason = "Waiting for the Studio’s private slot"
            return 200, {**result, "run_id": job, "status": row["state"], "queue_reason": reason}
        if post and action == "stop":
            if queue.cancel_queued(job) or row["state"] in TERMINAL:
                return 200, {"accepted": True}
            row = queue.lookup(job)
        if post and action in {"stop", "approval", "steer"}:
            if not row["upstream_id"]:
                raise RequestError(503, "Waiting for Hermes to acknowledge the run.")
            body = b"{}" if action == "stop" else json.dumps(self.read_json()).encode()
            result = json_request(studio.hermes, studio.hermes_token,
                                  f"/v1/runs/{row['upstream_id']}/{action}", body)
            return 200, result
        raise RequestError(404, "Queue route not found.")

    def forward_inference(self, data):
        studio = self.studio
        if data.get("model") != studio.model:
            raise RequestError(422, "Only the pinned Inkling model is available.")
        if data.get("n", 1) != 1:
            raise RequestError(422, "Only one completion per private request is allowed.")
        for key in ("max_tokens", "max_completion_tokens"):
            if key in data and (type(data[key]) is not int or not 1 <= data[key] <= studio.output_tokens):
                raise RequestError(422, "Requested output exceeds the Studio budget.")
        if "max_completion_tokens" in data:
            data["max_tokens"] = min(data.get("max_tokens", studio.output_tokens),
                                     data.pop("max_completion_tokens"))
        data.setdefault("max_tokens", studio.output_tokens)
        messages = data.get("messages")
        if not isinstance(messages, list) or any(
            not isinstance(message, dict) or
            not isinstance(message.get("content"), (str, type(None)))
            for message in messages
        ):
            raise RequestError(422, "Private inference accepts text messages only.")
        if not studio.inference_lock.acquire(blocking=False):
            raise RequestError(429, "Inkling is already processing a private request.")
        try:
            reason = studio.readiness()
            if reason:
                raise RequestError(503, reason)
            studio.inference_marker.touch(exist_ok=False)
            try:
                response = upstream(studio.omlx, studio.omlx_token, "/v1/chat/completions",
                                    json.dumps(data).encode())
            except HTTPError:
                studio.inference_marker.unlink()
                raise
            with response:
                self.send_response(200)
                self.send_header("Content-Type", response.headers.get("Content-Type", "application/json"))
                self.end_headers()
                disconnected = False
                streaming = "text/event-stream" in response.headers.get("Content-Type", "")
                trailing = b""
                completed = False
                while block := response.read1(8192):
                    if streaming and not completed:
                        chunk = trailing + block
                        completed = b"data: [DONE]" in chunk
                        trailing = chunk[-16:]
                    if not disconnected:
                        try:
                            self.wfile.write(block)
                            self.wfile.flush()
                        except (BrokenPipeError, ConnectionResetError):
                            disconnected = True
            if not streaming or completed:
                studio.inference_marker.unlink()
        finally:
            studio.inference_lock.release()


def main():
    os.umask(0o077)
    directory = Path(os.environ["TETHER_QUEUE_DIR"])
    directory.mkdir(parents=True, exist_ok=True)
    with (directory / "worker.lock").open("a") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        studio = Studio(directory)
        Handler.studio = studio

        class InferenceHandler(Handler):
            inference = True

        inference = ThreadingHTTPServer(("127.0.0.1", 18645), InferenceHandler)
        api = ThreadingHTTPServer(("127.0.0.1", 18644), Handler)
        threading.Thread(target=studio.queue.work, daemon=True).start()
        threading.Thread(target=inference.serve_forever, daemon=True).start()
        api.serve_forever()


if __name__ == "__main__":
    main()
