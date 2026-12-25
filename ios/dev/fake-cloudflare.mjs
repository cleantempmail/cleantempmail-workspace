#!/usr/bin/env node
// 本地的「假 Cloudflare」和「假 Resend」：开发和测试 Mailcabin 时用，不碰真实账户。
//   node ios/dev/fake-cloudflare.mjs [端口]          默认 8787；部署出来的邮箱在 端口+1
// 手机上传的东西会真的运行：建表语句在本地 D1 执行，Worker 和网页文件用 Miniflare 启动，
// 所以手机端拼错了绑定、漏传了文件、权限没申请，都会在这里暴露出来。
//
//   /oauth2/*            Cloudflare 授权页、换 token（校验 PKCE、回调地址、权限名）
//   /client/v4/*         Cloudflare API（每个接口都检查授权里有没有对应权限）
//   /resend/*            Resend 授权和 API
//   /relay/*             推送中转：运行的是 relay/ 里真正的代码，苹果的服务器换成假的
//                        设置了 SIM_UDID 时，把通知真的推到那台模拟器上（simctl push）
//   /dns-query           公共 DNS（MX 在配置后过几秒才查得到，模拟生效延迟）
//   /__reset /__state /__set /__deliver /__cron    测试用：重置、查看状态、改场景、投递一封信、触发定时任务
import { spawnSync } from "node:child_process";
import { createHash, generateKeyPairSync, randomBytes } from "node:crypto";
import { mkdirSync, mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { createServer } from "node:http";
import { tmpdir } from "node:os";
import { dirname, join, resolve } from "node:path";
import { createRequire } from "node:module";

const require = createRequire(resolve(import.meta.dirname, "../../package.json"));
const { Miniflare, Log, LogLevel, convertV4MiniflareOptions } = require("miniflare");
const esbuild = require("esbuild");

export const CLIENT_ID = "dev-client";
const RESEND_REDIRECT = "com.cleantempmail.mailcabin:/oauth/resend";
// 真实存在的权限名（2026-12-23 用 cf iam oauth-scopes list 和控制台的授权应用页面核对过），申请了别的会像真的一样被拒绝
const SCOPES = new Set("offline_access user-details.read account-settings.read workers-scripts.read workers-scripts.write workers-scripts.metadata_read workers-scripts.content_read workers-scripts.edit workers-scripts.admin workers-routes.write d1.read d1.write workers-r2.read workers-r2.write workers-kv-storage.read workers-kv-storage.write zone.read zone.write zone-settings.read zone-settings.write dns.read dns.write email-routing-rule.read email-routing-rule.write email-routing-address.read email-routing-address.write email-sending.read email-sending.write ai.read analytics.read".split(" "));

const id = (n = 16) => randomBytes(n).toString("hex");
const sha = (s) => createHash("sha256").update(s).digest("base64url");
const ACCOUNT = "a".repeat(32);
const RELAY = "https://push.fake.test"; // 邮箱服务只接受 https 的推送网址：访问这个假域名时转给本地的中转
const APP = "com.cleantempmail.mailcabin";

export async function startFakeCloudflare({ port = 8787, quiet = false } = {}) {
  const log = (...a) => quiet || console.log(...a);
  let S; // 当前状态
  let mf = null; // 已部署的邮箱
  let dbs = null; // 只跑 D1 的 Miniflare（部署前执行建表语句）
  let dir = mkdtempSync(join(tmpdir(), "fake-cf-"));
  const origin = `http://127.0.0.1:${port}`;
  const mailbox = `http://127.0.0.1:${port + 1}`;

  const fresh = () => ({
    r2: false, // 全新免费账户没有开通 R2
    free: true,
    subdomain: null,
    accounts: [{ id: ACCOUNT, name: "我的账户" }],
    zones: [zone("z1", "example-mail.com"), zone("z2", "busy.example", { mx: "aspmx.l.google.com" }), zone("z3", "taken.example", { catchAll: { type: "worker", value: ["other-worker"] } })],
    d1: [], kv: [], buckets: [], scripts: {}, domains: [],
    codes: {}, tokens: {}, refresh: {}, uploads: {},
    dnsDelay: 3000, fail: {}, // fail["PUT /workers/scripts"] = 次数：让某个接口先失败几次
    resend: { clients: {}, codes: {}, tokens: {}, refresh: {}, domains: [], keys: [], sent: [], verifyAfter: 2 },
    suppressions: [{ id: "sup-1", email: "gone@partner.test", reason: "hard_bounce" }],
    calls: [], pushes: [],
  });
  function zone(zid, name, { mx, catchAll } = {}) {
    return {
      id: zid, name, status: "active", account: { id: ACCOUNT }, routing: false, mxAt: null, rules: [], sending: [],
      dns: mx ? [{ id: id(8), type: "MX", name, content: mx, priority: 1 }] : [],
      catchAll: catchAll ? { enabled: true, name: "", matchers: [{ type: "all" }], actions: [catchAll] } : null,
    };
  }
  async function reset() {
    await mf?.dispose();
    await dbs?.dispose();
    mf = dbs = null;
    rmSync(dir, { recursive: true, force: true });
    dir = mkdtempSync(join(tmpdir(), "fake-cf-"));
    S = fresh();
  }
  await reset();

  // ---------- 推送中转（relay/ 的真实代码） ----------
  const relayCode = await esbuild.build({ entryPoints: [resolve(import.meta.dirname, "../../relay/src/index.ts")], bundle: true, format: "esm", write: false });
  const relay = new Miniflare(
    convertV4MiniflareOptions({
      modules: true, script: relayCode.outputFiles[0].text, compatibilityDate: "2026-10-01",
      bindings: {
        APNS_KEY: generateKeyPairSync("ec", { namedCurve: "P-256" }).privateKey.export({ type: "pkcs8", format: "pem" }),
        APNS_KEY_ID: "FAKEKEY123", APNS_TEAM_ID: "FAKETEAM12", APNS_TOPIC: APP, SEAL_KEY: id(), APNS_HOST: `${origin}/apns`,
      },
    }),
  );
  await relay.ready;
  function apns(path, req) {
    const payload = req.json();
    S.pushes.push({ token: path.split("/").pop(), topic: req.headers["apns-topic"], payload });
    if (process.env.SIM_UDID) {
      const r = spawnSync("xcrun", ["simctl", "push", process.env.SIM_UDID, APP, "-"], { input: JSON.stringify(payload), encoding: "utf8" });
      log(`  ▶ 推送到模拟器：${(r.stdout + r.stderr).trim()}`);
    }
    return [200, {}];
  }

  // ---------- D1、部署 ----------
  const d1Options = () => ({ d1Databases: Object.fromEntries(S.d1.map((d) => [d.uuid, d.uuid])), resourcePersistencePath: join(dir, "state") });
  async function d1(uuid) {
    if (mf) return mf.getD1Database(Object.entries(S.live.d1).find(([, v]) => v === uuid)[0]);
    const opts = convertV4MiniflareOptions({ modules: true, script: "export default { fetch() { return new Response() } }", compatibilityDate: "2026-10-01", ...d1Options() });
    if (!dbs) dbs = new Miniflare(opts);
    else if (S.d1Changed) await dbs.setOptions(opts);
    S.d1Changed = false;
    return dbs.getD1Database(uuid);
  }
  async function runSql(uuid, sql, params = []) {
    const db = await d1(uuid);
    if (params.length) return [await db.prepare(sql).bind(...params).all()];
    // 和线上一样一次可以执行多条语句：拆开后放进一个事务（触发器里的分号不能拆）
    const stmts = splitSql(sql);
    return stmts.length ? db.batch(stmts.map((s) => db.prepare(s))) : [];
  }

  async function deploy(name, meta, script) {
    const b = Object.fromEntries((meta.bindings ?? []).map((x) => [x.name, x]));
    const prev = S.scripts[name];
    const keep = new Set(meta.keep_bindings ?? []);
    for (const x of prev?.meta.bindings ?? []) if (keep.has(x.type) && !b[x.name]) b[x.name] = x;
    const bindings = Object.values(b);
    for (const x of bindings) {
      if (x.type === "d1" && !S.d1.some((d) => d.uuid === x.id)) return err(400, 10181, `D1 binding '${x.name}' references database '${x.id}' which was not found`);
      if (x.type === "kv_namespace" && !S.kv.some((k) => k.id === x.namespace_id)) return err(400, 10041, `KV namespace '${x.namespace_id}' not found`);
      if (x.type === "r2_bucket" && !S.buckets.includes(x.bucket_name)) return err(400, 10085, `R2 bucket '${x.bucket_name}' not found`);
      if (!["d1", "kv_namespace", "r2_bucket", "plain_text", "secret_text", "assets", "ai", "send_email"].includes(x.type)) return err(400, 10021, `Unknown binding type ${x.type}`);
    }
    const files = S.uploads[meta.assets?.jwt];
    if (!files?.done) return err(400, 10304, "Invalid assets completion token");
    const assets = mkdtempSync(join(dir, "assets-"));
    for (const [path, f] of Object.entries(files.manifest)) {
      const to = join(assets, path);
      mkdirSync(dirname(to), { recursive: true });
      writeFileSync(to, S.files[f.hash].bytes);
    }
    if (meta.assets.config?._headers) writeFileSync(join(assets, "_headers"), meta.assets.config._headers);
    const of = (t) => bindings.filter((x) => x.type === t);
    const live = { d1: Object.fromEntries(of("d1").map((x) => [x.name, x.id])) };
    await dbs?.dispose();
    dbs = null;
    const options = {
      name, host: "127.0.0.1", port: port + 1, log: new Log(LogLevel.ERROR), unsafeTriggerHandlers: true,
      modules: [{ type: "ESModule", path: meta.main_module, contents: script }],
      compatibilityDate: meta.compatibility_date, compatibilityFlags: meta.compatibility_flags,
      bindings: { ...Object.fromEntries([...of("plain_text"), ...of("secret_text")].map((x) => [x.name, x.text])), CF_API_BASE: `${origin}/client/v4`, RESEND_API_BASE: `${origin}/resend` },
      d1Databases: live.d1, resourcePersistencePath: join(dir, "state"),
      kvNamespaces: Object.fromEntries(of("kv_namespace").map((x) => [x.name, x.namespace_id])),
      r2Buckets: Object.fromEntries(of("r2_bucket").map((x) => [x.name, x.bucket_name])),
      outboundService: (request) => (request.url.startsWith(RELAY) ? relay.dispatchFetch(request.url, { method: request.method, headers: request.headers }) : fetch(request.url, { method: request.method, headers: request.headers, body: request.body, duplex: "half" })),
      email: { send_email: of("send_email").map((x) => ({ name: x.name })) },
      assets: {
        directory: assets, binding: of("assets")[0]?.name,
        routerConfig: { has_user_worker: true, static_routing: { user_worker: meta.assets.config?.run_worker_first ?? [] } },
        assetConfig: { not_found_handling: meta.assets.config?.not_found_handling, html_handling: meta.assets.config?.html_handling },
      },
    };
    try {
      if (mf) await mf.setOptions(convertV4MiniflareOptions(options));
      else await (mf = new Miniflare(convertV4MiniflareOptions(options))).ready;
    } catch (e) {
      mf = null;
      return err(400, 10021, `Uncaught: ${e.message}`);
    }
    S.live = live;
    S.scripts[name] = { id: name, meta: { ...meta, bindings }, crons: prev?.crons ?? [], dev: prev?.dev ?? false };
    log(`  ▶ 邮箱已启动：${mailbox}（${bindings.map((x) => `${x.name}:${x.type}`).join(" ")}）`);
    return ok({ id: name });
  }

  const ok = (result, extra = {}) => [200, { success: true, errors: [], messages: [], result, ...extra }];
  const err = (status, code, message) => [status, { success: false, errors: [{ code, message }], messages: [], result: null }];

  // ---------- Cloudflare API ----------
  async function api(method, path, url, req) {
    const token = (req.headers.authorization ?? "").replace(/^Bearer /, "");
    const up = path === `/accounts/${ACCOUNT}/workers/assets/upload` && S.uploads[token];
    const grant = S.tokens[token];
    if (!up) {
      if (!grant || grant.expires < Date.now()) return err(401, 10000, "Authentication error");
    }
    const need = (...any) => any.some((s) => grant.scopes.includes(s)) || (S.denied.push(`${method} ${path}：${any.join(" / ")}`), false);
    S.denied ??= [];
    const no = () => err(403, 10000, "Authentication error");
    const f = Object.keys(S.fail).find((k) => `${method} ${path}`.includes(k) && S.fail[k] > 0);
    if (f) {
      S.fail[f]--;
      return err(500, 10013, "Simulated outage");
    }

    if (path === "/user") return need("user-details.read") ? ok({ id: "user-1", email: "owner@example-mail.com" }) : no();
    if (path === "/accounts") return need("account-settings.read") ? ok(S.accounts, { result_info: { total_pages: 1 } }) : no();
    if (path === "/zones") return need("zone.read") ? ok(S.zones.filter((z) => !url.searchParams.get("name") || z.name === url.searchParams.get("name")).map(pub), { result_info: { total_pages: 1 } }) : no();

    const acc = path.match(/^\/accounts\/([^/]+)(\/.*)$/);
    if (acc) {
      if (acc[1] !== ACCOUNT) return err(404, 7003, "Account not found");
      const p = acc[2];
      if (p === "/r2/buckets") {
        if (!need("workers-r2.read", "workers-r2.write")) return no();
        if (!S.r2) return err(403, 10042, "Please enable R2 through the Cloudflare Dashboard.");
        if (method === "GET") return ok({ buckets: S.buckets.map((name) => ({ name })) });
        const { name } = req.json();
        if (S.buckets.includes(name)) return err(409, 10004, "The bucket you tried to create already exists, and you own it.");
        S.buckets.push(name);
        return ok({ name });
      }
      const bucket = p.match(/^\/r2\/buckets\/([^/]+)$/);
      if (bucket && method === "DELETE") {
        if (!need("workers-r2.write")) return no();
        if (!S.buckets.includes(bucket[1])) return err(404, 10006, "The specified bucket does not exist.");
        const files = mf && (await (await mf.getR2Bucket("MAIL")).list({ limit: 1 })).objects.length;
        if (files) return err(409, 10008, "The bucket you tried to delete is not empty.");
        S.buckets = S.buckets.filter((x) => x !== bucket[1]);
        return ok({});
      }
      const gone = p.match(/^\/(d1\/database|storage\/kv\/namespaces|workers\/domains|workers\/scripts)\/([^/]+)$/);
      if (gone && gone[1] === "d1/database" && method === "GET") {
        if (!need("d1.read", "d1.write")) return no();
        const d = S.d1.find((x) => x.uuid === gone[2]);
        return d ? ok(d) : err(404, 7404, "The database could not be found");
      }
      if (gone && method === "DELETE") {
        const [, kind, key] = gone;
        if (kind === "d1/database") {
          if (!need("d1.write")) return no();
          if (!S.d1.some((d) => d.uuid === key)) return err(404, 7404, "The database could not be found");
          S.d1 = S.d1.filter((d) => d.uuid !== key);
          return ok(null);
        }
        if (kind === "storage/kv/namespaces") {
          if (!need("workers-kv-storage.write")) return no();
          if (!S.kv.some((k) => k.id === key)) return err(404, 10013, "namespace not found");
          S.kv = S.kv.filter((k) => k.id !== key);
          return ok(null);
        }
        // 2026-09 起的新权限：新建和删除 Worker 都要 Admin，旧的 Workers Scripts Write 只够更新已有的
        if (!need("workers-scripts.admin") || (kind === "workers/domains" && !need("workers-routes.write"))) return no();
        if (kind === "workers/domains") {
          S.domains = S.domains.filter((d) => d.id !== key);
          return ok(null);
        }
        if (!S.scripts[key]) return err(404, 10007, "This Worker does not exist on your account.");
        delete S.scripts[key];
        await mf?.dispose();
        mf = null;
        return ok(null);
      }
      if (p === "/d1/database") {
        if (method === "GET") return need("d1.read", "d1.write") ? ok(S.d1.filter((d) => !url.searchParams.get("name") || d.name.includes(url.searchParams.get("name")))) : no();
        if (!need("d1.write")) return no();
        const { name } = req.json();
        if (S.d1.some((d) => d.name === name)) return err(400, 7502, `A database with the name '${name}' already exists`);
        const d = { uuid: `${id(4)}-${id(2)}-${id(2)}-${id(2)}-${id(6)}`, name };
        S.d1.push(d);
        S.d1Changed = true;
        return ok(d);
      }
      const q = p.match(/^\/d1\/database\/([^/]+)\/query$/);
      if (q) {
        if (!need("d1.write")) return no();
        if (!S.d1.some((d) => d.uuid === q[1])) return err(404, 7404, "The database could not be found");
        const { sql, params } = req.json();
        try {
          const res = await runSql(q[1], sql, params);
          return ok(res.map((r) => ({ results: r.results, success: true, meta: r.meta })));
        } catch (e) {
          return err(400, 7500, e.message.replace(/^D1_ERROR: /, ""));
        }
      }
      if (p === "/storage/kv/namespaces") {
        if (method === "GET") return need("workers-kv-storage.read", "workers-kv-storage.write") ? ok(S.kv, { result_info: { total_pages: 1 } }) : no();
        if (!need("workers-kv-storage.write")) return no();
        const { title } = req.json();
        if (S.kv.some((k) => k.title === title)) return err(400, 10014, "a namespace with this account ID and title already exists");
        const k = { id: id(), title };
        S.kv.push(k);
        return ok(k);
      }
      if (p === "/workers/scripts") return need("workers-scripts.read", "workers-scripts.admin") ? ok(Object.values(S.scripts).map((s) => ({ id: s.id }))) : no();
      if (p === "/workers/subdomain") {
        if (method === "GET") return !need("workers-scripts.read", "workers-scripts.admin") ? no() : S.subdomain ? ok({ subdomain: S.subdomain }) : err(404, 10007, "This account does not have a workers.dev subdomain");
        if (!need("workers-scripts.admin")) return no();
        S.subdomain = req.json().subdomain;
        return ok({ subdomain: S.subdomain });
      }
      if (p === "/workers/assets/upload") {
        if (!up) return err(401, 10304, "Unauthorized");
        for (const part of multipart(req)) {
          const want = Object.values(up.manifest).find((m) => m.hash === part.name);
          const bytes = Buffer.from(part.body.toString("latin1"), "base64");
          if (!want) return err(400, 10304, `Unexpected file ${part.name}`);
          if (bytes.length !== want.size) return err(400, 10304, `Size mismatch for ${part.name}: ${bytes.length} != ${want.size}`);
          (S.files ??= {})[part.name] = { bytes, type: part.type };
          up.left.delete(part.name);
        }
        if (up.left.size) return [202, { success: true, errors: [], messages: [], result: {} }];
        const jwt = `done-${id()}`;
        S.uploads[jwt] = { done: true, manifest: up.manifest };
        return [201, { success: true, errors: [], messages: [], result: { jwt } }];
      }
      if (p === "/workers/domains") {
        if (!need("workers-scripts.admin") || (method !== "GET" && !need("workers-routes.write"))) return no();
        if (method === "GET") return ok(S.domains.filter((d) => ["hostname", "service"].every((k) => !url.searchParams.get(k) || d[k] === url.searchParams.get(k))));
        const d = { id: id(), ...req.json() };
        const z = S.zones.find((x) => x.id === d.zone_id);
        if (!z || !d.hostname.endsWith(z.name)) return err(400, 100116, "Invalid zone");
        if (z.dns.some((r) => r.name === d.hostname)) return err(409, 100117, "Hostname already has externally managed DNS records (A, CNAME, etc).");
        S.domains = [...S.domains.filter((x) => x.hostname !== d.hostname), d];
        return ok(d);
      }
      const w = p.match(/^\/workers\/scripts\/([^/]+)(\/.*)?$/);
      if (w) {
        const s = S.scripts[w[1]];
        const sub = w[2] ?? "";
        if (method === "GET" ? !need("workers-scripts.read", "workers-scripts.admin") : !need("workers-scripts.admin")) return no();
        if (sub === "/assets-upload-session") {
          const { manifest } = req.json();
          for (const [k, v] of Object.entries(manifest)) if (!k.startsWith("/") || !/^[0-9a-f]{2,32}$/.test(v.hash)) return err(400, 10304, "Invalid manifest");
          const missing = [...new Set(Object.values(manifest).map((m) => m.hash))].filter((h) => !S.files?.[h]);
          const jwt = `${missing.length ? "up" : "done"}-${id()}`;
          S.uploads[jwt] = { done: !missing.length, manifest, left: new Set(missing) };
          const buckets = [];
          for (let i = 0; i < missing.length; i += 12) buckets.push(missing.slice(i, i + 12));
          return ok({ jwt, buckets });
        }
        if (sub === "" && method === "PUT") {
          const parts = multipart(req);
          const meta = JSON.parse(parts.find((x) => x.name === "metadata").body.toString("utf8"));
          const main = parts.find((x) => x.name === meta.main_module);
          if (!main) return err(400, 10021, "No such module");
          if (main.type !== "application/javascript+module") return err(400, 10021, `Unexpected module type ${main.type}`);
          return deploy(w[1], meta, main.body.toString("utf8"));
        }
        if (!s) return err(404, 10007, "This Worker does not exist on your account.");
        if (sub === "/settings") return ok({ bindings: s.meta.bindings.map(({ text, ...b }) => (b.type === "secret_text" ? b : { ...b, ...(text === undefined ? {} : { text }) })), annotations: s.meta.annotations });
        if (sub === "/schedules" && method === "PUT") return (s.crons = req.json().map((c) => c.cron)), ok({ schedules: s.crons });
        if (sub === "/subdomain") {
          if (method === "POST") s.dev = req.json().enabled;
          return ok({ enabled: s.dev });
        }
      }
      if (p === "/email/sending/suppressions") return need("email-sending.read", "email-sending.write") ? ok(S.suppressions) : no();
      const lifted = p.match(/^\/email\/sending\/suppressions\/(.+)$/);
      if (lifted && method === "DELETE") {
        if (!need("email-sending.write")) return no();
        S.suppressions = S.suppressions.filter((x) => x.id !== lifted[1]);
        return ok(null);
      }
      if (p === "/email/sending/limits") return need("email-sending.read", "email-sending.write") ? ok({ recipient_mode: S.free ? "verified" : "arbitrary" }) : no();
      return err(404, 7003, `not implemented: ${method} ${path}`);
    }

    const zm = path.match(/^\/zones\/([^/]+)(\/.*)?$/);
    const z = zm && S.zones.find((x) => x.id === zm[1]);
    if (!z) return err(404, 1001, "zone not found");
    const p = zm[2] ?? "";
    if (p === "") return need("zone.read") ? ok(pub(z)) : no();
    if (p === "/dns_records") {
      if (method === "GET") {
        if (!need("dns.read", "dns.write")) return no();
        const g = (k) => url.searchParams.get(k);
        return ok(z.dns.filter((r) => (!g("type") || r.type === g("type")) && (!g("name") || r.name === g("name"))));
      }
      if (!need("dns.write")) return no();
      const r = { id: id(8), ...req.json() };
      z.dns.push(r);
      return ok(r);
    }
    const del = p.match(/^\/dns_records\/(.+)$/);
    if (del && method === "DELETE") {
      if (!need("dns.write")) return no();
      z.dns = z.dns.filter((r) => r.id !== del[1]);
      return ok({ id: del[1] });
    }
    if (p === "/email/routing") return need("zone-settings.read", "zone-settings.write", "email-routing-rule.read") ? ok({ enabled: z.routing, status: z.routing ? "ready" : "unconfigured" }) : no();
    if (p === "/email/routing/dns") {
      if (!need("zone-settings.write")) return no();
      if (method === "DELETE") {
        z.routing = false;
        z.mxAt = null;
        z.dns = z.dns.filter((r) => !/mx\.cloudflare\.net/.test(r.content));
        return ok({ enabled: false });
      }
      if (z.dns.some((r) => r.type === "MX" && !/mx\.cloudflare\.net$/.test(r.content))) return err(400, 2008, "Non-Cloudflare MX records exist");
      if (!z.routing) {
        z.routing = true;
        z.mxAt = Date.now() + S.dnsDelay;
        for (const n of [1, 2, 3]) z.dns.push({ id: id(8), type: "MX", name: z.name, content: `route${n}.mx.cloudflare.net`, priority: n * 10 });
        z.dns.push({ id: id(8), type: "TXT", name: z.name, content: "v=spf1 include:_spf.mx.cloudflare.net ~all" });
      }
      return ok({ enabled: true });
    }
    if (p === "/email/routing/rules") return need("email-routing-rule.read", "email-routing-rule.write") ? ok([...z.rules, ...(z.catchAll ? [z.catchAll] : [])], { result_info: { total_pages: 1 } }) : no();
    if (p === "/email/routing/rules/catch_all") {
      if (method === "PUT") {
        if (!need("email-routing-rule.write")) return no();
        z.catchAll = req.json();
      } else if (!need("email-routing-rule.read", "email-routing-rule.write")) return no();
      return ok(z.catchAll ?? { enabled: false, matchers: [{ type: "all" }], actions: [{ type: "drop" }] });
    }
    if (p === "/email/sending/subdomains") {
      if (method === "GET") return need("email-sending.read", "email-sending.write") ? ok(z.sending) : no();
      if (!need("email-sending.write")) return no();
      const s = { tag: id(8), name: req.json().name, enabled: true };
      z.sending.push(s);
      return ok(s);
    }
    if (/^\/email\/sending\/subdomains\/[^/]+\/dns$/.test(p)) return need("email-sending.write") ? ok({}) : no();
    return err(404, 7003, `not implemented: ${method} ${path}`);
  }
  const pub = ({ id, name, status, account }) => ({ id, name, status, account });

  // ---------- 授权（Cloudflare 和 Resend 共用） ----------
  const page = (title, body) => `<!doctype html><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1"><title>${title}</title>
<style>body{font:17px/1.5 -apple-system,sans-serif;max-width:420px;margin:48px auto;padding:0 20px}a{display:block;text-align:center;padding:14px;border-radius:12px;margin:12px 0;background:#f38020;color:#fff;text-decoration:none;font-weight:600}a.no{background:#eee;color:#333}li{font-size:13px;color:#666}</style><h2>${title}</h2>${body}`;
  function authorize(url, { store, allowRedirect, scopes, title }) {
    const g = (k) => url.searchParams.get(k);
    if (!allowRedirect(g("client_id"), g("redirect_uri"))) return [400, "invalid client or redirect_uri"];
    const back = (p) => `${g("redirect_uri")}?${new URLSearchParams({ ...p, state: g("state") ?? "" })}`;
    const asked = (g("scope") ?? "").split(" ").filter(Boolean);
    const bad = asked.filter((s) => !scopes.has(s));
    if (g("response_type") !== "code" || g("code_challenge_method") !== "S256" || !g("code_challenge") || !g("state")) return [400, "PKCE S256 and state are required"];
    if (bad.length) return [302, back({ error: "invalid_scope", error_description: `unknown scope ${bad.join(",")}` })];
    const code = id();
    store.codes[code] = { challenge: g("code_challenge"), scopes: asked, redirect: g("redirect_uri"), client: g("client_id"), used: false };
    if (g("auto") === "1" || S.autoApprove) return [302, back({ code })];
    return [200, page(title, `<p>Mailcabin 想要访问你的账户：</p><ul>${asked.map((s) => `<li>${s}</li>`).join("")}</ul><a href="${back({ code })}">同意</a><a class="no" href="${back({ error: "access_denied" })}">取消</a>`)];
  }
  function token(form, store, ttl) {
    const g = (k) => form.get(k);
    const issue = (scopes, client) => {
      const [a, r] = [id(24), id(24)];
      store.tokens[a] = { scopes, expires: Date.now() + ttl * 1000 };
      store.refresh[r] = { scopes, client };
      return [200, { access_token: a, refresh_token: r, token_type: "bearer", expires_in: ttl, scope: scopes.join(" ") }];
    };
    if (g("grant_type") === "authorization_code") {
      const c = store.codes[g("code")];
      if (!c || c.used || c.redirect !== g("redirect_uri") || c.client !== g("client_id") || sha(g("code_verifier") ?? "") !== c.challenge) return [400, { error: "invalid_grant", error_description: "code, redirect_uri or code_verifier mismatch" }];
      c.used = true;
      return issue(c.scopes, c.client);
    }
    const r = store.refresh[g("refresh_token")];
    if (!r || r.client !== g("client_id")) return [400, { error: "invalid_grant" }];
    delete store.refresh[g("refresh_token")]; // 每次换新
    return issue(r.scopes, r.client);
  }

  // ---------- Resend ----------
  function resend(method, path, url, req) {
    const R = S.resend;
    if (path === "/oauth/register") {
      const m = req.json();
      const c = { client_id: id(), ...m };
      R.clients[c.client_id] = c;
      return [201, c];
    }
    if (path === "/oauth/authorize") return authorize(url, { store: R, scopes: new Set(["full_access", "emails:send"]), title: "Resend 授权（本地模拟）", allowRedirect: (c, r) => R.clients[c]?.redirect_uris.includes(r) && r === RESEND_REDIRECT });
    if (path === "/oauth/token") return token(req.form(), R, 900);
    if (path === "/oauth/revoke") return delete R.refresh[req.form().get("token")], [200, {}];
    const auth = (req.headers.authorization ?? "").replace(/^Bearer /, "");
    const key = R.keys.find((k) => k.token === auth);
    const grant = R.tokens[auth];
    if (!key && !(grant && grant.expires > Date.now())) return [401, { name: "invalid_api_key", message: "API key is invalid" }];
    const full = grant?.scopes.includes("full_access");
    if (path === "/emails" && method === "POST") {
      const m = req.json();
      const domain = m.from.match(/@([^>]+)>?$/)[1];
      if (R.domains.find((d) => d.name === domain)?.status !== "verified") return [403, { name: "validation_error", message: `The ${domain} domain is not verified` }];
      const e = { id: id(), ...m };
      R.sent.push(e);
      return [200, { id: e.id }];
    }
    if (!full) return [401, { name: "restricted_api_key", message: "This API key is restricted to only send emails" }];
    if (path.startsWith("/emails/")) return [404, { message: "not found" }];
    if (path === "/api-keys" && method === "POST") {
      const k = { id: id(8), token: `re_${id()}`, permission: req.json().permission };
      R.keys.push(k);
      return [201, { id: k.id, token: k.token }];
    }
    if (path.startsWith("/api-keys/") && method === "DELETE") return (R.keys = R.keys.filter((k) => k.id !== path.slice(10))), [200, {}];
    if (path === "/domains" && method === "GET") return [200, { data: R.domains.map(({ records, ...d }) => d) }];
    if (path === "/domains" && method === "POST") {
      const { name } = req.json();
      const d = {
        id: id(8), name, status: "not_started", polls: 0,
        records: [
          { record: "DKIM", name: "resend._domainkey", type: "TXT", value: "p=MIGfFAKE" },
          { record: "SPF", name: "send", type: "MX", value: "feedback-smtp.us-east-1.amazonses.com", priority: 10 },
          { record: "SPF", name: "send", type: "TXT", value: "v=spf1 include:amazonses.com ~all" },
        ],
      };
      R.domains.push(d);
      return [201, d];
    }
    const m = path.match(/^\/domains\/([^/]+)(\/verify)?$/);
    const d = m && R.domains.find((x) => x.id === m[1]);
    if (!d) return [404, { message: "Domain not found" }];
    if (m[2]) return (d.status = "pending"), [200, { id: d.id }];
    if (d.status === "pending") {
      const z = S.zones.find((x) => x.name === d.name);
      const all = d.records.every((r) => z?.dns.some((x) => x.type === r.type && x.name === `${r.name}.${d.name}` && x.content.replace(/^"|"$/g, "") === r.value));
      if (all && ++d.polls >= R.verifyAfter) d.status = "verified";
    }
    return [200, d];
  }

  // ---------- 测试控制 ----------
  async function control(path, url, req) {
    if (path === "/__reset") return await reset(), [200, { ok: true }];
    if (path === "/__set") return Object.assign(S, req.json()), [200, { ok: true }];
    if (path === "/__state") {
      const { tokens, codes, refresh, uploads, files, live, ...rest } = S;
      return [200, { authorizations: Object.keys(S.refresh).length, ...rest, scripts: Object.fromEntries(Object.entries(S.scripts).map(([k, s]) => [k, { bindings: s.meta.bindings, compatibility_date: s.meta.compatibility_date, assets: s.meta.assets.config, crons: s.crons, dev: s.dev }])), mailbox }];
    }
    if (path === "/__sql") return [200, await runSql(S.d1.find((d) => d.name === (url.searchParams.get("db") ?? "mailcabin")).uuid, req.body.toString("utf8"))];
    // 把应用开通的邮箱改成用户自己用命令行部署的样子：换名字、去掉标记、关掉 workers.dev，host 是它自己的域名
    if (path === "/__selfhost") {
      const [old] = Object.values(S.scripts);
      const name = url.searchParams.get("name");
      const host = url.searchParams.get("host");
      S.scripts = { [name]: { ...old, id: name, dev: false, meta: { ...old.meta, bindings: old.meta.bindings.filter((b) => !b.name.startsWith("DEPLOYED_")) } } };
      S.domains = host ? [{ id: id(), hostname: host, service: name }] : [];
      return [200, { ok: true }];
    }
    if (path === "/__cron") return [(await fetch(`${mailbox}/cdn-cgi/local/scheduled?cron=${encodeURIComponent(url.searchParams.get("cron") ?? "* * * * *")}`)).status, {}];
    if (path === "/__deliver") {
      // 投递一封信：和真的一样，只有 catch-all 指向这个 Worker 的域名才收得到
      const g = (k, d) => url.searchParams.get(k) ?? d;
      const to = g("to", "hello@example-mail.com");
      const z = S.zones.find((x) => to.endsWith("@" + x.name));
      const target = z?.catchAll?.enabled && z.catchAll.actions.find((a) => a.type === "worker")?.value[0];
      if (!z?.routing || !S.scripts[target]) return [550, { error: `没有收件规则指向已部署的邮箱（catch-all：${JSON.stringify(z?.catchAll?.actions)}）` }];
      const b64 = (s) => Buffer.from(s).toString("base64");
      const raw = [`From: =?UTF-8?B?${b64(g("name", "OpenAI"))}?= <${g("from", "noreply@sender.test")}>`, `To: ${to}`, `Subject: =?UTF-8?B?${b64(g("subject", "你的验证码是 482913"))}?=`, `Message-ID: <${id()}@sender.test>`, `Date: ${new Date().toUTCString()}`, "MIME-Version: 1.0", "Content-Type: text/plain; charset=utf-8", "Content-Transfer-Encoding: base64", "", b64(g("text", "你好，\n\n你的验证码是 482913，10 分钟内有效。")), ""].join("\r\n");
      const r = await fetch(`${mailbox}/cdn-cgi/local/email?from=${encodeURIComponent(g("from", "noreply@sender.test"))}&to=${encodeURIComponent(to)}`, { method: "POST", body: raw });
      return [r.status, { result: await r.text() }];
    }
    return [404, { error: "not found" }];
  }

  const server = createServer(async (nreq, res) => {
    const chunks = [];
    for await (const c of nreq) chunks.push(c);
    const body = Buffer.concat(chunks);
    const req = { headers: nreq.headers, body, json: () => JSON.parse(body.toString("utf8") || "{}"), form: () => new URLSearchParams(body.toString("utf8")) };
    const url = new URL(nreq.url, origin);
    const p = url.pathname;
    let out;
    try {
      if (p === "/oauth2/auth") out = authorize(url, { store: S, scopes: SCOPES, title: "Cloudflare 授权（本地模拟）", allowRedirect: (c, r) => c === CLIENT_ID && r === `${origin}/relay/oauth/cloudflare` });
      else if (p === "/oauth2/token") out = token(req.form(), S, S.tokenTtl ?? 3600);
      else if (p === "/oauth2/revoke") out = (delete S.refresh[req.form().get("token")], [200, {}]);
      else if (p.startsWith("/client/v4/")) {
        out = await api(nreq.method, p.slice(10), url, req);
        S.calls.push(`${nreq.method} ${p.slice(10)} ${out[0]}`);
        log(`${nreq.method} ${p.slice(10).replace(ACCOUNT, ":account")}${url.search} → ${out[0]}${out[1]?.errors?.length ? " " + out[1].errors[0].message : ""}`);
      } else if (p.startsWith("/resend/")) {
        out = resend(nreq.method, p.slice(7), url, req);
        log(`resend ${nreq.method} ${p.slice(7)} → ${out[0]}`);
      } else if (p.startsWith("/relay/")) {
        const get = nreq.method === "GET";
        const r = await relay.dispatchFetch(RELAY + p.slice(6) + url.search, { method: nreq.method, redirect: "manual", ...(get ? {} : { body, headers: { "content-type": "application/json" } }) });
        out = r.status === 302 ? [302, r.headers.get("location")] : [r.status, await r.json().catch(() => ({}))];
      } else if (p.startsWith("/apns/")) out = apns(p, req);
      else if (p === "/dns-query") {
        const z = S.zones.find((x) => x.name === url.searchParams.get("name"));
        const visible = z?.mxAt && Date.now() >= z.mxAt;
        out = [200, { Status: 0, Answer: visible ? z.dns.filter((r) => r.type === "MX").map((r) => ({ name: z.name, type: 15, TTL: 300, data: `${r.priority} ${r.content}.` })) : undefined }];
      } else out = await control(p, url, req);
    } catch (e) {
      console.error(e);
      out = err(500, 10013, String(e.message));
    }
    const [status, data] = out;
    if (status === 302) res.writeHead(302, { Location: data }).end();
    else if (typeof data === "string") res.writeHead(status, { "Content-Type": "text/html; charset=utf-8" }).end(data);
    else res.writeHead(status, { "Content-Type": "application/json" }).end(JSON.stringify(data));
  });
  await new Promise((r, j) => server.once("error", j).listen(port, "127.0.0.1", r));
  return {
    origin, mailbox,
    async close() {
      server.close();
      server.closeAllConnections();
      await mf?.dispose();
      await dbs?.dispose();
      await relay.dispose();
      rmSync(dir, { recursive: true, force: true });
    },
  };
}

function multipart(req) {
  const boundary = req.headers["content-type"]?.match(/boundary="?([^";]+)"?/)?.[1];
  if (!boundary) throw new Error("not multipart");
  const parts = [];
  const sep = Buffer.from(`--${boundary}`);
  let at = req.body.indexOf(sep);
  while (at >= 0) {
    const next = req.body.indexOf(sep, at + sep.length);
    if (next < 0) break;
    const chunk = req.body.subarray(at + sep.length + 2, next - 2);
    const h = chunk.indexOf("\r\n\r\n");
    const head = chunk.subarray(0, h).toString("utf8");
    parts.push({ name: head.match(/name="([^"]+)"/)?.[1], type: head.match(/content-type:\s*([^\r\n]+)/i)?.[1]?.trim(), body: chunk.subarray(h + 4) });
    at = next;
  }
  return parts;
}

// 按分号拆语句：跳过字符串、注释，以及触发器 BEGIN … END 里的分号
export function splitSql(sql) {
  const out = [];
  let cur = "";
  let depth = 0;
  const re = /'(?:[^']|'')*'|--[^\n]*|\/\*[\s\S]*?\*\/|\b(?:BEGIN|CASE|END)\b|;|[\s\S]/gi;
  for (const [t] of sql.matchAll(re)) {
    if (t.startsWith("--") || t.startsWith("/*")) continue;
    if (/^(begin|case)$/i.test(t)) depth++;
    if (/^end$/i.test(t)) depth--;
    if (t === ";" && depth <= 0) {
      if (cur.trim()) out.push(cur.trim());
      cur = "";
    } else cur += t;
  }
  if (cur.trim()) out.push(cur.trim());
  return out;
}

if (process.argv[1] && resolve(process.argv[1]) === import.meta.filename) {
  const fake = await startFakeCloudflare({ port: Number(process.argv[2] ?? 8787) });
  console.log(`假 Cloudflare：${fake.origin}   部署后的邮箱：${fake.mailbox}`);
  for (const s of ["SIGINT", "SIGTERM"]) process.on(s, () => fake.close().then(() => process.exit(0)));
}
