// Called directly by appointment-service (lookup + appending visit records).
const router = require('express').Router();
const Patient = require('../models/Patient');
const { internalOnly } = require('../lib/auth');
const { asyncHandler, httpError } = require('../lib/http');

router.use(internalOnly);

router.get(
  '/patients/by-user/:userId',
  asyncHandler(async (req, res) => {
    const patient = await Patient.findOne({ userId: req.params.userId }, { records: 0 });
    if (!patient) throw httpError(404, 'Patient not found');
    res.json(patient);
  })
);

router.post(
  '/patients/by-user/:userId/records',
  asyncHandler(async (req, res) => {
    const { appointmentId } = req.body || {};
    const patient = await Patient.findOne({ userId: req.params.userId });
    if (!patient) throw httpError(404, 'Patient not found');
    // Idempotent per appointment so retries don't duplicate history.
    const existing = appointmentId && patient.records.find((r) => r.appointmentId === appointmentId);
    if (existing) return res.json(existing);
    patient.records.push(req.body);
    await patient.save();
    res.status(201).json(patient.records[patient.records.length - 1]);
  })
);

module.exports = router;
