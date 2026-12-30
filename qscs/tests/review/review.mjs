// Run only inside the disposable review container. All services use loopback.
import assert from 'node:assert/strict';
import { execFileSync, spawn } from 'node:child_process';
import { mkdtempSync, mkdirSync, writeFileSync, rmSync, statfsSync } from 'node:fs';
import { once } from 'node:events';
import http from 'node:http';
import os from 'node:os';
import { setTimeout as sleep } from 'node:timers/promises';
import { delivery } from './delivery.mjs';
import { routing } from './routes.mjs';
import { identity } from './identity.mjs';
import { federation } from './federation.mjs';

assert.deepEqual(Object.keys(os.networkInterfaces()), ['lo'], 'Requires --network none');
process.umask(0o077);
const host = 'app.example.test';
const binary = 'qscs';
assert.equal(execFileSync(binary, ['--version'], { encoding: 'utf8' }).trim(), 'QSCSCore QSCS-4.3.69');

async function waitFor(label, predicate, timeoutMs = 45000) {
  const until = Date.now() + timeoutMs;
  do {
    const value = await predicate();
    if (value) return value;
    await sleep(300);
  } while (Date.now() < until);
  throw new Error('Timed out waiting for ' + label);
}

function request(node, path, { method = 'GET', headers = {}, body = '' } = {}) {
  return new Promise((resolve, reject) => {
    const req = http.request(
      {
        hostname: '127.0.0.1',
        port: node.port,
        path,
        method,
        agent: false,
        headers: { Host: host, ...headers },
        signal: AbortSignal.timeout(12000),
      },
      (res) => {
        let text = '';
        res.setEncoding('utf8');
        res.on('data', (part) => (text += part));
        res.on('end', () => resolve({ status: res.statusCode, headers: res.headers, body: text }));
        res.on('error', reject);
      }
    );
    req.on('error', reject);
    req.end(body);
  });
}

class Replica {
  constructor(dir, index, options) {
    this.port = 8100 + index;
    this.dir = dir + '/edge' + index;
    mkdirSync(this.dir);
    this.env = {
      PATH: process.env.PATH,
      HOME: this.dir,
      QSCS_PACKAGE_DIR: process.env.QSCS_PACKAGE_DIR || '/usr/share/qscs',
      QSCS_STATE_DIR: this.dir,
      QSCS_INITIAL_CONFIG: this.dir + '/initial.conf',
      FRONTEND: host,
      QSCS_LOCAL_ENROLLMENT: 'true',
      QSCS_DISABLE_TELEMETRY: '1',
      QSCS_DISABLE_INVENTORY: '1',
      QSCS_ADVERTISED_PEER: '127.0.0.' + (index + 1),
      QSCS_BOOTSTRAP_MODE: index ? 'join' : 'create',
      ...options,
    };
    writeFileSync(
      this.env.QSCS_INITIAL_CONFIG,
      [
        '[QSCS Daemon]',
        'Listen = ' + (14443 + index),
        'Log = true',
        'LogLevel = info',
        '[HTTP Listener]',
        'Bind = 127.0.0.1',
        'Port = ' + this.port,
        '',
      ].join('\n')
    );
  }
  cli(args, input = '') {
    try {
      return execFileSync(binary, args, {
        cwd: this.dir,
        env: this.env,
        input,
        stdio: 'pipe',
        encoding: 'utf8',
        timeout: 15000,
      });
    } catch {
      throw new Error('QSCS command failed: ' + args.slice(0, 2).join(' '));
    }
  }
  status() {
    if (this.proc.exitCode !== null) throw new Error('Replica exited during startup on ' + this.port);
    try {
      return JSON.parse(this.cli(['enrollment', 'status']));
    } catch {
      return null;
    } // The administration socket appears during startup.
  }
  start(issuer) {
    if (issuer) {
      this.env.QSCS_INVITE_FILE = this.dir + '/invitation.json';
      writeFileSync(this.env.QSCS_INVITE_FILE, issuer.cli(['enrollment', 'invite']));
    }
    this.proc = spawn(binary, ['foreground'], { cwd: this.dir, env: this.env, stdio: ['ignore', 'pipe', 'pipe'] });
    // Observe replication without warming the peer through an HTTP request.
    let log = '';
    const observe = (chunk) => {
      log = (log + chunk).slice(-65536);
    };
    this.received = (path) => log.split('ResponseCache delta applied: ' + host + path).length - 1;
    this.proc.stdout.on('data', observe);
    this.proc.stderr.on('data', observe);
  }
  async stop() {
    if (!this.proc || this.proc.exitCode !== null || this.proc.signalCode) return;
    const done = once(this.proc, 'exit');
    this.proc.kill('SIGTERM');
    const kill = setTimeout(() => this.proc.kill('SIGKILL'), 15000);
    try {
      await done;
    } finally {
      clearTimeout(kill);
    }
  }
}

