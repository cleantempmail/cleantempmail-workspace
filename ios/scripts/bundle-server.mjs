#!/usr/bin/env node
// 把邮箱服务（本仓库的 Worker）打包成应用里自带的资源，手机授权后直接用它部署，不从网上下载：
//   npm run ios:bundle
// 输出到 ios/Mailcabin/Resources/Server（不提交到 git）：
//   manifest.json   版本、兼容日期、绑定名称、静态文件清单（路径、哈希、大小、类型）、数据库迁移顺序
//   worker.js       打包好的 Worker
//   assets/…        网页文件，按哈希命名
//   migrations/…    建表语句
import { createHash } from "node:crypto";
import { spawnSync } from "node:child_process";
import { cpSync, existsSync, mkdirSync, mkdtempSync, readFileSync, readdirSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { extname, join, relative, resolve } from "node:path";
import { readConfig } from "../../scripts/config.mjs";

const root = resolve(import.meta.dirname, "../..");
process.chdir(root);
const out = resolve(process.argv[2] ?? "ios/Mailcabin/Resources/Server");
const config = readConfig();
const version = JSON.parse(readFileSync("package.json", "utf8")).version;

// 这些字段手机端的部署逻辑都认识；以后配置里多出新字段时在这里停下，避免手机部署出缺东西的版本
const known = ["$schema", "name", "main", "compatibility_date", "compatibility_flags", "workers_dev", "preview_urls", "assets", "d1_databases", "r2_buckets", "send_email", "vars", "triggers", "ai", "observability"];
const unknown = Object.keys(config).filter((k) => !known.includes(k));
if (unknown.length) throw new Error(`wrangler.jsonc 里有手机部署还不支持的字段：${unknown.join(", ")}（见 ios/Packages/MailcabinCore 的 Deployer）`);
const vars = Object.keys(config.vars ?? {}).filter((k) => k !== "WORKER_NAME");
if (vars.length) throw new Error(`手机部署还不支持这些变量：${vars.join(", ")}`);

const TYPES = {
  ".html": "text/html; charset=utf-8", ".js": "text/javascript; charset=utf-8", ".css": "text/css; charset=utf-8", ".svg": "image/svg+xml", ".png": "image/png",
  ".ico": "image/x-icon", ".webmanifest": "application/manifest+json", ".json": "application/json", ".txt": "text/plain; charset=utf-8", ".woff2": "font/woff2", ".webp": "image/webp",
};

const build = mkdtempSync(join(tmpdir(), "mailcabin-server-"));
try {
  const wrangler = resolve("node_modules/wrangler/bin/wrangler.js");
  if (!existsSync(wrangler)) throw new Error("没有找到 wrangler：先在仓库根目录运行 npm install");
  const r = spawnSync(process.execPath, [wrangler, "deploy", "--dry-run", "--minify", "--outdir", build], { encoding: "utf8", env: { ...process.env, WRANGLER_SEND_METRICS: "false" } });
  if (r.status !== 0) throw new Error(`打包 Worker 失败：\n${r.stdout}${r.stderr}`);
  const modules = readdirSync(build).filter((f) => !/\.(map|md)$/.test(f));
  if (modules.length !== 1 || modules[0] !== "index.js") throw new Error(`打包结果和预期不同（只应该有 index.js）：${modules.join(", ")}`);

  rmSync(out, { recursive: true, force: true });
  mkdirSync(join(out, "assets"), { recursive: true });
  cpSync(join(build, "index.js"), join(out, "worker.js"));

  const dir = config.assets.directory;
  const files = readdirSync(dir, { recursive: true, withFileTypes: true }).filter((f) => f.isFile()).map((f) => relative(dir, join(f.parentPath, f.name)).replaceAll("\\", "/")).sort();
  let headers = null;
  const assets = [];
  for (const f of files) {
    if (f === "_headers") {
      headers = readFileSync(join(dir, f), "utf8");
      continue;
    }
    if (f === "_redirects" || f === ".assetsignore") throw new Error(`手机部署还不支持 ${f}`);
    if (f.split("/").some((p) => p.startsWith("."))) continue;
    const ext = extname(f);
    const type = TYPES[ext];
    if (!type) throw new Error(`不知道 ${f} 的文件类型，请在 bundle-server.mjs 里补上`);
    const bytes = readFileSync(join(dir, f));
    // 和 Cloudflare 官方示例相同的算法：内容或扩展名变了，哈希就变
    const hash = createHash("sha256").update(bytes.toString("base64") + ext.slice(1)).digest("hex").slice(0, 32);
    writeFileSync(join(out, "assets", hash), bytes);
    assets.push({ path: `/${f}`, hash, size: bytes.length, type });
  }

  mkdirSync(join(out, "migrations"));
  const db = config.d1_databases.find((d) => d.binding === "DB");
  const migrations = readdirSync(db.migrations_dir).filter((f) => f.endsWith(".sql")).sort();
  for (const m of migrations) cpSync(join(db.migrations_dir, m), join(out, "migrations", m));

  const manifest = {
    version,
    compatibilityDate: config.compatibility_date,
    compatibilityFlags: config.compatibility_flags ?? [],
    crons: config.triggers?.crons ?? [],
    notFoundHandling: config.assets.not_found_handling,
    runWorkerFirst: config.assets.run_worker_first,
    headers,
    assets,
    migrations,
  };
  writeFileSync(join(out, "manifest.json"), JSON.stringify(manifest, null, 2));
  // 应用里「开源许可」页的内容：打包进 Worker 的组件，许可证要求随程序一起提供
  const licenses = Object.keys(JSON.parse(readFileSync("package.json", "utf8")).dependencies).map((name) => {
    const file = readdirSync(join("node_modules", name)).find((f) => /^licen[sc]e/i.test(f));
    if (!file) throw new Error(`${name} 没有许可证文件`);
    return `${name}\n\n${readFileSync(join("node_modules", name, file), "utf8").trim()}`;
  });
  writeFileSync(join(out, "licenses.txt"), licenses.join("\n\n\n") + "\n");
  const size = readFileSync(join(out, "worker.js")).length;
  console.log(`已打包 v${version}：Worker ${(size / 1024).toFixed(0)} KB，${assets.length} 个网页文件，${migrations.length} 个数据库迁移 → ${relative(root, out)}`);
} finally {
  rmSync(build, { recursive: true, force: true });
}
