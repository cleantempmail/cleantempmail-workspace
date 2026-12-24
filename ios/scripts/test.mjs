#!/usr/bin/env node
// 手机端核心的测试：打包邮箱服务 → 启动假 Cloudflare → swift test（在 Mac 上直接运行，不需要模拟器）
//   npm run ios:test            全部
//   npm run ios:test -- 授权     只跑名字匹配的
import { spawn, spawnSync } from "node:child_process";
import { mkdtempSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import { startFakeCloudflare } from "../dev/fake-cloudflare.mjs";

const root = resolve(import.meta.dirname, "../..");
const bundle = mkdtempSync(join(tmpdir(), "mailcabin-bundle-"));
const packed = spawnSync(process.execPath, [join(root, "ios/scripts/bundle-server.mjs"), bundle], { stdio: "inherit" });
if (packed.status !== 0) process.exit(1);
const pkg = join(root, "ios/Packages/MailcabinCore");
const run = (args, env = {}) =>
  new Promise((done) => {
    let out = "";
    const p = spawn("swift", ["test", "--package-path", pkg, ...args], { env: { ...process.env, ...env } });
    p.stdout.on("data", (d) => (out += d));
    p.stderr.on("data", (d) => (out += d));
    p.on("exit", (c) => done({ code: c ?? 1, out }));
  });
// 完整流程的测试共用一个假 Cloudflare，只能一个接一个跑：分成两半，各用一个假 Cloudflare 同时跑
const half = "manage|devices|removal|rules|blocking|sides|push|writing";
const wanted = process.argv.slice(2).flatMap((f) => ["--filter", f]);
const shards = wanted.length ? [wanted] : [["--filter", `FakeCloudflareTests/(${half})`], ["--skip", `FakeCloudflareTests/(${half})`]];
const port = Number(process.env.FAKE_PORT ?? 8797);
let code = spawnSync("swift", ["build", "--build-tests", "--package-path", pkg, "-q"], { stdio: "inherit" }).status ?? 1;
if (code === 0) {
  const results = await Promise.all(
    shards.map(async (args, i) => {
      const fake = await startFakeCloudflare({ port: port + i * 2, quiet: !process.env.VERBOSE });
      const r = await run(["--skip-build", ...args], { FAKE_CLOUDFLARE: fake.origin, SERVER_BUNDLE: bundle });
      await fake.close();
      return r;
    }),
  );
  for (const r of results) console.log(r.out);
  code = results.some((r) => r.code) ? 1 : 0;
}
rmSync(bundle, { recursive: true, force: true });
process.exit(code);
