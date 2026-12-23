// Service Worker：接收 Web Push（空推送），拉取最新邮件后显示系统通知
self.addEventListener("install", () => self.skipWaiting());
self.addEventListener("activate", (e) => e.waitUntil(self.clients.claim()));

const TAG = "new-mail";
const DAY = 86400;

// Service Worker 读不到 localStorage，和页面共用的状态放在 Cache Storage
async function readMeta(path) {
  try {
    const res = await (await caches.open("cfm-meta")).match(path);
    return res ? await res.text() : null;
  } catch {
    return null;
  }
}

// 通知文字跟应用里设置的界面语言一致：页面每次打开时存一份（见 i18n.js），没有存过时按浏览器语言
async function appLang() {
  const l = await readMeta("/__cfm/lang");
  if (l === "zh" || l === "en") return l;
  return (self.navigator.language || "").toLowerCase().startsWith("zh") ? "zh" : "en";
}

// 已经提醒过、或打开页面时已经在列表里的邮件：since 是其中最新一封的时间，ids 是最近几封的 ID（页面也会写，见 push-client.js）
async function readNotified() {
  try {
    const s = JSON.parse(await readMeta("/__cfm/notified"));
    if (s && Array.isArray(s.ids)) return { since: Number(s.since) || 0, ids: s.ids };
  } catch {}
  return { since: 0, ids: [] };
}
async function writeNotified(s) {
  try {
    await (await caches.open("cfm-meta")).put("/__cfm/notified", new Response(JSON.stringify(s)));
  } catch {}
}

const newMailNotifications = () => self.registration.getNotifications({ tag: TAG }).catch(() => []);

const show = (title, opts) =>
  self.registration.showNotification(title, { icon: "/brand/apple-touch-icon.png?v=3", badge: "/brand/favicon-32.png?v=3", tag: TAG, renotify: true, ...opts });

async function onPush() {
  // 页面正开着且可见时不弹系统通知（页面自己会提示）
  const clients = await self.clients.matchAll({ type: "window", includeUncontrolled: true });
  if (clients.some((c) => c.visibilityState === "visible")) return;
  const en = (await appLang()) === "en";
  const seen = await readNotified();
  // 设备离线、休眠时推送会晚到（最多一天）：查这段时间里到达、现在还没看过的邮件，不能只看最近几分钟。
  // 往前多查 2 分钟：较大的邮件处理得慢，可能比后到的邮件更晚出现；已经提醒过的按 ID 排除
  const since = Math.max(seen.since - 120, Math.floor(Date.now() / 1000) - DAY);
  let d = null;
  try {
    const res = await fetch(`/api/poll?recent=1&since=${since}`, { credentials: "same-origin" });
    if (res.ok) d = await res.json();
  } catch {}
  // 取不到详情（没有网络、登录过期）：只能提示有新邮件
  if (!d) return show("CleanTempMail Workspace", { body: en ? "New mail" : "收到新邮件", data: { url: "/#/inbox" } });

  await (d.unread ? self.navigator.setAppBadge?.(d.unread) : self.navigator.clearAppBadge?.())?.catch?.(() => {});
  const fresh = d.recent.filter((m) => !seen.ids.includes(m.id));
  if (fresh.length) {
    const m = fresh[0];
    const n = fresh.length;
    await writeNotified({ since: Math.max(seen.since, d.latestInboxAt || 0), ids: [...fresh.map((x) => x.id), ...seen.ids].slice(0, 60) });
    return show(m.from_name || m.from_addr, {
      body: en ? `${m.subject || "(no subject)"}\nTo ${m.mailbox}${n > 1 ? ` · ${n} new` : ""}` : `${m.subject || "（无主题）"}\n发到 ${m.mailbox}${n > 1 ? `　等 ${n} 封` : ""}`,
      timestamp: m.created_at * 1000,
      data: { url: `/#/inbox/t/${encodeURIComponent(m.thread_id)}` },
    });
  }

  // 这封邮件已经看过了（在别的设备上，或刚才在页面里），或者上一次通知已经包含了它：不再提醒。
  // 浏览器要求每次推送都显示通知（否则会自己弹一条"网站已在后台更新"，Safari 会取消订阅），所以安静地处理：
  // 还有没看的：把正在显示的那条原样再放一次，不响；都看过了：放一条说明后马上收起，连同之前的一起清掉
  const [old] = await newMailNotifications();
  if (old && d.unread) return show(old.title, { body: old.body, data: old.data, timestamp: old.timestamp, renotify: false, silent: true });
  await show("CleanTempMail Workspace", { body: en ? "No new unread mail" : "没有新的未读邮件", renotify: false, silent: true, data: { url: "/#/inbox" } });
  for (const n of await newMailNotifications()) n.close();
}

// 连着来的推送一个一个处理，避免同一封邮件响两次
let queue = Promise.resolve();
self.addEventListener("push", (event) => {
  queue = queue.then(onPush, onPush);
  event.waitUntil(queue);
});

self.addEventListener("notificationclick", (event) => {
  event.notification.close();
  const url = event.notification.data?.url || "/";
  event.waitUntil(
    (async () => {
      const clients = await self.clients.matchAll({ type: "window", includeUncontrolled: true });
      for (const c of clients) {
        if (new URL(c.url).origin === self.location.origin) {
          await c.focus();
          c.navigate?.(url);
          return;
        }
      }
      await self.clients.openWindow(url);
    })(),
  );
});
