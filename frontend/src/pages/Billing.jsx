import { useState } from 'react';
import { api, fmtDate, fmtDateTime, money } from '../api';
import { useAuth } from '../auth';
import { Badge, Empty, ErrorBox, Modal, Spinner, StatCard, useFetch } from '../components/ui';

function InvoiceModal({ id, onClose, onPaid }) {
  const { user } = useAuth();
  const inv = useFetch(() => api(`/invoices/${id}`), [id]);
  const [method, setMethod] = useState(user.role === 'patient' ? 'card' : 'cash');
  const [card, setCard] = useState('');
  const [error, setError] = useState('');
  const [busy, setBusy] = useState(false);

  const pay = async () => {
    setBusy(true);
    setError('');
    try {
      await api(`/invoices/${id}/pay`, { method: 'POST', body: { method, cardNumber: card } });
      onPaid(`Payment received for invoice ${inv.data.invoiceNumber}. A receipt has been emailed.`);
    } catch (e) {
      setError(e.message);
      inv.reload();
    } finally {
      setBusy(false);
    }
  };

  const voidInvoice = async () => {
    try {
      await api(`/invoices/${id}/void`, { method: 'PATCH' });
      onPaid('Invoice voided.');
    } catch (e) {
      setError(e.message);
    }
  };

  const i = inv.data;
  const methods = user.role === 'patient' ? ['card', 'mobile'] : ['cash', 'card', 'mobile', 'insurance'];
  return (
    <Modal title={i ? `Invoice ${i.invoiceNumber}` : 'Invoice'} onClose={onClose} wide>
      {!i ? (
        <Spinner />
      ) : (
        <>
          <div className="invoice-head">
            <div>
              <div className="muted small">Billed to</div>
              <div className="strong">{i.patient.name}</div>
              <div className="muted small">{i.patient.email}</div>
            </div>
            <div className="right">
              <Badge status={i.status} />
              <div className="muted small">Service date {fmtDate(i.serviceDate)}</div>
              <div className="muted small">Due {fmtDate(i.dueDate)}</div>
            </div>
          </div>
          <table className="invoice-table">
            <thead>
              <tr>
                <th>Item</th>
                <th className="right">Qty</th>
                <th className="right">Amount</th>
              </tr>
            </thead>
            <tbody>
              {i.items.map((it, idx) => (
                <tr key={idx}>
                  <td>{it.description}</td>
                  <td className="right">{it.quantity}</td>
                  <td className="right">{money(it.unitPrice * it.quantity)}</td>
                </tr>
              ))}
            </tbody>
            <tfoot>
              <tr>
                <td colSpan={2}>Subtotal</td>
                <td className="right">{money(i.subtotal)}</td>
              </tr>
              <tr>
                <td colSpan={2}>VAT</td>
                <td className="right">{money(i.tax)}</td>
              </tr>
              <tr className="total">
                <td colSpan={2}>Total</td>
                <td className="right">{money(i.total)}</td>
              </tr>
            </tfoot>
          </table>

          {i.payments.length > 0 && (
            <>
              <h3>Payment attempts</h3>
              <ul className="list">
                {i.payments.map((p) => (
                  <li className="list-row" key={p.id}>
                    <div className="grow">
                      <span className="mono">{p.reference}</span> · {p.method} · {fmtDateTime(p.createdAt)}
                      {p.failureReason && <div className="muted small">{p.failureReason}</div>}
                    </div>
                    <Badge status={p.status} />
                  </li>
                ))}
              </ul>
            </>
          )}

          {i.status === 'unpaid' && (
            <div className="pay-box">
              <h3>Take payment</h3>
              <ErrorBox error={error} />
              <div className="chips">
                {methods.map((m) => (
                  <button key={m} type="button" className={`chip ${method === m ? 'active' : ''}`} onClick={() => setMethod(m)}>
                    {m}
                  </button>
                ))}
              </div>
              {method === 'card' && (
                <label>
                  Card number
                  <input inputMode="numeric" placeholder="4242 4242 4242 4242" value={card} onChange={(e) => setCard(e.target.value)} />
                  <span className="muted small">Test mode: any 12+ digit number succeeds; numbers ending in 0000 are declined.</span>
                </label>
              )}
              <div className="modal-actions">
                {user.role === 'admin' && (
                  <button className="btn btn-danger-ghost" onClick={voidInvoice}>
                    Void invoice
                  </button>
                )}
                <button className="btn btn-primary" disabled={busy || (method === 'card' && !card)} onClick={pay}>
                  {busy ? 'Processing…' : `Pay ${money(i.total)}`}
                </button>
              </div>
            </div>
          )}
        </>
      )}
    </Modal>
  );
}

export default function Billing() {
  const { user } = useAuth();
  const [status, setStatus] = useState('');
  const [open, setOpen] = useState(null);
  const [flash, setFlash] = useState('');
  const list = useFetch(() => api(`/invoices${status ? `?status=${status}` : ''}`), [status]);
  const summary = useFetch(() => (user.role === 'admin' ? api('/invoices/summary') : Promise.resolve(null)));

  return (
    <>
      <div className="page-head">
        <div>
          <h1>{user.role === 'patient' ? 'My bills' : 'Billing'}</h1>
          <p className="muted">Invoices are raised automatically when a doctor completes a visit.</p>
        </div>
        <div className="tabs">
          {[
            ['', 'All'],
            ['unpaid', 'Unpaid'],
            ['paid', 'Paid'],
          ].map(([v, l]) => (
            <button key={v} className={status === v ? 'active' : ''} onClick={() => setStatus(v)}>
              {l}
            </button>
          ))}
        </div>
      </div>
      {summary.data && (
        <div className="stats">
          <StatCard label="Collected" value={money(summary.data.collected)} tone="green" />
          <StatCard label="Outstanding" value={money(summary.data.outstanding)} tone="rose" />
          <StatCard label="Overdue invoices" value={summary.data.overdueCount} tone="amber" />
        </div>
      )}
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
          <Empty>No invoices yet.</Empty>
        ) : (
          <div className="table-wrap">
            <table>
              <thead>
                <tr>
                  <th>Invoice</th>
                  {user.role !== 'patient' && <th>Patient</th>}
                  <th>Visit</th>
                  <th className="right">Total</th>
                  <th>Status</th>
                  <th />
                </tr>
              </thead>
              <tbody>
                {list.data.map((i) => (
                  <tr key={i.id}>
                    <td>
                      <div className="mono">{i.invoiceNumber}</div>
                      <div className="muted small">Issued {fmtDate(i.createdAt)}</div>
                    </td>
                    {user.role !== 'patient' && <td>{i.patient.name}</td>}
                    <td>
                      <div>{i.doctorName}</div>
                      <div className="muted small">{fmtDate(i.serviceDate)}</div>
                    </td>
                    <td className="right strong">{money(i.total)}</td>
                    <td>
                      <Badge status={i.status} />
                    </td>
                    <td className="actions">
                      <button className={`btn btn-sm ${i.status === 'unpaid' ? 'btn-primary' : 'btn-ghost'}`} onClick={() => setOpen(i.id)}>
                        {i.status === 'unpaid' ? 'Pay' : 'View'}
                      </button>
                    </td>
                  </tr>
                ))}
              </tbody>
            </table>
          </div>
        )}
      </div>
      {open && (
        <InvoiceModal
          id={open}
          onClose={() => setOpen(null)}
          onPaid={(msg) => {
            setOpen(null);
            setFlash(msg);
            list.reload();
            summary.reload();
          }}
        />
      )}
    </>
  );
}
