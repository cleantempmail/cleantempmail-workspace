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
const fake = await startFakeCloudflare({ port: Number(process.env.FAKE_PORT ?? 8797), quiet: !process.env.VERBOSE });
const filter = process.argv.slice(2).flatMap((f) => ["--filter", f]);
const code = await new Promise((done) =>
  spawn("swift", ["test", "--package-path", join(root, "ios/Packages/MailcabinCore"), ...filter], {
    stdio: "inherit",
    env: { ...process.env, FAKE_CLOUDFLARE: fake.origin, SERVER_BUNDLE: bundle },
  }).on("exit", (c) => done(c ?? 1)),
);
await fake.close();
rmSync(bundle, { recursive: true, force: true });
process.exit(code);
