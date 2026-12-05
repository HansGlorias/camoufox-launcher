//@@ navigator
return { webdriver: navigator.webdriver, ua: navigator.userAgent, platform: navigator.platform, oscpu: navigator.oscpu,
  cores: navigator.hardwareConcurrency, language: navigator.language, languages: navigator.languages,
  pdfViewer: navigator.pdfViewerEnabled, dnt: navigator.doNotTrack, gpc: navigator.globalPrivacyControl,
  plugins: navigator.plugins.length, maxTouch: navigator.maxTouchPoints, historyLength: history.length,
  colorScheme: matchMedia('(prefers-color-scheme: dark)').matches ? 'dark' : 'light' };
//@@ intl
const r = Intl.DateTimeFormat().resolvedOptions();
return { locale: r.locale, timeZone: r.timeZone, numberLocale: Intl.NumberFormat().resolvedOptions().locale,
  offsetMin: new Date().getTimezoneOffset(), dateStr: new Date().toString(), toLocale: (1234567.891).toLocaleString() };
//@@ screen
return { w: screen.width, h: screen.height, aw: screen.availWidth, ah: screen.availHeight, cd: screen.colorDepth,
  dpr: devicePixelRatio, ow: outerWidth, oh: outerHeight, iw: innerWidth, ih: innerHeight, sx: screenX, sy: screenY };
//@@ canvas
const draw = () => { const c = document.createElement('canvas'); c.width = 280; c.height = 60; const x = c.getContext('2d');
  x.textBaseline = 'top'; x.font = '16px Arial'; x.fillStyle = '#f60'; x.fillRect(100, 1, 62, 20);
  x.fillStyle = '#069'; x.fillText('Cwm fjordbank glyphs vext quiz', 2, 15);
  x.fillStyle = 'rgba(102, 204, 0, 0.7)'; x.fillText('Cwm fjordbank glyphs vext quiz', 4, 17);
  x.beginPath(); x.arc(50, 30, 20, 0, Math.PI * 2); x.stroke(); return c; };
const a = draw().toDataURL(), b = draw().toDataURL();
const d = draw().getContext('2d').getImageData(0, 0, 280, 60).data;
let colored = 0; for (let i = 0; i < d.length; i += 4) if (d[i + 3] && (d[i] !== 255 || d[i + 1] !== 255 || d[i + 2] !== 255)) colored++;
const shapes = document.createElement('canvas'); shapes.width = 120; shapes.height = 60;
const s2 = shapes.getContext('2d'); s2.fillStyle = '#f60'; s2.fillRect(10, 5, 50, 20); s2.beginPath(); s2.arc(80, 30, 20, 0, Math.PI * 2); s2.strokeStyle = '#069'; s2.lineWidth = 3; s2.stroke();
s2.fillStyle = 'rgba(102,204,0,0.5)'; s2.beginPath(); s2.moveTo(5, 55); s2.bezierCurveTo(30, 0, 60, 60, 115, 10); s2.fill();
const text = document.createElement('canvas'); text.width = 240; text.height = 30;
const t2 = text.getContext('2d'); t2.font = '16px Arial'; t2.fillStyle = '#069'; t2.textBaseline = 'top'; t2.fillText('Cwm fjordbank glyphs vext quiz', 2, 5);
return { hashA: hash(a), hashB: hash(b), sameAcrossDraws: a === b, coloredPixels: colored, len: a.length,
  shapes: hash(shapes.toDataURL()), text: hash(text.toDataURL()), textWidth: t2.measureText('Cwm fjordbank glyphs vext quiz').width };
//@@ webgl
const c = document.createElement('canvas'); c.width = 64; c.height = 64;
const gl = c.getContext('webgl'); if (!gl) return 'no webgl';
const ext = gl.getExtension('WEBGL_debug_renderer_info');
gl.clearColor(0.2, 0.4, 0.6, 1); gl.clear(gl.COLOR_BUFFER_BIT);
const px = new Uint8Array(16); gl.readPixels(0, 0, 2, 2, gl.RGBA, gl.UNSIGNED_BYTE, px);
return { vendor: gl.getParameter(gl.VENDOR), renderer: gl.getParameter(gl.RENDERER),
  unmaskedVendor: ext && gl.getParameter(ext.UNMASKED_VENDOR_WEBGL), unmaskedRenderer: ext && gl.getParameter(ext.UNMASKED_RENDERER_WEBGL),
  clearPixel: Array.from(px.slice(0, 4)), expected: [51, 102, 153, 255], webgl2: !!document.createElement('canvas').getContext('webgl2') };
