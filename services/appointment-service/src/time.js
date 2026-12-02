// Small date/time helpers. All clinic times are local wall-clock (container TZ).
const pad = (n) => String(n).padStart(2, '0');

const toMinutes = (t) => {
  const [h, m] = t.split(':').map(Number);
  return h * 60 + m;
};
const fromMinutes = (m) => `${pad(Math.floor(m / 60))}:${pad(m % 60)}:00`;
const localDate = (d = new Date()) => `${d.getFullYear()}-${pad(d.getMonth() + 1)}-${pad(d.getDate())}`;
const localDateTime = (d = new Date()) => `${localDate(d)} ${pad(d.getHours())}:${pad(d.getMinutes())}:${pad(d.getSeconds())}`;
const nowMinutes = () => {
  const d = new Date();
  return d.getHours() * 60 + d.getMinutes();
};
const isValidDate = (s) => /^\d{4}-\d{2}-\d{2}$/.test(s) && !Number.isNaN(Date.parse(s));
const normaliseTime = (t) => (/^\d{2}:\d{2}$/.test(t) ? `${t}:00` : t);
const isValidTime = (t) => /^\d{2}:\d{2}(:\d{2})?$/.test(t || '');

// All slot start times for a doctor's working day.
function daySlots(doctor) {
  const slots = [];
  const start = toMinutes(doctor.work_start);
  const end = toMinutes(doctor.work_end);
  for (let m = start; m + doctor.slot_minutes <= end; m += doctor.slot_minutes) slots.push(fromMinutes(m));
  return slots;
}

module.exports = { toMinutes, fromMinutes, localDate, localDateTime, nowMinutes, isValidDate, isValidTime, normaliseTime, daySlots };
