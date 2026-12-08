"""Langflow sandbox backend "cpln": runs Python Interpreter code in a Control Plane worker sandbox session.

Rendered by the langflow chart (executionSandbox.enabled). Each run opens a session on the chart's worker,
runs the code with python3, and deletes the session. Configuration comes from env vars the chart sets.
"""
import base64
import http.client
import json
import os
import time
import urllib.parse

from lfx.utils.sandbox.base import Capabilities, SandboxExecutionError, SandboxResult, SandboxUnavailableError

WAKE_SECONDS = 120  # budget to wake a scaled-to-zero worker; not counted against the execution timeout


def _env(key):
    value = os.environ.get(key, "")
    if not value:
        raise SandboxUnavailableError(f"cpln sandbox: {key} is not set")
    return value


class CplnSandboxBackend:
    name = "cpln"

    def capabilities(self):
        return Capabilities(
            isolation="hardware-virtualized",
            supports_deny_all_egress=os.environ.get("LF_SANDBOX_EGRESS") == "closed",
            supports_domain_allowlist=False,
            max_timeout_seconds=300,
        )

    def _sessions(self):
        return f"/org/{_env('CPLN_ORG')}/gvc/{_env('LF_SANDBOX_GVC')}/workload/{_env('LF_SANDBOX_WORKER')}/-sessions"

    def _api(self, method, path, body=None, timeout=60):
        url = urllib.parse.urlsplit(_env("CPLN_ENDPOINT"))
        cls = http.client.HTTPSConnection if url.scheme == "https" else http.client.HTTPConnection
        conn = cls(url.netloc, timeout=timeout)
        try:
            conn.request(method, path, body=None if body is None else json.dumps(body),
                         headers={"Authorization": _env("CPLN_TOKEN"), "Content-Type": "application/json"})
            resp = conn.getresponse()
            return resp.status, resp.getheader("Retry-After"), resp.read().decode("utf-8", "replace")
        finally:
            conn.close()

    def _create(self, memory_mb):
        body = {"limits": {"memoryMb": memory_mb}, "runtime": os.environ.get("LF_SANDBOX_RUNTIME") or "runsc"}
        if os.environ.get("LF_SANDBOX_IMAGE"):
            body["image"] = os.environ["LF_SANDBOX_IMAGE"]
        deadline = time.monotonic() + WAKE_SECONDS
        while True:
            wait = max(1, min(60, int(deadline - time.monotonic())))
            try:
                status, retry, text = self._api("POST", f"{self._sessions()}?wait={wait}", body, timeout=wait + 30)
            except (OSError, http.client.HTTPException) as exc:
                raise SandboxUnavailableError(f"cpln sandbox: could not reach the Control Plane API: {exc}") from exc
            if status == 201:
                return json.loads(text)
            pause = float(retry or 5)
            if status in (429, 503) and time.monotonic() + pause < deadline:
                time.sleep(pause)
                continue
            hint = ""
            if status in (401, 403):
                hint = " (the Langflow identity needs connect and view on the sandbox worker; the chart's policy grants them)"
            elif status == 429:
                hint = " (every slot is busy; raise executionSandbox.maxConcurrent or the worker's memory)"
            raise SandboxUnavailableError(f"cpln sandbox: session create answered HTTP {status}{hint}: {text[:300]}")

    def _delete(self, name):
        try:
            self._api("DELETE", f"{self._sessions()}/{name}", timeout=30)
        except Exception:  # noqa: BLE001 - never hide the run's result behind a cleanup failure
            pass

    def run(self, code, *, env=None):
        timeout = int(os.environ.get("LANGFLOW_SANDBOX_TIMEOUT_SECONDS") or 30)
        memory_mb = int(os.environ.get("LANGFLOW_SANDBOX_MEMORY_MB") or 256)
        session = self._create(memory_mb)
        started = time.monotonic()
        try:
            endpoint = urllib.parse.urlsplit(session["endpoint"])
            conn = http.client.HTTPSConnection(endpoint.netloc, timeout=timeout + 30)
            conn.request("POST", "/_api/process/start",
                         body=json.dumps({"cmd": "python3", "args": ["-c", code], "session": session["name"],
                                          "envs": env or {}, "timeoutMs": timeout * 1000}),
                         headers={"X-Access-Token": session["token"], "Content-Type": "application/json"})
            resp = conn.getresponse()
            if resp.status != 200:
                raise SandboxExecutionError(f"cpln sandbox: process start answered HTTP {resp.status}: {resp.read()[:300]!r}")
            out, err, exit_code = [], [], None
            for raw in resp:
                line = raw.decode("utf-8", "replace").strip()
                if not line.startswith("data:"):
                    continue
                event = json.loads(line[5:])
                if event.get("event") == "data":
                    chunk = base64.b64decode(event.get("b64", "")).decode("utf-8", "replace")
                    (err if event.get("channel") == "stderr" else out).append(chunk)
                elif event.get("event") == "end":
                    exit_code = event.get("exitCode")
                    break
            elapsed = time.monotonic() - started
            stderr = "".join(err)
            if exit_code is None or exit_code < 0 or (exit_code == 137 and elapsed >= timeout):
                exit_code = 124
                stderr += f"\n[cpln sandbox] stopped: the code ran longer than {timeout} seconds (executionSandbox.timeoutSeconds)"
            elif exit_code in (128, 137) and ("WaitPID" in stderr or exit_code == 137):
                exit_code = 137
                stderr = f"[cpln sandbox] stopped: the code used more than {memory_mb} MB of memory (executionSandbox.memoryMb)"
            return SandboxResult(stdout="".join(out), stderr=stderr.lstrip("\n"), exit_code=int(exit_code),
                                 execution_time_ms=int(elapsed * 1000))
        except (OSError, http.client.HTTPException, ValueError) as exc:
            raise SandboxExecutionError(f"cpln sandbox: {exc}") from exc
        finally:
            self._delete(session["name"])

    def shutdown(self):
        pass

    def reset_after_fork(self):
        pass


def factory():
    return CplnSandboxBackend()
