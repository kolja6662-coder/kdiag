// Работа без интернета (18.11.2026, новый файл вместо sw.js).
// Сначала берём страницу из памяти телефона — она открывается мгновенно и без сети,
// а свежую версию тихо докачиваем в фоне (видна со следующего открытия; кнопка ↻ — сразу).
const CACHE = 'kdiag-mobile-v2';
const CORE = ['./', './index.html', './icon.png', './manifest.json'];
self.addEventListener('install', e => {
  e.waitUntil(caches.open(CACHE).then(c => Promise.all(CORE.map(u => c.add(u).catch(() => {})))).then(() => self.skipWaiting()));
});
self.addEventListener('activate', e => {
  e.waitUntil(caches.keys().then(k => Promise.all(k.filter(x => x !== CACHE).map(x => caches.delete(x)))).then(() => self.clients.claim()));
});
function save(req, r) { if (r && r.ok) { const copy = r.clone(); caches.open(CACHE).then(c => c.put(req, copy)).catch(() => {}); } return r; }
self.addEventListener('fetch', e => {
  const req = e.request, url = new URL(req.url);
  if (req.method !== 'GET' || url.origin !== location.origin) return;
  if (/[?&]t=/.test(url.search) || req.cache === 'no-store') return;   // проверка обновления (кнопка ↻) — только сеть
  const nav = req.mode === 'navigate';
  e.respondWith(caches.open(CACHE).then(async c => {
    const hit = nav ? (await c.match(req, { ignoreSearch: true }) || await c.match('./index.html') || await c.match('./'))
                    : await c.match(req, { ignoreSearch: true });
    const net = fetch(req).then(r => save(nav ? './index.html' : req, r));
    if (hit) { e.waitUntil(net.catch(() => {})); return hit; }
    return net.catch(() => c.match('./index.html'));
  }));
});
