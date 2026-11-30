// Прокси личности. config.js рядом пишет лаунчер при каждом запуске:
//   const CAMOUFOX_PROXY = {type: "socks"|"http"|"https", host, port, username, password};
//
// Сам маршрут задают и prefs network.proxy.* (лаунчер пишет их в user.js), так
// что запросы до загрузки расширения тоже идут через прокси, а не напрямую;
// без логина SOCKS5-прокси их просто не пропустит. Расширение добавляет к
// маршруту логин и пароль: SOCKS5 — через proxy.onRequest (RFC 1929), HTTP —
// ответом на запрос авторизации прокси.
"use strict";

const P = typeof CAMOUFOX_PROXY === "object" ? CAMOUFOX_PROXY : null;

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
  // логина и показали ошибку — загружаем их ещё раз, уже с ним.
  browser.tabs.query({ active: true }).then((tabs) => {
    for (const t of tabs) {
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
