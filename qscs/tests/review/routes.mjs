import assert from 'node:assert/strict';
import { randomUUID } from 'node:crypto';

// Both backends are disposable. Exercise the manual isolation acknowledgement
// only after closing the simulated primary, never against a real datastore.
export async function routing({ cluster, serve }) {
  const host = 'app.example.test';
  const checks = [];
  let primaryStatus = 204;
  const backend = (name) => (req, res) => {
    res.setHeader('Cache-Control', 'no-store');
    if (req.url === '/ready') {
      checks.push([name, req.method]);
      res.writeHead(name === 'primary' ? primaryStatus : 204).end();
    } else {
      res.end(name);
    }
  };
  const primary = await serve(backend('primary'));
  const alternate = await serve(backend('fallback'));
  const routes = [
    {
      origin: host,
      primary: '127.0.0.2',
      fallback: '127.0.0.3',
      healthcheck_uri: '/ready',
      expected_status: 204,
      fallback_backend: alternate.url,
    },
  ];
  await cluster(
    { ORIGIN: primary.url, QSCS_ALLOW_PRIVATE_BACKEND: 'true', QSCS_ORIGIN_ROUTES: JSON.stringify(routes) },
    async ({ nodes, request, waitFor }) => {
      const [issuer, first, second] = nodes;
      const lease = (node) => node.status()?.deployment.serving_leases?.[host];
      await waitFor('primary lease', () => lease(first)?.local_active, 90000);
      const fresh = () => request(issuer, '/check/' + randomUUID());
      await waitFor('primary via ingress', async () => (await fresh()).body === 'primary');
      assert(checks.some(([site, verb]) => site === 'primary' && verb === 'GET'));
      console.log('PASS /ready requires 204 on the designated primary');
      // A healthy TCP connection and HTTP 200 should still fail this custom check.
      primaryStatus = 200;
      const operation = await waitFor('standby fencing request', () => lease(second)?.pending_fence, 110000);
      await waitFor('both writers inactive', () => {
        const oldLease = lease(first),
          newLease = lease(second);
        return (
          oldLease &&
          newLease &&
          newLease.pending_fence === operation &&
          !newLease.local_active &&
          !oldLease.local_active
        );
      });
      assert((await fresh()).status >= 500, 'A fresh read reached a backend before isolation');
      await primary.close();
      second.cli(
        ['enrollment', 'origin.fence'],
        JSON.stringify({ origin: host, operation_id: operation, isolated: true }) + '\n'
      );
      await waitFor('alternate lease', () => lease(second)?.local_active);
      assert(checks.some(([site, verb]) => site === 'fallback' && verb === 'GET'));
      await waitFor('alternate via ingress', async () => (await fresh()).body === 'fallback');
      console.log('PASS standby waited for isolation and served the alternate backend');
    }
  );
}
