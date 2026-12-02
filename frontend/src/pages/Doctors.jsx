import { useEffect, useState } from 'react';
import { useNavigate } from 'react-router-dom';
import { api, fmtDate, money, todayStr } from '../api';
import { useAuth } from '../auth';
import { Empty, ErrorBox, Modal, Spinner, useFetch } from '../components/ui';

function PatientPicker({ value, onChange }) {
  const [q, setQ] = useState('');
  const [results, setResults] = useState([]);
  useEffect(() => {
    const id = setTimeout(() => {
      api(`/patients?q=${encodeURIComponent(q)}`).then(setResults).catch(() => setResults([]));
    }, 250);
    return () => clearTimeout(id);
  }, [q]);
  return (
    <div className="picker">
      <input placeholder="Search patient by name, email, MRN or phone" value={q} onChange={(e) => setQ(e.target.value)} />
      <div className="picker-list">
        {results.slice(0, 6).map((p) => (
          <button type="button" key={p.userId} className={`picker-item ${value?.userId === p.userId ? 'selected' : ''}`} onClick={() => onChange(p)}>
            <strong>{p.name}</strong>
            <span className="muted small">
              {p.mrn} · {p.email}
            </span>
          </button>
        ))}
        {!results.length && <div className="muted small pad">No patients found.</div>}
      </div>
    </div>
  );
}

function BookingModal({ doctor, onClose }) {
  const { user } = useAuth();
  const navigate = useNavigate();
  const [date, setDate] = useState(todayStr());
  const [slots, setSlots] = useState(null);
  const [time, setTime] = useState('');
  const [reason, setReason] = useState('');
  const [patient, setPatient] = useState(null);
  const [error, setError] = useState('');
  const [busy, setBusy] = useState(false);
  const staff = user.role !== 'patient';

  useEffect(() => {
    setSlots(null);
    setTime('');
    api(`/doctors/${doctor.id}/slots?date=${date}`)
      .then((r) => setSlots(r.slots))
      .catch((e) => setError(e.message));
  }, [date, doctor.id]);

  const book = async () => {
    setBusy(true);
    setError('');
    try {
      await api('/appointments', {
        method: 'POST',
        body: { doctorId: doctor.id, date, startTime: time, reason, patientUserId: patient?.userId },
      });
      navigate('/appointments', { state: { flash: `Booked with ${doctor.name} on ${fmtDate(date)} at ${time}. A confirmation is on its way.` } });
    } catch (e) {
      setError(e.message);
      api(`/doctors/${doctor.id}/slots?date=${date}`).then((r) => setSlots(r.slots));
    } finally {
      setBusy(false);
    }
  };

  const free = slots?.filter((s) => s.available).length ?? 0;
  return (
    <Modal title={`Book with ${doctor.name}`} onClose={onClose} wide>
      <ErrorBox error={error} />
      <div className="muted small mb">
        {doctor.specialty} · {money(doctor.fee)} consultation · {doctor.slotMinutes}-minute slots
      </div>
      {staff && (
        <label>
          Patient
          <PatientPicker value={patient} onChange={setPatient} />
        </label>
      )}
      <label>
        Date
        <input type="date" min={todayStr()} value={date} onChange={(e) => setDate(e.target.value)} />
      </label>
      <div className="label">
        Available times {slots && <span className="muted small">({free} free)</span>}
      </div>
      {!slots ? (
        <Spinner />
      ) : (
        <div className="slots">
          {slots.map((s) => (
            <button
              type="button"
              key={s.time}
              disabled={!s.available}
              title={s.reason || ''}
              className={`slot ${time === s.time ? 'selected' : ''}`}
              onClick={() => setTime(s.time)}
            >
              {s.time}
            </button>
          ))}
          {!slots.length && <Empty>No working hours on this day.</Empty>}
        </div>
      )}
      <label>
        Reason for visit
        <input value={reason} onChange={(e) => setReason(e.target.value)} placeholder="e.g. chest pain, follow-up, vaccination" maxLength={255} />
      </label>
      <div className="modal-actions">
        <button className="btn btn-ghost" onClick={onClose}>
          Cancel
        </button>
        <button className="btn btn-primary" disabled={!time || busy || (staff && !patient)} onClick={book}>
          {busy ? 'Booking…' : time ? `Confirm ${time}` : 'Pick a time'}
        </button>
      </div>
    </Modal>
  );
}

