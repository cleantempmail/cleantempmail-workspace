#!/usr/bin/env node
// 部署 Mailcabin 推送中转（relay/）。只有应用开发者需要，用户不用管。
//
//   npm run relay:deploy                        部署，并检查能不能连上苹果的推送服务器
//   npm run relay:key                           把 relay/secrets/ 里的苹果推送密钥放进中转（也可以在后面写上文件路径）
//
// 名字、网址和应用标识在 relay/relay.json。必须用自己域名下的网址，不能只用 workers.dev：
// 同一个账户里的 Worker 互相访问 workers.dev 会被 Cloudflare 拦下（错误 1042），自定义域名没有这个限制。
// 加密用的 SEAL_KEY 第一次部署时自动生成，之后沿用；换掉它，所有手机都要重新登记。
import { spawnSync } from "node:child_process";
import { createPrivateKey, randomBytes } from "node:crypto";
import { existsSync, mkdtempSync, readFileSync, readdirSync, rmSync, writeFileSync } from "node:fs";
import { homedir, tmpdir } from "node:os";
import { basename, join, resolve } from "node:path";

const root = resolve(import.meta.dirname, "..");
const CF_BIN = join(root, "node_modules/cf/bin/cf");
const config = JSON.parse(readFileSync(join(root, "relay/relay.json"), "utf8"));
const scratch = mkdtempSync(join(tmpdir(), "relay-"));
process.on("exit", () => rmSync(scratch, { recursive: true, force: true }));
const env = { ...process.env };

