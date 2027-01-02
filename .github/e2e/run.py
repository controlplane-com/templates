#!/usr/bin/env python3
"""End-to-end template tests: install a chart for real, check it works, tear it down.

Subcommands (see E2E_TESTING.md for the test-file format):
  plan     --base SHA [--targets "svc/ver ..."]   which versions this PR must test (JSON on stdout)
  gate     --base SHA                             fail when a chart change ships without test changes
  run      --target svc/ver --out FILE            one target: every scenario (install, variants, upgrades), then teardown
  sweep    [--older-than-hours N]                 delete CI GVCs a dead run left behind
  report   --dir DIR --out FILE                   one Markdown report from the per-target JSON files

`run` creates its own GVC (named templates-ci-*) unless --gvc names an existing one, which is the local
development mode: the GVC is then left in place and only this run's release is removed from it.
The CPLN_TOKEN / CPLN_ORG environment (or a cpln profile) selects the org.
"""
import argparse
import base64
import contextlib
import datetime as dt
import hashlib
import hmac
import ipaddress
import json
import os
import re
import secrets as pysecrets
import signal
import subprocess
import sys
import tempfile
import time

import yaml

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import drift  # noqa: E402

ROOT = os.path.abspath(os.path.join(os.path.dirname(__file__), "..", ".."))
GVC_PREFIX = "templates-ci-"
# The CI service account manages only resources carrying this tag (its policies match on it).
MANAGED_TAG = ("templates-ci/managed", "true")
# Files inside a version directory that never change what a chart deploys: docs and Console metadata.
IGNORED_FOR_RENDER = re.compile(r"(\.md|/wizard\.yaml|/catalog\.yaml|\.png|\.svg)$")


# ─── small helpers ────────────────────────────────────────────────────────────

def log(msg):
    print(msg, flush=True)


def group(title):
    if os.environ.get("GITHUB_ACTIONS"):
        print(f"::group::{title}", flush=True)
    else:
        print(f"── {title}", flush=True)


def endgroup():
    if os.environ.get("GITHUB_ACTIONS"):
        print("::endgroup::", flush=True)


def mask(value):
    if os.environ.get("GITHUB_ACTIONS"):
        print(f"::add-mask::{value}", flush=True)


def sh(cmd, timeout=600, check=False, input=None):
    """Run a command; return (code, stdout, stderr). Never raises on a non-zero exit unless check."""
    try:
        p = subprocess.run(cmd, capture_output=True, text=True, timeout=timeout, input=input)
        code, out, err = p.returncode, p.stdout, p.stderr
    except subprocess.TimeoutExpired as e:
        code, out, err = 124, (e.stdout or b"").decode() if isinstance(e.stdout, bytes) else (e.stdout or ""), "timeout"
    if check and code:
        raise RuntimeError(f"{' '.join(cmd[:4])} … exited {code}: {(err or out).strip()[-400:]}")
    return code, out, err


def semver(v):
    return tuple(int(x) for x in v.split("."))


def in_range(version, check):
    v = semver(version)
    if check.get("since") and v < semver(str(check["since"])):
        return False
    if check.get("until") and v > semver(str(check["until"])):
        return False
    return True


def fill(obj, ctx):
    """Replace {release}, {gvc}, {org}, {locations.N} and {secrets.NAME.KEY|name|ca|cert} placeholders in every string."""
    if isinstance(obj, dict):
        return {k: fill(v, ctx) for k, v in obj.items()}
    if isinstance(obj, list):
        return [fill(v, ctx) for v in obj]
    if isinstance(obj, str):
        def sub(m):
            key = m.group(1)
            if key not in ctx:
                raise KeyError(f"unknown placeholder {{{key}}}")
            return ctx[key]
        return re.sub(r"\{([a-zA-Z0-9_.-]+)\}", sub, obj)
    return obj


def load_yaml(path):
    with open(path) as f:
        return yaml.safe_load(f) or {}


def cpln(*args, timeout=300):
    # Org flags go before a `--`, or `workload exec` would pass them to the container command.
    split = args.index("--") if "--" in args else len(args)
    return sh(["cpln", *args[:split], *ORG_ARGS, *args[split:]], timeout=timeout)


def cpln_json(*args):
    code, out, _ = cpln(*args, "-o", "json")
    if code:
        return None
    try:
        return json.loads(out)
    except json.JSONDecodeError:
        return None


def missing(*args):
    """True only when the API says 404. Any other failure (403, 500, a timeout) is not proof of absence."""
    code, out, err = cpln(*args, "-o", "json")
    return code != 0 and '"status": 404' in (out + err)


ORG_ARGS = []


# ─── interrupts ───────────────────────────────────────────────────────────────
# SIGINT (Ctrl-C, or a cancelled Actions job) and SIGTERM both raise KeyboardInterrupt in the main thread, so
# the running scenario uninstalls its release before the run exits. Once cleanup has begun, further signals
# are logged and ignored: Actions sends SIGTERM a few seconds after SIGINT, and that must not abort the uninstall.
STOP = {"signal": None, "cleaning": False}


def on_signal(signum, frame):
    name = signal.Signals(signum).name
    if STOP["cleaning"]:
        log(f"{name} received again: still cleaning up (kill -9 abandons the cleanup)")
        return
    STOP["signal"] = name
    raise KeyboardInterrupt(name)


@contextlib.contextmanager
def scenario(t, sc):
    """One scenario's group. A scenario sets t.installed right before its helm install; if the scenario is cut
    short (an interrupt, or a harness error) while that release may exist, it is uninstalled here. The normal
    path uninstalls explicitly, exactly as before."""
    group(sc)
    t.installed = None
    try:
        yield
    except BaseException as e:
        if isinstance(e, KeyboardInterrupt):
            STOP["cleaning"] = True
            log(f"interrupted ({STOP['signal'] or 'KeyboardInterrupt'}) during {sc}: uninstalling "
                f"{t.installed or 'nothing (no release installed yet)'}")
        if t.installed:
            uninstall(t, sc)
        raise
    finally:
        endgroup()


# ─── plan / gate: what changed ────────────────────────────────────────────────

def changed_files(base):
    code, out, err = sh(["git", "-C", ROOT, "diff", "--name-only", f"{base}...HEAD"])
    if code:
        code, out, err = sh(["git", "-C", ROOT, "diff", "--name-only", base, "HEAD"], check=True)
    return [l for l in out.splitlines() if l]


def render(chart_dir):
    if not os.path.isdir(os.path.join(chart_dir, "charts")):
        sh(["helm", "dependency", "build", chart_dir], timeout=300)
    code, out, err = sh(["helm", "template", "ci", chart_dir, "--set", "global.cpln.gvc=ci"], timeout=120)
    return out if code == 0 else f"RENDER-ERROR {err}"


def render_changed(base, version_dir):
    """True when the version is new or its default render differs from the base commit's."""
    tmp = tempfile.mkdtemp(prefix="e2e-base-")
    code, _, _ = sh(["git", "-C", ROOT, "archive", "--format=tar", "-o", f"{tmp}/b.tar", base, version_dir])
    if code:  # the directory does not exist on the base commit: a new version
        return True
    sh(["tar", "-xf", f"{tmp}/b.tar", "-C", tmp], check=True)
    return render(os.path.join(tmp, version_dir)) != render(os.path.join(ROOT, version_dir))


