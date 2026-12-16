{{/*
Container start script. Every new Umami database seeds the login admin/umami,
and Umami has no setting that changes it. This script removes it before the
replica serves: readiness requires /tmp/umami-admin-ready, which the script
writes only once the seeded login no longer works, and a not-ready replica
receives no traffic.

On every start the script tries admin/umami against the app on loopback. When
that is refused (any release whose seeded password was already changed, which
includes every later restart) it marks ready without reading the secret, so an
upgrade from 3.2.0 whose password was changed does not need the secret at all.
When the seeded login still works, it reads the admin secret through the
Control Plane API with the workload's own token, instead of a cpln://secret
reference, because a referenced secret that does not exist would stop the
replica from starting even when it is never needed. It then renames the seeded
user to the secret's username and sets its password (Umami's own users API, the
call its admin Settings page makes), and checks that the new login works and
admin/umami is refused. It retries every 10 s and logs why it is waiting.

The JavaScript holds no `$`; the script still goes through umami.inlineScript
because container args expand $(VAR) and collapse $$.
*/}}
{{- define "umami.script.start" -}}
cat > /tmp/admin-preseed.cjs <<'PRESEED'
"use strict";
const fs = require("fs");

const MARK = "/tmp/umami-admin-ready";
const SECRET = process.env.ADMIN_SECRET_NAME || "";
const APP = "http://127.0.0.1:3000";
const SEEDED = { username: "admin", password: "umami" };
const log = (m) => console.log("[admin-preseed] " + m);
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));

async function call(method, path, body, token) {
  const headers = { "Content-Type": "application/json" };
  if (token) headers.Authorization = "Bearer " + token;
  let res;
  try {
    res = await fetch(APP + path, {
      method, headers, body: body ? JSON.stringify(body) : undefined, signal: AbortSignal.timeout(20000),
    });
  } catch (e) {
    throw new Error("Umami is not answering on " + APP + " yet");
  }
  const text = await res.text();
  let data = null;
  try { data = JSON.parse(text); } catch (e) { data = null; }
  return { status: res.status, data, text };
}

const login = (c) => call("POST", "/api/auth/login", { username: c.username, password: c.password });

async function reveal() {
  if (!SECRET) throw new Error("admin.secretName is empty");
  const url = (process.env.CPLN_ENDPOINT || "http://api.cpln.io") + "/org/" + process.env.CPLN_ORG +
    "/secret/" + encodeURIComponent(SECRET) + "/-reveal";
  let res;
  try {
    res = await fetch(url, { headers: { Authorization: process.env.CPLN_TOKEN || "" }, signal: AbortSignal.timeout(15000) });
  } catch (e) {
    throw new Error("reading secret " + SECRET + ": " + e.message);
  }
  if (res.status === 404) throw new Error("secret " + SECRET + " does not exist; create it (keys username and password)");
  if (res.status !== 200) {
    throw new Error("cannot read secret " + SECRET + " (HTTP " + res.status + "); a new policy can take a few minutes to apply");
  }
  let d = null;
  try { d = (await res.json()).data; } catch (e) { d = null; }
  if (!d || typeof d !== "object" || !d.username || !d.password) {
    throw new Error("secret " + SECRET + " must be a dictionary secret with the keys username and password");
  }
  const username = String(d.username).trim().toLowerCase();
  const password = String(d.password);
  if (password.length < 8) throw new Error("the password in " + SECRET + " is shorter than 8 characters, which Umami refuses");
  if (username !== String(d.username)) log("Umami stores usernames in lowercase: the admin logs in as " + username);
  return { username, password };
}

// Returns once the seeded admin/umami login no longer works.
async function attempt() {
  const seeded = await login(SEEDED);
  if (seeded.status === 401) {
    log("the seeded admin/umami login is already gone; nothing to change");
    return;
  }
  if (seeded.status !== 200 || !seeded.data) {
    throw new Error("Umami login answered HTTP " + seeded.status + ": " + seeded.text.slice(0, 200));
  }
  if (seeded.data.requiresTwoFactor) {
    log("WARNING: admin/umami still logs in, but the account has two-factor authentication, so it cannot be " +
      "changed from here; change its password in Umami (Settings, Profile)");
    return;
  }
  const id = seeded.data.user && seeded.data.user.id;
  if (!seeded.data.token || !id) throw new Error("Umami login returned no session: " + seeded.text.slice(0, 200));
  const c = await reveal();
  const upd = await call("POST", "/api/users/" + id, { username: c.username, password: c.password }, seeded.data.token);
  if (upd.status !== 200) {
    const why = upd.data && upd.data.message ? upd.data.message : upd.text.slice(0, 200);
    throw new Error("Umami refused the new admin login (HTTP " + upd.status + "): " + why);
  }
  const check = await login(c);
  if (check.status !== 200 || !check.data || !(check.data.token || check.data.requiresTwoFactor)) {
    throw new Error("the new admin login " + c.username + " does not work (HTTP " + check.status + ")");
  }
  const old = await login(SEEDED);
  if (old.status !== 401) throw new Error("admin/umami still logs in after the change (HTTP " + old.status + ")");
  log("replaced the seeded admin/umami login with " + c.username + " from secret " + SECRET);
}

(async () => {
  fs.rmSync(MARK, { force: true });
  let last = "";
  for (;;) {
    try {
      await attempt();
      fs.writeFileSync(MARK, new Date().toISOString() + "\n");
      log("ready to serve");
      process.exit(0);
    } catch (e) {
      if (e.message !== last) log("not serving yet: " + e.message);
      last = e.message;
    }
    await sleep(10000);
  }
})();
PRESEED
( node /tmp/admin-preseed.cjs & )
exec sh scripts/start-docker.sh
{{- end }}
