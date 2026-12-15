// time.js: slot and date helpers behind doctor schedules and booking.
const { test, describe } = require('node:test');
const assert = require('node:assert/strict');
const t = require('../src/time');

describe('time', () => {
  test('toMinutes / fromMinutes round-trip', () => {
    assert.equal(t.toMinutes('09:30'), 570);
    assert.equal(t.toMinutes('09:30:00'), 570);
    assert.equal(t.fromMinutes(570), '09:30:00');
    assert.equal(t.fromMinutes(0), '00:00:00');
  });

  test('daySlots: every start time that fits the working day', () => {
    const doctor = { work_start: '09:00:00', work_end: '11:00:00', slot_minutes: 30 };
    assert.deepEqual(t.daySlots(doctor), ['09:00:00', '09:30:00', '10:00:00', '10:30:00']);
  });

  test('daySlots: a slot that would run past the end is not offered', () => {
    const doctor = { work_start: '09:00:00', work_end: '10:10:00', slot_minutes: 20 };
    assert.deepEqual(t.daySlots(doctor), ['09:00:00', '09:20:00', '09:40:00']);
  });

  test('daySlots: no room for one slot -> no slots', () => {
    assert.deepEqual(t.daySlots({ work_start: '09:00', work_end: '09:10', slot_minutes: 15 }), []);
  });

  test('isValidDate accepts YYYY-MM-DD only', () => {
    assert.equal(t.isValidDate('2026-12-17'), true);
    assert.equal(t.isValidDate('2026-13-01'), false);
    assert.equal(t.isValidDate('17-12-2026'), false);
    assert.equal(t.isValidDate('2026-12-17T09:00'), false);
    assert.equal(t.isValidDate(''), false);
  });

  test('isValidTime / normaliseTime', () => {
    assert.equal(t.isValidTime('09:30'), true);
    assert.equal(t.isValidTime('09:30:00'), true);
    assert.equal(t.isValidTime('9:30'), false);
    assert.equal(t.isValidTime(undefined), false);
    assert.equal(t.normaliseTime('09:30'), '09:30:00');
    assert.equal(t.normaliseTime('09:30:00'), '09:30:00');
  });

  test('localDate / localDateTime use the local wall clock', () => {
    const d = new Date(2026, 11, 5, 8, 4, 3); // 5 Dec 2026 08:04:03 local
    assert.equal(t.localDate(d), '2026-12-05');
    assert.equal(t.localDateTime(d), '2026-12-05 08:04:03');
  });
});