def touched_versions(files):
    out = set()
    for f in files:
        m = re.match(r"^([^/]+)/versions/(\d+\.\d+\.\d+)/", f)
        if m and not IGNORED_FOR_RENDER.search(f):
            out.add((m.group(1), m.group(2)))
    return out


def cmd_plan(a):
    if a.targets:
        targets = [tuple(t.split("/")) for t in a.targets.split()]
    else:
        files = changed_files(a.base)
        targets = {tv for tv in touched_versions(files) if render_changed(a.base, f"{tv[0]}/versions/{tv[1]}")}
        # A change to a template's tests re-runs its newest tested version.
        for f in files:
            m = re.match(r"^([^/]+)/tests/", f)
            if m:
                vs = baselines(m.group(1))
                if vs:
                    targets.add((m.group(1), max(vs, key=semver)))
    plan = [f"{s}/{v}" for s, v in sorted(targets)
            if os.path.exists(os.path.join(ROOT, s, "tests", "baselines", f"{v}.yaml"))]
    print(json.dumps(plan))


def baselines(service):
    d = os.path.join(ROOT, service, "tests", "baselines")
    return [f[:-5] for f in os.listdir(d) if re.match(r"^\d+\.\d+\.\d+\.yaml$", f)] if os.path.isdir(d) else []


def cmd_gate(a):
    """A template that has opted in (it has a tests/ directory) must update its tests with any render change."""
    files = changed_files(a.base)
    problems = []
    for s, v in sorted(touched_versions(files)):
        if not os.path.isdir(os.path.join(ROOT, s, "tests")):
            continue
        if not render_changed(a.base, f"{s}/versions/{v}"):
            continue
        if not os.path.exists(os.path.join(ROOT, s, "tests", "baselines", f"{v}.yaml")):
            problems.append(f"{s} {v}: the render changed but {s}/tests/baselines/{v}.yaml does not exist")
        elif not any(f.startswith(f"{s}/tests/") for f in files):
            problems.append(f"{s} {v}: the render changed but nothing under {s}/tests/ did — add or update a check "
                            f"for this change in {s}/tests/checks.yaml")
    for p in problems:
        print(f"::error::{p}" if os.environ.get("GITHUB_ACTIONS") else f"FAIL {p}")
    if not problems:
        print("e2e coverage gate: ok")
    return 1 if problems else 0


# ─── run: one target ──────────────────────────────────────────────────────────

class Target:
    def __init__(self, service, version, release, gvc, own_gvc):
        self.service, self.version = service, version
        self.chart = os.path.join(ROOT, service, "versions", version)
        self.release, self.gvc, self.own_gvc = release, gvc, own_gvc
        self.org = os.environ.get("CPLN_ORG", "")
        self.results = []          # {scenario, check, status, detail, new}
        self.created_secrets = []
        self.installed = None      # the release the running scenario installed and has not yet uninstalled
        self.known = {}            # scenario → note: an upgradeFrom marked knownIssue warns instead of failing
        checks = load_yaml(os.path.join(ROOT, service, "tests", "checks.yaml"))
        self.checks = checks.get("checks", [])
        for c in self.checks:
            if c.get("phase", "ready") not in ("ready", "refused", "setup"):
                raise ValueError(f"check {c.get('id')}: phase must be ready, refused or setup, not {c['phase']!r}")
        # driftBlocks: true opts a template in to a FAILING drift check (it has no drift left to warn about).
        self.drift_blocks = checks.get("driftBlocks") is True

    def baseline(self, version):
        return load_yaml(os.path.join(ROOT, self.service, "tests", "baselines", f"{version}.yaml"))

    def base_ctx(self, installed, base):
        """Placeholders every scenario has: {locations.0}, {locations.1}, ... follow the baseline's list order."""
        ctx = {"release": self.release, "gvc": self.gvc, "org": self.org, "installed_version": installed}
        for i, loc in enumerate(base.get("locations") or ["aws-us-east-1"]):
            ctx[f"locations.{i}"] = loc
        return ctx

    def record(self, scenario, check, ok, detail="", new=False, skipped=False, warn=False):
        """warn=True: a failure is reported as a warning and does not fail the run."""
        note = self.known.get(scenario)
        if not ok and note and check != "uninstall removes everything":  # a leak is never a known issue
            warn, detail = True, f"known issue: {note} | {detail}"
        status = "skip" if skipped else ("pass" if ok else ("warn" if warn else "fail"))
        self.results.append({"scenario": scenario, "check": check, "status": status, "detail": detail, "new": new})
        log(f"  [{status.upper():4}] {scenario} · {check}{(' — ' + detail) if detail else ''}")
        return ok


def make_release(run_id, index):
    """Short and unique per run, attempt and matrix job: secret and policy names are org-wide."""
    n, digits = int(run_id), "0123456789abcdefghijklmnopqrstuvwxyz"
    s = ""
    while n:
        n, r = divmod(n, 36)
        s = digits[r] + s
    return f"e2e{s[-7:] or '0'}{os.environ.get('GITHUB_RUN_ATTEMPT', '1')}{index}"


def create_gvc(t, locations):
    manifest = {"kind": "gvc", "name": t.gvc, "description": f"templates e2e CI: {t.service} {t.version}",
                "tags": {MANAGED_TAG[0]: MANAGED_TAG[1], "cpln/marketplace-gvc": t.gvc, "templates-ci/target": f"{t.service}-{t.version}",
                         "templates-ci/run": os.environ.get("GITHUB_RUN_ID", "local")},
                "spec": {"staticPlacement": {"locationLinks": [f"//location/{l}" for l in sorted(locations)]}}}
    code, out, err = apply(manifest)
    g = cpln_json("gvc", "get", t.gvc)
    if not g:  # `cpln apply` exits 0 on a 400, so the read-back is the real check
        raise RuntimeError(f"GVC {t.gvc} was not created or cannot be read: {(err or out).strip()[-300:]}")


def apply(manifest):
    with tempfile.NamedTemporaryFile("w", suffix=".yaml", delete=False) as f:
        yaml.safe_dump(manifest, f)
    try:
        args = ["apply", "--file", f.name] + (["--gvc", manifest["gvc"]] if manifest.get("gvc") else [])
        return cpln(*args)
    finally:
        os.unlink(f.name)


def generate_pkcs12(passphrase):
    """A throwaway self-signed certificate as the base64 text of a PKCS#12 file (openssl's default
    `pkcs12 -export` encryption), for templates that sign with a user-supplied .p12."""
    with tempfile.TemporaryDirectory() as d:
        key, crt, p12 = (os.path.join(d, n) for n in ("key.pem", "crt.pem", "cert.p12"))
        run = lambda *args: subprocess.run(["openssl", *args], check=True, capture_output=True,
                                           env={**os.environ, "E2E_P12_PASS": passphrase})
        run("req", "-x509", "-newkey", "rsa:2048", "-nodes", "-keyout", key, "-out", crt,
            "-days", "30", "-subj", "/CN=templates-ci")
        run("pkcs12", "-export", "-out", p12, "-inkey", key, "-in", crt, "-passout", "env:E2E_P12_PASS")
        with open(p12, "rb") as f:
            return base64.b64encode(f.read()).decode()


