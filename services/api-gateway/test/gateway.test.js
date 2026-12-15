// The gateway: routing table, path rewrite, aggregated health, and what it must never expose.
// The five services are replaced by tiny fake HTTP servers on random local ports.
const { test, describe, before, after } = require('node:test');
const assert = require('node:assert/strict');
const http = require('node:http');

const NAMES = ['auth', 'patient', 'appointment', 'billing', 'notification'];
const fakes = {};   // name -> { server, hits: [url], healthy }

function startFake(name) {
  const fake = { hits: [], healthy: true };
  fake.server = http.createServer((req, res) => {
    fake.hits.push(req.url);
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
