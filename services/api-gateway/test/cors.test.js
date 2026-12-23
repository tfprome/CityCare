// CORS (#661121): no other website may call the API from a browser unless CORS_ORIGIN lists it.
const { test } = require('node:test');
const assert = require('node:assert/strict');
const cors = require('cors');
const { serve } = require('./helpers');
const { corsOptions } = require('../src/lib/cors');

async function withCors(value, fn) {
  const app = await serve((a) => {
    a.use(cors(corsOptions(value)));
    a.get('/api/x', (req, res) => res.json({ ok: true }));
  });
  try { await fn(app); } finally { await app.close(); }
}

for (const value of [undefined, '', ' , ']) {
  test(`CORS_ORIGIN ${JSON.stringify(value)}: another site gets no CORS headers`, () =>
    withCors(value, async ({ base, get }) => {
      const res = await get('/api/x', { Origin: 'https://evil.example' });
      assert.equal(res.status, 200); // same-origin callers are not affected
      assert.equal(res.headers.get('access-control-allow-origin'), null);
      assert.equal(res.headers.get('access-control-allow-credentials'), null);
      const pre = await fetch(`${base}/api/x`, {
        method: 'OPTIONS',
        headers: { Origin: 'https://evil.example', 'Access-Control-Request-Method': 'POST' },
      });
      assert.equal(pre.headers.get('access-control-allow-origin'), null);
    }));
}

test('CORS_ORIGIN with a list: only those sites are allowed', () =>
  withCors('https://a.example, https://b.example', async ({ get }) => {
    const ok = await get('/api/x', { Origin: 'https://b.example' });
    assert.equal(ok.headers.get('access-control-allow-origin'), 'https://b.example');
    assert.equal(ok.headers.get('access-control-allow-credentials'), 'true');
    const other = await get('/api/x', { Origin: 'https://evil.example' });
    assert.equal(other.headers.get('access-control-allow-origin'), null);
  }));

test('CORS_ORIGIN "*" is refused at start', () => {
  assert.throws(() => corsOptions('*'), /exact origins/);
  assert.throws(() => corsOptions('https://a.example,*'), /exact origins/);
});