def generate_jwt_set(secret):
    """Supabase-style keys: {gen.KEY} is a random HS256 signing secret, {gen.KEY.anon} and
    {gen.KEY.service} are JWTs signed with it for the `anon` and `service_role` roles (valid 30 days)."""
    b64 = lambda b: base64.urlsafe_b64encode(b).decode().rstrip("=")
    now = int(dt.datetime.now(dt.timezone.utc).timestamp())
    def sign(role):
        head = b64(json.dumps({"alg": "HS256", "typ": "JWT"}, separators=(",", ":")).encode())
        body = b64(json.dumps({"role": role, "iss": "supabase", "iat": now, "exp": now + 30 * 86400},
                              separators=(",", ":")).encode())
        sig = hmac.new(secret.encode(), f"{head}.{body}".encode(), hashlib.sha256).digest()
        return f"{head}.{body}.{b64(sig)}"
    return {"anon": sign("anon"), "service": sign("service_role")}


def generate_tls(hosts):
    """A throwaway CA and a server certificate it signed for `hosts` (DNS names or IP addresses, the
    first is also the CN), valid 30 days. Returns PEM text: {ca, cert, key}. A client given `ca` as its
    root can verify the server (verify-ca, and verify-full for a host in the list)."""
    if not hosts:
        raise ValueError("a tls secret needs at least one entry in `hosts`")
    def is_ip(h):
        try:
            return bool(ipaddress.ip_address(h))
        except ValueError:
            return False
    san = ",".join(("IP:" if is_ip(h) else "DNS:") + h for h in hosts)
    cnf = ("[req]\ndistinguished_name = dn\nprompt = no\n[dn]\nCN = templates-ci\n"
           "[ca]\nbasicConstraints = critical,CA:TRUE\nkeyUsage = critical,keyCertSign,cRLSign\n"
           "subjectKeyIdentifier = hash\n"
           "[server]\nbasicConstraints = critical,CA:FALSE\nkeyUsage = critical,digitalSignature,keyEncipherment\n"
           f"extendedKeyUsage = serverAuth\nsubjectAltName = {san}\n"
           "subjectKeyIdentifier = hash\nauthorityKeyIdentifier = keyid,issuer\n")
    with tempfile.TemporaryDirectory() as d:
        path = lambda n: os.path.join(d, n)
        with open(path("openssl.cnf"), "w") as f:
            f.write(cnf)
        run = lambda *args: subprocess.run(["openssl", *args], check=True, capture_output=True)
        run("req", "-x509", "-config", path("openssl.cnf"), "-extensions", "ca", "-newkey", "rsa:2048", "-nodes",
            "-keyout", path("ca.key"), "-out", path("ca.crt"), "-days", "30", "-subj", "/CN=templates-ci-ca")
        run("req", "-new", "-config", path("openssl.cnf"), "-newkey", "rsa:2048", "-nodes",
            "-keyout", path("server.key"), "-out", path("server.csr"), "-subj", f"/CN={hosts[0][:64]}")
        run("x509", "-req", "-in", path("server.csr"), "-CA", path("ca.crt"), "-CAkey", path("ca.key"),
            "-set_serial", "0x" + pysecrets.token_hex(16), "-days", "30", "-out", path("server.crt"),
            "-extfile", path("openssl.cnf"), "-extensions", "server")
        read = lambda n: open(path(n)).read().strip() + "\n"
        return {"ca": read("ca.crt"), "cert": read("server.crt"), "key": read("server.key")}


HATCHET_ADMIN_IMAGE = "ghcr.io/hatchet-dev/hatchet/hatchet-admin:v0.120.24"


def generate_hatchet_keyset():
    """Hatchet's encryption keys: Tink keysets only its own CLI can make, so the pinned hatchet-admin
    image writes them (docker on the runner). Returns {master, private, public, cookies}."""
    with tempfile.TemporaryDirectory() as d:
        os.chmod(d, 0o777)  # the image runs as root, the runner's user reads the files back
        subprocess.run(["docker", "run", "--rm", "-v", f"{d}:/k", HATCHET_ADMIN_IMAGE, "/hatchet/hatchet-admin",
                        "keyset", "create-local-keys", "--key-dir", "/k"], check=True, capture_output=True)
        subprocess.run(["docker", "run", "--rm", "-v", f"{d}:/k", HATCHET_ADMIN_IMAGE, "chmod", "644",
                        "/k/master.key", "/k/private_ec256.key", "/k/public_ec256.key"], check=True, capture_output=True)
        read = lambda n: open(os.path.join(d, n)).read().strip()
        return {"master": read("master.key"), "private": read("private_ec256.key"),
                "public": read("public_ec256.key"),
                "cookies": f"{pysecrets.token_hex(16)} {pysecrets.token_hex(16)}"}


def generate(kind):
    if kind == "kraft-cluster-id":  # a KRaft cluster id is a base64url UUID without padding
        return base64.urlsafe_b64encode(pysecrets.token_bytes(16)).decode().rstrip("=")
    if kind == "fernet":  # a Fernet key is 32 random bytes, base64url WITH padding (44 characters)
        return base64.urlsafe_b64encode(pysecrets.token_bytes(32)).decode()
    if kind == "password":  # upper, lower and a digit for password policies; still URL-safe
        return "Aa1" + pysecrets.token_hex(13)
    return pysecrets.token_hex(16)


