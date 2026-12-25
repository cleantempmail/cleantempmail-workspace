import { Hono, type Context, type Next } from "hono";
import { deleteCookie, getCookie, setCookie } from "hono/cookie";
import { Cf, CfApiError, isPermissionError } from "./cf";
import type { AppEnv, Env, Session } from "./env";
import { sendVia, type Provider } from "./providers";
import { FULL, parseScope } from "./scope";
import { clearFailures, hashPassword, newChallenge, passwordProblem, takeAttempt, verifyAssertion, verifyPassword, type AttemptResult } from "./local-auth";
import { decrypt, domainOf, encrypt, getSetting, getSettings, isEmail, logEventOnce, now, randomId, setSetting, sha256hex, workerName } from "./util";

const AUTH_URL = "https://dash.cloudflare.com/oauth2/auth";
const TOKEN_URL = "https://dash.cloudflare.com/oauth2/token";
const REVOKE_URL = "https://dash.cloudflare.com/oauth2/revoke";

// 创建 OAuth client 时需要勾选同样的 scope（见 README / scripts/create-oauth-client.sh）
export const SCOPES = [
  "offline_access", // 获取 refresh token
  "user-details.read",
  "account-settings.read",
  "workers-scripts.metadata_read",
  "zone.read",
  "zone-settings.write",
  "dns.read",
  "dns.write",
  "email-routing-rule.read",
  "email-routing-rule.write",
  "email-sending.read",
  "email-sending.write",
];
// 可选：用于查询外发邮件的投递状态。OAuth 客户端没有勾选时会自动退回不带它的登录。
export const OPTIONAL_SCOPES = ["analytics.read"];

const SESSION_TTL = 30 * 24 * 3600;
const APP_SESSION_TTL = 365 * 24 * 3600; // 手机应用：会话存在钥匙串里，登录一次长期有效
const MEMBER_LINK_TTL = 15 * 60;

interface Tokens {
  access_token: string;
  refresh_token?: string;
  expires_at: number;
  scope?: string;
}

export const oauthConfigured = (env: Env) => Boolean(env.CF_OAUTH_CLIENT_ID && env.CF_OAUTH_CLIENT_SECRET);

// 本地开发判断：wrangler dev 配了自定义域名路由时会改写 URL 的主机名，所以同时看客户端 IP。
// 线上的 CF-Connecting-IP 由 Cloudflare 写入，客户端无法伪造成回环地址。
const LOOPBACK = ["127.0.0.1", "::1", "localhost"];
const isLocal = (c: Context<AppEnv>) =>
  LOOPBACK.includes(new URL(c.req.url).hostname) || LOOPBACK.includes(c.req.header("cf-connecting-ip") ?? "");
const devLogin = (c: Context<AppEnv>) => c.env.DEV_LOGIN === "1" && isLocal(c);

// 线上用 __Host- 前缀（强制 Secure、Path=/、不能设 Domain，子域名无法覆盖）；本地 http 用普通名字
const cookieName = (c: Context<AppEnv>) => (isLocal(c) ? "sid" : "__Host-sid");
// 线上只认 __Host-sid：普通的 sid 能被兄弟子域名用 Domain= 种进来，让你登录到对方的会话（登录 CSRF）。
// 只有本地开发（我们自己设的就是 sid）才接受普通名字
// 手机应用没有 Cookie，用 Authorization: Bearer <会话>（网页发不出这个请求头：跨站带它会先触发预检，而我们不允许跨站）
const readSid = (c: Context<AppEnv>) =>
  c.req.header("authorization")?.match(/^Bearer ([0-9a-f]{64})$/)?.[1] ?? getCookie(c, "__Host-sid") ?? (isLocal(c) ? getCookie(c, "sid") : undefined) ?? null;

// 手机应用把 Cloudflare 授权留在手机的钥匙串里，需要时随请求带上短期 access token：只在这次请求里使用，不保存。
// 请求头名字里有 "token"，Workers 日志会自动打码
const requestCfToken = (c: Context<AppEnv>) => c.req.header("x-cloudflare-token")?.trim() || null;

function redirectUri(c: Context<AppEnv>) {
  return new URL("/auth/callback", c.req.url).toString();
}

async function tokenRequest(env: Env, params: Record<string, string>): Promise<Tokens> {
  const res = await fetch(TOKEN_URL, {
    method: "POST",
    headers: {
      "Content-Type": "application/x-www-form-urlencoded",
      Authorization: "Basic " + btoa(`${env.CF_OAUTH_CLIENT_ID}:${env.CF_OAUTH_CLIENT_SECRET}`),
    },
    body: new URLSearchParams(params),
  });
  const data: any = await res.json().catch(() => ({}));
  if (!res.ok || !data.access_token) {
    const err = new Error(`OAuth token 请求失败：${data.error_description ?? data.error ?? res.status}`) as Error & { code?: string };
    err.code = data.error;
    throw err;
  }
  return {
    access_token: data.access_token,
    refresh_token: data.refresh_token ?? params.refresh_token,
    expires_at: now() + (data.expires_in ?? 3600) - 60,
    scope: data.scope,
  };
}

// 设备列表里显示的名字：手机应用用 X-Device 自报（"iPhone; iOS 27.3"，请求头只能放英文），浏览器从 User-Agent 里认
function deviceName(c: Context<AppEnv>): string {
  const own = c.req.header("x-device")?.replace(/[^\x20-\x7e]/g, "").replace(/;\s*/g, " · ").trim().slice(0, 60);
  if (own) return own;
  const ua = c.req.header("user-agent") ?? "";
  const os = /iPhone/.test(ua) ? "iPhone" : /iPad/.test(ua) ? "iPad" : /Android/.test(ua) ? "Android" : /Mac OS X/.test(ua) ? "macOS" : /Windows/.test(ua) ? "Windows" : /Linux/.test(ua) ? "Linux" : "";
  const browser = /Edg\//.test(ua) ? "Edge" : /OPR\//.test(ua) ? "Opera" : /Firefox\//.test(ua) ? "Firefox" : /Chrome\//.test(ua) ? "Chrome" : /Safari\//.test(ua) ? "Safari" : "";
  return [browser, os].filter(Boolean).join(" · ");
}

