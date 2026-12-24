#!/usr/bin/env node
// 检查英文界面有没有漏翻：npm run ios:strings
// 让 Xcode 提取代码里的全部界面文字，和 en.lproj 里的对照
import { execFileSync } from "node:child_process";
import { mkdtempSync, readFileSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";

const ios = resolve(import.meta.dirname, "..");
const out = mkdtempSync(join(tmpdir(), "mailcabin-strings-"));
try {
  execFileSync("xcodebuild", ["-exportLocalizations", "-project", "Mailcabin.xcodeproj", "-localizationPath", out, "-exportLanguage", "en"], { cwd: ios, stdio: "pipe" });
  const xliff = readFileSync(join(out, "en.xcloc/Localized Contents/en.xliff"), "utf8");
  const unescape = (s) => s.replace(/&#(\d+);/g, (_, n) => String.fromCodePoint(n)).replace(/&lt;/g, "<").replace(/&gt;/g, ">").replace(/&quot;/g, '"').replace(/&apos;/g, "'").replace(/&amp;/g, "&");
  const used = new Set([...xliff.matchAll(/<trans-unit id="([^"]*)"/g)].map((m) => unescape(m[1]).replace(/^\/(.*?):dict\/.*$/s, "$1")).filter((k) => /[\u4e00-\u9fff]/.test(k)));
  const strings = readFileSync(join(ios, "Mailcabin/en.lproj/Localizable.strings"), "utf8");
  const done = new Set([...strings.matchAll(/^"((?:[^"\\]|\\.)*)" = /gm)].map((m) => JSON.parse(`"${m[1]}"`)));
  for (const m of readFileSync(join(ios, "Mailcabin/en.lproj/Localizable.stringsdict"), "utf8").matchAll(/^\t<key>(.*)<\/key>$/gm)) done.add(m[1]);
  const missing = [...used].filter((k) => !done.has(k));
  const stale = [...done].filter((k) => /[\u4e00-\u9fff]/.test(k) && !used.has(k));
  // 带数量的文字和系统弹窗的说明，中文也要有一份：缺了系统会显示英文
  const keys = (f, re) => [...readFileSync(join(ios, "Mailcabin", f), "utf8").matchAll(re)].map((m) => m[1]);
  for (const [f, re] of [["Localizable.stringsdict", /^\t<key>(.*)<\/key>$/gm], ["InfoPlist.strings", /^"(\w+)" = /gm]]) {
    const zh = new Set(keys(`zh-Hans.lproj/${f}`, re));
    for (const k of keys(`en.lproj/${f}`, re)) if (!zh.has(k)) missing.push(`${k}（zh-Hans.lproj/${f} 里没有）`);
  }
  console.log(`界面文字 ${used.size} 条，漏翻 ${missing.length} 条，不再使用 ${stale.length} 条`);
  for (const k of missing) console.log(`  漏翻：${k}`);
  for (const k of stale) console.log(`  没用到：${k}`);
  process.exitCode = missing.length ? 1 : 0;
} finally {
  rmSync(out, { recursive: true, force: true });
}
