import { useEffect, useState } from 'react';
import { api, fmtDate } from '../api';
import { useAuth } from '../auth';
import { Badge, Empty, ErrorBox, Modal, Spinner, useFetch } from '../components/ui';
import { RecordTimeline } from './Records';

const age = (dob) => (dob ? Math.floor((Date.now() - new Date(dob)) / (365.25 * 864e5)) : null);

function PatientModal({ id, onClose }) {
  const { user } = useAuth();
  const patient = useFetch(() => api(`/patients/${id}`), [id]);
  const [appts, setAppts] = useState(null);
  useEffect(() => {
    if (patient.data && user.role !== 'doctor') {
      api(`/appointments?patientUserId=${patient.data.userId}`).then(setAppts).catch(() => setAppts([]));
    }
  }, [patient.data, user.role]);

  const p = patient.data;
  return (
    <Modal title={p ? p.name : 'Patient'} onClose={onClose} wide>
      <ErrorBox error={patient.error} />
      {!p ? (
        <Spinner />
      ) : (
        <>
          <div className="profile-strip">
            <div>
              <span className="muted small">MRN</span>
              <div className="strong">{p.mrn}</div>
            </div>
            <div>
              <span className="muted small">Age / Gender</span>
              <div>
                {age(p.dateOfBirth) ?? '—'} / {p.gender || '—'}
              </div>
            </div>
            <div>
              <span className="muted small">Blood group</span>
              <div>{p.bloodGroup || '—'}</div>
            </div>
            <div>
              <span className="muted small">Contact</span>
              <div>{p.phone || p.email}</div>
            </div>
          </div>
          {(p.allergies?.length > 0 || p.chronicConditions?.length > 0) && (
            <div className="alert alert-warn">
              {p.allergies?.length > 0 && (
                <div>
                  <strong>Allergies:</strong> {p.allergies.join(', ')}
                </div>
              )}
              {p.chronicConditions?.length > 0 && (
                <div>
                  <strong>Conditions:</strong> {p.chronicConditions.join(', ')}
                </div>
              )}
            </div>
          )}
          {user.role !== 'receptionist' && (
            <>
              <h3>Visit history</h3>
              <RecordTimeline records={p.records} />
            </>
          )}
          {appts && (
            <>
              <h3>Appointments</h3>
              {!appts.length ? (
                <Empty>None.</Empty>
              ) : (
                <ul className="list">
                  {appts.map((a) => (
                    <li className="list-row" key={a.id}>
                      <div className="grow">
                        {fmtDate(a.date)} {a.startTime} · {a.doctor.name}
                      </div>
                      <Badge status={a.status} />
                    </li>
                  ))}
                </ul>
              )}
            </>
          )}
        </>
      )}
    </Modal>
  );
}

export default function Patients() {
  const [q, setQ] = useState('');
  const [term, setTerm] = useState('');
  const [open, setOpen] = useState(null);
  useEffect(() => {
    const id = setTimeout(() => setTerm(q), 300);
    return () => clearTimeout(id);
  }, [q]);
  const list = useFetch(() => api(`/patients?q=${encodeURIComponent(term)}`), [term]);

  return (
    <>
      <div className="page-head">
        <div>
          <h1>Patients</h1>
          <p className="muted">Registered patients and their medical files.</p>
        </div>
        <input className="search" placeholder="Search name, email, MRN, phone" value={q} onChange={(e) => setQ(e.target.value)} />
      </div>
      <ErrorBox error={list.error} />
      <div className="card no-pad">
        {list.loading ? (
          <Spinner />
        ) : !list.data?.length ? (
          <Empty>No patients found.</Empty>
        ) : (
          <div className="table-wrap">
            <table>
              <thead>
                <tr>
                  <th>Name</th>
                  <th>MRN</th>
                  <th>Age</th>
                  <th>Contact</th>
                  <th>Registered</th>
                  <th />
                </tr>
              </thead>
              <tbody>
                {list.data.map((p) => (
                  <tr key={p._id}>
                    <td className="strong">{p.name}</td>
                    <td className="mono">{p.mrn}</td>
                    <td>{age(p.dateOfBirth) ?? '—'}</td>
                    <td>
                      <div>{p.email}</div>
                      <div className="muted small">{p.phone}</div>
                    </td>
                    <td className="muted">{fmtDate(p.createdAt)}</td>
                    <td className="actions">
                      <button className="btn btn-ghost btn-sm" onClick={() => setOpen(p._id)}>
                        Open file
                      </button>
                    </td>
                  </tr>
                ))}
              </tbody>
            </table>
          </div>
        )}
      </div>
      {open && <PatientModal id={open} onClose={() => setOpen(null)} />}
    </>
  );
}