async function insertSession(c: Context<AppEnv>, userId: string, email: string | null, tokens: Tokens | null, ttl: number): Promise<string> {
  const sid = randomId(32);
  await c.env.DB.prepare("INSERT INTO sessions (id, user_id, email, tokens, expires_at, created_at, device, last_seen_at) VALUES (?, ?, ?, ?, ?, ?, ?, ?)")
    .bind(await sha256hex(sid), userId, email, tokens ? await encrypt(c.env, JSON.stringify(tokens)) : null, now() + ttl, now(), deviceName(c) || null, now())
    .run();
  return sid;
}

async function createSession(c: Context<AppEnv>, userId: string, email: string | null, tokens: Tokens | null) {
  const sid = await insertSession(c, userId, email, tokens, SESSION_TTL);
  setCookie(c, cookieName(c), sid, { httpOnly: true, secure: !isLocal(c), sameSite: "Lax", path: "/", maxAge: SESSION_TTL });
}

// 写设置的语句（与 util.ts 的 setSetting 等价），用于 DB.batch 一次性原子写入
function settingStmt(env: Env, key: string, value: string | null): D1PreparedStatement {
  return value === null
    ? env.DB.prepare("DELETE FROM settings WHERE key = ?").bind(key)
    : env.DB.prepare("INSERT INTO settings (key, value) VALUES (?, ?) ON CONFLICT(key) DO UPDATE SET value = excluded.value").bind(key, value);
}

// 认领这套邮箱：写入 owner_user_id，并在同一个事务里写入其他设置。
// 其他设置只在 owner_user_id 确实是自己时才写（别人抢先认领时不会覆盖对方的设置）；任何一条失败整体回滚，
// 不会留下"已认领但没有密码"的状态。返回是否认领成功
async function claimOwner(env: Env, ownerId: string, settings: Record<string, string | null>): Promise<boolean> {
  const mine = "(SELECT value FROM settings WHERE key = 'owner_user_id') = ?";
  const stmts = [env.DB.prepare("INSERT OR IGNORE INTO settings (key, value) VALUES ('owner_user_id', ?)").bind(ownerId)];
  for (const [key, value] of Object.entries(settings)) {
    stmts.push(
      value === null
        ? env.DB.prepare(`DELETE FROM settings WHERE key = ? AND ${mine}`).bind(key, ownerId)
        : env.DB.prepare(`INSERT INTO settings (key, value) SELECT ?, ? WHERE ${mine} ON CONFLICT(key) DO UPDATE SET value = excluded.value`).bind(key, value, ownerId),
    );
  }
  await env.DB.batch(stmts);
  return (await getSetting(env, "owner_user_id")) === ownerId;
}

// 认领时要证明操作的人拥有本部署（见 workerAccountId 的 host 参数）；本地开发跳过
const claimHost = (c: Context<AppEnv>) => (c.env.DEV_LOGIN === "1" || isLocal(c) ? undefined : new URL(c.req.url).hostname.toLowerCase());

// 第一个登录的人成为这套邮箱的主人（管理员）。只用于本地开发登录；OAuth 登录见 /callback
async function checkOwner(env: Env, userId: string): Promise<boolean> {
  const owner = await getSetting(env, "owner_user_id");
  if (!owner) {
    await env.DB.prepare("INSERT OR IGNORE INTO settings (key, value) VALUES ('owner_user_id', ?)").bind(userId).run();
    return (await getSetting(env, "owner_user_id")) === userId;
  }
  return owner === userId;
}

// ---------- CSRF：只接受同源的写请求 ----------
// 本应用与公开站同属一个主域，SameSite=Lax 挡不住同站（兄弟子域）的请求，所以显式校验来源。
export async function csrf(c: Context<AppEnv>, next: Next) {
  const m = c.req.method;
  if (m !== "GET" && m !== "HEAD" && m !== "OPTIONS") {
    const site = c.req.header("sec-fetch-site");
    const origin = c.req.header("origin");
    const ok = site ? site === "same-origin" || site === "none" : !origin || origin === new URL(c.req.url).origin;
    if (!ok) return c.json({ error: "跨站请求已被拒绝" }, 403);
    // JSON 接口必须声明 application/json（表单和 text/plain 都属于"简单请求"，可被跨站提交）
    const ct = c.req.header("content-type") ?? "";
    const isUpload = c.req.path === "/api/uploads" || c.req.path === "/api/import";
    if (!isUpload && c.req.path.startsWith("/api/") && m !== "DELETE" && !ct.includes("application/json")) {
      return c.json({ error: "请求格式错误" }, 415);
    }
  }
  await next();
}

export const auth = new Hono<AppEnv>();

// 未捕获的错误：请求体不是合法 JSON 时返回 400；其他错误记进系统事件（设置 → 系统状态），不再只返回一个空白的 500
auth.onError((err, c) => {
  if (err instanceof SyntaxError) return c.json({ error: "请求格式错误" }, 400);
  console.error(err);
  c.executionCtx.waitUntil(logEventOnce(c.env, "api_error", { path: `${c.req.method} ${c.req.routePath || c.req.path}`, error: String(err.message || err).slice(0, 500) }));
  const msg = err.message || "服务器错误";
  // /login、/callback 是浏览器直接打开的页面，用纯文本
  return c.req.method === "GET" ? c.text(msg, 500) : c.json({ error: msg }, 500);
});

auth.get("/login", async (c) => {
  if (devLogin(c)) {
    await checkOwner(c.env, "dev-user");
    await createSession(c, "dev-user", "dev@localhost", null);
    return c.redirect("/");
  }
  if (!oauthConfigured(c.env)) return c.redirect("/");
  const basic = c.req.query("basic") === "1";
  const state = randomId(16);
  setCookie(c, "oauth_state", `${state}.${basic ? 1 : 0}`, { httpOnly: true, secure: true, sameSite: "Lax", path: "/auth", maxAge: 600 });
  const url = new URL(AUTH_URL);
  url.search = new URLSearchParams({
    response_type: "code",
    client_id: c.env.CF_OAUTH_CLIENT_ID!,
    redirect_uri: redirectUri(c),
    scope: (basic ? SCOPES : [...SCOPES, ...OPTIONAL_SCOPES]).join(" "),
    state,
  }).toString();
  return c.redirect(url.toString());
});

