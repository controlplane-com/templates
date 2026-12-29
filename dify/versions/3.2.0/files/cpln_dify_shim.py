"""Dify code executor relay: speaks the dify-sandbox API and runs each request in a Control Plane sandbox session.

Rendered by the dify chart (codeExecution.controlPlaneSandbox.enabled) and run with the dify-api image's python3.
Each POST /v1/sandbox/run opens a session on the chart's worker, uploads the program, runs it with python3 or node,
answers in dify-sandbox's format and deletes the session. Configuration comes from env vars the chart sets.
"""
import base64
import hmac
import http.client
import io
import json
import os
import sys
import threading
import time
import urllib.parse
import zipfile
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

PORT = 8194
WAKE_SECONDS = 120  # budget to wake a scaled-to-zero worker; not counted against the run timeout
MAX_IN_FLIGHT = 50  # dify-sandbox's max_requests: above it, 503 Too many requests
MAX_BODY = 16 * 1024 * 1024
MAX_STDOUT = 2 * 1024 * 1024
MAX_STDERR = 256 * 1024
EXIT_KILLED = 137

ORG = os.environ.get("CPLN_ORG", "")
GVC = os.environ.get("DIFY_SBX_GVC", "")
WORKER = os.environ.get("DIFY_SBX_WORKER", "")
RUNTIME = os.environ.get("DIFY_SBX_RUNTIME") or "runsc"
NODE_IMAGE = os.environ.get("DIFY_SBX_NODE_IMAGE", "")
TIMEOUT = int(os.environ.get("DIFY_SBX_TIMEOUT") or 15)
MEMORY_MB = int(os.environ.get("DIFY_SBX_MEMORY_MB") or 256)
API_KEY = os.environ.get("API_KEY", "").encode()
SELF = os.environ.get("CPLN_WORKLOAD", "").rsplit("/", 1)[-1]

NO_NODE = ("error: JavaScript needs a Node.js image: copy node:20-bookworm-slim into your org's registry once and set "
           "codeExecution.controlPlaneSandbox.nodeImage to //image/node:20-bookworm-slim (README, Control Plane sandbox)\n")

RUNS = threading.BoundedSemaphore(int(os.environ.get("DIFY_SBX_MAX_CONCURRENT") or 6))
IN_FLIGHT = [0]
IN_FLIGHT_LOCK = threading.Lock()
LIBS = b""  # Dify's own jinja2 + markupsafe (.py files), for Template Transform and Jinja2 runs


def log(msg):
    sys.stdout.write(time.strftime("%Y-%m-%dT%H:%M:%SZ ", time.gmtime()) + msg + "\n")
    sys.stdout.flush()


def build_libs():
    """Zip the jinja2 and markupsafe packages this image ships (Dify's own versions), sources only."""
    import jinja2
    import markupsafe
    buf = io.BytesIO()
    with zipfile.ZipFile(buf, "w", zipfile.ZIP_DEFLATED) as zf:
        for mod in (jinja2, markupsafe):
            root = os.path.dirname(mod.__file__)
            base = os.path.dirname(root)
            for dirpath, _, files in os.walk(root):
                for f in files:
                    if f.endswith(".py") or f == "py.typed":
                        full = os.path.join(dirpath, f)
                        zf.write(full, os.path.relpath(full, base))
    return buf.getvalue()


class SessionError(Exception):
    pass


def api(method, path, body=None, timeout=60):
    url = urllib.parse.urlsplit(os.environ["CPLN_ENDPOINT"])
    cls = http.client.HTTPSConnection if url.scheme == "https" else http.client.HTTPConnection
    conn = cls(url.netloc, timeout=timeout)
    try:
        conn.request(method, path, body=None if body is None else json.dumps(body),
                     headers={"Authorization": os.environ["CPLN_TOKEN"], "Content-Type": "application/json"})
        resp = conn.getresponse()
        return resp.status, resp.getheader("Retry-After"), resp.read().decode("utf-8", "replace")
    finally:
        conn.close()


