import assert from 'node:assert/strict';
import { createHmac, generateKeyPairSync, randomBytes, sign } from 'node:crypto';
import { setTimeout as sleep } from 'node:timers/promises';

const id = () => randomBytes(16).toString('hex');
const step = () => Math.floor(Date.now() / 30_000);

// RFC 6238, six digits and a 30-second period. Keep the setup key in memory.
function totp(secret, counter) {
  assert(/^[A-Z2-7]{32}$/.test(secret), 'Expected a Base32 authenticator key');
  const bits = [...secret]
    .map((c) => 'ABCDEFGHIJKLMNOPQRSTUVWXYZ234567'.indexOf(c).toString(2).padStart(5, '0'))
    .join('');
  const key = Buffer.from(bits.match(/.{8}/g).map((byte) => parseInt(byte, 2)));
  const time = Buffer.alloc(8);
  time.writeBigUInt64BE(BigInt(counter));
  const mac = createHmac('sha1', key).update(time).digest();
  const value = mac.readUInt32BE(mac.at(-1) & 15) & 0x7fffffff;
  return String(value % 1_000_000).padStart(6, '0');
}

// A malformed response could contain credentials. Keep it out of test logs.
function json(body) {
  try {
    return JSON.parse(body);
  } catch {
    throw new Error('Expected an InstantAuth JSON response');
  }
}

export async function identity({ nodes, host, request, waitFor }) {
  const [issuer, edge, peer] = nodes;
  async function addReader(policy) {
    const username = 'reader-' + id();
    const password = id();
    // Membership can appear before the issuer's directory quorum is ready.
    // Reuse the same name and check the directory before retrying a write.
    const reader = await waitFor('reader creation with ' + policy + ' 2FA', () => {
      let listing;
      try {
        listing = issuer.cli(['instant-auth', 'user', 'list', host]);
      } catch {
        return false;
      }
      const found = json(listing).readers.find((row) => row.username === username);
      if (found) return found;
      try {
        issuer.cli(['instant-auth', 'user', 'add', host, username, '--2fa', policy], password + '\n');
      } catch {
        // The issuer may still be initializing, or the write may have committed.
      }
      return false;
    });
    assert.equal(reader['2fa'], policy);
    assert.equal(reader.authenticator_enrolled, false);
    const { subject } = reader;
    assert(subject, 'Missing reader subject');
    return { credentials: { username, password }, subject };
  }

  // Each browser has independent signing keys. Sign the exact bytes sent.
  function browser() {
    const { publicKey, privateKey } = generateKeyPairSync('ed25519');
    const pubkey = Buffer.from(publicKey.export({ format: 'jwk' }).x, 'base64url').toString('hex');
    const uuid = id();
    function signed(node, path, fields) {
      const method = fields ? 'POST' : 'GET';
      const body = fields ? JSON.stringify({ ...fields, client_uuid: uuid, pubkey }) : '';
      const ts = String(Date.now()),
        nonce = id();
      const message = [method, host, path, body, ts, nonce].join('\n');
      const headers = {
        'Content-Type': 'application/json',
        'X-QSCS-Client-Uuid': uuid,
        'X-QSCS-Ts': ts,
        'X-QSCS-Nonce': nonce,
        'X-QSCS-Sig': sign(null, Buffer.from(message), privateKey).toString('base64'),
      };
      return request(node, path, { method, headers, body });
    }
    return {
      account: (node) => signed(node, '/.qscs/instant-auth/account'),
      async login(node, reader, answer = {}) {
        const reply = await signed(node, '/auth/login', { ...reader.credentials, ...answer });
        assert.equal(reply.status, 200, 'InstantAuth login request failed');
        return json(reply.body);
      },
    };
  }

  function checkSession(client, node, reader) {
    return waitFor('signed account on port ' + node.port, async () => {
      const reply = await client.account(node);
      return reply.status === 200 && json(reply.body).subject === reader.subject;
    });
  }

  const plain = await addReader('optional');
  const enrolled = await addReader('enabled');
  assert(plain.subject !== enrolled.subject, 'Expected distinct reader subjects');
  const a = browser(),
    b = browser();
  assert((await a.login(issuer, plain)).ok === true, 'Optional reader needs password-only access');
  const setup = await b.login(issuer, enrolled);
  assert(setup.ok === false && setup.stage === 'enroll' && setup.challenge, 'Expected enrollment');
  assert(setup.qr?.startsWith('iVBORw0KGgo'), 'Expected a PNG enrollment QR code');
  assert.equal((await b.account(issuer)).status, 401, 'No session before confirmation');
  const firstStep = step();
  const confirmed = await b.login(issuer, enrolled, {
    challenge: setup.challenge,
    code: totp(setup.manual_key, firstStep),
  });
  assert(confirmed.ok === true && confirmed.recovery_codes, 'Enrollment confirmation failed');
  for (const node of nodes) {
    await checkSession(a, node, plain);
    await checkSession(b, node, enrolled);
    assert.equal((await browser().account(node)).status, 401, 'Unrelated browser gained access');
  }

  await issuer.stop();
  await checkSession(a, peer, plain);
  await checkSession(b, edge, enrolled);
  const fresh = browser();
  assert((await fresh.login(edge, plain)).ok === true, 'Password login without issuer failed');
  await checkSession(fresh, peer, plain);

  // Use a new time step, then try that same code with a fresh challenge on the other node.
  if (step() === firstStep) await sleep((firstStep + 1) * 30_000 - Date.now() + 250);
  const login = browser(),
    replay = browser();
  const challenge = await login.login(peer, enrolled);
  assert(challenge.ok === false && challenge.stage === 'code' && challenge.challenge, 'Expected TOTP');
  assert.equal((await login.account(peer)).status, 401, 'Password alone granted access');
  const code = totp(setup.manual_key, step());
  const accepted = await login.login(peer, enrolled, { challenge: challenge.challenge, code });
  assert(accepted.ok === true, 'TOTP login without issuer failed');
  const next = await replay.login(edge, enrolled);
  assert(next.stage === 'code' && next.challenge, 'Expected another TOTP challenge');
  const rejected = await replay.login(edge, enrolled, { challenge: next.challenge, code });
  assert(rejected.ok === false && rejected.error === 'authentication failed', 'Expected TOTP replay rejection');
  assert.equal((await replay.account(edge)).status, 401, 'Replayed code created a session');
  await checkSession(login, edge, enrolled);
}
