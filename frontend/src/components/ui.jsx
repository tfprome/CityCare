import { useCallback, useEffect, useState } from 'react';

export function useFetch(fn, deps = []) {
  const [data, setData] = useState(null);
  const [error, setError] = useState('');
  const [loading, setLoading] = useState(true);
  // eslint-disable-next-line react-hooks/exhaustive-deps
  const load = useCallback(() => {
    setLoading(true);
    setError('');
    return fn()
      .then(setData)
      .catch((e) => setError(e.message))
      .finally(() => setLoading(false));
  }, deps);
  useEffect(() => {
    load();
  }, [load]);
  return { data, error, loading, reload: load, setData };
}

export const Badge = ({ status }) => <span className={`badge badge-${status}`}>{String(status).replace('_', ' ')}</span>;

export const Spinner = () => <div className="spinner" aria-label="Loading" />;

export const ErrorBox = ({ error }) => (error ? <div className="alert alert-error">{error}</div> : null);

export const Empty = ({ children }) => <div className="empty">{children}</div>;

export function Modal({ title, onClose, children, wide }) {
  useEffect(() => {
    const onKey = (e) => e.key === 'Escape' && onClose();
    window.addEventListener('keydown', onKey);
    return () => window.removeEventListener('keydown', onKey);
  }, [onClose]);
  return (
    <div className="modal-backdrop" onMouseDown={(e) => e.target === e.currentTarget && onClose()}>
      <div className={`modal ${wide ? 'modal-wide' : ''}`} role="dialog" aria-label={title}>
        <div className="modal-head">
          <h3>{title}</h3>
          <button className="icon-btn" onClick={onClose} aria-label="Close">
            ×
          </button>
        </div>
        <div className="modal-body">{children}</div>
      </div>
    </div>
  );
}

export function StatCard({ label, value, hint, tone = 'teal' }) {
  return (
    <div className={`stat stat-${tone}`}>
      <div className="stat-label">{label}</div>
      <div className="stat-value">{value}</div>
      {hint && <div className="stat-hint">{hint}</div>}
    </div>
  );
}

export function BarList({ rows, labelKey, valueKey }) {
  const max = Math.max(1, ...rows.map((r) => Number(r[valueKey])));
  return (
    <div className="barlist">
      {rows.map((r) => (
        <div className="barlist-row" key={r[labelKey]}>
          <span className="barlist-label">{r[labelKey]}</span>
          <div className="barlist-track">
            <div className="barlist-fill" style={{ width: `${(Number(r[valueKey]) / max) * 100}%` }} />
          </div>
          <span className="barlist-value">{r[valueKey]}</span>
        </div>
      ))}
    </div>
  );
}