def prepare(t, base, ctx, version):
    """Resolve a baseline's generated values, create its prerequisite secrets, then resolve its vars.

    Every generated value is masked in the CI log. Secrets are tagged so CI may manage and later delete
    them (its policies only reach resources tagged with a templates-ci-* GVC)."""
    for key, kind in (base.get("generated") or {}).items():
        if f"gen.{key}" not in ctx:
            if kind == "pkcs12":  # {gen.KEY} = base64 .p12, {gen.KEY.passphrase} = its password
                ctx[f"gen.{key}.passphrase"] = generate("hex")
                mask(ctx[f"gen.{key}.passphrase"])
                ctx[f"gen.{key}"] = generate_pkcs12(ctx[f"gen.{key}.passphrase"])
            elif kind == "jwt-set":  # {gen.KEY} = HS256 secret, {gen.KEY.anon} / {gen.KEY.service} = signed JWTs
                ctx[f"gen.{key}"] = pysecrets.token_hex(32)
                for role, token in generate_jwt_set(ctx[f"gen.{key}"]).items():
                    ctx[f"gen.{key}.{role}"] = token
                    mask(token)
            elif kind == "hatchet-keyset":  # {gen.KEY.master|private|public|cookies}
                for part, v in generate_hatchet_keyset().items():
                    ctx[f"gen.{key}.{part}"] = v
                    mask(v)
                ctx[f"gen.{key}"] = ctx[f"gen.{key}.master"]
            else:
                ctx[f"gen.{key}"] = generate(kind)
            mask(ctx[f"gen.{key}"])
    for key, spec in (base.get("secrets") or {}).items():
        if f"secrets.{key}.name" in ctx:  # an upgrade keeps the secrets the install created
            continue
        name = f"{t.release}-{key}"
        tags = {MANAGED_TAG[0]: MANAGED_TAG[1], "cpln/marketplace-gvc": t.gvc, "app.cpln.io/instance": t.release}
        if spec.get("type", "dictionary") == "dictionary":
            values = {k: generate("hex") for k in spec.get("keys", [])}
            for v in values.values():
                mask(v)
            ctx.update({f"secrets.{key}.{k}": v for k, v in values.items()})
            values.update({k: str(v) for k, v in fill(spec.get("entries") or {}, ctx).items()})
            manifest = {"kind": "secret", "name": name, "type": "dictionary", "tags": tags, "data": values}
        elif spec["type"] == "tls":  # a CA-signed server certificate; {secrets.KEY.ca|cert} are its PEMs
            pem = generate_tls([fill(str(h), ctx) for h in spec.get("hosts") or []])
            # The key goes only into the secret: it is never a placeholder, so it never reaches a log.
            ctx[f"secrets.{key}.ca"], ctx[f"secrets.{key}.cert"] = pem["ca"], pem["cert"]
            manifest = {"kind": "secret", "name": name, "type": "tls", "tags": tags,
                        "data": {"key": pem["key"], "cert": pem["cert"]}}
        else:
            manifest = {"kind": "secret", "name": name, "type": "opaque", "tags": tags,
                        "data": {"encoding": "plain", "payload": fill(spec["payload"], ctx)}}
        apply(manifest)
        if not cpln_json("secret", "get", name):  # `cpln apply` exits 0 on a 400
            raise RuntimeError(f"secret {name} was not created")
        t.created_secrets.append(name)
        ctx[f"secrets.{key}.name"] = name
    for key, value in (base.get("vars") or {}).items():
        ctx[key] = fill(str(value), ctx)


def deep_merge(a, b):
    """b over a: maps merge key by key, anything else in b replaces a's value (as Helm merges -f files)."""
    if not (isinstance(a, dict) and isinstance(b, dict)):
        return b
    return {**a, **{k: deep_merge(a.get(k), v) for k, v in b.items()}}


def values_file(base, ctx, overrides=None):
    """overrides: an upgradeFrom entry's then.set, deep-merged over the baseline's values."""
    f = tempfile.NamedTemporaryFile("w", suffix=".yaml", delete=False)
    yaml.safe_dump(deep_merge(fill(base.get("values") or {}, ctx), fill(overrides or {}, ctx)), f)
    f.close()
    return f.name


def chart_values(chart):
    """The version's own values.yaml, passed explicitly: some versions' .helmignore leaves it out of the
    chart (kafka 2.0.0-3.5.1), so Helm alone would render them with no defaults at all."""
    return ["-f", os.path.join(chart, "values.yaml")]


def helm(t, verb, version, vfile, timeout_s, wait=True):
    """wait=False is a user's plain `cpln helm upgrade`: no --wait (so a never-ready release leaves no failed
    revision behind) and no replica wait."""
    chart = os.path.join(ROOT, t.service, "versions", version)
    args = ["helm", verb, t.release, chart, "--gvc", t.gvc, "--dependency-update", *chart_values(chart), "-f", vfile,
            *(["--wait", "--timeout", str(timeout_s)] if wait else []),
            "--tag", "=".join(MANAGED_TAG), "--state-tag", "=".join(MANAGED_TAG)]
    code, out, err = cpln(*args, timeout=timeout_s + 300)
    if code == 0 and wait and not wait_all_replicas(t, timeout_s):
        return 1, out + err + f"\nnot every replica was ready within {timeout_s}s of the helm {verb} returning"
    return code, out + err


def release_workloads(t):
    wls = cpln_json("workload", "query", "--gvc", t.gvc, "--tag", f"app.cpln.io/instance={t.release}") or {}
    return wls.get("items", [])


def all_replicas_ready(t, lag_ok=False):
    """`--wait` reads the workload's server-side health, which can report ready while a stateful workload is
    still starting its later replicas one by one (elasticsearch, redis-cluster). Count them instead: every
    location has its desired number of replicas, all of them ready.

    Right after an upgrade the deployment status can still list only the PREVIOUS version, all ready, for a
    minute or more (measured: openclaw 1.0.0 -> 1.1.0, spec version 3 while every deployment still reported
    version 2; the checks then ran on the old replica until it was replaced). So a deployment whose newest
    version is older than the workload's spec version is not ready, unless lag_ok (an edit that never makes a
    new deployment version, such as a tags-only change, must not wait forever)."""
    for w in release_workloads(t):
        if w.get("spec", {}).get("type") == "cron":
            continue
        d = cpln_json("workload", "get-deployments", w["name"], "--gvc", t.gvc)
        if d is None:
            return False
        for dep in d.get("items", []):
            st = dep.get("status", {})
            want = st.get("desiredScale") or 0
            if want == 0:  # a location scaled to zero or deactivated
                continue
            # Measured: a standard workload has ONE `versions` entry for its version, holding the replica counts
            # (3 ready replicas = one entry, replicasReady 3); a stateful workload has one entry PER REPLICA
            # (replicasReady 1 each). So sum replicasReady over the newest version's entries.
            vers = st.get("versions") or []
            if not st.get("ready") or not vers:
                return False
            newest = max(v.get("workload") or 0 for v in vers)
            if not lag_ok and newest < (w.get("version") or 0):
                return False
            cur = [v for v in vers if (v.get("workload") or 0) == newest]
            if not all(v.get("ready") and v.get("containers") for v in cur):
                return False
            ready = sum(min(((c.get("resources") or {}).get("replicasReady") or 0) for c in v["containers"].values())
                        for v in cur)
            if ready < want:
                return False
    return True


VERSION_LAG_GRACE_S = 180


def wait_all_replicas(t, timeout_s):
    """True once all_replicas_ready holds on two polls in a row, so a ramp that briefly reads ready does not count.
    For the first VERSION_LAG_GRACE_S seconds the deployments must also report the workload's current version."""
    start = time.time()
    deadline, streak = start + timeout_s, 0
    while time.time() < deadline:
        streak = streak + 1 if all_replicas_ready(t, lag_ok=time.time() - start > VERSION_LAG_GRACE_S) else 0
        if streak >= 2:
            return True
        time.sleep(10)
    return False


REFUSED_HELD_POLLS, REFUSED_HELD_S = 3, 60
TRANSITION_RE = re.compile(r"transition|restarted shortly|initializing", re.I)


