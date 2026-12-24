// Mailcabin 推送中转。
//
// 苹果的推送密钥只属于应用开发者，不能发给每个用户自己的邮箱服务，所以需要这个中转：
//   1. 手机把推送标识交给 /register，换回一个网址
//   2. 手机把网址登记到用户自己的邮箱服务（和浏览器的 Web Push 订阅是同一个接口）
//   3. 邮箱服务收到新邮件时访问这个网址，中转通知手机「有新邮件」，手机自己去取发件人和主题
//
// 另外还有一个授权回调地址 /oauth/cloudflare，只负责跳回应用。
//
// 中转不保存任何东西：推送标识加密后就写在网址里。它看不到邮件、发件人、主题和邮箱地址，也不记录请求。

export interface Env {
  APNS_KEY: string; // 苹果推送密钥（.p8 文件的内容，Secret）
  APNS_KEY_ID: string;
  APNS_TEAM_ID: string;
  APNS_TOPIC: string; // 应用的 Bundle ID
  SEAL_KEY: string; // 加密推送标识用的随机密钥（Secret）。换掉它，所有手机要重新登记
  CACHE?: KVNamespace; // 各处共用同一个推送签名：苹果要求 20 分钟内不要换来换去，否则返回 429（TooManyProviderTokenUpdates）
  LIMIT?: RateLimit;
  APNS_HOST?: string; // 仅测试
}

const json = (data: unknown, status = 200, reason?: string) => Response.json(data, { status, headers: { "Cache-Control": "no-store", ...(reason ? { "X-Relay-Reason": reason } : {}) } });
const b64url = (buf: ArrayBuffer | Uint8Array) => {
  let s = "";
  for (const b of buf instanceof Uint8Array ? buf : new Uint8Array(buf)) s += String.fromCharCode(b);
  return btoa(s).replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/, "");
};
const unb64 = (s: string) => Uint8Array.from(atob(s.replace(/-/g, "+").replace(/_/g, "/")), (c) => c.charCodeAt(0));
const text = new TextEncoder();

interface Device {
  token: string;
  env: "sandbox" | "production";
}

// ---------- 推送标识 ⇄ 网址 ----------

async function derive(env: Env, purpose: string): Promise<ArrayBuffer> {
  if (!env.SEAL_KEY || env.SEAL_KEY.length < 32) throw new Error("SEAL_KEY 没有设置，或少于 32 个字符");
  return crypto.subtle.digest("SHA-256", text.encode(`${purpose}:${env.SEAL_KEY}`));
}
const sealKey = async (env: Env) => crypto.subtle.importKey("raw", await derive(env, "mailcabin-relay"), "AES-GCM", false, ["encrypt", "decrypt"]);

// 同一台手机每次得到同一个网址：重新登录、重装后再登记，邮箱服务里也只有一条，一封信不会响两次。
// 随机数由内容算出（同样的内容才会有同样的随机数），不会出现两份不同内容共用随机数的问题
async function seal(env: Env, d: Device): Promise<string> {
  const plain = text.encode(`${d.env === "production" ? "p" : "s"}${d.token}`);
  const mac = await crypto.subtle.importKey("raw", await derive(env, "mailcabin-relay-iv"), { name: "HMAC", hash: "SHA-256" }, false, ["sign"]);
  const iv = new Uint8Array(await crypto.subtle.sign("HMAC", mac, plain)).slice(0, 12);
  const ct = new Uint8Array(await crypto.subtle.encrypt({ name: "AES-GCM", iv }, await sealKey(env), plain));
  const out = new Uint8Array(12 + ct.length);
  out.set(iv);
  out.set(ct, 12);
  return b64url(out);
}

async function unseal(env: Env, sealed: string): Promise<Device | null> {
  const key = await sealKey(env); // 密钥没配好时要报错，不能当成网址失效（那样邮箱服务会删掉登记）
  try {
    const raw = unb64(sealed);
    const s = new TextDecoder().decode(await crypto.subtle.decrypt({ name: "AES-GCM", iv: raw.subarray(0, 12) }, key, raw.subarray(12)));
    return { env: s[0] === "p" ? "production" : "sandbox", token: s.slice(1) };
  } catch {
    return null;
  }
}

// ---------- 苹果推送签名（ES256，约 40 分钟换一次） ----------

const JWT_TTL = 40 * 60;
let cached: { jwt: string; at: number } | null = null;