def sessions_path():
    return "/org/%s/gvc/%s/workload/%s/-sessions" % (ORG, GVC, WORKER)


def retry_after(header):
    try:
        return max(1.0, float(header))
    except (TypeError, ValueError):
        return 5.0


def create_session(image):
    body = {
        "limits": {"memoryMb": MEMORY_MB},
        "runtime": RUNTIME,
        # The worker ends the session on its own if the relay never deletes it (a restart mid-run).
        "timeoutSeconds": TIMEOUT + WAKE_SECONDS,
        "metadata": {"app": "dify", "workload": SELF},
    }
    if image:
        body["image"] = image
    deadline = time.monotonic() + WAKE_SECONDS
    while True:
        try:
            status, retry, text = api("POST", sessions_path(), body, timeout=90)
        except (OSError, http.client.HTTPException) as exc:
            if time.monotonic() + 5 < deadline:
                time.sleep(5)
                continue
            raise SessionError("cpln sandbox: could not reach the Control Plane API: %s" % exc)
        if status == 201:
            try:
                s = json.loads(text)
            except ValueError:
                raise SessionError("cpln sandbox: session create returned a body that is not JSON")
            if not all(s.get(k) for k in ("name", "token", "endpoint", "workspace")):
                raise SessionError("cpln sandbox: session create returned no name, token, endpoint or workspace")
            return s
        # Busy (429), a worker without an endpoint yet (409), or one waking or restarting (502/503/504, or 424
        # with an upstream connect error). A 424 for a failed image pull is final and is not retried.
        transient = status in (409, 429, 502, 503, 504) or (status == 424 and "upstream connect error" in text)
        pause = retry_after(retry)
        if transient and time.monotonic() + pause < deadline:
            time.sleep(pause)
            continue
        hint = ""
        if status == 403 and "pull" in text:
            hint = " (the relay identity needs pull on codeExecution.controlPlaneSandbox.nodeImage; the platform honours only a pull grant on all org images today, see the README, Control Plane sandbox)"
        elif status in (401, 403):
            hint = " (the relay's identity needs connect and view on the sandbox worker; the chart's policy grants them, allow a minute after install)"
        elif status == 429:
            hint = " (every slot is busy; raise codeExecution.controlPlaneSandbox.maxConcurrent and worker.memory)"
        elif status == 424 and image:
            hint = " (the worker could not pull codeExecution.controlPlaneSandbox.nodeImage; with egress closed it must be in your org's registry, //image/NAME:TAG)"
        raise SessionError("cpln sandbox: session create answered HTTP %d%s: %s" % (status, hint, text[:300]))


def delete_session(name):
    try:
        api("DELETE", "%s/%s" % (sessions_path(), name), timeout=30)
    except Exception:  # the session's own timeout ends it
        pass


def worker_conn(session, timeout):
    return http.client.HTTPSConnection(urllib.parse.urlsplit(session["endpoint"]).netloc, timeout=timeout)


def upload(session, path, data):
    conn = worker_conn(session, 60)
    try:
        q = urllib.parse.urlencode({"session": session["name"], "path": path})
        conn.request("POST", "/_files?" + q, body=data,
                     headers={"X-Access-Token": session["token"], "Content-Type": "application/octet-stream"})
        resp = conn.getresponse()
        text = resp.read()[:300]
        if resp.status != 200:
            raise SessionError("cpln sandbox: file upload answered HTTP %d: %r" % (resp.status, text))
    finally:
        conn.close()