def held_workloads(t, targets):
    """The release's workloads whose new version is held: in every location that wants replicas, the
    deployment is not ready and has a version entry for the workload version the upgrade set
    (targets[name]) or later that is not ready and carries no transition message ("Replica 0 will be
    restarted shortly (version transition 2 -> 3)", "Replica 0 is initializing"). Older entries may still
    be ready: a stateful workload with several replicas rolls one at a time, and the replicas the rollout
    has not reached yet keep serving while the first replaced one is held.

    Measured (2026-11-23, get-deployments every 5 s):
    - postgres 3.4.3 -> 4.0.0 (1 replica): for ~90 s only `v2 ready "Replica 0 will be restarted shortly
      (version transition: 2 -> 3)"`, with NO v3 entry; then `v3 not ready "Replica 0 is initializing"`;
      then held: `v3 not ready "containers with unready status: [postgresql]"`.
    - pgedge 3.0.2 -> 4.0.0 (2 replicas/location, CI): held = `v2 ready "Replica 0 will be restarted
      shortly (version transition: 2 -> 3)"` + `v3 not ready "containers with unready status: [pgedge]"`;
      the v2 entry keeps that message for as long as node-1 is held."""
    held = []
    for w in release_workloads(t):
        if w.get("spec", {}).get("type") == "cron" or w["name"] not in targets:
            continue
        d = cpln_json("workload", "get-deployments", w["name"], "--gvc", t.gvc)
        if d is None:
            continue
        deps = [dep for dep in d.get("items", []) if (dep.get("status", {}).get("desiredScale") or 0) > 0]
        if not deps:
            continue
        ok = True
        for dep in deps:
            st = dep.get("status", {})
            new = [v for v in st.get("versions") or [] if (v.get("workload") or 0) >= targets[w["name"]]]
            if (st.get("ready") or not new
                    or any(v.get("ready") or TRANSITION_RE.search(v.get("message") or "") for v in new)):
                ok = False
                break
        if ok:
            held.append(w["name"])
    return held


def watch_refused(t, timeout_s):
    """After a no-wait upgrade the chart must refuse to start: for the whole window the release never reads
    ready, and the window ends with a workload's new version HELD (held_workloads) on at least
    REFUSED_HELD_POLLS consecutive polls spanning REFUSED_HELD_S seconds, so the `phase: refused` checks
    then run on the new replica, not the old one still serving through the platform's version transition.
    Returns (ok, detail)."""
    targets = {w["name"]: w.get("version") or 0 for w in release_workloads(t)}  # spec versions the upgrade set
    deadline = time.time() + timeout_s
    streak, since, held = 0, None, []
    while True:
        if all_replicas_ready(t):  # lag_ok=False: the old version still serving does not count as ready
            return False, "the upgrade became ready: nothing refused it"
        held = held_workloads(t, targets)
        if held:
            streak, since = streak + 1, since or time.time()
        else:
            streak, since = 0, None
        if time.time() >= deadline:
            break
        time.sleep(10)
    if streak >= REFUSED_HELD_POLLS and time.time() - since >= REFUSED_HELD_S:
        return True, (f"never ready in {timeout_s}s; new version held by {', '.join(held)} "
                      f"for the last {int(time.time() - since)}s ({streak} polls)")
    if streak:
        return False, (f"never ready in {timeout_s}s, but the new version was held only for the last "
                       f"{int(time.time() - since)}s ({streak} polls; need {REFUSED_HELD_POLLS} over "
                       f"{REFUSED_HELD_S}s): raise refused.timeoutSeconds if the transition is slow")
    return False, (f"never ready in {timeout_s}s, but no workload's new version was ever held at the end "
                   "(the old replica still serving, or still in its version transition: lag, not a refusal)")


def deployments_summary(t):
    """One line per deployment, with every version entry's workload version, readiness and message."""
    lines = []
    for w in release_workloads(t):
        d = cpln_json("workload", "get-deployments", w["name"], "--gvc", t.gvc) or {}
        for dep in d.get("items", []):
            st = dep.get("status", {})
            vers = "; ".join(f"v{v.get('workload')} ready={v.get('ready')}" + (f" {v['message']}" if v.get("message") else "")
                             for v in st.get("versions") or [])
            lines.append(f"{w['name']}@{dep.get('name')} (spec v{w.get('version')}): ready={st.get('ready')} "
                         f"{vers[:300]}")
    return lines


def rendered_docs(t, version, vfile):
    chart = os.path.join(ROOT, t.service, "versions", version)
    code, out, err = sh(["helm", "template", t.release, chart, "--set", f"global.cpln.gvc={t.gvc}",
                         *chart_values(chart), "-f", vfile])
    if code:
        raise RuntimeError(err.strip()[-400:])
    return [d for d in yaml.safe_load_all(out) if isinstance(d, dict) and d.get("kind")]


def fetch(t):
    def f(kind, name, gvc_scoped):
        return cpln_json(kind, "get", name, *(["--gvc", t.gvc] if gvc_scoped else []))
    return f


def check_drift(t, scenario, version, vfile):
    drifted, env, errors = drift.compare(rendered_docs(t, version, vfile), fetch(t))
    detail = "; ".join(errors + drifted)[:1500]
    if env:
        log(f"  (environment-dependent, not drift: {'; '.join(env)[:300]})")
    # Drift warns for now: most shipped templates still drift, so it would block every PR until they are
    # fixed. A template whose tests/checks.yaml sets `driftBlocks: true` has none left, so for it drift
    # fails. A resource that could not be read always fails, since that is not drift.
    if drifted and not errors and not t.drift_blocks:
        log(f"::warning::{t.service}/{t.version} {scenario}: drift — {detail[:300]}")
    return t.record(scenario, "rendered == stored (Console Drift tab)", not (drifted or errors), detail,
                    warn=not errors and not t.drift_blocks)


def stored_specs(t):
    out = {}
    for kind in ("workload", "volumeset", "identity"):
        r = cpln_json(kind, "query", "--gvc", t.gvc, "--tag", f"app.cpln.io/instance={t.release}") or {}
        for i in r.get("items", []):
            out[f"{kind}/{i['name']}"] = {k: i.get(k) for k in ("spec", "aws", "gcp", "azure") if k in i}
    return out


def check_noop_upgrade(t, scenario, version, vfile, timeout_s):
    """Two upgrades with identical values. The second must be all Unchanged; anything the first reports
    Updated must be spec-identical before and after (a one-time re-apply, not chart drift)."""
    before = stored_specs(t)
    code, out = helm(t, "upgrade", version, vfile, timeout_s)
    if code:
        return t.record(scenario, "no-op upgrade", False, out.strip()[-600:])
    first = re.findall(r"^\s*Updated\s+(\S+)", out, re.M)
    after = stored_specs(t)
    changed = [k for k in before if before[k] != after.get(k)]
    code, out2 = helm(t, "upgrade", version, vfile, timeout_s)
    second = re.findall(r"^\s*Updated\s+(\S+)", out2, re.M)
    ok = code == 0 and not second and not changed
    detail = []
    if changed:
        detail.append("stored spec changed on upgrade 1: " + ", ".join(changed))
    if second:
        detail.append("upgrade 2 still Updated: " + ", ".join(s.rsplit("/", 2)[-2] + "/" + s.rsplit("/", 1)[-1] for s in second))
    if first and not changed:
        log(f"  (upgrade 1 re-applied {len(first)} resource(s) with identical specs: known one-time re-apply)")
    return t.record(scenario, "no-op upgrade ×2 (no churn)", ok, "; ".join(detail))


