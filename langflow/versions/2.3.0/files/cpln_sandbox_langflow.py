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
EXIT_TIMEOUT = -1  # Langflow reports these two codes with its own timeout and memory messages
EXIT_KILLED = 137


def _env(key):
    value = os.environ.get(key, "")
    if not value:
        raise SandboxUnavailableError(f"cpln sandbox: {key} is not set")
    return value


def _retry_after(header):
    try:
        return max(1.0, float(header))
    except (TypeError, ValueError):
        return 5.0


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

    def _create(self, timeout, memory_mb):
        body = {
            "limits": {"memoryMb": memory_mb},
            "runtime": os.environ.get("LF_SANDBOX_RUNTIME") or "runsc",
            # The worker ends the session on its own if Langflow never deletes it (a restart mid-run).
            "timeoutSeconds": timeout + WAKE_SECONDS,
            "metadata": {"app": "langflow", "workload": os.environ.get("CPLN_WORKLOAD", "").rsplit("/", 1)[-1]},
        }
        if os.environ.get("LF_SANDBOX_IMAGE"):
            body["image"] = os.environ["LF_SANDBOX_IMAGE"]
        deadline = time.monotonic() + WAKE_SECONDS
        while True:
            try:
                status, retry, text = self._api("POST", self._sessions(), body, timeout=90)
            except (OSError, http.client.HTTPException) as exc:
                if time.monotonic() + 5 < deadline:
                    time.sleep(5)
                    continue
                raise SandboxUnavailableError(f"cpln sandbox: could not reach the Control Plane API: {exc}") from exc
            if status == 201:
                session = json.loads(text)
                if not all(session.get(k) for k in ("name", "token", "endpoint")):
                    raise SandboxExecutionError("cpln sandbox: session create returned no name, token or endpoint")
                return session
            # Busy (429), a worker without an endpoint yet (409), or one still waking or restarting (502/503/504,
            # or 424 with an upstream connect error). A 424 for a failed image pull is final and is not retried.
            transient = status in (409, 429, 502, 503, 504) or (status == 424 and "upstream connect error" in text)
            pause = _retry_after(retry)
            if transient and time.monotonic() + pause < deadline:
                time.sleep(pause)
                continue
            hint = ""
            if status in (401, 403):
                hint = " (the Langflow identity needs connect and view on the sandbox worker; the chart's policy grants them)"
            elif status == 429:
                hint = " (every slot is busy; raise executionSandbox.maxConcurrent and the worker's memory)"
            raise SandboxUnavailableError(f"cpln sandbox: session create answered HTTP {status}{hint}: {text[:300]}")

    def _delete(self, name):
        try:
            self._api("DELETE", f"{self._sessions()}/{name}", timeout=30)
        except Exception:  # noqa: BLE001 - the session's own timeout ends it; never hide the run's result
            pass

    def run(self, code, *, env=None):
        timeout = int(os.environ.get("LANGFLOW_SANDBOX_TIMEOUT_SECONDS") or 30)
        memory_mb = int(os.environ.get("LANGFLOW_SANDBOX_MEMORY_MB") or 256)
        session = self._create(timeout, memory_mb)
        started = time.monotonic()
        conn = None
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
            out, err, exit_code, ended = [], [], None, False
            for raw in resp:
                line = raw.decode("utf-8", "replace").strip()
                if not line.startswith("data:"):
                    continue
                event = json.loads(line[5:])
                if event.get("event") == "data":
                    chunk = base64.b64decode(event.get("b64", "")).decode("utf-8", "replace")
                    (err if event.get("channel") == "stderr" else out).append(chunk)
                elif event.get("event") == "end":
                    exit_code, ended = event.get("exitCode"), True
                    break
            elapsed = time.monotonic() - started
            if not ended and elapsed < timeout:
                raise SandboxExecutionError("cpln sandbox: the worker closed the run before it finished; try again")
            stderr = "".join(err)
            if exit_code is None or (exit_code < 0 and elapsed >= timeout) or (exit_code == EXIT_KILLED and elapsed >= timeout):
                exit_code = EXIT_TIMEOUT
                stderr += f"\n[cpln sandbox] stopped after {timeout} seconds (executionSandbox.timeoutSeconds)"
            elif exit_code == 128 and "WaitPID" in stderr:
                exit_code = EXIT_KILLED  # gVisor reports a memory kill this way
                stderr = f"[cpln sandbox] stopped: more than {memory_mb} MB of memory (executionSandbox.memoryMb)"
            return SandboxResult(stdout="".join(out), stderr=stderr.lstrip("\n"), exit_code=int(exit_code),
                                 execution_time_ms=int(elapsed * 1000))
        except (OSError, http.client.HTTPException, ValueError) as exc:
            raise SandboxExecutionError(f"cpln sandbox: {exc}") from exc
        finally:
            if conn is not None:
                conn.close()
            self._delete(session["name"])

    def shutdown(self):
        pass

    def reset_after_fork(self):
        pass


def factory():
    return CplnSandboxBackend()
