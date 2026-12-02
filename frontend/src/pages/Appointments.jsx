import { useState } from 'react';
import { useLocation } from 'react-router-dom';
import { api, fmtDate, money } from '../api';
import { useAuth } from '../auth';
import { Badge, Empty, ErrorBox, Modal, Spinner, useFetch } from '../components/ui';

function CompleteModal({ appt, onClose, onDone }) {
  const [form, setForm] = useState({ diagnosis: '', prescription: '', notes: '' });
  const [error, setError] = useState('');
  const [busy, setBusy] = useState(false);
  const set = (k) => (e) => setForm({ ...form, [k]: e.target.value });
  const submit = async () => {
    setBusy(true);
    try {
      await api(`/appointments/${appt.id}/complete`, { method: 'PATCH', body: form });
      onDone('Visit completed. The record was saved to the patient file and billing will raise an invoice.');
    } catch (e) {
      setError(e.message);
      setBusy(false);
    }
  };
  return (
    <Modal title={`Complete visit · ${appt.patient.name}`} onClose={onClose} wide>
      <ErrorBox error={error} />
      <div className="muted small mb">
        {fmtDate(appt.date)} at {appt.startTime} · MRN {appt.patient.mrn || '—'} · Reason: {appt.reason || '—'}
      </div>
      <label>
        Diagnosis *
        <textarea rows={2} value={form.diagnosis} onChange={set('diagnosis')} />
      </label>
      <label>
        Prescription
        <textarea rows={3} value={form.prescription} onChange={set('prescription')} placeholder="Drug, dose, frequency, duration" />
      </label>
      <label>
        Clinical notes
        <textarea rows={2} value={form.notes} onChange={set('notes')} />
      </label>
      <div className="modal-actions">
        <button className="btn btn-ghost" onClick={onClose}>
          Cancel
        </button>
        <button className="btn btn-primary" disabled={!form.diagnosis || busy} onClick={submit}>
          {busy ? 'Saving…' : 'Complete visit'}
        </button>
      </div>
    </Modal>
  );
}

function CancelModal({ appt, onClose, onDone }) {
  const [reason, setReason] = useState('');
  const [error, setError] = useState('');
  const submit = async () => {
    try {
      await api(`/appointments/${appt.id}/cancel`, { method: 'PATCH', body: { reason } });
      onDone('Appointment cancelled.');
    } catch (e) {
      setError(e.message);
    }
  };
  return (
    <Modal title="Cancel appointment" onClose={onClose}>
      <ErrorBox error={error} />
      <p>
        Cancel the {appt.startTime} appointment on {fmtDate(appt.date)} with {appt.doctor.name}?
      </p>
      <label>
        Reason (optional)
        <input value={reason} onChange={(e) => setReason(e.target.value)} />
      </label>
      <div className="modal-actions">
        <button className="btn btn-ghost" onClick={onClose}>
          Keep it
        </button>
        <button className="btn btn-danger" onClick={submit}>
          Cancel appointment
        </button>
      </div>
    </Modal>
  );
}

function DetailModal({ appt, onClose }) {
  return (
    <Modal title={`Appointment #${appt.id}`} onClose={onClose}>
      <dl className="dl">
        <dt>Status</dt>
        <dd>
          <Badge status={appt.status} />
        </dd>
        <dt>When</dt>
        <dd>
          {fmtDate(appt.date)}, {appt.startTime}–{appt.endTime}
        </dd>
        <dt>Doctor</dt>
        <dd>
          {appt.doctor.name} ({appt.doctor.specialty})
        </dd>
        <dt>Patient</dt>
        <dd>
          {appt.patient.name} · {appt.patient.mrn}
        </dd>
        <dt>Fee</dt>
        <dd>{money(appt.doctor.fee)}</dd>
        <dt>Reason</dt>
        <dd>{appt.reason || '—'}</dd>
        {appt.diagnosis && (
          <>
            <dt>Diagnosis</dt>
            <dd>{appt.diagnosis}</dd>
            <dt>Prescription</dt>
            <dd className="pre">{appt.prescription || '—'}</dd>
            <dt>Notes</dt>
            <dd>{appt.notes || '—'}</dd>
          </>
        )}
        {appt.status === 'cancelled' && (
          <>
            <dt>Cancelled by</dt>
            <dd>
              {appt.cancelledBy} {appt.cancelReason && `— ${appt.cancelReason}`}
            </dd>
          </>
        )}
      </dl>
    </Modal>
  );
}