async function cluster(options, run) {
  const root = mkdtempSync('/tmp/qscs-review-');
  const nodes = [];
  let status;
  try {
    for (let i = 0; i < 3; ++i) {
      const node = new Replica(root, i, options);
      node.start(nodes[0]);
      nodes.push(node);
      status = await waitFor('membership of ' + nodes.length, () => {
        const snapshot = nodes.map((n) => n.status());
        return (
          snapshot.every(
            (s) =>
              s?.peer_count === nodes.length &&
              s.node_uuid &&
              s.substrate_id &&
              s.deployment?.authority?.mode === 'local'
          ) && snapshot
        );
      });
    }
    assert.equal(new Set(status.map((s) => s.node_uuid)).size, 3);
    assert.equal(new Set(status.map((s) => s.substrate_id)).size, 1);
    assert(
      status.every((s) => s.monitoring_enabled === false && s.deployment.authority.inventory_enabled === false)
    );
    console.log('PASS three distinct members enrolled without network access or reporting');
    await run({ nodes, host, request, waitFor });
  } finally {
    await Promise.all(nodes.map((node) => node.stop()));
    rmSync(root, { recursive: true, force: true });
  }
}

// Use only the private 64 MiB memory mount. Leave at least 5 MiB free.
async function storage() {
  const mib = 1024 * 1024;
  const fs = statfsSync('/limited');
  assert(
    fs.type === 0x01021994 && fs.blocks * fs.bsize === 64 * mib && fs.bavail * fs.bsize >= 63 * mib,
    'Expected an empty 64 MiB tmpfs at /limited'
  );
  const dir = mkdtempSync('/limited/qscs-');
  const node = new Replica(dir, 0, {});
  async function pressure() {
    const res = await request(node, '/qscs/metrics', { headers: { Host: '127.0.0.1:' + node.port } });
    assert.equal(res.status, 200);
    assert.match(res.body, /^qscs_storage_sample_valid 1$/m);
    assert.match(res.body, /^qscs_storage_reserve_bytes [1-9][0-9]*$/m);
    return Number(res.body.match(/^qscs_storage_pressure ([012])$/m)[1]);
  }
  try {
    node.start();
    const state = await waitFor('single node', () => node.status());
    assert(state.node_uuid);
    assert.equal(await pressure(), 0);
    writeFileSync(dir + '/load', Buffer.alloc(58 * mib, 1));
    await waitFor('critical pressure', async () => (await pressure()) === 2);
    rmSync(dir + '/load');
    await waitFor('pressure recovery', async () => (await pressure()) === 0);
    await node.stop();
    node.start();
    await waitFor('retained node identity', () => node.status()?.node_uuid === state.node_uuid);
    console.log('PASS normal, critical and recovered storage pressure, node identity retained after restart');
  } finally {
    await node.stop();
    rmSync(dir, { recursive: true, force: true });
  }
}

const origins = new Set();
async function serve(handler) {
  const app = http.createServer(handler);
  app.listen(0, '127.0.0.1');
  await once(app, 'listening');
  origins.add(app);
  return {
    url: 'http://127.0.0.1:' + app.address().port,
    async close() {
      if (!origins.delete(app)) return;
      app.close();
      app.closeAllConnections();
      await once(app, 'close');
    },
  };
}
// Revoke the frontend's exception with the original state still mounted.
async function privateBackend() {
  const hits = [];
  const app = await serve((req, res) => {
    hits.push(req.url);
    res.end('Private service');
  });
  const dir = mkdtempSync('/tmp/qscs-private-');
  const node = new Replica(dir, 0, { ORIGIN: app.url, QSCS_ALLOW_PRIVATE_BACKEND: 'true' });
  try {
    node.start();
    const original = await waitFor('local backend', () => node.status()?.node_uuid);
    await waitFor(
      'permitted private origin',
      async () => (await request(node, '/allowed')).body === 'Private service'
    );
    assert(hits.includes('/allowed'));
    await node.stop();
    delete node.env.ORIGIN;
    node.env.QSCS_ALLOW_PRIVATE_BACKEND = 'false';
    node.start();
    await waitFor('same node after revocation', () => node.status()?.node_uuid === original);
    assert.equal((await request(node, '/denied')).status, 503);
    assert(!hits.includes('/denied'));
    console.log('PASS per-origin private backend access and revocation on the same volume');
  } finally {
    await node.stop();
    rmSync(dir, { recursive: true, force: true });
    await app.close();
  }
}

const selected = process.argv.slice(2);
assert(
  selected.every((name) => ['storage', 'private', 'identity', 'federation', 'delivery', 'routing'].includes(name)),
  'Unknown test name'
);
const check = (name) => !selected.length || selected.includes(name);
try {
  if (check('storage')) await storage();
  if (check('private')) await privateBackend();
  if (check('identity')) {
    const app = await serve((req, res) => res.end('Test origin'));
    await cluster({ ORIGIN: app.url, QSCS_ALLOW_PRIVATE_BACKEND: 'true', QSCS_INSTANT_AUTH: 'true' }, identity);
    console.log('PASS InstantAuth, TOTP and sessions after issuer loss');
  }
  if (check('federation')) await federation({ cluster, serve, host });
  if (check('delivery')) await delivery({ cluster, serve, host });
  if (check('routing')) await routing({ cluster, serve });
} finally {
  for (const app of origins) app.close();
}
