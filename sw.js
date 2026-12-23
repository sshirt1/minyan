self.addEventListener('install', () => self.skipWaiting());
self.addEventListener('activate', e => e.waitUntil(clients.claim()));
self.addEventListener('push', e => {
  let d = {}; try { d = e.data.json(); } catch {}
  e.waitUntil(registration.showNotification(d.title || 'Can you make the 12:35 minyan?', {
    body: d.body || 'Tap to sign up.', icon: 'icon-192.png', tag: 'minyan', renotify: true }));
});
self.addEventListener('notificationclick', e => {
  e.notification.close();
  e.waitUntil(clients.matchAll({ type: 'window', includeUncontrolled: true }).then(all => {
    const open = all.find(c => c.url.startsWith(registration.scope) && !c.url.includes('admin'));
    return open ? open.focus() : clients.openWindow(registration.scope);
  }));
});