def execute(language, code):
    """Returns (stdout, error) the way dify-sandbox fills data.stdout and data.error. Raises SessionError."""
    if language == "nodejs" and not NODE_IMAGE:
        return "", NO_NODE
    image = NODE_IMAGE if language == "nodejs" else ""
    session = create_session(image)
    ws = session["workspace"].rstrip("/")
    started = None
    conn = None
    try:
        envs = {}
        if language == "nodejs":
            prog, cmd = ws + "/main.js", "node"
        else:
            prog, cmd = ws + "/main.py", "python3"
            if "jinja2" in code:
                upload(session, ws + "/dify-libs.zip", LIBS)
                envs["PYTHONPATH"] = ws + "/dify-libs.zip"
        upload(session, prog, code.encode("utf-8"))
        started = time.monotonic()
        conn = worker_conn(session, TIMEOUT + 30)
        conn.request("POST", "/_api/process/start",
                     body=json.dumps({"cmd": cmd, "args": [prog], "session": session["name"],
                                      "envs": envs, "timeoutMs": TIMEOUT * 1000}),
                     headers={"X-Access-Token": session["token"], "Content-Type": "application/json"})
        resp = conn.getresponse()
        if resp.status != 200:
            raise SessionError("cpln sandbox: process start answered HTTP %d: %r" % (resp.status, resp.read()[:300]))
        out, err = bytearray(), bytearray()  # raw bytes: a UTF-8 character can span two chunks
        exit_code, ended, over = None, False, False
        for raw in resp:
            line = raw.decode("utf-8", "replace").strip()
            if not line.startswith("data:"):
                continue
            event = json.loads(line[5:])
            if event.get("event") == "data":
                chunk = base64.b64decode(event.get("b64", ""))
                if event.get("channel") == "stderr":
                    if len(err) < MAX_STDERR:
                        err += chunk[:MAX_STDERR - len(err)]
                else:
                    if len(out) + len(chunk) > MAX_STDOUT:
                        over = True
                        break
                    out += chunk
            elif event.get("event") == "end":
                exit_code, ended = event.get("exitCode"), True
                break
        elapsed = time.monotonic() - started
        if over:
            return "", "error: output exceeded 2 MiB\n"
        if not ended and elapsed < TIMEOUT:
            raise SessionError("cpln sandbox: the worker closed the run before it finished; try again")
        stdout = out.decode("utf-8", "replace")
        stderr = err.decode("utf-8", "replace")
        if exit_code is None and elapsed < TIMEOUT:
            raise SessionError("cpln sandbox: the run ended without an exit code: %s" % stderr[-300:])
        if exit_code is None or (exit_code < 0 and elapsed >= TIMEOUT) or (exit_code == EXIT_KILLED and elapsed >= TIMEOUT):
            return stdout, ("error: timeout\n[cpln sandbox] stopped after %d seconds "
                                  "(codeExecution.controlPlaneSandbox.timeoutSeconds)\n" % TIMEOUT)
        if (exit_code == 128 and "WaitPID" in stderr) or exit_code == EXIT_KILLED:
            return stdout, ("error: [cpln sandbox] stopped: more than %d MB of memory "
                                  "(codeExecution.controlPlaneSandbox.memoryMb)\n" % MEMORY_MB)
        if exit_code != 0:
            if stderr and not stderr.endswith("\n"):
                stderr += "\n"
            stderr += "error: exit status %d\n" % exit_code
        return stdout, stderr
    except (OSError, http.client.HTTPException, ValueError) as exc:
        raise SessionError("cpln sandbox: %s" % exc)
    finally:
        if conn is not None:
            conn.close()
        # Deleted after the answer is built; the caller does not wait on it.
        threading.Thread(target=delete_session, args=(session["name"],), daemon=True).start()


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    server_version = "cpln-dify-shim"

    def log_message(self, fmt, *args):  # one line per run is logged instead
        pass

    def reply(self, status, obj=None, close=False):
        if close:
            self.close_connection = True
        data = b"" if obj is None else json.dumps(obj).encode()
        self.send_response(status)
        if obj is not None:
            self.send_header("Content-Type", "application/json; charset=utf-8")
        self.send_header("Content-Length", str(len(data)))
        if close:
            self.send_header("Connection", "close")
        self.end_headers()
        self.wfile.write(data)

    def authorized(self):
        return bool(API_KEY) and hmac.compare_digest(self.headers.get("X-Api-Key", "").encode(), API_KEY)

    def do_GET(self):
        path = self.path.split("?", 1)[0]
        if path == "/health":
            return self.reply(200, "ok")
        if not path.startswith("/v1/sandbox/"):
            return self.reply(404, {"code": -404, "message": "not found", "data": None})
        if not self.authorized():
            return self.reply(401)
        if path == "/v1/sandbox/dependencies":
            return self.reply(200, {"code": 0, "message": "success", "data": {"dependencies": []}})
        if path == "/v1/sandbox/dependencies/refresh":
            return self.reply(200, {"code": 0, "message": "success", "data": {}})
        return self.reply(404, {"code": -404, "message": "not found", "data": None})

    def do_POST(self):
        path = self.path.split("?", 1)[0]
        if not path.startswith("/v1/sandbox/"):
            return self.reply(404, {"code": -404, "message": "not found", "data": None}, close=True)
        if not self.authorized():
            return self.reply(401, close=True)
        try:
            length = int(self.headers.get("Content-Length") or 0)
        except ValueError:
            length = -1
        if length < 0 or length > MAX_BODY:
            return self.reply(400, {"code": -400, "message": "invalid request", "data": None}, close=True)
        raw = self.rfile.read(length)
        if path == "/v1/sandbox/dependencies/update":
            return self.reply(200, {"code": 0, "message": "success", "data": {}})
        if path != "/v1/sandbox/run":
            return self.reply(404, {"code": -404, "message": "not found", "data": None})
        try:
            req = json.loads(raw)
            language, code = req["language"], req["code"]
            if not isinstance(language, str) or not isinstance(code, str) or not code:
                raise ValueError
        except (ValueError, KeyError, TypeError):
            return self.reply(400, {"code": -400, "message": "invalid request", "data": None})
        if language not in ("python3", "nodejs"):
            return self.reply(400, {"code": -400, "message": "unsupported language", "data": None})
        # enable_network and preload are accepted and ignored: network is the worker's firewall
        # (codeExecution.controlPlaneSandbox.egress), and 3.1.0's dify-sandbox ignores preload too.
        with IN_FLIGHT_LOCK:
            if IN_FLIGHT[0] >= MAX_IN_FLIGHT:
                busy = True
            else:
                busy = False
                IN_FLIGHT[0] += 1
        if busy:
            return self.reply(503, {"code": -503, "message": "Too many requests", "data": None})
        t0 = time.monotonic()
        try:
            with RUNS:
                try:
                    stdout, error = execute(language, code)
                except SessionError as exc:
                    log("run %s failed after %.1fs: %s" % (language, time.monotonic() - t0, exc))
                    return self.reply(200, {"code": -500, "message": str(exc), "data": None})
            log("run %s %.1fs%s" % (language, time.monotonic() - t0, " error" if error else ""))
            return self.reply(200, {"code": 0, "message": "success", "data": {"error": error, "stdout": stdout}})
        finally:
            with IN_FLIGHT_LOCK:
                IN_FLIGHT[0] -= 1


def main():
    global LIBS
    missing = [k for k in ("CPLN_ORG", "CPLN_ENDPOINT", "CPLN_TOKEN", "DIFY_SBX_GVC", "DIFY_SBX_WORKER", "API_KEY")
               if not os.environ.get(k)]
    if missing:
        log("cannot start: %s not set" % ", ".join(missing))
        sys.exit(1)
    LIBS = build_libs()
    server = ThreadingHTTPServer(("0.0.0.0", PORT), Handler)
    server.daemon_threads = True
    log("relay ready on :%d -> %s/%s (runtime %s, node image %s, %ds, %d MB, jinja2 libs %d bytes)"
        % (PORT, GVC, WORKER, RUNTIME, NODE_IMAGE or "none", TIMEOUT, MEMORY_MB, len(LIBS)))
    server.serve_forever()


if __name__ == "__main__":
    main()