auth.get("/callback", async (c) => {
  const { code, state, error, error_description } = c.req.query();
  const [savedState, basic] = (getCookie(c, "oauth_state") ?? "").split(".");
  // OAuth 客户端没有勾选可选权限时，自动用基础权限重试
  if (error === "invalid_scope" && basic !== "1") return c.redirect("/auth/login?basic=1");
  if (error) return c.text(`授权失败：${error_description ?? error}`, 400);
  if (!code || !state || state !== savedState) return c.text("state 校验失败，请重新登录", 400);
  deleteCookie(c, "oauth_state", { path: "/auth" });

  const tokens = await tokenRequest(c.env, { grant_type: "authorization_code", code, redirect_uri: redirectUri(c) });
  const who = await ownerByCloudflare(c, new Cf(tokens.access_token));
  if ("error" in who) return c.text(who.error, 403);
  await createSession(c, who.id, who.email, tokens);
  return c.redirect("/");
});

// 用 Cloudflare 授权证明身份：还没有管理员就认领，已有管理员时必须是同一个 Cloudflare 用户
async function ownerByCloudflare(c: Context<AppEnv>, cf: Cf): Promise<{ id: string; email: string | null; claimed: boolean } | { error: string; code?: string }> {
  const user = await cf.user();
  const taken = { error: "这套邮箱已绑定到另一个 Cloudflare 用户。团队成员请在登录页使用「成员登录」。", code: "other_owner" };
  const owner = await getSetting(c.env, "owner_user_id");
  if (!owner) {
    // 还没有管理员：和首次设置一样，授权的账户必须是部署了本应用、并且拥有当前网址的那个账户，
    // 否则任何人都能用自己的 Cloudflare 账号抢先认领刚部署好的实例
    const strict = c.env.DEV_LOGIN !== "1";
    const accountId = await workerAccountId(c.env, cf, { strict, cache: false, host: claimHost(c) }).catch((e: Error) => e);
    if (accountId instanceof Error) {
      const perm = accountId instanceof CfApiError && (accountId.status === 401 || accountId.status === 403);
      return { error: perm ? "授权缺少「账户设置：读取」「Workers 脚本：读取」权限，无法确认你拥有这套邮箱" : accountId.message };
    }
    if (!(await claimOwner(c.env, user.id, { account_id: accountId, owner_email: user.email ?? null }))) return taken;
    return { id: user.id, email: user.email ?? null, claimed: true };
  }
  // 首次设置时用的 API 令牌读不到用户信息：不知道是不是同一个人，不能说成「另一个用户」
  if (owner.startsWith("token:")) return { error: "这个邮箱是用 API 令牌设置的，请用管理员密码登录" };
  return owner === user.id ? { id: user.id, email: user.email ?? null, claimed: false } : taken;
}

// 手机应用登录：带上手机刚拿到的 Cloudflare access token，换一个本邮箱的会话。
// 刚部署好时顺便认领；换手机时重新授权一次就能连回来。access token 不保存
auth.post("/app/session", async (c) => {
  const attempt = await takeAttempt(c.env, clientIp(c), { kind: "app" });
  if (attempt !== "ok") return limited(c, attempt);
  const token = requestCfToken(c);
  if (!token) return c.json({ error: "缺少 Cloudflare 授权" }, 400);
  const who = await ownerByCloudflare(c, new Cf(token)).catch((e) => {
    if (e instanceof CfApiError && (e.status === 401 || e.status === 403)) return { error: "Cloudflare 授权无效或已过期，请重新授权" };
    throw e;
  });
  if ("error" in who) return c.json(who, 403);
  const session = await insertSession(c, who.id, who.email, null, APP_SESSION_TTL);
  return c.json({ session, expiresAt: now() + APP_SESSION_TTL, email: who.email, claimed: who.claimed });
});

// 生成代码或点了确认之后，账户可能已经换人或停用
async function stillAllowed(env: Env, userId: string): Promise<boolean> {
  if (userId.startsWith("member:")) return Boolean(await env.DB.prepare("SELECT 1 FROM members WHERE id = ? AND disabled = 0").bind(userId.slice(7)).first());
  return (await getSetting(env, "owner_user_id")) === userId;
}

// 用手机扫码登录网页版。登录页自己生成随机数，二维码里只放它的哈希；手机确认时登记这个哈希（见 routes/devices.ts），
// 登录页每隔两三秒拿随机数来换会话。看到二维码的人算不出随机数，抢不走登录；手机确认之前这里不写数据库
auth.post("/web-login", async (c) => {
  const { secret } = await c.req.json<{ secret?: string }>().catch(() => ({}) as { secret?: string });
  if (!/^[0-9a-f]{64}$/.test(String(secret ?? ""))) return c.json({ error: "请求格式错误" }, 400);
  const hash = "web:" + (await sha256hex(secret!));
  if (!(await c.env.DB.prepare("SELECT 1 FROM pairings WHERE hash = ? AND expires_at > ?").bind(hash, now()).first())) return c.json({ ok: false });
  const row = await c.env.DB.prepare("DELETE FROM pairings WHERE hash = ? RETURNING user_id, email").bind(hash).first<{ user_id: string; email: string | null }>();
  if (!row) return c.json({ ok: false });
  if (!(await stillAllowed(c.env, row.user_id))) return c.json({ error: "这个账户已经不能登录" }, 403);
  await createSession(c, row.user_id, row.email, null);
  return c.json({ ok: true });
});

