// 浏览器推送订阅
import { api } from "./api.js";
import { prefs } from "./util.js";

const supported = () => "serviceWorker" in navigator && "PushManager" in window && "Notification" in window;
export const pushSupported = supported;
// 真的能收到通知：开关打开，并且浏览器权限没有被收回
export const pushOn = () => prefs.get("notify", false) && supported() && Notification.permission === "granted";

function keyBytes(b64) {
  const pad = "=".repeat((4 - (b64.length % 4)) % 4);
  const raw = atob((b64 + pad).replace(/-/g, "+").replace(/_/g, "/"));
  return Uint8Array.from(raw, (c) => c.charCodeAt(0));
}

export async function enablePush() {
  if (!supported()) throw new Error("这个浏览器不支持推送通知");
  const perm = await Notification.requestPermission();
  if (perm !== "granted") throw new Error("浏览器拒绝了通知权限");
  const reg = await navigator.serviceWorker.register("/sw.js");
  await navigator.serviceWorker.ready;
  const { key } = await api("/push/key");
  let sub = await reg.pushManager.getSubscription();
  if (!sub) sub = await reg.pushManager.subscribe({ userVisibleOnly: true, applicationServerKey: keyBytes(key) });
  const json = sub.toJSON();
  await api("/push/subscribe", { body: { endpoint: json.endpoint, keys: json.keys } });
  prefs.set("notify", true);
  markMailSeen();
}

// 退出登录：这台设备不再收推送（否则退出后还会一直弹"收到新邮件"），收起通知、清掉角标。
// 只删服务端的订阅、保留开关：下次登录时 refreshPush 会用原来的订阅重新登记
export async function pausePush() {
  navigator.clearAppBadge?.()?.catch?.(() => {});
  if (!supported()) return;
  try {
    await clearNotifications();
    const reg = await navigator.serviceWorker.getRegistration("/sw.js");
    const sub = await reg?.pushManager.getSubscription();
    if (sub) await api("/push/unsubscribe", { body: { endpoint: sub.endpoint } });
  } catch {}
}

// 打开或切回应用时收起之前的新邮件通知：邮件已经在眼前了，不用再留在通知中心里
export async function clearNotifications() {
  if (!supported()) return;
  try {
    const reg = await navigator.serviceWorker.getRegistration("/sw.js");
    for (const n of (await reg?.getNotifications({ tag: "new-mail" })) ?? []) n.close();
  } catch {}
}

// 告诉 Service Worker 页面里已经能看到哪些邮件（见 sw.js 的 readNotified），之后的系统通知不再提这些
export async function markMailSeen() {
  if (!pushOn() || !self.caches || document.hidden) return;
  try {
    const d = await api(`/poll?recent=1&since=${Math.floor(Date.now() / 1000) - 86400}`);
    const cache = await caches.open("cfm-meta");
    await cache.put("/__cfm/notified", new Response(JSON.stringify({ since: d.latestInboxAt, ids: d.recent.map((m) => m.id) })));
  } catch {}
}

export async function disablePush() {
  prefs.set("notify", false);
  if (!supported()) return;
  const reg = await navigator.serviceWorker.getRegistration("/sw.js");
  const sub = await reg?.pushManager.getSubscription();
  if (sub) {
    await api("/push/unsubscribe", { body: { endpoint: sub.endpoint } }).catch(() => {});
    await sub.unsubscribe().catch(() => {});
  }
}

// 已开启时，每次打开页面确认订阅仍然有效（浏览器可能轮换订阅）
export async function refreshPush() {
  if (!pushOn()) return;
  try {
    await enablePush();
  } catch {}
}
