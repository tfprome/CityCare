import { api, fmtDateTime } from '../api';
import { Empty, ErrorBox, Spinner, useFetch } from '../components/ui';

const ICON = { welcome: '👋', appointment: '📅', reminder: '⏰', visit: '🩺', billing: '💳' };
const changed = () => window.dispatchEvent(new Event('notifications:changed'));

export default function Notifications() {
  const list = useFetch(() => api('/notifications?limit=100'));

  const markRead = async (n) => {
    if (n.read) return;
    await api(`/notifications/${n.id}/read`, { method: 'PATCH' });
    list.setData(list.data.map((x) => (x.id === n.id ? { ...x, read: true } : x)));
    changed();
  };
  const readAll = async () => {
    await api('/notifications/read-all', { method: 'POST' });
    list.setData(list.data.map((x) => ({ ...x, read: true })));
    changed();
  };

  const unread = list.data?.filter((n) => !n.read).length || 0;
  return (
    <>
      <div className="page-head">
        <div>
          <h1>Notifications</h1>
          <p className="muted">Sent by the notification service as things happen. Emails go out at the same time.</p>
        </div>
        <div className="row gap-sm">
          <button className="btn btn-ghost" onClick={list.reload}>
            Refresh
          </button>
          <button className="btn btn-primary" disabled={!unread} onClick={readAll}>
            Mark all read
          </button>
        </div>
      </div>
      <ErrorBox error={list.error} />
      {list.loading ? (
        <Spinner />
      ) : !list.data?.length ? (
        <Empty>You're all caught up.</Empty>
      ) : (
        <ul className="notif-list">
          {list.data.map((n) => (
            <li key={n.id} className={`notif ${n.read ? '' : 'unread'}`} onClick={() => markRead(n)}>
              <div className="notif-icon">{ICON[n.type] || '🔔'}</div>
              <div className="grow">
                <div className="row between">
                  <strong>{n.title}</strong>
                  <span className="muted small">{fmtDateTime(n.createdAt)}</span>
                </div>
                <div className="pre small">{n.message}</div>
                {n.emailStatus && n.emailStatus !== 'skipped' && <div className="muted tiny">email: {n.emailStatus}</div>}
              </div>
            </li>
          ))}
        </ul>
      )}
    </>
  );
}
