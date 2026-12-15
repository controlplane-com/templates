{{/*
Docmost start script (inline in the container args; it holds no credential). Before 3.0.0 the first
visitor to a fresh install created the workspace and became its owner, on a public endpoint. Now a
one-shot background job creates the workspace and its owner from the admin secret through Docmost's own
setup API on loopback, then the image's own command runs (`pnpm start`, the image CMD).

- The admin values arrive as SEED_* env vars from the admin secret; the job never prints them, and
  they are removed from the environment of the Docmost process itself.
- HTTP 200: created. 403 "Workspace setup already completed": a workspace exists (an upgrade, a restart,
  or another replica got there first) and the secret is not used. 400: Docmost refused the values
  (password 8-70 characters, a valid email, name and workspace name 1-50 characters, no URL in the
  name); the job logs Docmost's reason and stops, so the replica never becomes ready.
- The readiness probe (curl -f, so any 4xx/5xx or a timeout fails it) passes only when GET /api/health and
  POST /api/workspace/public both succeed. The latter answers 404 "Workspace not found" until a workspace
  exists, so the platform sends no traffic, public or internal, to a replica before the workspace is created.
- Only the first replica of a fresh multi-replica install creates the workspace; the others wait for it.
*/}}
{{- define "docmost.script.start" -}}
cat > /tmp/docmost-setup.js <<'EOF'
const url = 'http://127.0.0.1:3000/api/auth/setup';
const body = JSON.stringify({
  name: process.env.SEED_ADMIN_NAME,
  email: process.env.SEED_ADMIN_EMAIL,
  password: process.env.SEED_ADMIN_PASSWORD,
  workspaceName: process.env.SEED_WORKSPACE_NAME,
});
const log = (m) => console.log('[docmost-setup] ' + m);
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
const reason = async (r) => {
  try {
    const j = await r.json();
    const m = j.message;
    return String(Array.isArray(m) ? m.join('; ') : m).slice(0, 300);
  } catch (e) {
    return 'no reason given';
  }
};
(async () => {
  for (;;) {
    let r;
    try {
      r = await fetch(url, { method: 'POST', headers: { 'content-type': 'application/json' }, body: body });
    } catch (e) {
      await sleep(3000);
      continue;
    }
    if (r.status === 200) {
      log('created the workspace and its owner account from the admin secret');
      return;
    }
    if (r.status === 403) {
      log('a workspace already exists; the admin secret is not used');
      return;
    }
    if (r.status === 400) {
      log('Docmost refused the values in the admin secret: ' + (await reason(r)) +
        '. Fix the secret, then run cpln workload force-redeployment on this workload.');
      process.exit(1);
    }
    log('setup returned HTTP ' + r.status + ', retrying');
    await sleep(r.status === 429 ? 20000 : 5000);
  }
})();
EOF
case "${HOSTNAME:-}" in
  *-[1-9] | *-[1-9][0-9] | *-[1-9][0-9][0-9])
    echo "[docmost-setup] ${HOSTNAME} is not the first replica: it serves once a workspace exists" ;;
  *)
    node /tmp/docmost-setup.js & ;;
esac
exec env -u SEED_ADMIN_NAME -u SEED_ADMIN_EMAIL -u SEED_ADMIN_PASSWORD -u SEED_WORKSPACE_NAME pnpm start
{{- end -}}

{{/*
Render a script as an args block scalar. The platform expands $(VAR) and collapses $$ in container args,
so every $ is doubled and the stored script reduces back to the source byte for byte. The first line is
"|-", so heredoc terminators keep column 0.
*/}}
{{- define "docmost.inlineScript" -}}
|-
{{ . | replace "$" "$$" | indent 2 }}
{{- end -}}