function EditDoctorModal({ doctor, onClose, onSaved }) {
  const [form, setForm] = useState({ ...doctor });
  const [error, setError] = useState('');
  const set = (k) => (e) => setForm({ ...form, [k]: e.target.value });
  const save = async () => {
    try {
      await api(`/doctors/${doctor.id}`, { method: 'PUT', body: { ...form, fee: Number(form.fee), slotMinutes: Number(form.slotMinutes) } });
      onSaved();
    } catch (e) {
      setError(e.message);
    }
  };
  return (
    <Modal title={`Edit ${doctor.name}`} onClose={onClose}>
      <ErrorBox error={error} />
      <div className="grid-2">
        <label>
          Specialty
          <input value={form.specialty} onChange={set('specialty')} />
        </label>
        <label>
          Fee (BDT)
          <input type="number" min="0" value={form.fee} onChange={set('fee')} />
        </label>
        <label>
          Work starts
          <input type="time" value={form.workStart} onChange={set('workStart')} />
        </label>
        <label>
          Work ends
          <input type="time" value={form.workEnd} onChange={set('workEnd')} />
        </label>
      </div>
      <label>
        Slot length
        <select value={form.slotMinutes} onChange={set('slotMinutes')}>
          {[10, 15, 20, 30, 45, 60].map((m) => (
            <option key={m} value={m}>
              {m} minutes
            </option>
          ))}
        </select>
      </label>
      <label>
        Bio
        <textarea rows={3} value={form.bio || ''} onChange={set('bio')} />
      </label>
      <div className="modal-actions">
        <button className="btn btn-ghost" onClick={onClose}>
          Cancel
        </button>
        <button className="btn btn-primary" onClick={save}>
          Save
        </button>
      </div>
    </Modal>
  );
}

export default function Doctors() {
  const { user } = useAuth();
  const [specialty, setSpecialty] = useState('');
  const [q, setQ] = useState('');
  const [booking, setBooking] = useState(null);
  const [editing, setEditing] = useState(null);
  const specialties = useFetch(() => api('/doctors/specialties'));
  const doctors = useFetch(
    () => api(`/doctors?${new URLSearchParams({ ...(specialty && { specialty }), ...(q && { q }), ...(user.role === 'admin' && { all: 1 }) })}`),
    [specialty, q]
  );

  return (
    <>
      <div className="page-head">
        <div>
          <h1>{user.role === 'admin' ? 'Doctors' : 'Find a doctor'}</h1>
          <p className="muted">Choose a specialist and pick a free slot.</p>
        </div>
        <input className="search" placeholder="Search by name or specialty" value={q} onChange={(e) => setQ(e.target.value)} />
      </div>
      <div className="chips">
        <button className={`chip ${!specialty ? 'active' : ''}`} onClick={() => setSpecialty('')}>
          All
        </button>
        {(specialties.data || []).map((s) => (
          <button key={s.specialty} className={`chip ${specialty === s.specialty ? 'active' : ''}`} onClick={() => setSpecialty(s.specialty)}>
            {s.specialty} <span className="muted">({s.doctors})</span>
          </button>
        ))}
      </div>
      <ErrorBox error={doctors.error} />
      {doctors.loading ? (
        <Spinner />
      ) : !doctors.data?.length ? (
        <Empty>No doctors match.</Empty>
      ) : (
        <div className="doctor-grid">
          {doctors.data.map((d) => (
            <div className={`card doctor-card ${d.active ? '' : 'inactive'}`} key={d.id}>
              <div className="doctor-top">
                <div className="avatar avatar-lg">{d.name.replace('Dr. ', '')[0]}</div>
                <div>
                  <div className="strong">{d.name}</div>
                  <div className="specialty">{d.specialty}</div>
                </div>
              </div>
              <p className="muted small grow">{d.bio || 'No bio provided.'}</p>
              <div className="doctor-meta">
                <span>
                  🕘 {d.workStart}–{d.workEnd}
                </span>
                <span className="strong">{money(d.fee)}</span>
              </div>
              <div className="row gap-sm">
                {user.role !== 'doctor' && d.active && (
                  <button className="btn btn-primary grow" onClick={() => setBooking(d)}>
                    Book
                  </button>
                )}
                {user.role === 'admin' && (
                  <button className="btn btn-ghost" onClick={() => setEditing(d)}>
                    Edit
                  </button>
                )}
              </div>
              {!d.active && <div className="badge badge-cancelled">inactive</div>}
            </div>
          ))}
        </div>
      )}
      {booking && <BookingModal doctor={booking} onClose={() => setBooking(null)} />}
      {editing && (
        <EditDoctorModal
          doctor={editing}
          onClose={() => setEditing(null)}
          onSaved={() => {
            setEditing(null);
            doctors.reload();
          }}
        />
      )}
    </>
  );
}