// 扫码登录：已登录的网页或手机生成一次性代码（见 routes/devices.ts），新设备扫码后来这里换会话。
// 代码是 32 字节随机数，猜不出来；只能用一次，两分钟有效
auth.post("/pair", async (c) => {
  const { code } = await c.req.json<{ code?: string }>().catch(() => ({}) as { code?: string });
  if (!/^[0-9a-f]{64}$/.test(String(code ?? ""))) return c.json({ error: "二维码不对，请重新扫一次" }, 400);
  const row = await c.env.DB.prepare("DELETE FROM pairings WHERE hash = ? RETURNING user_id, email, expires_at").bind(await sha256hex(code!)).first<{ user_id: string; email: string | null; expires_at: number }>();
  if (!row || row.expires_at < now()) return c.json({ error: "二维码已失效，请在原来的设备上重新生成" }, 400);
  if (!(await stillAllowed(c.env, row.user_id))) return c.json({ error: "这个账户已经不能登录" }, 403);
  const session = await insertSession(c, row.user_id, row.email, null, APP_SESSION_TTL);
  return c.json({ session, expiresAt: now() + APP_SESSION_TTL, email: row.email });
});

// ---------- 不依赖 OAuth 的管理员登录 ----------
const clientIp = (c: Context<AppEnv>) => c.req.header("cf-connecting-ip") ?? "unknown";
const limited = (c: Context<AppEnv>, r: AttemptResult) =>
  c.json(
    {
      error:
        r === "global"
          ? "最近有大量失败的登录尝试，密码登录暂停 15 分钟。可以用通行密钥登录，或点「忘记密码」用 Cloudflare API 令牌重设"
          : "尝试次数太多，请 15 分钟后再试",
    },
    429,
  );
const rpOf = (c: Context<AppEnv>) => {
  const u = new URL(c.req.url);
  return { rpId: u.hostname, origin: u.origin };
};

// 首次设置：粘贴 API 令牌 + 设置管理员密码。
// 令牌必须能看到部署了本 Worker 的账户——这就证明了操作的人是账户主人，别人无法抢先认领。
auth.post("/setup", async (c) => {
  const body = await c.req.json<{ token?: string; password?: string }>().catch(() => ({}) as { token?: string; password?: string });
  if (await getSetting(c.env, "owner_user_id")) return c.json({ error: "管理员已经设置过了，请直接登录" }, 409);
  const bad = passwordProblem(body.password);
  if (bad) return c.json({ error: bad }, 400);
  const token = String(body.token ?? "").trim();
  if (!/^[\w.-]{20,}$/.test(token)) return c.json({ error: "API 令牌格式不对，请粘贴完整的令牌" }, 400);
  // 还要确认当前网址属于令牌所在的账户：只凭"账户里有同名 Worker"，别人在自己账户里建个同名 Worker 就能抢先认领
  const checked = await checkApiToken(c.env, token, true, claimHost(c)).catch((e: Error) => e);
  if (checked instanceof Error) return c.json({ error: checked.message }, 400);
  const { ownerId, email, accountId, warnings, missing } = checked;
  // 认领和所有设置在一个事务里写入
  const claimed = await claimOwner(c.env, ownerId, {
    account_id: accountId,
    owner_email: email,
    cf_api_token: await encrypt(c.env, token),
    admin_password: await hashPassword(body.password!),
    cf_token_missing: JSON.stringify(missing),
  });
  if (!claimed) return c.json({ error: "管理员已经设置过了，请直接登录" }, 409);
  await createSession(c, ownerId, email, null);
  return c.json({ ok: true, warnings });
});

auth.post("/password", async (c) => {
  const ip = clientIp(c);
  const attempt = await takeAttempt(c.env, ip, { global: true });
  if (attempt !== "ok") return limited(c, attempt);
  const { password } = await c.req.json<{ password?: string }>().catch(() => ({}) as { password?: string });
  const st = await getSettings(c.env, ["owner_user_id", "admin_password", "owner_email"]);
  if (!st.owner_user_id || !st.admin_password) return c.json({ error: "还没有设置管理员密码" }, 400);
  if (!(await verifyPassword(String(password ?? ""), st.admin_password))) return c.json({ error: "密码不正确" }, 401);
  await clearFailures(c.env, ip, { global: true });
  await createSession(c, st.owner_user_id, st.owner_email, null);
  return c.json({ ok: true });
});

// 忘记密码：用同一个 Cloudflare 账户的 API 令牌证明身份后重设
auth.post("/reset", async (c) => {
  const ip = clientIp(c);
  const attempt = await takeAttempt(c.env, ip);
  if (attempt !== "ok") return limited(c, attempt);
  const body = await c.req.json<{ token?: string; password?: string }>().catch(() => ({}) as { token?: string; password?: string });
  const st = await getSettings(c.env, ["owner_user_id", "owner_email", "account_id"]);
  if (!st.owner_user_id) return c.json({ error: "还没有设置管理员，请先完成首次设置" }, 400);
  const bad = passwordProblem(body.password);
  if (bad) return c.json({ error: bad }, 400);
  const token = String(body.token ?? "").trim();
  // 还没记下账户（早期通过 OAuth 认领的实例）时，和首次设置一样要确认当前网址属于令牌所在的账户
  const host = st.account_id ? undefined : claimHost(c);
  const checked = /^[\w.-]{20,}$/.test(token) ? await checkApiToken(c.env, token, true, host).catch((e: Error) => e) : new Error("API 令牌格式不对，请粘贴完整的令牌");
  if (checked instanceof Error) return c.json({ error: checked.message }, 400);
  if (st.account_id && checked.accountId !== st.account_id) return c.json({ error: "这个令牌属于另一个 Cloudflare 账户" }, 400);
  // 重设是被盗后的找回途径：旧会话和通行密钥（可能是别人添加的）全部失效。一个事务里完成
  await c.env.DB.batch([
    settingStmt(c.env, "admin_password", await hashPassword(body.password!)),
    settingStmt(c.env, "cf_api_token", await encrypt(c.env, token)),
    settingStmt(c.env, "cf_token_missing", JSON.stringify(checked.missing)),
    ...(st.account_id ? [] : [settingStmt(c.env, "account_id", checked.accountId)]),
    c.env.DB.prepare("DELETE FROM push_subs WHERE session_id IN (SELECT id FROM sessions WHERE user_id = ?)").bind(st.owner_user_id),
    c.env.DB.prepare("DELETE FROM sessions WHERE user_id = ?").bind(st.owner_user_id),
    c.env.DB.prepare("DELETE FROM passkeys WHERE user_id = ?").bind(st.owner_user_id),
  ]);
  await clearFailures(c.env, ip);
  await createSession(c, st.owner_user_id, st.owner_email, null);
  return c.json({ ok: true, warnings: checked.warnings });
});

