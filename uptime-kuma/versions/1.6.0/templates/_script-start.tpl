{{/*
Container start script. Uptime Kuma has no setting that presets an admin: the
first client to send the socket.io `setup` event (what the browser setup page
does) creates the account. This script sends that event itself, from loopback,
with the credentials in the admin secret, so the instance never serves while the
account is unclaimed: readiness requires /tmp/uptime-kuma-admin-ready, which the
script writes only once an admin exists, and a not-ready replica refuses every
inbound connection.

On every start the script asks the app whether setup is still needed. When an
admin already exists (any upgrade of a claimed instance) it marks ready and
exits without reading the secret, so an existing admin is never changed and a
release upgraded from 1.5.0 does not need the secret at all. When setup is
needed it reads the secret through the Control Plane API with the workload's
own token, instead of a cpln://secret reference, because a referenced secret
that does not exist would stop the replica from starting even when it is never
needed. It retries every 10 s and logs why it is waiting.

The JavaScript holds no `$`; the script still goes through uptime-kuma.inlineScript
because container args expand $(VAR) and collapse $$.
*/}}
{{- define "uptime-kuma.script.start" -}}
cat > /tmp/admin-preseed.js <<'PRESEED'
"use strict";
const fs = require("fs");
const http = require("http");
const { io } = require("/app/node_modules/socket.io-client");

const MARK = "/tmp/uptime-kuma-admin-ready";
const SECRET = process.env.ADMIN_SECRET_NAME || "";
const APP = "http://127.0.0.1:3001";
const log = (m) => console.log("[admin-preseed] " + m);
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));

function emit(socket, event, ...args) {
  return new Promise((resolve, reject) => {
    const t = setTimeout(() => reject(new Error(event + " got no answer")), 20000);
    socket.emit(event, ...args, (res) => { clearTimeout(t); resolve(res); });
  });
}

function connect() {
  return new Promise((resolve, reject) => {
    const s = io(APP, { transports: ["websocket"], reconnection: false, timeout: 10000 });
    s.once("connect", () => resolve(s));
    s.once("connect_error", () => { s.close(); reject(new Error("Uptime Kuma is not answering on " + APP + " yet")); });
  });
}

function reveal() {
  return new Promise((resolve, reject) => {
    if (!SECRET) return reject(new Error("admin.secretName is empty"));
    const url = (process.env.CPLN_ENDPOINT || "http://api.cpln.io") + "/org/" + process.env.CPLN_ORG +
      "/secret/" + encodeURIComponent(SECRET) + "/-reveal";
    const req = http.get(url, { headers: { Authorization: process.env.CPLN_TOKEN || "" }, timeout: 15000 }, (res) => {
      let body = "";
      res.setEncoding("utf8");
      res.on("data", (c) => { body += c; });
      res.on("end", () => {
        if (res.statusCode === 404) return reject(new Error("secret " + SECRET + " does not exist; create it (keys username and password)"));
        if (res.statusCode !== 200) return reject(new Error("cannot read secret " + SECRET + " (HTTP " + res.statusCode + "); a new policy can take a few minutes to apply"));
        let d = null;
        try { d = JSON.parse(body).data; } catch (e) { d = null; }
        if (!d || typeof d !== "object" || !d.username || !d.password) {
          return reject(new Error("secret " + SECRET + " must be a dictionary secret with the keys username and password"));
        }
        resolve({ username: String(d.username), password: String(d.password) });
      });
    });
    req.on("timeout", () => req.destroy(new Error("reading secret " + SECRET + " timed out")));
    req.on("error", (e) => reject(new Error("reading secret " + SECRET + ": " + e.message)));
  });
}

async function attempt() {
  const s = await connect();
  try {
    if (!(await emit(s, "needSetup"))) {
      log("an admin account exists; nothing to set up");
      return;
    }
    const c = await reveal();
    const r = await emit(s, "setup", c.username, c.password);
    if (!r || !r.ok) {
      const why = r && r.msg === "passwordTooWeak" ? "the password in " + SECRET + " is too weak; use a longer one" : (r && r.msg);
      throw new Error("setup refused: " + why);
    }
    log("created the admin account " + c.username + " from secret " + SECRET);
    const l = await emit(s, "login", { username: c.username, password: c.password, token: "" });
    if (!l || !l.ok) throw new Error("the new admin account cannot log in: " + (l && l.msg));
    log("admin login verified");
  } finally {
    s.close();
  }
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
( node /tmp/admin-preseed.js & )
exec node server/server.js
{{- end }}
