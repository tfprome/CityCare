// lib/health.js: the /live and /health endpoints used by the Kubernetes probes and monitoring.
const { test, describe, after, mock } = require('node:test');
const assert = require('node:assert/strict');
const { log } = require('../src/lib/logger');

const { healthRoutes } = require('../src/lib/health');
const { serve } = require('./helpers');

describe('lib/health', () => {
  mock.method(log, 'error', () => {}); // failed checks are logged
  const servers = [];
  const start = async (checks) => {
    const s = await serve((app) => app.use(healthRoutes('test-service', checks)));
    servers.push(s);
    return s;
  };
  after(async () => { await Promise.all(servers.map((s) => s.close())); mock.restoreAll(); });

  test('/live answers 200 without running any check', async () => {
    let ran = false;
    const s = await start({ db: () => { ran = true; } });
    const res = await s.get('/live');
    assert.equal(res.status, 200);
    assert.deepEqual(await res.json(), { service: 'test-service', status: 'ok' });
    assert.equal(ran, false);
  });

  test('/health: every check up -> 200 ok', async () => {
    const s = await start({ db: async () => {}, queue: () => {} });
    const res = await s.get('/health');
    assert.equal(res.status, 200);
    assert.deepEqual(await res.json(), { service: 'test-service', status: 'ok', checks: { db: 'up', queue: 'up' } });
  });

  test('/health: one check throws -> 503 degraded, names it', async () => {
    const s = await start({ db: async () => {}, queue: () => { throw new Error('not connected'); } });
    const res = await s.get('/health');
    assert.equal(res.status, 503);
    const body = await res.json();
    assert.equal(body.status, 'degraded');
    assert.deepEqual(body.checks, { db: 'up', queue: 'down' });
  });

  test('/health: a check that hangs counts as down after the 2 s timeout', async () => {
    const s = await start({ db: () => new Promise(() => {}) });
    const t0 = Date.now();
    const res = await s.get('/health');
    assert.equal(res.status, 503);
    assert.deepEqual((await res.json()).checks, { db: 'down' });
    assert.ok(Date.now() - t0 < 3500, 'answered soon after the timeout');
  });
});