auth.post("/passkey/begin", async (c) => {
  // 每次都会写一条 challenge：按 IP 限流，避免被用来刷 D1 写入额度
  const attempt = await takeAttempt(c.env, clientIp(c), { kind: "challenge" });
  if (attempt !== "ok") return limited(c, attempt);
  const owner = await getSetting(c.env, "owner_user_id");
  const { results } = owner ? await c.env.DB.prepare("SELECT id FROM passkeys WHERE user_id = ?").bind(owner).all<{ id: string }>() : { results: [] };
  if (!results.length) return c.json({ error: "还没有添加通行密钥" }, 400);
  return c.json({ challenge: await newChallenge(c.env, "login"), rpId: rpOf(c).rpId, allowCredentials: results.map((r) => r.id) });
});

auth.post("/passkey/finish", async (c) => {
  const ip = clientIp(c);
  const attempt = await takeAttempt(c.env, ip);
  if (attempt !== "ok") return limited(c, attempt);
  const body = await c.req.json<{ id: string; clientDataJSON: string; authenticatorData: string; signature: string }>().catch(() => null);
  if (!body || typeof body !== "object") return c.json({ error: "请求格式错误" }, 400);
  const st = await getSettings(c.env, ["owner_user_id", "owner_email"]);
  const row = await c.env.DB.prepare("SELECT id, user_id, public_key, alg, sign_count FROM passkeys WHERE id = ?")
    .bind(String(body.id ?? ""))
    .first<{ id: string; user_id: string; public_key: string; alg: number; sign_count: number }>();
  if (!row || row.user_id !== st.owner_user_id) return c.json({ error: "这个通行密钥不属于管理员" }, 401);
  const { rpId, origin } = rpOf(c);
  try {
    const count = await verifyAssertion(c.env, body, { jwk: JSON.parse(row.public_key), alg: row.alg, signCount: row.sign_count }, rpId, origin);
    await c.env.DB.prepare("UPDATE passkeys SET sign_count = ?, last_used_at = ? WHERE id = ?").bind(count, now(), row.id).run();
  } catch (e: any) {
    return c.json({ error: e.message }, 401);
  }
  await clearFailures(c.env, ip);
  await createSession(c, row.user_id, st.owner_email, null);
  return c.json({ ok: true });
});

// 检查 API 令牌：能找到部署了本 Worker 的账户；顺便检查读取域名的权限。
// strict：必须真的找到本 Worker（本地开发时 Worker 可能还没部署，放宽）
// host：认领时传入当前网址的主机名，账户还必须拥有这个地址（见 workerAccountId）
export async function checkApiToken(env: Env, token: string, strict: boolean, host?: string) {
  const cf = new Cf(token);
  const user = await cf.user().catch(() => null);
  const verify = await cf.get<{ id: string; status: string }>("/user/tokens/verify").catch(() => null);
  if (verify && verify.status !== "active") throw new Error("这个令牌已停用或过期");
  let accountId: string;
  try {
    accountId = await workerAccountId(env, cf, { strict: strict && env.DEV_LOGIN !== "1", cache: false, host });
  } catch (e: any) {
    throw new Error(
      e instanceof CfApiError && (e.status === 401 || e.status === 403)
        ? "令牌无效，或者缺少「账户设置：读取」「Workers 脚本：读取」权限"
        : e.message,
    );
  }
  const warnings: string[] = [];
  const zones = await cf.get<{ id: string }[]>(`/zones?account.id=${accountId}&per_page=1`).catch(() => null);
  const missing = zones ? await missingPermissions(cf, zones[0]?.id) : ["Zone · Read"];
  if (missing.length) warnings.push(missingText(missing));
  const ownerId = user?.id ?? `token:${verify?.id ?? (await sha256hex(token)).slice(0, 24)}`;
  return { ownerId, email: user?.email ?? null, accountId, warnings, missing };
}

// 用只读请求探测令牌缺少哪些权限（模板链接里的权限可能没被选上，或者用户手动创建时漏了）。
// 只判断"完全没有这项权限"：有编辑权限就一定能读
export async function missingPermissions(cf: Cf, zoneId: string | undefined): Promise<string[]> {
  if (!zoneId) return [];
  const probes: [string, string][] = [
    [`/zones/${zoneId}/dns_records?per_page=1`, "DNS · Edit"],
    [`/zones/${zoneId}/email/routing/rules/catch_all`, "Email Routing Rules · Edit"],
    [`/zones/${zoneId}/email/routing`, "Zone Settings · Edit"],
  ];
  const out: string[] = [];
  await Promise.all(probes.map(([path, perm]) => cf.get(path).catch((e) => isPermissionError(e) && out.push(perm))));
  return probes.map(([, p]) => p).filter((p) => out.includes(p));
}

export const missingText = (missing: string[]) =>
  `令牌缺少这些权限：${missing.join("、")}。在 Cloudflare「我的个人资料 → API 令牌」里编辑这个令牌补上即可（令牌本身不变，不用重新粘贴）`;

// ---------- 团队成员：邮件登录链接 ----------

