// totals.js: invoice amounts (what the patient is charged).
const { test, describe } = require('node:test');
const assert = require('node:assert/strict');
const { round, computeTotals, invoiceNumber } = require('../src/totals');

describe('totals', () => {
  test('consultation + service charge with 5 % tax', () => {
    const items = [{ quantity: 1, unitPrice: 1500 }, { quantity: 1, unitPrice: 100 }];
    assert.deepEqual(computeTotals(items, 0.05), { subtotal: 1600, tax: 80, total: 1680 });
  });

  test('quantity counts', () => {
    assert.deepEqual(computeTotals([{ quantity: 3, unitPrice: 250 }], 0), { subtotal: 750, tax: 0, total: 750 });
  });

  test('rounds to 2 decimals at each step', () => {
    // 0.1 + 0.2 is 0.30000000000000004 in floating point.
    const t = computeTotals([{ quantity: 1, unitPrice: 0.1 }, { quantity: 1, unitPrice: 0.2 }], 0.075);
    assert.deepEqual(t, { subtotal: 0.3, tax: 0.02, total: 0.32 });
    assert.equal(round(1.236), 1.24);
    assert.equal(round(1.234), 1.23);
  });

  test('no items -> all zero', () => {
    assert.deepEqual(computeTotals([], 0.05), { subtotal: 0, tax: 0, total: 0 });
  });

  test('invoiceNumber: year and 6-digit appointment id', () => {
    assert.equal(invoiceNumber(42, 2026), 'INV-2026-000042');
    assert.equal(invoiceNumber(1234567, 2026), 'INV-2026-1234567');
  });
});