const fail = (msg) => {
  console.error(`\n✘ ${msg}\n`);
  process.exit(1);
};
function cf(args, { cwd = scratch, inherit = false, input } = {}) {
  const r = spawnSync(process.execPath, [CF_BIN, ...args], { cwd, env, input, encoding: "utf8", stdio: inherit ? "inherit" : "pipe", maxBuffer: 64 * 1024 * 1024 });
  let json;
  try {
    json = JSON.parse(r.stdout);
  } catch {}
  return { ok: r.status === 0, json, out: `${r.stdout ?? ""}${r.stderr ?? ""}`.replace(/\x1b\[[0-9;]*m/g, "").trim().split("\n").slice(0, 8).join("\n") };
}
// 密钥写进只有自己能读的临时文件交给 cf，不出现在命令行参数里（命令行参数其他程序看得到）
function putSecrets(values) {
  const file = join(scratch, "secrets.json");
  writeFileSync(file, JSON.stringify({ secrets: Object.fromEntries(Object.entries(values).map(([name, text]) => [name, { name, text, type: "secret_text" }])) }), { mode: 0o600 });
  const r = cf(["workers", "secrets", "bulk-edit", "--worker", config.name, "--file", file]);
  rmSync(file, { force: true });
  if (!r.ok) fail(`保存 ${Object.keys(values).join("、")} 失败：\n${Object.values(values).reduce((out, v) => out.replaceAll(v, "***"), r.out)}`);
}

const who = cf(["auth", "whoami"]);
if (!who.json?.authenticated || who.json.tokenValid === false) fail("cf 还没有登录。先运行：npx cf auth login");
if (!env.CLOUDFLARE_ACCOUNT_ID) {
  const accounts = who.json.accounts ?? [];
  if (accounts.length !== 1) fail(`这个登录可以访问 ${accounts.length} 个账户，请用 CLOUDFLARE_ACCOUNT_ID 指定`);
  env.CLOUDFLARE_ACCOUNT_ID = accounts[0].id;
}
const secretNames = () => {
  const r = cf(["workers", "secrets", "list", "--worker", config.name]);
  if (r.ok) return (r.json ?? []).map((s) => s.name);
  if (/10007|does not exist/i.test(r.out)) return null; // 还没有部署过
  fail(`读取已有密钥失败：\n${r.out}`);
};
const base = `https://${config.domain}`;
const post = (url, body) => fetch(url, { method: "POST", headers: { "Content-Type": "application/json" }, body: body && JSON.stringify(body), signal: AbortSignal.timeout(20000) });

// 用一个不存在的手机标识试推：苹果认得我们的签名时会说「标识不存在」，中转据此返回 410
async function check() {
  const r = await post(`${base}/register`, { token: randomBytes(32).toString("hex"), env: "production" });
  if (!r.ok) return `登记失败（${r.status}）`;
  const res = await post((await r.json()).endpoint);
  const reason = res.headers.get("x-relay-reason") ?? "";
  return res.status === 410 && reason === "BadDeviceToken" ? null : `推送失败（${res.status}${reason && `，${reason}`}）`;
}

const keyArg = process.argv.indexOf("--key");
if (keyArg > 0) {
  // 不写路径时，用 relay/secrets/ 里的那一个（这个文件夹不提交到 git）
  const saved = () => {
    const dir = join(root, "relay/secrets");
    const keys = existsSync(dir) ? readdirSync(dir).filter((f) => f.endsWith(".p8")) : [];
    return keys.length === 1 ? join(dir, keys[0]) : null;
  };
  const path = process.argv[keyArg + 1]?.replace(/^~(?=\/)/, homedir()) ?? saved();
  if (!path || !existsSync(path)) fail("没有找到密钥。把 AuthKey_XXXXXXXXXX.p8 放进 relay/secrets/，或写上路径：npm run relay:key -- <路径>");
  const id = process.argv[keyArg + 2] ?? basename(path).match(/^AuthKey_([A-Z0-9]{10})\b.*\.p8$/)?.[1];
  if (!id) fail("从文件名看不出密钥编号。在路径后面加上 10 位编号再运行一次");
  const pem = readFileSync(path, "utf8").trim();
  try {
    if (createPrivateKey(pem).asymmetricKeyType !== "ec") throw new Error();
  } catch {
    fail("这个文件不是苹果的推送密钥（.p8）");
  }
  const team = readFileSync(join(root, "ios/Config/Local.xcconfig"), "utf8").match(/^DEVELOPMENT_TEAM *= *([A-Z0-9]{10})/m)?.[1];
  if (!team) fail("ios/Config/Local.xcconfig 里没有 DEVELOPMENT_TEAM");
  if (!secretNames()) fail("中转还没有部署，先运行 npm run relay:deploy");
  putSecrets({ APNS_KEY: pem, APNS_KEY_ID: id, APNS_TEAM_ID: team });
  console.log("密钥已保存，正在向苹果试推一次…");
  let problem;
  for (let i = 0; i < 8; i++) {
    problem = await check().catch((e) => e.message);
    if (!problem) break;
    await new Promise((r) => setTimeout(r, 4000)); // 新密钥要几秒到几十秒才在各地生效
  }
  if (problem) fail(`密钥已保存，但试推没有成功：${problem}`);
  console.log("\n✅ 苹果接受了这个密钥，推送已接通。.p8 文件只能下载一次，请保留好 relay/secrets/ 里的这份。\n");
  process.exit(0);
}

// ---------- 部署 ----------

const existing = secretNames();
const secrets = new Set(existing ?? []);
// cf 要在装了依赖的项目根目录里打包（和 deploy-cf.mjs 一样），所以临时配置放在根目录
const files = [join(root, "cloudflare.config.ts"), join(root, "wrangler.config.ts")];
const MARKER = "// 由 scripts/deploy-relay.mjs 临时生成，部署后自动删除";
for (const f of files) if (existsSync(f) && !readFileSync(f, "utf8").startsWith(MARKER)) fail(`${f} 不是这个脚本生成的，请先移走`);
const q = JSON.stringify;

// 各地的实例共用同一个推送签名，只存这一个值
const title = `${config.name}-cache`;
function cacheId() {
  for (let page = 1; page < 50; page++) {
    const r = cf(["kv", "namespaces", "list", "--per-page", "100", "--page", String(page)]);
    if (!r.ok) fail(`查询 KV 命名空间失败：\n${r.out}`);
    const hit = (r.json ?? []).find((n) => n.title === title);
    if (hit) return hit.id;
    if ((r.json ?? []).length < 100) break;
  }
  if (process.argv.includes("--dry-run")) return null;
  const r = cf(["kv", "namespaces", "create", "--title", title]);
  if (!r.ok || !r.json?.id) fail(`创建 KV 命名空间失败：\n${r.out}`);
  console.log(`已创建 KV 命名空间：${title}`);
  return r.json.id;
}
const kv = cacheId();
writeFileSync(files[0], `${MARKER}
import { bindings, defineConfig } from "cf/config";

export default defineConfig({
  worker: {
    name: ${q(config.name)},
    compatibilityDate: ${q(config.compatibilityDate)},
    entrypoint: "relay/src/index.ts",
    workersDev: false,
    previewUrls: false,
    observability: { enabled: false }, // 不留访问记录：推送标识加密后在网址里
    domains: [${q(config.domain)}],
    env: {
      APNS_TOPIC: bindings.text(${q(config.topic)}),
      CACHE: bindings.kv({${kv ? ` id: ${q(kv)} ` : ""}}),
      LIMIT: bindings.rateLimit({ namespace: "4201", simple: { limit: 60, period: 60 } }),
${[...secrets].map((s) => `      ${s}: bindings.secret(),`).join("\n")}
    },
  },
});
`);
writeFileSync(files[1], `${MARKER}
import { defineWranglerConfig } from "wrangler/experimental-config";

export default defineWranglerConfig({});
`);
let ok;
try {
  ok = cf(["deploy", ...(process.argv.includes("--dry-run") ? ["--dry-run"] : [])], { cwd: root, inherit: true }).ok;
} finally {
  for (const f of files) rmSync(f, { force: true });
}
if (!ok) process.exit(1);
if (process.argv.includes("--dry-run")) process.exit(0);
if (!secrets.has("SEAL_KEY")) {
  putSecrets({ SEAL_KEY: randomBytes(32).toString("hex") });
  console.log("已生成加密密钥 SEAL_KEY");
}
console.log(`\n✅ 已部署：${base}${secrets.has("APNS_KEY") ? "" : "\n下一步：把苹果推送密钥 .p8 放进 relay/secrets/，再运行 npm run relay:key"}\n`);