auth.post("/magic", async (c) => {
  // 每次都可能发一封邮件：按 IP 限流，匿名请求不能刷光发信额度
  const attempt = await takeAttempt(c.env, clientIp(c), { kind: "magic" });
  if (attempt !== "ok") return limited(c, attempt);
  const { email } = await c.req.json<{ email: string }>().catch(() => ({ email: "" }));
  const addr = (email ?? "").trim().toLowerCase();
  // 无论成员是否存在都返回同样的结果，避免被用来探测成员名单
  const generic = c.json({ ok: true });
  if (!isEmail(addr)) return generic;
  const member = await c.env.DB.prepare(
    "SELECT id, name, (SELECT value FROM settings WHERE key = 'pref_member_login') AS pref FROM members WHERE email = ? AND disabled = 0",
  ).bind(addr).first<{ id: string; name: string | null; pref: string | null }>();
  if (!member || member.pref === "off") return generic;
  // 同一成员 1 分钟内只发一次。login_tokens 没有创建时间，用过期时间反推：只看最近 60 秒内创建、还没用过的登录链接，
  // 不能把邀请链接（7 天有效）和已经用掉的链接算进去，否则被邀请后 7 天内都拿不到登录链接
  const t = now();
  const recent = await c.env.DB.prepare("SELECT 1 FROM login_tokens WHERE member_id = ? AND used = 0 AND expires_at > ? AND expires_at <= ? LIMIT 1")
    .bind(member.id, t + MEMBER_LINK_TTL - 60, t + MEMBER_LINK_TTL)
    .first();
  if (recent) return generic;
  const token = randomId(32);
  await c.env.DB.prepare("INSERT INTO login_tokens (hash, member_id, expires_at) VALUES (?, ?, ?)")
    .bind(await sha256hex(token), member.id, t + MEMBER_LINK_TTL)
    .run();
  const link = new URL(`/auth/magic/${token}`, c.req.url).toString();
  c.executionCtx.waitUntil(
    sendSystemMail(c.env, addr, "登录 Mailcabin", `你好${member.name ? " " + member.name : ""}：\n\n点击下面的链接登录（15 分钟内有效，只能使用一次）：\n${link}\n\n如果不是你本人操作，请忽略这封邮件。`).catch((e) =>
      console.warn("magic link send failed", e),
    ),
  );
  return generic;
});

// 打开登录链接只显示确认页，点按钮（POST）才真正登录：
// 邮件里藏的 <img src="/auth/magic/..."> 之类的请求不能悄悄把当前登录的账户换掉
auth.get("/magic/:token", async (c) => {
  const en = !/^zh/i.test(c.req.header("accept-language") ?? "");
  const t = en
    ? { title: "Sign in to Mailcabin", btn: "Sign in", note: "This link can be used once and expires in 15 minutes." }
    : { title: "登录 Mailcabin", btn: "登录", note: "这个链接只能使用一次，15 分钟内有效。" };
  return c.html(
    `<!doctype html><html lang="${en ? "en" : "zh-CN"}"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1"><title>${t.title}</title>
<style>body{font:15px/1.6 system-ui,-apple-system,"Segoe UI","PingFang SC","Microsoft YaHei",sans-serif;background:#f3f4f7;color:#1f2329;display:grid;place-items:center;min-height:100vh;margin:0}
main{background:#fff;border-radius:16px;padding:32px 28px;max-width:360px;width:calc(100% - 32px);box-shadow:0 10px 30px -12px rgba(15,23,42,.18);text-align:center}
h1{font-size:18px;margin:0 0 18px}button{font:inherit;font-weight:600;color:#fff;background:#2f6bff;border:0;border-radius:10px;padding:11px 0;width:100%;cursor:pointer}
p{color:#6b7280;font-size:13px;margin:14px 0 0}</style></head>
<body><main><h1>${t.title}</h1><form method="post"><button type="submit">${t.btn}</button></form><p>${t.note}</p></main></body></html>`,
    200,
    { "Content-Security-Policy": "default-src 'none'; style-src 'unsafe-inline'; form-action 'self'; frame-ancestors 'none'", "Referrer-Policy": "no-referrer", "Cache-Control": "no-store" },
  );
});

auth.post("/magic/:token", async (c) => {
  const hash = await sha256hex(c.req.param("token"));
  const row = await c.env.DB.prepare(
    "UPDATE login_tokens SET used = 1 WHERE hash = ? AND used = 0 AND expires_at > ? RETURNING member_id",
  ).bind(hash, now()).first<{ member_id: string }>();
  if (!row) return c.text("登录链接无效或已过期，请重新获取。", 400);
  const m = await c.env.DB.prepare("SELECT id, email FROM members WHERE id = ? AND disabled = 0").bind(row.member_id).first<{ id: string; email: string }>();
  if (!m) return c.text("该成员已被停用。", 403);
  await c.env.DB.prepare("UPDATE members SET last_login_at = ? WHERE id = ?").bind(now(), m.id).run();
  await createSession(c, "member:" + m.id, m.email, null);
  return c.redirect("/");
});

// 系统邮件（登录链接、邀请）：用设置里的系统发件地址，默认第一个已开通发件的域名
export async function sendSystemMail(env: Env, to: string, subject: string, text: string): Promise<void> {
  let from = await getSetting(env, "system_from");
  let provider: Provider = "none";
  if (from) {
    provider = (await env.DB.prepare("SELECT send_provider FROM domains WHERE name = ?").bind(domainOf(from)).first<{ send_provider: Provider }>())?.send_provider ?? "none";
  }
  if (!from || provider === "none") {
    const d = await env.DB.prepare("SELECT name, send_provider FROM domains WHERE send_provider != 'none' ORDER BY send_status = 'active' DESC, name LIMIT 1").first<{ name: string; send_provider: Provider }>();
    if (!d) throw new Error("没有可用的发件域名");
    from = `noreply@${d.name}`;
    provider = d.send_provider;
  }
  await sendVia(env, provider, { from: { email: from, name: "Mailcabin" }, to: [to], cc: [], bcc: [], subject, text, headers: {}, attachments: [] });
}