def run_checks(t, scenario, version, ctx, new_version, warn=False, phase="ready"):
    """warn=True for the starting version of an upgrade: it has already shipped, so a PR cannot fix it.
    phase="refused" runs only the `phase: refused` checks (the step where the chart refused to start);
    every other step runs only the rest. A check's `scenarios` regex limits it to matching scenario names."""
    ctx["version"] = version  # the version running now; {installed_version} is the scenario's first one
    for c in t.checks:
        cid = c["id"]
        if not in_range(version, c) or c.get("phase", "ready") != phase:
            continue
        if c.get("scenarios") and not re.search(c["scenarios"], scenario):
            continue
        is_new = str(c.get("since", "")) == new_version and version == new_version
        ok, detail = exec_check(t, c, ctx)
        label = cid + (f" ({c['issue']})" if c.get("issue") else "")
        known = c.get("knownIssue") or {}
        is_known = bool(known) and re.search(known.get("scenarios", ""), scenario) is not None
        if not ok and is_known:
            detail = f"known issue: {known.get('note', '').strip()} | {detail}"
        t.record(scenario, label, ok, detail, new=is_new, warn=warn or is_known)


def has_setup(t, scenario, version):
    """True when a `phase: setup` check covers this version and scenario: it must run before the readiness wait."""
    return any(c.get("phase") == "setup" and in_range(version, c) and
               (not c.get("scenarios") or re.search(c["scenarios"], scenario)) for c in t.checks)


def install_ready(t, scenario, version, vfile, timeout_s, ctx, warn=False):
    """Install `version` and wait until every replica is ready. A chart that is never ready until the user
    acts (openbao: `bao operator init`) has `phase: setup` checks covering this version and scenario: it is
    installed as a user would, with no --wait, the setup checks act, and then the readiness wait runs. Used
    for a fresh install and for an upgrade's starting version alike. Returns (code, output)."""
    if not has_setup(t, scenario, version):
        return helm(t, "install", version, vfile, timeout_s)
    code, out = helm(t, "install", version, vfile, timeout_s, wait=False)
    if code == 0:
        run_checks(t, scenario, version, ctx, t.version, warn=warn, phase="setup")
        if not wait_all_replicas(t, timeout_s):
            code, out = 1, f"not every replica was ready within {timeout_s}s of the setup checks"
    return code, out


def exec_check(t, c, ctx):
    e = fill(c["exec"], ctx)
    expect = c.get("expect") or {}
    tries, delay = int(c.get("retries", 3)), int(c.get("retryDelaySeconds", 15))
    detail = ""
    for attempt in range(1, tries + 1):
        cmd = ["workload", "exec", e["workload"], "--gvc", t.gvc]
        if e.get("container"):
            cmd += ["--container", e["container"]]
        if e.get("location"):  # run in one location's replica (multi-location templates)
            cmd += ["--location", e["location"]]
        if e.get("replica"):
            cmd += ["--replica", e["replica"]]
        cmd += ["--", e.get("shell", "sh"), "-c", e["script"]]
        code, out, err = cpln(*cmd, timeout=int(c.get("timeoutSeconds", 120)))
        problems = []
        if code != int(expect.get("exitCode", 0)):
            problems.append(f"exit {code}, expected {expect.get('exitCode', 0)}")
        if expect.get("stdout") and not re.search(expect["stdout"], out, re.M):
            problems.append(f"stdout did not match /{expect['stdout']}/")
        if expect.get("notStdout") and re.search(expect["notStdout"], out, re.M):
            problems.append(f"stdout matched forbidden /{expect['notStdout']}/")
        if not problems:
            return True, ""
        if c.get("logFailedOutput"):  # a check that prints its own diagnostics: show them whole
            log(f"::group::{c.get('id', 'check')} attempt {attempt}/{tries} output")
            log(out.strip() or err.strip())
            log("::endgroup::")
        tail = (out.strip() or err.strip())[-300:].replace("\n", " ⏎ ")
        detail = f"{'; '.join(problems)} (attempt {attempt}/{tries}): {tail}"
        if attempt < tries:
            time.sleep(delay)
    return False, detail


def uninstall(t, scenario):
    """Uninstall and prove nothing of this release is left (uninstall can exit 0 having deleted nothing)."""
    # A volumeset still finishing its deletion (or final snapshot) can abort an uninstall partway;
    # running it again resumes. Measured on kafka 4.4.0: the second run removed everything.
    ok, detail = False, ""
    for attempt in range(1, 7):
        cpln("helm", "uninstall", t.release, "--gvc", t.gvc, timeout=900)
        left = leftovers(t)
        if not left:
            ok = True
            t.installed = None
            detail = f"needed {attempt} uninstall runs" if attempt > 1 else ""
            break
        detail = f"left behind after {attempt} runs: {', '.join(left)[:400]}"
        time.sleep(45)
    t.record(scenario, "uninstall removes everything", ok, detail)
    return ok


def leftovers(t):
    left = []
    for kind, scoped in (("workload", True), ("volumeset", True), ("identity", True), ("policy", False), ("secret", False)):
        r = cpln_json(kind, "query", *(["--gvc", t.gvc] if scoped else []),
                      "--tag", f"app.cpln.io/instance={t.release}")
        if r is None:  # an unreadable kind is not an empty one
            left.append(f"{kind}/? (query failed)")
            continue
        left += [f"{kind}/{i['name']}" for i in r.get("items", [])
                 if not (kind == "secret" and i["name"] in t.created_secrets)]
    return left


VARIANT_NAME = re.compile(r"^[a-z0-9][a-z0-9-]{0,19}$")


def variants(base):
    """The baseline's `variants`: extra fresh installs of the same version, each with `values` deep-merged
    over the baseline's (optional `timeoutSeconds`). They test optional features without changing the
    baseline, which stays the chart's typical install."""
    out = base.get("variants") or []
    names = [str(v.get("name", "")) for v in out]
    for v, n in zip(out, names):
        if not VARIANT_NAME.match(n):
            raise ValueError(f"variant name {n!r}: lowercase letters, digits and '-', at most 20 characters")
        if not v.get("values"):
            raise ValueError(f"variant {n}: `values` is required (the overlay that makes it a variant)")
    if len(set(names)) != len(names):
        raise ValueError(f"variant names must be unique: {names}")
    return out


def scenario_fresh(t, timeout_s, variant=None):
    """variant: one of the baseline's `variants`; its scenario is named `install VERSION [NAME]`."""
    sc = f"install {t.version}" + (f" [{variant['name']}]" if variant else "")
    with scenario(t, sc):
        base = t.baseline(t.version)
        ctx = t.base_ctx(t.version, base)
        prepare(t, base, ctx, t.version)
        vfile = values_file(base, ctx, (variant or {}).get("values"))
        if variant and variant.get("timeoutSeconds"):
            timeout_s = int(variant["timeoutSeconds"])
        t.installed = t.release
        code, out = install_ready(t, sc, t.version, vfile, timeout_s, ctx)
        if t.record(sc, "install + every workload ready", code == 0,
                    "" if code == 0 else (out.strip()[-500:] + " | " + " | ".join(deployments_summary(t)))[:1500]):
            check_drift(t, sc, t.version, vfile)
            run_checks(t, sc, t.version, ctx, t.version)
            check_noop_upgrade(t, sc, t.version, vfile, timeout_s)
        uninstall(t, sc)


