// The gateway: routing table, path rewrite, aggregated health, and what it must never expose.
process.env.LOG_LEVEL = 'error'; // keep the access lines out of the test output
// The five services are replaced by tiny fake HTTP servers on random local ports.
const { test, describe, before, after } = require('node:test');
const assert = require('node:assert/strict');
const http = require('node:http');
const { register } = require('../src/lib/metrics');

const NAMES = ['auth', 'patient', 'appointment', 'billing', 'notification'];
const fakes = {};   // name -> { server, hits: [url], requestIds: [x-request-id], healthy }

function startFake(name) {
  const fake = { hits: [], requestIds: [], healthy: true };
  fake.server = http.createServer((req, res) => {
    fake.hits.push(req.url);
    fake.requestIds.push(req.headers['x-request-id']);
    res.setHeader('content-type', 'application/json');
    if (req.url === '/health') {
      res.statusCode = fake.healthy ? 200 : 503;
      return res.end(JSON.stringify({ status: fake.healthy ? 'ok' : 'degraded', checks: { db: fake.healthy ? 'up' : 'down' } }));
    }
    res.end(JSON.stringify({ service: name, url: req.url }));
  });
  return new Promise((resolve) => fake.server.listen(0, '127.0.0.1', () => { fakes[name] = fake; resolve(); }));
}

describe('api-gateway', () => {
  let gw;
  let base;
  before(async () => {
    await Promise.all(NAMES.map(startFake));
    for (const n of NAMES) {
      process.env[`${n.toUpperCase()}_SERVICE_URL`] = `http://127.0.0.1:${fakes[n].server.address().port}`;
    }
    const { app } = require('../src/index'); // reads the URLs above at load time
    gw = await new Promise((resolve) => { const s = app.listen(0, '127.0.0.1', () => resolve(s)); });
    base = `http://127.0.0.1:${gw.address().port}`;
  });
  after(async () => {
    await new Promise((r) => gw.close(r));
    await Promise.all(Object.values(fakes).map((f) => new Promise((r) => f.server.close(r))));
  });

  test('/live and /health answer 200', async () => {
    assert.equal((await fetch(`${base}/live`)).status, 200);
    const res = await fetch(`${base}/health`);
    assert.equal(res.status, 200);
    assert.equal((await res.json()).status, 'ok');
  });

  const routes = [
    ['/api/auth/login', 'auth', '/auth/login'],
    ['/api/users', 'auth', '/users'],
    ['/api/patients/me', 'patient', '/patients/me'],
    ['/api/doctors', 'appointment', '/doctors'],
    ['/api/appointments/mine', 'appointment', '/appointments/mine'],
    ['/api/invoices/summary', 'billing', '/invoices/summary'],
    ['/api/notifications/unread-count', 'notification', '/notifications/unread-count'],
  ];
  for (const [path, service, upstream] of routes) {
    test(`${path} -> ${service}-service ${upstream}`, async () => {
      const res = await fetch(base + path);
      assert.equal(res.status, 200);
      assert.deepEqual(await res.json(), { service, url: upstream });
    });
  }

  test('unknown /api path -> 404 JSON, no service called', async () => {
    const before = NAMES.reduce((n, s) => n + fakes[s].hits.length, 0);
    const res = await fetch(`${base}/api/nope`);
    assert.equal(res.status, 404);
    assert.deepEqual(await res.json(), { error: 'Route not found' });
    assert.equal(NAMES.reduce((n, s) => n + fakes[s].hits.length, 0), before);
  });

  test('internal endpoints are never reachable through the gateway', async () => {
    for (const path of ['/api/internal/users', '/internal/users', '/api/auth/../internal/users']) {
      const res = await fetch(base + path);
      assert.equal(res.status, 404, path);
    }
    for (const n of NAMES) {
      assert.ok(!fakes[n].hits.some((u) => u.startsWith('/internal')), `${n} got an /internal request`);
    }
  });

  test('request id: made at the gateway when missing, passed to the service, returned to the caller', async () => {
    const res = await fetch(`${base}/api/patients/me`);
    const id = res.headers.get('x-request-id');
    assert.match(id, /^[0-9a-f-]{36}$/);
    assert.equal(fakes.patient.requestIds.at(-1), id);
  });

  test('request id: the one from nginx is kept end to end', async () => {
    const res = await fetch(`${base}/api/invoices/summary`, { headers: { 'x-request-id': 'nginx-42' } });
    assert.equal(res.headers.get('x-request-id'), 'nginx-42');
    assert.equal(fakes.billing.requestIds.at(-1), 'nginx-42');
  });

  test('/metrics: proxied requests are labelled by route prefix, not by URL', async () => {
    await (await fetch(`${base}/api/appointments/123`)).text();
    await (await fetch(`${base}/api/appointments/mine`)).text();
    // The counter goes up on the server's 'finish' event, which for a proxied response can come
    // just after the client has read the body: wait up to 1 s for it.
    let routes = new Set();
    for (let i = 0; i < 20 && !routes.has('/api/appointments'); i++) {
      const metric = (await register.getMetricsAsJSON()).find((m) => m.name === 'http_requests_total');
      routes = new Set((metric?.values || []).map((v) => v.labels.route));
      if (!routes.has('/api/appointments')) await new Promise((r) => setTimeout(r, 50));
    }
    assert.ok(routes.has('/api/appointments'), [...routes].join(', '));
    assert.ok(![...routes].some((r) => r.includes('123')), [...routes].join(', '));
    const text = await (await fetch(`${base}/metrics`)).text();
    const line = text.split('\n').find((l) => l.startsWith('http_requests_total{') && l.includes('route="/api/appointments"'));
    assert.ok(line, 'no http_requests_total series for /api/appointments');
    assert.match(line, /service="api-gateway"/);
  });

  test('/api/health: every service up -> 200 ok', async () => {
    const res = await fetch(`${base}/api/health`);
    assert.equal(res.status, 200);
    const body = await res.json();
    assert.equal(body.status, 'ok');
    assert.deepEqual(Object.keys(body.services).sort(), [...NAMES].sort());
  });

  test('/api/health: one service degraded, one unreachable -> 503 naming both', async () => {
    fakes.billing.healthy = false;
    const port = fakes.notification.server.address().port;
    await new Promise((r) => fakes.notification.server.close(r));
    try {
      const res = await fetch(`${base}/api/health`);
      assert.equal(res.status, 503);
      const body = await res.json();
      assert.equal(body.status, 'degraded');
      assert.equal(body.services.billing.status, 'degraded');
      assert.deepEqual(body.services.billing.checks, { db: 'down' });
      assert.equal(body.services.notification.status, 'down');
      assert.equal(body.services.auth.status, 'up');
    } finally {
      fakes.billing.healthy = true;
      await new Promise((r) => fakes.notification.server.listen(port, '127.0.0.1', r));
    }
  });
});