export default function Appointments() {
  const { user } = useAuth();
  const location = useLocation();
  const [scope, setScope] = useState('upcoming');
  const [status, setStatus] = useState('');
  const [date, setDate] = useState('');
  const [flash, setFlash] = useState(location.state?.flash || '');
  const [modal, setModal] = useState(null);

  const query = new URLSearchParams({ ...(scope === 'upcoming' && { scope }), ...(status && { status }), ...(date && { date }) });
  const list = useFetch(() => api(`/appointments?${query}`), [scope, status, date]);

  const done = (msg) => {
    setModal(null);
    setFlash(msg);
    list.reload();
  };

  const markNoShow = async (a) => {
    try {
      await api(`/appointments/${a.id}/no-show`, { method: 'PATCH' });
      done('Marked as no-show.');
    } catch (e) {
      setFlash(e.message);
    }
  };

  const isPatient = user.role === 'patient';
  return (
    <>
      <div className="page-head">
        <div>
          <h1>{user.role === 'doctor' ? 'My schedule' : isPatient ? 'My appointments' : 'Appointments'}</h1>
        </div>
        <div className="filters">
          <div className="tabs">
            <button className={scope === 'upcoming' ? 'active' : ''} onClick={() => setScope('upcoming')}>
              Upcoming
            </button>
            <button className={scope === 'all' ? 'active' : ''} onClick={() => setScope('all')}>
              All
            </button>
          </div>
          {scope === 'all' && (
            <select value={status} onChange={(e) => setStatus(e.target.value)}>
              <option value="">Any status</option>
              <option value="booked">Booked</option>
              <option value="completed">Completed</option>
              <option value="cancelled">Cancelled</option>
              <option value="no_show">No show</option>
            </select>
          )}
          <input type="date" value={date} onChange={(e) => setDate(e.target.value)} />
          {date && (
            <button className="btn btn-ghost btn-sm" onClick={() => setDate('')}>
              Clear
            </button>
          )}
        </div>
      </div>
      {flash && (
        <div className="alert alert-success" onClick={() => setFlash('')}>
          {flash}
        </div>
      )}
      <ErrorBox error={list.error} />
      <div className="card no-pad">
        {list.loading ? (
          <Spinner />
        ) : !list.data?.length ? (
          <Empty>No appointments found.</Empty>
        ) : (
          <div className="table-wrap">
            <table>
              <thead>
                <tr>
                  <th>Date & time</th>
                  {!isPatient && <th>Patient</th>}
                  {user.role !== 'doctor' && <th>Doctor</th>}
                  <th>Reason</th>
                  <th>Status</th>
                  <th />
                </tr>
              </thead>
              <tbody>
                {list.data.map((a) => (
                  <tr key={a.id}>
                    <td>
                      <div className="strong">{fmtDate(a.date)}</div>
                      <div className="muted small">
                        {a.startTime}–{a.endTime}
                      </div>
                    </td>
                    {!isPatient && (
                      <td>
                        <div>{a.patient.name}</div>
                        <div className="muted small">{a.patient.mrn}</div>
                      </td>
                    )}
                    {user.role !== 'doctor' && (
                      <td>
                        <div>{a.doctor.name}</div>
                        <div className="muted small">{a.doctor.specialty}</div>
                      </td>
                    )}
                    <td className="muted">{a.reason || '—'}</td>
                    <td>
                      <Badge status={a.status} />
                    </td>
                    <td className="actions">
                      <button className="btn btn-ghost btn-sm" onClick={() => setModal({ type: 'detail', appt: a })}>
                        View
                      </button>
                      {a.status === 'booked' && user.role === 'doctor' && (
                        <button className="btn btn-primary btn-sm" onClick={() => setModal({ type: 'complete', appt: a })}>
                          Complete
                        </button>
                      )}
                      {a.status === 'booked' && user.role !== 'patient' && (
                        <button className="btn btn-ghost btn-sm" onClick={() => markNoShow(a)}>
                          No-show
                        </button>
                      )}
                      {a.status === 'booked' && (
                        <button className="btn btn-danger-ghost btn-sm" onClick={() => setModal({ type: 'cancel', appt: a })}>
                          Cancel
                        </button>
                      )}
                    </td>
                  </tr>
                ))}
              </tbody>
            </table>
          </div>
        )}
      </div>
      {modal?.type === 'complete' && <CompleteModal appt={modal.appt} onClose={() => setModal(null)} onDone={done} />}
      {modal?.type === 'cancel' && <CancelModal appt={modal.appt} onClose={() => setModal(null)} onDone={done} />}
      {modal?.type === 'detail' && <DetailModal appt={modal.appt} onClose={() => setModal(null)} />}
    </>
  );
}