def scenario_upgrade(t, src, timeout_s):
    """src: {"version": "4.1.0", "values": "carry"|"new", "set": {...}, "name": "x", "timeoutSeconds": N,
    "knownIssue": {"note": ...}}. `set` is deep-merged over the upgrade's values (a feature turned on by the
    upgrade); `name` labels the scenario `... [x]` so checks can select it.
    "carry" upgrades with the starting version's own values, the way a user's `helm upgrade -f
    my-values.yaml` does; "new" switches to the target's baseline. knownIssue makes every failure after
    the starting install warn (except a leak on uninstall); timeoutSeconds overrides the upgrade's wait.
    "refused": {"timeoutSeconds": N} + "then": {"set": {...}}: the plain upgrade must be refused (see
    upgrade_refused), then the same upgrade with then.set merged over its values must succeed."""
    old, mode = str(src["version"]), src.get("values", "carry")
    refused = src.get("refused")
    if refused is not None and not (src.get("then") or {}).get("set"):
        raise ValueError(f"upgradeFrom {old}: `refused` needs `then.set`, the values that make the upgrade start")
    if refused is not None and src.get("set"):
        raise ValueError(f"upgradeFrom {old}: use `then.set` with `refused`, not `set`")
    sc = f"upgrade {old} → {t.version}" + (" (new values)" if mode == "new" else "") + \
        (" (refused, then pinned)" if refused is not None else "") + \
        (f" [{src['name']}]" if src.get("name") else (" (+set)" if src.get("set") else ""))
    with scenario(t, sc):
        install_timeout = timeout_s
        timeout_s = int(src.get("timeoutSeconds", timeout_s))
        old_base, new_base = t.baseline(old), t.baseline(t.version)
        ctx = t.base_ctx(old, new_base)
        prepare(t, old_base, ctx, old)
        old_vfile = values_file(old_base, ctx)
        t.installed = t.release
        before = sc + f" [before, on {old}]"
        # The starting version's own `phase: setup` checks run when they select this step (scenario name
        # "upgrade OLD → NEW ... [before, on OLD]"), so a version that is not ready until initialized can
        # be an upgrade source. Like every check on the starting version, they only warn.
        code, out = install_ready(t, before, old, old_vfile, install_timeout, ctx, warn=True)
        if t.record(sc, f"install {old} (starting point)", code == 0,
                    "" if code == 0 else (out.strip()[-500:] + " | " + " | ".join(deployments_summary(t)))[:1500]):
            run_checks(t, before, old, ctx, t.version, warn=True)
            if mode == "new":
                # Secrets the new baseline adds are created now; ones it shares keep their values, as a user's would.
                prepare(t, new_base, ctx, t.version)
                new_vfile = values_file(new_base, ctx)
            else:
                new_vfile = old_vfile
            if src.get("set"):
                # Values the upgrade turns on: an optional feature switched on in an existing release.
                new_vfile = values_file(new_base if mode == "new" else old_base, ctx, src["set"])
            if src.get("knownIssue"):
                t.known[sc] = " ".join(str(src["knownIssue"].get("note", "")).split())
            label = f"upgrade to {t.version} + every workload ready"
            if refused is not None:
                if not upgrade_refused(t, sc, new_vfile, int((refused if isinstance(refused, dict) else {}).get("timeoutSeconds", 420)), ctx):
                    uninstall(t, sc)
                    return
                # The same upgrade again, with the pin the refusal asked for, must succeed with the data intact.
                new_vfile = values_file(new_base if mode == "new" else old_base, ctx, (src.get("then") or {}).get("set"))
                label = f"pinned upgrade to {t.version} (then.set) + every workload ready"
            code, out = helm(t, "upgrade", t.version, new_vfile, timeout_s)
            if t.record(sc, label, code == 0,
                        "" if code == 0 else (out.strip()[-500:] + " | " + " | ".join(deployments_summary(t)))[:1500]):
                check_drift(t, sc, t.version, new_vfile)
                run_checks(t, sc, t.version, ctx, t.version)
        uninstall(t, sc)


def upgrade_refused(t, sc, vfile, window_s, ctx):
    """A plain `cpln helm upgrade` (no --wait) must exit 0, then never become ready for window_s; the
    `phase: refused` checks then prove why (the guard's message, the data untouched)."""
    code, out = helm(t, "upgrade", t.version, vfile, window_s, wait=False)
    if not t.record(sc, f"upgrade to {t.version} accepted (no --wait)", code == 0, "" if code == 0 else out.strip()[-500:]):
        return False
    ok, detail = watch_refused(t, window_s)
    if not t.record(sc, f"upgrade to {t.version} refused (never ready)", ok,
                    detail if ok else (detail + " | " + " | ".join(deployments_summary(t)))[:1500]):
        return False
    if not any(c.get("phase") == "refused" and in_range(t.version, c) for c in t.checks):
        t.record(sc, "phase: refused checks", False, "no `phase: refused` check covers this version: "
                 "a refusal must be proven by its message, not only by never becoming ready")
    before = sum(r["status"] == "fail" for r in t.results)
    run_checks(t, sc + " [refused]", t.version, ctx, t.version, phase="refused")
    if sum(r["status"] == "fail" for r in t.results) > before:
        log("  deployments when the refused checks failed: " + " | ".join(deployments_summary(t))[:1500])
    return True


def teardown(t):
    group("teardown")
    for name in t.created_secrets:
        cpln("secret", "delete", name)
    if t.own_gvc:
        delete_gvc(t.gvc)
    endgroup()


def delete_gvc(gvc):
    """Workloads first (a volumeset in use cannot be deleted), then volumesets, then tagged org-scoped
    leftovers, then the GVC itself. Only ever called on a templates-ci-* GVC."""
    assert gvc.startswith(GVC_PREFIX), gvc
    for kind in ("workload", "volumeset"):
        for _ in range(6):
            items = (cpln_json(kind, "get", "--gvc", gvc, "--max", "0") or {}).get("items", [])
            if not items:
                break
            for i in items:
                cpln(kind, "delete", i["name"], "--gvc", gvc)
            time.sleep(15)
    for kind in ("secret", "policy"):
        r = cpln_json(kind, "query", "--tag", f"cpln/marketplace-gvc={gvc}") or {}
        for i in r.get("items", []):
            cpln(kind, "delete", i["name"])
    for _ in range(6):
        cpln("gvc", "delete", gvc)
        if missing("gvc", "get", gvc):
            log(f"deleted GVC {gvc}")
            return True
        time.sleep(20)
    log(f"::warning::GVC {gvc} could not be deleted; the sweep will retry")
    return False


