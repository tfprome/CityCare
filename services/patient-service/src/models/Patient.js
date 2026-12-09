const mongoose = require('mongoose');

const medicalRecordSchema = new mongoose.Schema(
  {
    appointmentId: Number,
    date: { type: Date, default: Date.now },
    doctorUserId: String,
    doctorName: String,
    specialty: String,
    diagnosis: String,
    prescription: String,
    notes: String,
  },
  { timestamps: true }
);

const patientSchema = new mongoose.Schema(
  {
    userId: { type: String, required: true, unique: true, index: true },
    mrn: { type: String, unique: true }, // medical record number
    name: { type: String, required: true },
    email: { type: String, required: true },
    phone: String,
    dateOfBirth: Date,
    gender: { type: String, enum: ['male', 'female', 'other', null] },
    bloodGroup: { type: String, enum: ['A+', 'A-', 'B+', 'B-', 'AB+', 'AB-', 'O+', 'O-', null] },
    address: String,
    allergies: [String],
    chronicConditions: [String],
    emergencyContact: { name: String, relation: String, phone: String },
    records: [medicalRecordSchema],
  },
  { timestamps: true }
);

const generateMrn = () =>
  'MRN-' + Date.now().toString(36).toUpperCase() + Math.random().toString(36).slice(2, 5).toUpperCase();

patientSchema.statics.generateMrn = generateMrn;
// Mongoose 9: pre hooks no longer get next(); a sync function just returns.
patientSchema.pre('save', function () {
  if (!this.mrn) this.mrn = generateMrn();
});

patientSchema.index({ name: 'text', email: 'text', mrn: 'text' });

module.exports = mongoose.model('Patient', patientSchema);
