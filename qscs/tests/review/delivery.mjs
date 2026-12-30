import assert from 'node:assert/strict';

export async function delivery({ cluster, serve, host }) {
  const backend = 'backend.example.test';
  let forwarded;
  const app = await serve((req, res) => {
    if (req.url === '/test.css') {
      res
        .writeHead(200, {
          'Content-Type': 'text/css',
          Vary: 'Accept-Language',
          'Cache-Control': 'public, max-age=600',
        })
        .end('body{color:blue}');
      return;
    }
    if (req.url.startsWith('/redirect')) {
      forwarded = req.headers;
      if (req.url === '/redirect') res.setHeader('QSCS-Frontend', host);
      res
        .writeHead(302, {
          'Cache-Control': 'private, no-store',
          Location: app.url.replace('127.0.0.1', backend) + '/destination?test=1',
          'Set-Cookie': 'demo=1; Domain=' + backend + '; Secure; HttpOnly',
        })
        .end();
      return;
    }
    const lang = req.headers['accept-language'] || 'none';
    const who = req.headers.cookie ? 'personal' : 'anonymous';
    res
      .writeHead(200, {
        'Content-Type': 'text/html',
        Vary: 'Accept-Language, Accept-Encoding',
        'Set-Cookie': 'demo=1; HttpOnly',
        'Cache-Control': req.url === '/private' ? 'private, no-store' : 'no-store',
      })
      .end('<html><body><main>' + lang + ' ' + who + '</main></body></html>');
  });
  await cluster(
    {
      ORIGIN: app.url,
      UPSTREAM: backend,
      QSCS_ALLOW_PRIVATE_BACKEND: 'true',
      QSCS_DELTA_REGISTRY: 'force',
      QSCS_HEADLESS_COOKIES: 'anonymous',
      QSCS_VARIANT_LIMIT: '4',
      QSCS_TRUSTED_PROXY_HEADERS: 'https',
      QSCS_COOKIE_DOMAIN_MAPPING: 'on',
      QSCS_REDIRECT_MAPPING: 'on',
    },
    async ({ nodes: [issuer, edge], request, waitFor }) => {
      const page = (node, lang, cookie = false, path = '/page') =>
        request(node, path, {
          headers: { Accept: 'text/html', 'Accept-Language': lang, ...(cookie ? { Cookie: 'demo=1' } : {}) },
        });
      const redirect = (path) => request(issuer, path, { headers: { 'X-Forwarded-Host': 'unused.example.test' } });
      const original = await redirect('/redirect-without-consent');
      assert.equal(original.headers.location, app.url.replace('127.0.0.1', backend) + '/destination?test=1');
      assert.match(original.headers['set-cookie'][0], /Domain=backend\.example\.test/);
      const mapped = await redirect('/redirect');
      assert.equal(mapped.status, 302);
      assert.equal(mapped.headers.location, '/destination?test=1');
      assert.equal(mapped.headers['set-cookie'][0], 'demo=1; Secure; HttpOnly');
      assert.equal(forwarded['x-forwarded-host'], host);
      assert.equal(forwarded['x-forwarded-proto'], 'https');
      assert.equal(forwarded['x-forwarded-port'], '443');
      console.log('PASS cookie and redirect mapping with and without consent, trusted headers');

      for (const language of ['en', 'fr']) {
        const warm = await page(issuer, language);
        assert(warm.body.includes(language + ' anonymous'));
        assert(warm.headers['set-cookie']);
      }
      assert((await page(issuer, 'fr', true)).body.includes('fr personal'));
      assert.equal((await page(issuer, 'en', false, '/private')).status, 200);
      await waitFor('both language variants on peer', () => edge.received('/page') >= 2);
      const style = { Accept: 'text/css,*/*;q=0.1', 'Sec-Fetch-Dest': 'style', 'Accept-Language': 'en' };
      const css = await request(issuer, '/test.css', { headers: style });
      assert.equal(css.status, 200);
      assert.match(css.headers['cache-control'], /max-age=600/);
      assert(!css.headers['cache-control'].includes('no-store'));
      await waitFor('stylesheet on peer', () => edge.received('/test.css') >= 1);
      await app.close();
      await issuer.stop();
      const cached = await request(edge, '/test.css', { headers: { ...style, Cookie: 'demo=1' } });
      assert.equal(cached.status, 200);
      assert.equal(cached.body, css.body);
      assert.match(cached.headers['cache-control'], /no-store/);
      console.log('PASS browser cache policy for live CSS and degraded cookie sessions');
      for (const lang of ['en', 'fr']) {
        const offline = await page(edge, lang, true);
        assert.equal(offline.status, 200);
        assert(offline.body.includes(lang + ' anonymous') && !offline.body.includes('personal'));
        assert.equal(offline.headers['set-cookie'], undefined);
      }
      assert.equal((await page(edge, 'de', true)).status, 503);
      assert.equal((await page(edge, 'en', true, '/private')).status, 503);
      console.log(
        'PASS matching anonymous Vary copies on a thin node without issuer or origin, no private or unseen copy'
      );
    }
  );
}
