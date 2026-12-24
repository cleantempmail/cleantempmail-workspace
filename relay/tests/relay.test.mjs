// 推送中转的测试：用假的苹果推送服务器检查请求内容和签名。运行：npm run relay:test
import assert from "node:assert/strict";
import { generateKeyPairSync, verify } from "node:crypto";
import { createServer } from "node:http";
import { after, before, test } from "node:test";
import { build } from "esbuild";
import { convertV4MiniflareOptions, Miniflare } from "miniflare";

const { privateKey, publicKey } = generateKeyPairSync("ec", { namedCurve: "P-256" });
const TOKEN = "ab".repeat(32);
let mf, apns, reply, seen;

before(async () => {
  apns = createServer(async (req, res) => {
    let body = "";
    for await (const c of req) body += c;
    seen.push({ path: req.url, headers: req.headers, body: JSON.parse(body) });
    res.writeHead(reply.status, { "Content-Type": "application/json" }).end(reply.reason ? JSON.stringify({ reason: reply.reason }) : "");
  });
  await new Promise((r) => apns.listen(0, "127.0.0.1", r));
  const out = await build({ entryPoints: [new URL("../src/index.ts", import.meta.url).pathname], bundle: true, format: "esm", write: false });
  mf = new Miniflare(
    convertV4MiniflareOptions({
      modules: true, script: out.outputFiles[0].text, compatibilityDate: "2026-10-01", kvNamespaces: ["CACHE"],
      ratelimits: { LIMIT: { namespace_id: "1", simple: { limit: 5, period: 60 } } },
      bindings: {
        APNS_KEY: privateKey.export({ type: "pkcs8", format: "pem" }), APNS_KEY_ID: "KEY1234567", APNS_TEAM_ID: "TEAM123456", APNS_TOPIC: "com.example.app",
        SEAL_KEY: "0123456789abcdef0123456789abcdef", APNS_HOST: `http://127.0.0.1:${apns.address().port}`,
      },
    }),
  );
  await mf.ready;
});
after(async () => {
  await mf?.dispose();
  apns?.close();
});

const post = (url, init = {}) => mf.dispatchFetch(url, { method: "POST", ...init });
async function register(token = TOKEN, env = "sandbox") {
  const r = await post("https://relay.test/register", { body: JSON.stringify({ token, env }), headers: { "cf-connecting-ip": token.slice(0, 8) } });
  return { status: r.status, ...(await r.json()) };
}
// 和邮箱服务的 notifyNewMail 发出的请求一样：空内容 + Web Push 的请求头
const notify = (endpoint) => post(endpoint, { headers: { TTL: "86400", Urgency: "high", Topic: "new-mail", Authorization: "vapid t=x, k=y" } });

test("登记后得到网址，里面看不出推送标识；同一台手机每次都相同，不同手机、不同环境不同", async () => {
  const [a, b, other, prod] = [await register(), await register(), await register("ba".repeat(32)), await register(TOKEN, "production")];
  assert.match(a.endpoint, /^https:\/\/relay\.test\/p\/[\w-]+$/);
  assert.ok(!a.endpoint.includes(TOKEN));
  assert.equal(a.endpoint, b.endpoint);
  assert.equal(new Set([a.endpoint, other.endpoint, prod.endpoint]).size, 3);
  assert.notEqual(a.endpoint.split("/p/")[1].slice(0, 16), other.endpoint.split("/p/")[1].slice(0, 16), "不同内容的随机数不同");
  assert.equal((await register("zz")).status, 400);
  assert.equal((await register(TOKEN, "other")).status, 400);
});

test("访问网址就通知手机：签名正确，内容只说有新邮件", async () => {
  seen = [];
  reply = { status: 200 };
  const { endpoint } = await register("cd".repeat(32));
  assert.equal((await notify(endpoint)).status, 201);
  assert.equal((await notify(endpoint)).status, 201);
  const [r, again] = seen;
  assert.equal(r.path, `/3/device/${"cd".repeat(32)}`);
  assert.equal(r.headers["apns-topic"], "com.example.app");
  assert.equal(r.headers["apns-push-type"], "alert");
  assert.deepEqual(r.body, { aps: { alert: { title: "Mailcabin", "loc-key": "NEW_MAIL" }, sound: "default", "mutable-content": 1 } });
  const [h, p, s] = r.headers.authorization.replace("bearer ", "").split(".");
  assert.deepEqual(JSON.parse(Buffer.from(h, "base64url")), { alg: "ES256", kid: "KEY1234567" });
  assert.equal(JSON.parse(Buffer.from(p, "base64url")).iss, "TEAM123456");
  assert.ok(verify("sha256", Buffer.from(`${h}.${p}`), { key: publicKey, dsaEncoding: "ieee-p1363" }, Buffer.from(s, "base64url")));
  assert.equal(again.headers.authorization, r.headers.authorization, "签名重复使用，不会每次都换");
});

test("应用被删后返回 410，邮箱服务据此删掉登记；临时故障不会误删", async () => {
  const { endpoint } = await register("ef".repeat(32));
  for (const [status, reason, want] of [[410, "Unregistered", 410], [400, "BadDeviceToken", 410], [500, "InternalServerError", 502], [403, "InvalidProviderToken", 502]]) {
    reply = { status, reason };
    assert.equal((await notify(endpoint)).status, want, reason);
  }
});

test("乱写的网址是 410；其他路径 404；刷得太快被限制", async () => {
  reply = { status: 200 };
  assert.equal((await notify(`https://relay.test/p/${"A".repeat(80)}`)).status, 410);
  assert.equal((await notify("https://relay.test/other")).status, 404);
  const { endpoint } = await register("12".repeat(32));
  const codes = [];
  for (let i = 0; i < 7; i++) codes.push((await notify(endpoint)).status);
  assert.ok(codes.includes(429), codes.join());
});

test("授权回调：只把需要的参数带回应用，不会跳到别的地方", async () => {
  const r = await mf.dispatchFetch("https://relay.test/oauth/cloudflare?code=abc%2B1&state=s%20t&scope=x&redirect=https%3A%2F%2Fevil.test", { redirect: "manual" });
  assert.equal(r.status, 302);
  const to = new URL(r.headers.get("location"));
  assert.equal(to.protocol, "com.example.app:");
  assert.equal(to.pathname, "/oauth/cloudflare");
  assert.deepEqual(Object.fromEntries(to.searchParams), { code: "abc+1", state: "s t" });
  const denied = await mf.dispatchFetch("https://relay.test/oauth/cloudflare?error=access_denied&state=s", { redirect: "manual" });
  assert.match(denied.headers.get("location"), /^com\.example\.app:\/oauth\/cloudflare\?.*error=access_denied/);
});
