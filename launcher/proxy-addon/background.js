// Расширение лаунчера в личности. config.js рядом пишет лаунчер при каждом запуске:
//   const CAMOUFOX_PROXY = {type: "socks"|"http"|"https", host, port, username, password} | null;
//   const CAMOUFOX_SAVER = {largeMediaKB: 50} | null;   // переключатель «Экономия трафика»
//   const CAMOUFOX_BOOKMARKS = {title, groups: [{title, items: [{title, url}]}]} | {remove: true} | null;
//
// Закладки сайтов проверки (переключатель checkBookmarks). Папка на панели закладок
// создаётся один раз, её id и добавленные адреса хранятся в storage.local: удалённую
// человеком закладку расширение повторно не добавляет. {remove: true} — удалить папку.
//
// Прокси. Сам маршрут задают и prefs network.proxy.* (лаунчер пишет их в user.js),
// так что запросы до загрузки расширения тоже идут через прокси, а не напрямую;
// без логина SOCKS5-прокси их просто не пропустит. Расширение добавляет к
// маршруту логин и пароль: SOCKS5 — через proxy.onRequest (RFC 1929), HTTP —
// ответом на запрос авторизации прокси.
//
// Экономия трафика. Видео и звук больше largeMediaKB не грузятся — как
// «блокировать большие медиаэлементы» в uBlock Origin (тот настраивается только
// политикой на весь движок, не на личность). Картинки и шрифты не трогаются.
"use strict";

const P = typeof CAMOUFOX_PROXY === "object" ? CAMOUFOX_PROXY : null;
const S = typeof CAMOUFOX_SAVER === "object" ? CAMOUFOX_SAVER : null;
const B = typeof CAMOUFOX_BOOKMARKS === "object" ? CAMOUFOX_BOOKMARKS : null;

async function syncBookmarks(b) {
  const store = await browser.storage.local.get(["bookmarksFolder", "bookmarksAdded"]);
  let folder = null;
  if (store.bookmarksFolder) {
    try { [folder] = await browser.bookmarks.get(store.bookmarksFolder); } catch (e) { folder = null; }
  }
  if (b.remove) {
    if (folder) await browser.bookmarks.removeTree(folder.id);
    await browser.storage.local.remove(["bookmarksFolder", "bookmarksAdded"]);
    return;
  }
  // Папку удалили вручную — создаётся заново со всеми адресами.
  const added = new Set(folder ? store.bookmarksAdded || [] : []);
  if (!folder) {
    folder = await browser.bookmarks.create({ parentId: "toolbar_____", title: b.title });
  } else if (folder.title !== b.title) {
    await browser.bookmarks.update(folder.id, { title: b.title });
  }
  const [tree] = await browser.bookmarks.getSubTree(folder.id);
  for (const group of b.groups || []) {
    let sub = (tree.children || []).find((c) => c.type === "folder" && c.title === group.title);
    for (const item of group.items || []) {
      if (added.has(item.url)) continue;
      if (!sub) sub = await browser.bookmarks.create({ parentId: folder.id, title: group.title });
      await browser.bookmarks.create({ parentId: sub.id, title: item.title, url: item.url });
      added.add(item.url);
    }
  }
  await browser.storage.local.set({ bookmarksFolder: folder.id, bookmarksAdded: [...added] });
}

if (B) syncBookmarks(B).catch((e) => console.error("bookmarks:", e.message));

if (P) {
  const info = { type: P.type, host: P.host, port: P.port, failoverTimeout: 5 };
  if (P.type === "socks") {
    info.proxyDNS = true;
    if (P.username) {
      info.username = P.username;
      info.password = P.password || "";
    }
  }

  browser.proxy.onRequest.addListener(() => info, { urls: ["<all_urls>"] });
  browser.proxy.onError.addListener((e) => console.error("proxy:", e.message));

  // Вкладки, открытые при старте до загрузки расширения, ушли в прокси без
  // логина и показали ошибку — загружаем их ещё раз, уже с ним. Это активная
  // вкладка и адреса из командной строки (прогрев); вкладки прошлого сеанса,
  // которые Firefox ещё не загружал (discarded), не трогаются.
  browser.tabs.query({}).then((tabs) => {
    for (const t of tabs) {
      if (t.discarded && !t.active) continue;
      if (t.url && /^(https?:|about:neterror)/.test(t.url)) browser.tabs.reload(t.id);
    }
  });

  if (P.type !== "socks" && P.username) {
    // Неверный пароль не должен крутить запрос бесконечно: на каждый запрос
    // отвечаем один раз, дальше — окно браузера.
    const answered = new Set();
    browser.webRequest.onAuthRequired.addListener(
      (details) => {
        if (!details.isProxy || answered.has(details.requestId)) return {};
        answered.add(details.requestId);
        return { authCredentials: { username: P.username, password: P.password || "" } };
      },
      { urls: ["<all_urls>"] },
      ["blocking"]
    );
    const forget = (d) => answered.delete(d.requestId);
    browser.webRequest.onCompleted.addListener(forget, { urls: ["<all_urls>"] });
    browser.webRequest.onErrorOccurred.addListener(forget, { urls: ["<all_urls>"] });
  }
}

if (S && S.largeMediaKB > 0) {
  const limit = S.largeMediaKB * 1024;
  // Полный размер: у частичного ответа (206) — из Content-Range, иначе Content-Length.
  const sizeOf = (headers) => {
    let length = NaN;
    for (const h of headers || []) {
      const name = h.name.toLowerCase();
      if (name === "content-range") {
        const m = /\/(\d+)\s*$/.exec(h.value || "");
        if (m) return Number(m[1]);
      } else if (name === "content-length") {
        length = Number(h.value);
      }
    }
    return length;
  };
  browser.webRequest.onHeadersReceived.addListener(
    (details) => {
      const size = sizeOf(details.responseHeaders);
      if (size > limit) return { cancel: true };
      return {};
    },
    { urls: ["<all_urls>"], types: ["media"] },
    ["blocking", "responseHeaders"]
  );
}