auth.post("/logout", async (c) => {
  const sid = readSid(c);
  if (sid) {
    const id = await sha256hex(sid);
    const row = await c.env.DB.prepare("SELECT tokens FROM sessions WHERE id = ?").bind(id).first<{ tokens: string | null }>();
    if (row?.tokens && oauthConfigured(c.env)) {
      try {
        const t: Tokens = JSON.parse(await decrypt(c.env, row.tokens));
        c.executionCtx.waitUntil(
          fetch(REVOKE_URL, {
            method: "POST",
            headers: {
              "Content-Type": "application/x-www-form-urlencoded",
              Authorization: "Basic " + btoa(`${c.env.CF_OAUTH_CLIENT_ID}:${c.env.CF_OAUTH_CLIENT_SECRET}`),
            },
            body: new URLSearchParams({ token: t.refresh_token ?? t.access_token }),
          }).catch(() => {}),
        );
      } catch {}
    }
    await c.env.DB.batch([c.env.DB.prepare("DELETE FROM push_subs WHERE session_id = ?").bind(id), c.env.DB.prepare("DELETE FROM sessions WHERE id = ?").bind(id)]);
  }
  deleteCookie(c, "__Host-sid", { path: "/", secure: true });
  deleteCookie(c, "sid", { path: "/" });
  // 邮件正文、附件按 private, max-age 缓存在浏览器里：退出时一并清掉（公用电脑上下一个人看不到）
  c.header("Clear-Site-Data", '"cache"');
  return c.json({ ok: true });
});

// ---------- 会话 ----------

interface SessionRow {
  id: string;
  user_id: string;
  email: string | null;
  tokens: string | null;
  owner: string | null;
  m_scope: string | null;
  m_disabled: number | null;
  api: number;
  last_seen_at: number | null;
}

export async function loadSession(c: Context<AppEnv>): Promise<Session | null> {
  const sid = readSid(c);
  if (!sid) return null;
  // 会话、主人设置、成员信息一次查询取回（每个请求都要执行，必须只有一次往返）
  const row = await c.env.DB.prepare(
    `SELECT s.id, s.user_id, s.email, s.tokens, s.last_seen_at, (SELECT value FROM settings WHERE key = 'owner_user_id') AS owner,
       EXISTS (SELECT 1 FROM settings WHERE key = 'cf_api_token') AS api,
       m.scope AS m_scope, m.disabled AS m_disabled
     FROM sessions s LEFT JOIN members m ON s.user_id LIKE 'member:%' AND m.id = substr(s.user_id, 8)
     WHERE s.id = ? AND s.expires_at > ?`,
  )
    .bind(await sha256hex(sid), now())
    .first<SessionRow>();
  if (!row) return null;
  // 最近使用时间：每小时最多写一次。手机应用（Bearer）用着就一直有效，不会过一年突然要重新登录
  if (now() - (row.last_seen_at ?? 0) > 3600) {
    const extend = c.req.header("authorization") ? now() + APP_SESSION_TTL : 0;
    c.executionCtx.waitUntil(c.env.DB.prepare("UPDATE sessions SET last_seen_at = ?, expires_at = MAX(expires_at, ?) WHERE id = ?").bind(now(), extend, row.id).run().catch(() => {}));
  }
  if (row.user_id.startsWith("member:")) {
    if (row.m_scope === null || row.m_disabled) return null;
    return { id: row.id, userId: row.user_id, email: row.email, role: "member", scope: parseScope(row.m_scope), hasCfToken: false };
  }
  // 管理员必须仍是主人（防止换绑后旧会话继续有效）
  if (row.owner && row.owner !== row.user_id) return null;
  return { id: row.id, userId: row.user_id, email: row.email, role: "admin", scope: FULL, hasCfToken: Boolean(row.tokens) || Boolean(row.api) || Boolean(requestCfToken(c)) || devLogin(c), tokens: row.tokens };
}

export async function requireSession(c: Context<AppEnv>, next: Next) {
  const session = await loadSession(c);
  if (!session) return c.json({ error: "未登录" }, 401);
  c.set("session", session);
  await next();
}

export async function requireAdmin(c: Context<AppEnv>, next: Next) {
  if (c.get("session")?.role !== "admin") return c.json({ error: "只有管理员可以进行此操作" }, 403);
  await next();
}

// 取可用的 access token：过期时用 refresh token 换新。
// 用"条件更新"避免并发刷新互相覆盖。并发的两个请求可能同时拿同一个 refresh token 去换：
// - 先换到的写入成功；后写的条件更新影响 0 行，重新读取，用对方存下的新 token
// - Cloudflare 轮换 refresh token，后换的会收到 invalid_grant：先等一下看会话里的 token 有没有被对方更新，有就用新的
// 只有确认 refresh token 本身失效时才清掉它（之后不再反复重试），返回 null 让用户重新登录
const sleep = (ms: number) => new Promise((r) => setTimeout(r, ms));
async function accessTokenFor(env: Env, sessionId: string): Promise<{ token: string; scope?: string } | null> {
  const read = async () => (await env.DB.prepare("SELECT tokens FROM sessions WHERE id = ?").bind(sessionId).first<{ tokens: string | null }>())?.tokens ?? null;
  for (let attempt = 0; attempt < 3; attempt++) {
    const enc = await read();
    if (!enc) return null;
    let tokens: Tokens;
    try {
      tokens = JSON.parse(await decrypt(env, enc));
    } catch {
      return null;
    }
    if (tokens.expires_at > now()) return { token: tokens.access_token, scope: tokens.scope };
    if (!tokens.refresh_token) return null;
    let fresh: Tokens;
    try {
      fresh = await tokenRequest(env, { grant_type: "refresh_token", refresh_token: tokens.refresh_token });
    } catch (e: any) {
      if (e?.code !== "invalid_grant") return null;
      // 可能是另一个请求刚用同一个 refresh token 换过（旧的随即作废），它的写入稍后才到
      let changed = false;
      for (let i = 0; i < 3 && !changed; i++) {
        await sleep(300);
        changed = (await read()) !== enc;
      }
      if (changed) continue;
      delete tokens.refresh_token;
      const res = await env.DB.prepare("UPDATE sessions SET tokens = ? WHERE id = ? AND tokens = ?")
        .bind(await encrypt(env, JSON.stringify(tokens)), sessionId, enc)
        .run();
      if (!res.meta.changes) continue; // 恰好被别的请求更新了：重新读取
      return null;
    }
    fresh.scope ??= tokens.scope;
    const res = await env.DB.prepare("UPDATE sessions SET tokens = ? WHERE id = ? AND tokens = ?")
      .bind(await encrypt(env, JSON.stringify(fresh)), sessionId, enc)
      .run();
    if (res.meta.changes) return { token: fresh.access_token, scope: fresh.scope };
    // 另一个请求已经刷新过：下一轮重新读取，用它存下的 token
  }
  return null;
}

