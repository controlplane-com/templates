import assert from 'node:assert/strict';
import { generateKeyPairSync, randomBytes, sign } from 'node:crypto';

// Test the issuer's decision for a signed API request. No external API is contacted.
export async function federation({ cluster, serve, host }) {
  const api = 'api.example.test';
  const id = () => randomBytes(16).toString('hex');
  const uuid = id(),
    password = id();
  const { publicKey, privateKey } = generateKeyPairSync('ed25519');
  const pubkey = Buffer.from(publicKey.export({ format: 'jwk' }).x, 'base64url').toString('hex');
  const app = await serve(async (req, res) => {
    if (req.url !== '/verify' || req.method !== 'POST') return res.end('Test origin');
    let body = '';
    for await (const chunk of req) body += chunk;
    const login = JSON.parse(body);
    const valid = login.origin === host && login.uuid === uuid && login.credentials === 'reader:' + password;
    res.setHeader('Content-Type', 'application/json');
    res.end(JSON.stringify(valid ? { authenticated: true, subject: 'user:42' } : { authenticated: false }));
  });

  function proof(method, target, path, body = '') {
    const ts = String(Date.now()),
      nonce = id();
    const message = [method, target, path, body, ts, nonce].join('\n');
    return {
      'X-QSCS-Client-Uuid': uuid,
      'X-QSCS-Ts': ts,
      'X-QSCS-Nonce': nonce,
      'X-QSCS-Sig': sign(null, Buffer.from(message), privateKey).toString('base64'),
    };
  }

  await cluster(
    {
      ORIGIN: app.url,
      QSCS_ALLOW_PRIVATE_BACKEND: 'true',
      QSCS_IDENTITY_GATE: 'true',
      QSCS_IDENTITY_AUTH_URL: app.url + '/verify',
      QSCS_FEDERATED_IDENTITY_AUDIENCES: JSON.stringify([api + ' Issuer=' + host + ' Paths=/api/']),
    },
    async ({ nodes, request, waitFor }) => {
      const [issuer, edge, peer] = nodes;
      async function binding(node, path = '/api/private') {
        const headers = {
          ...proof('GET', api, path),
          'X-QSCS-Federation-Host': api,
          'X-QSCS-Federation-Method': 'GET',
          'X-QSCS-Federation-Uri': path,
        };
        const reply = await request(node, '/api/identity/federated-binding?audience=' + api, { headers });
        assert.equal(reply.status, 200);
        return JSON.parse(reply.body);
      }
      async function check(node, blocked) {
        const expected = blocked ? [] : [{ origin: 'https://' + api, paths: ['/api/'] }];
        await waitFor('federation discovery on ' + node.port, async () => {
          const reply = await request(node, '/auth/federation');
          if (reply.status !== 200) return false;
          const policy = JSON.parse(reply.body);
          if (policy.recipients.length !== expected.length) return false;
          assert.deepEqual(policy, { managed: true, recipients: expected });
          return true;
        });
        const result = await binding(node);
        assert.equal(result.authenticated, !blocked);
        if (!blocked) {
          assert.equal(result.subject, 'user:42');
          assert.equal(result.authenticator_verified, false);
        }
      }

      const body = JSON.stringify({ username: 'reader', password, client_uuid: uuid, pubkey });
      const headers = { ...proof('POST', host, '/auth/login', body), 'Content-Type': 'application/json' };
      const login = await request(issuer, '/auth/login', { method: 'POST', headers, body });
      assert(login.status === 200 && JSON.parse(login.body).ok === true, 'Subject-only login failed');
      await check(issuer, false);
      assert.equal((await binding(issuer, '/other')).authenticated, false);
      for (const node of [edge, peer]) {
        await waitFor('session replication', async () => (await binding(node)).authenticated);
        await check(node, false);
      }

      assert.equal(JSON.parse(issuer.cli(['federation', 'revoke', host, api])).blocked, true);
      for (const node of nodes) await check(node, true);
      // Stop all replicas so no running peer can repopulate a lost hold.
      await Promise.all(nodes.map((node) => node.stop()));
      for (const node of nodes) node.start();
      await waitFor('restarted federation cluster', () => nodes.every((node) => node.status()?.peer_count === 3));
      await check(issuer, true);
      await check(peer, true);
      assert.equal(JSON.parse(issuer.cli(['federation', 'unblock', host, api])).blocked, false);
      for (const node of nodes) await check(node, false);
      console.log(
        'PASS subject-only login, scoped issuer binding without 2FA, persistent federation hold and release'
      );
    }
  );
}
