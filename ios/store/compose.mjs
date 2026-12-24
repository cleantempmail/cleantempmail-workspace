#!/usr/bin/env node
// 给原始画面加上标题，生成可以直接上传的商店截图（JPEG，没有透明通道）
//   node ios/store/compose.mjs        → ios/build/store/final/语言/iphone-1.jpg …
// 需要 Playwright：npm i --no-save playwright && npx playwright install chromium（或用 PLAYWRIGHT_MODULE 指定位置）
import { existsSync, mkdirSync, readFileSync } from "node:fs";
import { join, resolve } from "node:path";

const { chromium } = await import(process.env.PLAYWRIGHT_MODULE || "playwright");
const root = resolve(import.meta.dirname, "../build/store");
// App Store Connect 必填的两种：iPhone 灵动岛中等尺寸、iPad 13 寸。其他机型由 App Store 自动缩放
// iPhone Duo 用展开后横着的内屏尺寸
const SIZES = { iphone: [1206, 2622], ipad: [2064, 2752], duo: [2853, 2007] };
const SHOTS = [
  ["inbox", { "zh-Hans": ["用自己的域名收发邮件", "手机、平板和电脑都能用"], en: ["Email on your own domain", "On iPhone, iPad and the web"] }],
  ["setup", { "zh-Hans": ["授权一下就开通", "不用懂技术，应用替你全部配好"], en: ["Ready with one approval", "No technical skills needed"] }],
  ["addresses", { "zh-Hans": ["名字随便起，都能收到", "注册、购物、订阅，各用一个地址"], en: ["Any name receives mail", "One for shopping, another for sign-ups"] }],
  ["thread", { "zh-Hans": ["来信清楚，回复顺手", "附件、标签、定时发送，一样不少"], en: ["Easy to read and answer", "Attachments, labels and send later"] }],
  ["dark", { "zh-Hans": ["邮件只在你自己那里", "存在你的 Cloudflare 账户，我们看不到"], en: ["Your mail stays with you", "In your Cloudflare account. We can’t see it"] }],
];
const browser = await chromium.launch();
for (const [device, [w, h]] of Object.entries(SIZES)) {
  if (!existsSync(join(root, "raw", device))) continue;
  for (const lang of ["zh-Hans", "en"]) {
    mkdirSync(join(root, "final", lang), { recursive: true });
    for (const [i, [name, words]] of SHOTS.entries()) {
      const [title, sub] = words[lang];
      const dark = name === "dark";
      // 各设备的字号、边距和圆角，单位是画面宽度的百分之一
      const [big, small, top, gap, wide, bezel, radius] = { iphone: [8, 4.2, 12, 8, 82, 1.5, 12.5], ipad: [5.6, 2.9, 7, 5, 80, 1.4, 4.2], duo: [3.8, 1.9, 4, 3, 72, 0.9, 4.6] }[device];
      const u = w / 100;
      const screen = readFileSync(join(root, "raw", device, lang, `${name}.png`)).toString("base64");
      const page = await browser.newPage({ viewport: { width: w, height: h } });
      await page.setContent(`<!doctype html><html lang="${lang}"><style>
        * { box-sizing: border-box; margin: 0 }
        body { width: ${w}px; height: ${h}px; overflow: hidden; font-family: -apple-system, "SF Pro Display", "PingFang SC", sans-serif; text-align: center;
          background: ${dark ? "linear-gradient(180deg,#0b1a3a,#02060f)" : "linear-gradient(180deg,#f4f9ff,#cfe4ff)"}; color: ${dark ? "#fff" : "#0b1220"} }
        h1 { font-size: ${u * big}px; font-weight: 700; letter-spacing: -.02em; line-height: 1.15; padding-top: ${u * top}px }
        p { font-size: ${u * small}px; margin-top: ${small * u * 0.45}px; color: ${dark ? "#a9c4f5" : "#44546f"} }
        .screen { width: ${u * wide}px; margin: ${u * gap}px auto 0; padding: ${u * bezel}px; background: #0c0d10; border-radius: ${u * radius}px; box-shadow: 0 ${u * 2}px ${u * 7}px rgba(10,40,100,${dark ? 0.6 : 0.28}) }
        .screen img { display: block; width: 100%; border-radius: ${u * (radius - bezel)}px }
      </style><h1>${title}</h1><p>${sub}</p><div class="screen"><img src="data:image/png;base64,${screen}"></div></html>`);
      await page.screenshot({ path: join(root, "final", lang, `${device}-${i + 1}.jpg`), type: "jpeg", quality: 94 });
      await page.close();
    }
  }
}
await browser.close();
console.log(`已生成：${join(root, "final")}`);