export async function cfClient(c: Context<AppEnv>): Promise<Cf> {
  const s = c.get("session");
  if (s.role !== "admin") throw new ReauthError("只有管理员可以管理域名");
  const own = requestCfToken(c);
  if (own) return new Cf(own);
  if (devLogin(c) && c.env.DEV_CF_API_TOKEN) return new Cf(c.env.DEV_CF_API_TOKEN);
  const api = await apiTokenCf(c.env);
  if (api) return api;
  const t = await accessTokenFor(c.env, s.id);
  if (!t) throw new ReauthError();
  return new Cf(t.token);
}

// 只读取已保存的授权范围，不刷新 token（刷新要访问 Cloudflare，会让页面变慢）
export async function sessionTokenScope(c: Context<AppEnv>): Promise<string | null> {
  const enc = c.get("session").tokens;
  if (!enc) return null;
  try {
    return (JSON.parse(await decrypt(c.env, enc)) as Tokens).scope ?? null;
  } catch {
    return null;
  }
}

// 首次设置时保存的 API 令牌（不需要 OAuth）
export async function apiTokenCf(env: Env): Promise<Cf | null> {
  const enc = await getSetting(env, "cf_api_token");
  if (!enc) return null;
  try {
    return new Cf(await decrypt(env, enc));
  } catch {
    return null;
  }
}

// 定时任务没有请求上下文：优先用 API 令牌，否则用管理员最近一次的 OAuth 会话
export async function ownerCf(env: Env): Promise<{ cf: Cf; scope?: string } | null> {
  const api = await apiTokenCf(env);
  if (api) return { cf: api };
  const owner = await getSetting(env, "owner_user_id");
  if (!owner) return null;
  const { results } = await env.DB.prepare(
    "SELECT id FROM sessions WHERE user_id = ? AND tokens IS NOT NULL AND expires_at > ? ORDER BY created_at DESC LIMIT 3",
  ).bind(owner, now()).all<{ id: string }>();
  for (const r of results) {
    const t = await accessTokenFor(env, r.id);
    if (t) return { cf: new Cf(t.token), scope: t.scope };
  }
  return null;
}

export class ReauthError extends Error {
  constructor(msg = "Cloudflare 授权已过期，请重新登录") {
    super(msg);
  }
}

// 找到部署了本 Worker 的账户：catch-all 只能投递给同账户的 Worker，发件绑定也属于该账户。
// host：认领（首次设置 / 第一次 OAuth 登录）时传入当前网址的主机名。"账户里有同名 Worker"谁都能做到，
// 所以账户还必须拥有这个地址，才算证明了操作的人是这套部署的主人
export async function workerAccountId(env: Env, cf: Cf, opts: { strict?: boolean; cache?: boolean; host?: string } = {}): Promise<string> {
  const cached = opts.cache === false ? null : await getSetting(env, "account_id");
  if (cached) return cached;
  const accounts = await cf.accounts();
  const names = [...new Set([await workerName(env), env.WORKER_NAME])];
  let unproven = false;
  for (const a of accounts) {
    for (const name of names) {
      if (await cf.workerExists(a.id, name).catch(() => false)) {
        if (opts.host && !(await hostInAccount(cf, a.id, opts.host))) {
          unproven = true;
          break; // 换下一个账户
        }
        if (opts.cache !== false) await setSetting(env, "account_id", a.id);
        return a.id;
      }
    }
  }
  if (unproven) {
    throw new Error(
      `无法确认当前网址 ${opts.host} 属于部署了本应用的 Cloudflare 账户。请用该账户授权（API 令牌需要「Workers 脚本：读取」「区域：读取」权限），并通过它的 workers.dev 地址或在该账户中已激活的域名打开本页面`,
    );
  }
  if (accounts.length === 1 && !opts.strict) return accounts[0].id; // 本地开发时 Worker 尚未部署
  throw new Error(
    `在你授权的账户中没有找到名为 ${names.join(" 或 ")} 的 Worker。请授权部署了本应用的那个账户；如果部署时改了 Worker 名称，请先通过 workers.dev 地址打开一次本应用，或把变量 WORKER_NAME 改成新名称`,
  );
}

// 当前网址是否属于这个账户：
// - <名称>.<子域>.workers.dev：子域是该账户的 workers.dev 子域
// - 其他地址：是该账户里 Workers 自定义域名，或者属于该账户里已激活的区域（待激活的区域谁都能添加，不能作为证明）
async function hostInAccount(cf: Cf, accountId: string, host: string): Promise<boolean> {
  const wd = host.match(/^[a-z0-9-]+\.([a-z0-9-]+)\.workers\.dev$/);
  if (wd) {
    const sub = await cf.get<{ subdomain?: string }>(`/accounts/${accountId}/workers/subdomain`).catch(() => null);
    return sub?.subdomain?.toLowerCase() === wd[1];
  }
  const domains = await cf.get<{ hostname?: string }[]>(`/accounts/${accountId}/workers/domains?hostname=${encodeURIComponent(host)}`).catch(() => null);
  if (domains?.some((d) => d.hostname?.toLowerCase() === host)) return true;
  const zones = await cf.zones(accountId).catch(() => null);
  return Boolean(zones?.some((z) => z.status === "active" && (host === z.name.toLowerCase() || host.endsWith("." + z.name.toLowerCase()))));
}

export async function purgeExpiredSessions(env: Env): Promise<void> {
  await env.DB.batch([
    env.DB.prepare("DELETE FROM sessions WHERE expires_at < ?").bind(now()),
    env.DB.prepare("DELETE FROM login_tokens WHERE expires_at < ?").bind(now() - 86400),
    // 限流计数：窗口已过的行不再起作用（之前只在登录成功时清理）
    env.DB.prepare("DELETE FROM auth_attempts WHERE reset_at <= ?").bind(now()),
  ]);
}
