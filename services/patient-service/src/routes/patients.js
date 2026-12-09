const router = require('express').Router();
const Patient = require('../models/Patient');
const { authenticate, authorize } = require('../lib/auth');
const { asyncHandler, httpError } = require('../lib/http');

const EDITABLE = ['name', 'phone', 'dateOfBirth', 'gender', 'bloodGroup', 'address', 'allergies', 'chronicConditions', 'emergencyContact'];
const pick = (obj) => Object.fromEntries(EDITABLE.filter((k) => obj[k] !== undefined).map((k) => [k, obj[k] === '' ? null : obj[k]]));

router.use(authenticate);

// The logged-in patient's own profile. Created lazily if the registration event hasn't landed yet.
router.get(
  '/me',
  authorize('patient'),
  asyncHandler(async (req, res) => {
    let patient = await Patient.findOne({ userId: req.user.id });
    if (!patient) patient = await Patient.create({ userId: req.user.id, name: req.user.name, email: req.user.email });
    res.json(patient);
  })
);

router.put(
  '/me',
  authorize('patient'),
  asyncHandler(async (req, res) => {
    const patient = await Patient.findOneAndUpdate({ userId: req.user.id }, { $set: pick(req.body || {}) }, { returnDocument: 'after', runValidators: true });
    if (!patient) throw httpError(404, 'Profile not found');
    res.json(patient);
  })
);

// Staff search.
router.get(
  '/',
  authorize('admin', 'doctor', 'receptionist'),
  asyncHandler(async (req, res) => {
    const q = (req.query.q || '').trim();
    const filter = q
      ? { $or: ['name', 'email', 'mrn', 'phone'].map((f) => ({ [f]: { $regex: q.replace(/[.*+?^${}()|[\]\\]/g, '\\$&'), $options: 'i' } })) }
      : {};
    const patients = await Patient.find(filter, { records: 0 }).sort({ createdAt: -1 }).limit(100);
    res.json(patients);
  })
);

router.get(
  '/:id',
  authorize('admin', 'doctor', 'receptionist'),
  asyncHandler(async (req, res) => {
    const patient = await Patient.findById(req.params.id).catch(() => null);
    if (!patient) throw httpError(404, 'Patient not found');
    // Receptionists manage logistics, not clinical history.
    if (req.user.role === 'receptionist') {
      const { records, ...rest } = patient.toObject();
      return res.json({ ...rest, records: [] });
    }
    res.json(patient);
  })
);

module.exports = router;
