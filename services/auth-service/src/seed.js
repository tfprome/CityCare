// First-run data so the system is usable straight away.
const bcrypt = require('bcryptjs');
const User = require('./models/User');
const events = require('./lib/events');
const { log } = require('./lib/logger');

const DOCTORS = [
  { name: 'Dr. Ayesha Rahman', email: 'ayesha@hcm.local', specialty: 'Cardiology', fee: 1500, bio: 'Interventional cardiologist, 12 years of practice.' },
  { name: 'Dr. Imran Hossain', email: 'imran@hcm.local', specialty: 'Pediatrics', fee: 1000, bio: 'Child health and immunisation specialist.' },
  { name: 'Dr. Nadia Karim', email: 'nadia@hcm.local', specialty: 'Dermatology', fee: 1200, bio: 'Skin, hair and allergy clinic.', workStart: '10:00', workEnd: '16:00' },
  { name: 'Dr. Farhan Ahmed', email: 'farhan@hcm.local', specialty: 'General Medicine', fee: 800, bio: 'Family physician.', slotMinutes: 20 },
];

async function seed() {
  if (await User.exists({})) return;
  log.info('[seed] creating default accounts');
  const hash = (p) => bcrypt.hash(p, 10);

  await User.create({ name: 'System Admin', email: 'admin@hcm.local', role: 'admin', passwordHash: await hash('admin123') });
  await User.create({ name: 'Front Desk', email: 'reception@hcm.local', role: 'receptionist', passwordHash: await hash('reception123') });
  for (const d of DOCTORS) {
    const { name, email, ...profile } = d;
    const user = await User.create({ name, email, role: 'doctor', passwordHash: await hash('doctor123'), doctorProfile: profile });
    // Same event as an admin-created doctor, so appointment-service adds them to its directory.
    events.publish('user.registered', { userId: user._id.toString(), ...user.toPublic() });
  }
  log.info('[seed] done (admin@hcm.local / admin123, doctors use doctor123)');
}

module.exports = seed;