def cmd_run(a):
    service, version = a.target.split("/")
    run_id = os.environ.get("GITHUB_RUN_ID", str(int(time.time())))
    release = a.release or make_release(run_id, a.index)
    own = not a.gvc
    gvc = a.gvc or f"{GVC_PREFIX}{release}"
    t = Target(service, version, release, gvc, own)
    base = t.baseline(version)
    timeout_s = int(base.get("timeoutSeconds", 900))
    log(f"{service} {version}: release {release}, GVC {gvc} ({'created by this run' if own else 'existing'})")
    started = time.time()
    signal.signal(signal.SIGTERM, on_signal)
    signal.signal(signal.SIGINT, on_signal)
    try:
        if own:
            create_gvc(t, base.get("locations") or ["aws-us-east-1"])
            log(f"GVC locations: {', '.join(sorted(base.get('locations') or ['aws-us-east-1']))}")
        chosen = variants(base)  # checked before anything is installed
        if a.variants:
            wanted = set(a.variants.split(","))
            chosen = [v for v in chosen if v["name"] in wanted]
        if not a.skip_fresh:
            scenario_fresh(t, timeout_s)
        for i, v in enumerate(chosen):
            t.release = release + "v" + str(i)
            scenario_fresh(t, timeout_s, v)
        sources = [s if isinstance(s, dict) else {"version": str(s)} for s in base.get("upgradeFrom") or []]
        if a.upgrades:
            wanted = set(a.upgrades.split(","))
            sources = [s for s in sources if str(s["version"]) in wanted]
        versions = [str(s["version"]) for s in sources]
        for i, src in enumerate(sources):
            # The same version listed twice (plain, and with `set`) needs two release names.
            t.release = release + "u" + str(src["version"]).replace(".", "") + \
                (str(i) if versions.count(str(src["version"])) > 1 else "")
            scenario_upgrade(t, src, timeout_s)
    except Exception as e:  # a harness error is a failed run, never a silent pass
        t.record("harness", "runner", False, f"{type(e).__name__}: {e}")
    except KeyboardInterrupt:  # SIGINT or SIGTERM: the scenario has uninstalled its release; finish the teardown
        STOP["cleaning"] = True
        t.record("harness", "runner", False, f"interrupted by {STOP['signal'] or 'KeyboardInterrupt'}")
    finally:
        STOP["cleaning"] = True
        teardown(t)
    report = {"target": a.target, "gvc": gvc, "locations": base.get("locations"), "minutes": round((time.time() - started) / 60, 1),
              "results": t.results}
    with open(a.out, "w") as f:
        json.dump(report, f, indent=1)
    failed = [r for r in t.results if r["status"] == "fail"]
    log(f"{service} {version}: {len(t.results) - len(failed)} passed, {len(failed)} failed")
    if STOP["signal"] or any(r["scenario"] == "harness" and r["detail"].startswith("interrupted") for r in t.results):
        return 130
    return 1 if failed else 0


def cmd_sweep(a):
    gvcs = (cpln_json("gvc", "get", "--max", "0") or {}).get("items", [])
    now = dt.datetime.now(dt.timezone.utc)
    for g in gvcs:
        if not g["name"].startswith(GVC_PREFIX):
            continue
        age_h = (now - dt.datetime.fromisoformat(g["created"].replace("Z", "+00:00"))).total_seconds() / 3600
        if age_h >= a.older_than_hours:
            log(f"sweeping {g['name']} (created {age_h:.1f} h ago)")
            delete_gvc(g["name"])
    return 0


# ─── report ───────────────────────────────────────────────────────────────────

def cmd_report(a):
    files = sorted(f for f in os.listdir(a.dir) if f.endswith(".json")) if os.path.isdir(a.dir) else []
    lines = ["<!-- templates-e2e-report -->", "## Template e2e tests", ""]
    run_url = os.environ.get("RUN_URL")
    if not files:
        lines.append("No template in this PR has e2e tests to run.")
    total_fail = 0
    for fn in files:
        r = load_yaml(os.path.join(a.dir, fn))
        # --dir may hold other JSON (the documented local run uses /tmp): a result file is one `run` wrote.
        if not (isinstance(r, dict) and "target" in r and isinstance(r.get("results"), list)):
            print(f"report: skipping {fn}: not an e2e result file", file=sys.stderr)
            continue
        res = r.get("results", [])
        fails = [x for x in res if x["status"] == "fail"]
        warns = [x for x in res if x["status"] == "warn"]
        total_fail += len(fails)
        icon = "❌" if fails else ("⚠️" if warns else "✅")
        warned = f", {len(warns)} warning{'s' if len(warns) != 1 else ''}" if warns else ""
        lines.append(f"### {icon} {r['target']} — {len(res) - len(fails) - len(warns)}/{len(res)} passed{warned} "
                     f"({r.get('minutes')} min, {', '.join(r.get('locations') or [])})")
        lines.append("")
        lines.append("| Scenario | Check | Result |")
        lines.append("|---|---|---|")
        for x in res:
            mark = {"pass": "pass", "fail": "**FAIL**", "warn": "warn", "skip": "skip"}[x["status"]]
            if x.get("new"):
                mark += " · new"
            # A helm error's tail is multi-line, and a raw newline ends the table row.
            detail = (" — " + x["detail"].replace("|", "\\|").replace("\n", " ⏎ ")) if x.get("detail") else ""
            lines.append(f"| {x['scenario']} | {x['check']} | {mark}{detail[:400]} |")
        lines.append("")
    if run_url:
        lines.append(f"[Run logs]({run_url})")

    with open(a.out, "w") as f:
        f.write("\n".join(lines) + "\n")
    print("\n".join(lines))
    return 1 if total_fail else 0


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--org", help="org (default: CPLN_ORG or the cpln profile)")
    sub = ap.add_subparsers(dest="cmd", required=True)
    p = sub.add_parser("plan"); p.add_argument("--base", required=True); p.add_argument("--targets", default="")
    p = sub.add_parser("gate"); p.add_argument("--base", required=True)
    p = sub.add_parser("run")
    p.add_argument("--target", required=True); p.add_argument("--out", required=True)
    p.add_argument("--index", type=int, default=0)
    p.add_argument("--gvc", help="use this existing GVC instead of creating one (local development)")
    p.add_argument("--release", help="release name (default: generated from the run id)")
    p.add_argument("--skip-fresh", action="store_true", help="run only the upgrade scenarios")
    p.add_argument("--upgrades", help="comma-separated upgrade sources to run (default: the baseline's upgradeFrom; 'none' for none)")
    p.add_argument("--variants", help="comma-separated variant names to run (default: every variant; 'none' for none)")
    p = sub.add_parser("sweep"); p.add_argument("--older-than-hours", type=float, default=3)
    p = sub.add_parser("report"); p.add_argument("--dir", required=True); p.add_argument("--out", required=True)
    a = ap.parse_args()
    org = a.org or os.environ.get("CPLN_ORG")
    if org:
        ORG_ARGS.extend(["--org", org])
        os.environ["CPLN_ORG"] = org
    return {"plan": cmd_plan, "gate": cmd_gate, "run": cmd_run, "sweep": cmd_sweep, "report": cmd_report}[a.cmd](a) or 0


if __name__ == "__main__":
    sys.exit(main())