//@@ webgpu
if (!navigator.gpu) return 'navigator.gpu отсутствует';
const ad = await navigator.gpu.requestAdapter();
if (!ad) return 'requestAdapter() = null';
const i = ad.info || {};
return { vendor: i.vendor, architecture: i.architecture, device: i.device, description: i.description, features: ad.features.size };
//@@ permissions
const r = {};
for (const n of ['geolocation', 'notifications', 'camera', 'microphone', 'persistent-storage']) {
  try { r[n] = (await navigator.permissions.query({ name: n })).state; } catch (e) { r[n] = 'ERR ' + e.name; }
}
return r;
//@@ geolocation
return await new Promise(res => {
  const t0 = performance.now();
  const t = setTimeout(() => res('нет ответа за 12 с (запрос висит или ждёт разрешения)'), 12000);
  navigator.geolocation.getCurrentPosition(p => { clearTimeout(t); res({ lat: p.coords.latitude, lon: p.coords.longitude, acc: p.coords.accuracy, ms: Math.round(performance.now() - t0) }); },
    e => { clearTimeout(t); res('отказ: code ' + e.code + ' ' + e.message + ' за ' + Math.round(performance.now() - t0) + ' мс'); }, { timeout: 11000 });
});
//@@ media
return (await navigator.mediaDevices.enumerateDevices()).map(d => d.kind + ':' + (d.label || '-'));
//@@ voices
const get = () => speechSynthesis.getVoices().map(v => v.name + '|' + v.lang);
let v = get(); if (!v.length) { await new Promise(r => setTimeout(r, 1500)); v = get(); }
return v;
//@@ fonts
const probe = ['Segoe UI', 'Segoe UI Variable Display', 'Calibri', 'Cambria', 'Microsoft YaHei', 'Malgun Gothic', 'Nirmala Text', 'Arial Nova', 'Bahnschrift', 'Roboto', 'Helvetica Neue', 'Ubuntu', 'DejaVu Sans', 'Liberation Sans', 'Noto Sans', 'MS Gothic'];
const r = {}; for (const f of probe) r[f] = document.fonts.check('12px "' + f + '"');
return r;
//@@ audio
const ctx = new OfflineAudioContext(1, 44100, 44100);
const o = ctx.createOscillator(); o.type = 'triangle'; o.frequency.value = 10000;
const cmp = ctx.createDynamicsCompressor(); o.connect(cmp); cmp.connect(ctx.destination); o.start(0);
const buf = await ctx.startRendering(); const d = buf.getChannelData(0);
let s = 0; for (let i = 4500; i < 5000; i++) s += Math.abs(d[i]);
return { sum: s };
//@@ webrtc
return await new Promise(res => {
  const pc = new RTCPeerConnection({ iceServers: [{ urls: 'stun:stun.l.google.com:19302' }] });
  const c = []; pc.createDataChannel('x');
  pc.onicecandidate = e => { if (e.candidate) c.push(e.candidate.candidate.split(' ').slice(2, 8).join(' ')); };
  pc.createOffer().then(o => pc.setLocalDescription(o));
  setTimeout(() => { pc.close(); res(c.length ? c : 'кандидатов нет'); }, 6000);
});
//@@ storage
const e = await navigator.storage.estimate(); return { quotaGB: +(e.quota / 1e9).toFixed(1) };
//@@ privatemode
// Признаки, по которым страницы отличают приватный режим и профиль без хранилища.
const r = {}, t = async (k, f) => { try { r[k] = await f(); } catch (x) { r[k] = 'ERR ' + (x && (x.name || x.message) || x); } };
await t('cookieEnabled', () => navigator.cookieEnabled);
await t('cookie', () => { document.cookie = 'pm_probe=1; max-age=60; SameSite=Lax'; return document.cookie.includes('pm_probe=1'); });
await t('localStorage', () => { localStorage.setItem('pm', '1'); const ok = localStorage.getItem('pm') === '1'; localStorage.removeItem('pm'); return ok; });
await t('sessionStorage', () => { sessionStorage.setItem('pm', '1'); return sessionStorage.getItem('pm') === '1'; });
await t('indexedDB', () => new Promise((ok, no) => { const q = indexedDB.open('pm_probe', 1); q.onsuccess = () => { q.result.close(); indexedDB.deleteDatabase('pm_probe'); ok(true); }; q.onerror = () => no(q.error); }));
await t('caches', async () => { const c = await caches.open('pm_probe'); await caches.delete('pm_probe'); return !!c; });
await t('serviceWorker', () => 'serviceWorker' in navigator ? typeof navigator.serviceWorker.register : 'нет в navigator');
await t('swRegistrations', async () => (await navigator.serviceWorker.getRegistrations()).length);
await t('persisted', () => navigator.storage.persisted());
await t('storageDirectory', async () => typeof (await navigator.storage.getDirectory()));
await t('quotaBytes', async () => (await navigator.storage.estimate()).quota);
await t('historyLength', () => history.length);
return r;