async function apnsJwt(env: Env): Promise<string> {
  const now = Math.floor(Date.now() / 1000);
  if (cached && now - cached.at < JWT_TTL) return cached.jwt;
  const slot = `apns-jwt:${env.APNS_KEY_ID}`; // 换了密钥就不再用旧签名
  const shared = await env.CACHE?.get<{ jwt: string; at: number }>(slot, "json");
  if (shared && now - shared.at < JWT_TTL) return (cached = shared).jwt;
  const pem = env.APNS_KEY.replace(/-----[^-]+-----|\\n|\s/g, "");
  const key = await crypto.subtle.importKey("pkcs8", unb64(pem), { name: "ECDSA", namedCurve: "P-256" }, false, ["sign"]);
  const part = (o: object) => b64url(text.encode(JSON.stringify(o)));
  const unsigned = `${part({ alg: "ES256", kid: env.APNS_KEY_ID })}.${part({ iss: env.APNS_TEAM_ID, iat: now })}`;
  const sig = await crypto.subtle.sign({ name: "ECDSA", hash: "SHA-256" }, key, text.encode(unsigned));
  cached = { jwt: `${unsigned}.${b64url(sig)}`, at: now };
  await env.CACHE?.put(slot, JSON.stringify(cached), { expirationTtl: JWT_TTL + 600 });
  return cached.jwt;
}

// 标识已失效（应用被删、换了设备）：告诉邮箱服务 410，它会删掉这条登记
const GONE = new Set(["BadDeviceToken", "Unregistered", "DeviceTokenNotForTopic", "ExpiredToken"]);

async function push(env: Env, d: Device): Promise<Response> {
  const host = env.APNS_HOST ?? (d.env === "production" ? "https://api.push.apple.com" : "https://api.sandbox.push.apple.com");
  const res = await fetch(`${host}/3/device/${d.token}`, {
    method: "POST",
    headers: {
      authorization: `bearer ${await apnsJwt(env)}`,
      "apns-topic": env.APNS_TOPIC,
      "apns-push-type": "alert",
      "apns-priority": "10",
      "apns-expiration": String(Math.floor(Date.now() / 1000) + 86400),
    },
    // 文字由手机按系统语言显示；mutable-content 让手机有机会先取到发件人和主题再显示
    body: JSON.stringify({ aps: { alert: { title: "Mailcabin", "loc-key": "NEW_MAIL" }, sound: "default", "mutable-content": 1 } }),
    signal: AbortSignal.timeout(8000),
  });
  if (res.ok) return new Response(null, { status: 201 });
  const reason = ((await res.json().catch(() => ({}))) as { reason?: string }).reason ?? "";
  if (res.status === 410 || GONE.has(reason)) return json({ error: "gone" }, 410, reason || "410");
  // 只有签名过期才重签。密钥无效时重签也没用，反而会因为换得太频繁被苹果限制
  if (reason === "ExpiredProviderToken") {
    cached = null;
    await env.CACHE?.delete(`apns-jwt:${env.APNS_KEY_ID}`);
  }
  console.error("apns", res.status, reason); // 只有状态和原因，没有标识
  return json({ error: "push service unavailable" }, res.status === 429 ? 429 : 502, reason || `HTTP ${res.status}`); // 部署脚本用这个原因判断密钥对不对
}

async function limited(env: Env, key: string): Promise<boolean> {
  return env.LIMIT ? !(await env.LIMIT.limit({ key })).success : false;
}

export default {
  async fetch(req, env) {
    const url = new URL(req.url);
    // Cloudflare 只接受 https 的授权回调地址：授权完成后先到这里，马上跳回应用（应用的网址协议就是它的 Bundle ID）。
    // 授权码要配合手机里的校验码（PKCE）才能换到授权，经过这里也没用；同样不保存、不记录
    if (req.method === "GET" && url.pathname === "/oauth/cloudflare") {
      const back = new URLSearchParams();
      for (const k of ["code", "state", "error", "error_description"]) if (url.searchParams.has(k)) back.set(k, url.searchParams.get(k)!);
      return new Response(null, { status: 302, headers: { Location: `${env.APNS_TOPIC}:/oauth/cloudflare?${back}`, "Cache-Control": "no-store", "Referrer-Policy": "no-referrer" } });
    }
    if (req.method === "GET" && url.pathname === "/") return new Response("Mailcabin push relay. It stores nothing.\n");
    if (req.method !== "POST") return json({ error: "not found" }, 404);

    if (url.pathname === "/register") {
      if (await limited(env, `r:${req.headers.get("cf-connecting-ip") ?? ""}`)) return json({ error: "too many requests" }, 429);
      const body = (await req.json().catch(() => null)) as Partial<Device> | null;
      const token = String(body?.token ?? "").toLowerCase();
      if (!/^[0-9a-f]{64,200}$/.test(token) || (body?.env !== "sandbox" && body?.env !== "production")) return json({ error: "invalid device token" }, 400);
      return json({ endpoint: `${url.origin}/p/${await seal(env, { token, env: body.env })}` });
    }

    const sealed = url.pathname.match(/^\/p\/([\w-]{60,400})$/)?.[1];
    if (!sealed) return json({ error: "not found" }, 404);
    const device = await unseal(env, sealed);
    if (!device) return json({ error: "gone" }, 410);
    if (await limited(env, `p:${device.token}`)) return json({ error: "too many requests" }, 429);
    return push(env, device);
  },
} satisfies ExportedHandler<Env>;
