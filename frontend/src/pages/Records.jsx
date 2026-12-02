import { useEffect, useState } from 'react';
import { api, fmtDate } from '../api';
import { Empty, ErrorBox, Spinner, useFetch } from '../components/ui';

const BLOOD = ['', 'A+', 'A-', 'B+', 'B-', 'AB+', 'AB-', 'O+', 'O-'];

export function RecordTimeline({ records }) {
  if (!records?.length) return <Empty>No visits recorded yet.</Empty>;
  return (
    <ol className="timeline">
      {[...records]
        .sort((a, b) => new Date(b.date) - new Date(a.date))
        .map((r) => (
          <li key={r._id}>
            <div className="timeline-date">{fmtDate(r.date)}</div>
            <div className="card timeline-card">
              <div className="strong">{r.diagnosis}</div>
              <div className="muted small">
                {r.doctorName} · {r.specialty}
              </div>
              {r.prescription && (
                <div className="rx">
                  <span className="rx-label">Rx</span>
                  <span className="pre">{r.prescription}</span>
                </div>
              )}
              {r.notes && <p className="small">{r.notes}</p>}
            </div>
          </li>
        ))}
    </ol>
  );
}

export default function Records() {
  const profile = useFetch(() => api('/patients/me'));
  const [form, setForm] = useState(null);
  const [msg, setMsg] = useState('');
  const [error, setError] = useState('');

  useEffect(() => {
    if (profile.data) {
      const p = profile.data;
      setForm({
        name: p.name || '',
        phone: p.phone || '',
        dateOfBirth: p.dateOfBirth ? p.dateOfBirth.slice(0, 10) : '',
        gender: p.gender || '',
        bloodGroup: p.bloodGroup || '',
        address: p.address || '',
        allergies: (p.allergies || []).join(', '),
        chronicConditions: (p.chronicConditions || []).join(', '),
        ecName: p.emergencyContact?.name || '',
        ecRelation: p.emergencyContact?.relation || '',
        ecPhone: p.emergencyContact?.phone || '',
      });
    }
  }, [profile.data]);

  if (profile.loading || !form) return profile.error ? <ErrorBox error={profile.error} /> : <Spinner />;
  const set = (k) => (e) => setForm({ ...form, [k]: e.target.value });
  const list = (s) => s.split(',').map((x) => x.trim()).filter(Boolean);

  const save = async (e) => {
    e.preventDefault();
    setError('');
    setMsg('');
    try {
      const updated = await api('/patients/me', {
        method: 'PUT',
        body: {
          name: form.name,
          phone: form.phone,
          dateOfBirth: form.dateOfBirth,
          gender: form.gender,
          bloodGroup: form.bloodGroup,
          address: form.address,
          allergies: list(form.allergies),
          chronicConditions: list(form.chronicConditions),
          emergencyContact: { name: form.ecName, relation: form.ecRelation, phone: form.ecPhone },
        },
      });
      profile.setData(updated);
      setMsg('Profile saved.');
    } catch (err) {
      setError(err.message);
    }
  };

  const p = profile.data;
  return (
    <>
      <div className="page-head">
        <div>
          <h1>Medical records</h1>
          <p className="muted">
            Medical record number <strong>{p.mrn}</strong>
          </p>
        </div>
      </div>
      <div className="grid-2 gap align-start">
        <form className="card" onSubmit={save}>
          <h2>Personal & medical details</h2>
          {msg && <div className="alert alert-success">{msg}</div>}
          <ErrorBox error={error} />
          <label>
            Full name
            <input value={form.name} onChange={set('name')} />
          </label>
          <div className="grid-2">
            <label>
              Phone
              <input value={form.phone} onChange={set('phone')} />
            </label>
            <label>
              Date of birth
              <input type="date" value={form.dateOfBirth} onChange={set('dateOfBirth')} />
            </label>
            <label>
              Gender
              <select value={form.gender} onChange={set('gender')}>
                <option value="">—</option>
                <option value="female">Female</option>
                <option value="male">Male</option>
                <option value="other">Other</option>
              </select>
            </label>
            <label>
              Blood group
              <select value={form.bloodGroup} onChange={set('bloodGroup')}>
                {BLOOD.map((b) => (
                  <option key={b} value={b}>
                    {b || '—'}
                  </option>
                ))}
              </select>
            </label>
          </div>
          <label>
            Address
            <input value={form.address} onChange={set('address')} />
          </label>
          <label>
            Allergies <span className="muted small">(comma separated)</span>
            <input value={form.allergies} onChange={set('allergies')} placeholder="Penicillin, peanuts" />
          </label>
          <label>
            Chronic conditions <span className="muted small">(comma separated)</span>
            <input value={form.chronicConditions} onChange={set('chronicConditions')} placeholder="Diabetes, asthma" />
          </label>
          <h3>Emergency contact</h3>
          <div className="grid-3">
            <label>
              Name
              <input value={form.ecName} onChange={set('ecName')} />
            </label>
            <label>
              Relation
              <input value={form.ecRelation} onChange={set('ecRelation')} />
            </label>
            <label>
              Phone
              <input value={form.ecPhone} onChange={set('ecPhone')} />
            </label>
          </div>
          <button className="btn btn-primary">Save profile</button>
        </form>
        <div>
          <h2>Visit history</h2>
          <RecordTimeline records={p.records} />
        </div>
      </div>
    </>
  );
}
