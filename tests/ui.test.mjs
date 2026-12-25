// 浏览器测试（Playwright）：列表、阅读、写信、设置里的关键交互，以及英文界面不翻译用户内容
import assert from "node:assert/strict";
import { after, before, describe, test } from "node:test";
import { BASE, Client, deliver, mail, MOCK, sleep, sql } from "./helpers.mjs";

const { chromium } = await import(process.env.PLAYWRIGHT_MODULE || "playwright");
const HR = "hr@example.com";
let browser;
let errors = [];

async function open(opts = {}) {
  const ctx = await browser.newContext({ viewport: { width: 1440, height: 900 }, locale: opts.locale ?? "zh-CN" });
  await ctx.addInitScript((o) => {
    localStorage.setItem("cfm:undoSeconds", "0");
    if (o.lang) localStorage.setItem("cfm:lang", JSON.stringify(o.lang));
  }, opts);
  const page = await ctx.newPage();
  page.setDefaultTimeout(10000);
  page.on("pageerror", (e) => errors.push(e.message));
  await page.goto(BASE + "/auth/login");
  await page.waitForSelector(".row:not(.skeleton)");
  return page;
}

before(async () => {
  browser = await chromium.launch();
  // 接口测试留下的异常记录会在打开应用时弹出提醒，先清掉，免得挡住按钮
  sql("DELETE FROM events");
  // 单独跑这个文件时，接口测试建好的域名和发件设置还不存在
  const t = Math.floor(Date.now() / 1000);
  sql(`INSERT OR IGNORE INTO domains (name, zone_id, account_id, receive_status, send_provider, send_status, created_at, updated_at) VALUES
    ('example.com', 'z1', 'a1', 'active', 'resend', 'active', ${t}, ${t}), ('other.test', 'z2', 'a1', 'active', 'none', 'none', ${t}, ${t})`);
  const setup = await new Client().login();
  await setup.api("/settings", { method: "PUT", body: { resendApiKey: "re_test_key" } });
  // 足够多的邮件，用来测试列表滚动
  for (let i = 0; i < 45; i++) await deliver(mail({ to: HR, subject: `批量邮件 ${String(i).padStart(2, "0")}`, from: `user${i}@bulk.test` }), HR, `user${i}@bulk.test`);
  // 列表第一页 40 封，同一秒到的顺序不固定：隔开一秒，保证下面这几封排在最前面
  await sleep(1100);
  await deliver(mail({ to: HR, subject: "长会话", html: "<p>第一封 <b>HTML</b> 邮件</p>" }), HR);
  // 很长、带远程图片的 HTML 邮件：用来测试图片还没加载完时正文已经完整显示
  const paras = Array.from({ length: 40 }, (_, i) => `<p>第 ${i + 1} 段营销内容</p>`).join("");
  await deliver(mail({ to: HR, subject: "图片很多的邮件", html: `<img src="https://images.example.com/banner.png" width="600" height="200">${paras}` }), HR);
  await deliver(mail({ to: HR, subject: "预取后打开" }), HR);
  // 品牌头像：通过 DMARC 验证的显示，验证失败（冒充）的不显示
  await deliver(mail({ to: HR, subject: "GitHub 通知", from: "noreply@github.com", headers: { "Authentication-Results": "mx.cloudflare.net; dkim=pass header.d=github.com; dmarc=pass header.from=github.com; spf=pass" } }), HR, "noreply@github.com");
  await deliver(mail({ to: HR, subject: "冒充的通知", from: "service@paypal.com", headers: { "Authentication-Results": "mx.cloudflare.net; dkim=none; dmarc=none header.from=paypal.com; spf=fail" } }), HR, "service@paypal.com");
});

after(async () => {
  await browser?.close();
  assert.deepEqual(errors, [], "页面没有脚本错误");
});

describe("列表与阅读", () => {
  test("打开邮件后列表保持滚动位置", async () => {
    const page = await open();
    const body = page.locator(".list-body");
    await body.evaluate((el) => (el.scrollTop = 600));
    await page.waitForTimeout(300);
    // 点当前可见区域里的一行（同一秒投递的邮件排序不固定，不按主题找）
    const before = await body.evaluate((el) => el.scrollTop);
    const idx = await body.evaluate((el) => {
      const top = el.getBoundingClientRect().top;
      return [...el.querySelectorAll(".row")].findIndex((r) => r.getBoundingClientRect().top > top + 40);
    });
    assert.ok(before > 300 && idx > 0, `列表可以滚动（${before}，${idx}）`);
    await body.locator(".row").nth(idx).click();
    await page.waitForSelector(".reader-pane .thread-subject");
    const top = await body.evaluate((el) => el.scrollTop);
    assert.ok(top > 300, `滚动位置保留（${top}）`);
    await page.context().close();
  });

  test("点星标不会重新加载正文", async () => {
    const page = await open();
    await page.locator(".row", { hasText: "长会话" }).click();
    await page.waitForSelector(".reader-pane iframe");
    await page.evaluate(() => (document.querySelector(".reader-pane iframe").dataset.mark = "same"));
    await page.click(".reader-toolbar .star-btn");
    await page.waitForSelector(".reader-toolbar .star-btn.on");
    assert.equal(await page.evaluate(() => document.querySelector(".reader-pane iframe")?.dataset.mark), "same");
    await page.context().close();
  });

  test("图片还没加载完时，正文已经按完整高度显示", async () => {
    const page = await open();
    // 让图片代理非常慢
    await page.route("**/api/img**", (route) => setTimeout(() => route.abort().catch(() => {}), 8000));
    await page.locator(".row", { hasText: "图片很多的邮件" }).click();
    await page.waitForSelector(".reader-pane iframe");
    await page.waitForTimeout(1500);
    const h = await page.evaluate(() => document.querySelector(".reader-pane iframe").getBoundingClientRect().height);
    assert.ok(h > 600, `正文高度 ${h}px（不应停在初始的 120px）`);
    await page.context().close();
  });

  test("收信时没取到的图片：提示并可以手动加载；垃圾邮件不自动显示图片", async () => {
    const IMG = MOCK.replace("127.0.0.1", "localhost") + "/img";
    await deliver(mail({ to: HR, subject: "图片没取到", html: `<p>正文</p><img src="${IMG}/ui-down.png?fail=1">` }), HR);
    await deliver(mail({ to: HR, subject: "垃圾里的图片", html: `<p>正文</p><img src="${IMG}/ui-spam.png">`, headers: { "Authentication-Results": "mx.cloudflare.net; dmarc=fail header.from=sender.test" } }), HR);
    for (let i = 0; i < 20 && sql("SELECT state FROM message_images WHERE message_id = (SELECT id FROM messages WHERE subject = '图片没取到')")[0]?.state !== 1; i++) await sleep(300);
    const hits = () => fetch(`${MOCK}/__img`).then((r) => r.json()).then((xs) => xs.filter((x) => x.startsWith("/img/ui-")));
    for (const lang of ["zh", "en"]) {
      const page = await open({ lang });
      await page.locator(".row", { hasText: "图片没取到" }).click();
      const banner = page.locator(".reader-pane .remote-banner");
      await banner.getByText(lang === "zh" ? "有 1 张图片收信时没能取到。" : "1 image(s) couldn't be fetched when the mail arrived.").waitFor();
      if (process.env.SHOTS) await page.screenshot({ path: `${process.env.SHOTS}/missing-${lang}.png` });
      await page.context().close();
    }
    assert.equal((await hits()).length, 1, "打开两次都没有再联系发件人");
    const page = await open();
    await page.locator(".row", { hasText: "图片没取到" }).click();
    await page.locator("[data-load-img]").click();
    for (let i = 0; i < 20 && (await hits()).length < 2; i++) await sleep(200);
    assert.equal((await hits()).length, 2, "点了才去取");
    await page.goto(BASE + "/#/spam");
    await page.locator(".row", { hasText: "垃圾里的图片" }).click();
    await page.locator("[data-show-img]").waitFor();
    assert.equal(await page.locator("[data-trust]").count(), 0);
    if (process.env.SHOTS) await page.screenshot({ path: `${process.env.SHOTS}/spam.png` });
    assert.ok(!(await hits()).some((x) => x.includes("ui-spam")), "垃圾邮件的图片没有自动加载");
    await page.context().close();
  });

  test("悬停预取后打开：内容正确，邮件被标为已读", async () => {
    const page = await open();
    const row = page.locator(".row", { hasText: "预取后打开" });
    const peek = page.waitForRequest((r) => r.url().includes("peek=1"));
    await row.hover();
    await peek;
    await page.waitForTimeout(200);
    await row.click();
    await page.waitForSelector(".reader-pane .thread-subject", { hasText: "预取后打开" });
    await page.waitForTimeout(800);
    assert.equal(sql("SELECT is_read FROM messages WHERE subject = '预取后打开'")[0].is_read, 1);
    await page.context().close();
  });

  test("翻译：只有一个选项（界面语言），译文显示在正文位置，可以切回原文", async () => {
    const ctx = await browser.newContext({ viewport: { width: 1440, height: 900 }, locale: "zh-CN" });
    const page = await ctx.newPage();
    // 测试环境没有 Workers AI：模拟 AI 可用和翻译结果
    await page.route("**/api/me", async (route) => {
      const res = await route.fetch();
      route.fulfill({ response: res, json: { ...(await res.json()), ai: true } });
    });
    await page.route("**/api/ai/translate", (route) => route.fulfill({ json: { translation: "这是模拟的中文译文" } }));
    await page.goto(BASE + "/auth/login");
    await page.waitForSelector(".row:not(.skeleton)");
    await page.locator(".row", { hasText: "长会话" }).click();
    await page.waitForSelector(".reader-pane .msg.expanded [data-more]");
    await page.click(".reader-pane .msg.expanded [data-more]");
    assert.equal(await page.locator(".menu-item", { hasText: "翻译成" }).count(), 1, "只有一个翻译选项");
    await page.click(".menu-item:has-text('翻译成中文')");
    await page.waitForSelector(".msg.translated .tr-text", { hasText: "这是模拟的中文译文" });
    assert.ok(await page.locator(".msg.translated .tr-bar", { hasText: "已由 AI 翻译成中文" }).isVisible());
    assert.equal(await page.locator(".msg.translated .msg-body").isVisible(), false, "原文暂时隐藏");
    await page.click("[data-tr-toggle]");
    assert.ok(await page.locator(".msg.expanded .msg-body").isVisible(), "切回原文");
    await ctx.close();
  });

  test("品牌头像只给通过验证的发件人", async () => {
    const page = await open();
    assert.equal(await page.locator(".row", { hasText: "GitHub 通知" }).locator("img.av-img").count(), 1);
    assert.equal(await page.locator(".row", { hasText: "冒充的通知" }).locator("img.av-img").count(), 0);
    await page.context().close();
  });

  test("垃圾邮件列表里单行的永久删除：先确认，真正删掉，提示正确", async () => {
    await deliver(mail({ to: HR, subject: "单行删除的垃圾" }), HR);
    const page = await open();
    const [{ thread_id: tid }] = sql("SELECT thread_id FROM messages WHERE subject = '单行删除的垃圾'");
    await page.evaluate(
      (tid) => fetch("/api/threads/action", { method: "POST", headers: { "Content-Type": "application/json" }, body: JSON.stringify({ threadIds: [tid], action: "spam" }) }),
      tid,
    );
    await page.goto(BASE + "/#/spam");
    const row = page.locator(".row", { hasText: "单行删除的垃圾" });
    await row.hover();
    await row.locator('[data-act="delete_spam"]').click();
    await page.locator(".modal .btn.danger-solid", { hasText: "永久删除" }).click();
    await page.waitForSelector(".toast", { hasText: "已永久删除" });
    assert.equal(await page.locator(".toast", { hasText: "undefined" }).count(), 0);
    await row.waitFor({ state: "detached" });
    assert.equal(sql("SELECT COUNT(*) AS n FROM messages WHERE subject = '单行删除的垃圾'")[0].n, 0);
    await page.context().close();
  });

  test("焦点在侧栏链接上按回车，打开的是链接，不是第一封邮件", async () => {
    const page = await open();
    await page.focus('.sidebar a[href="#/sent"]');
    await page.keyboard.press("Enter");
    await page.waitForFunction(() => location.hash.startsWith("#/sent"));
    assert.equal(await page.evaluate(() => location.hash), "#/sent");
    await page.context().close();
  });
});

describe("写信", () => {
  test("双击发送只发出一封", async () => {
    const page = await open();
    let sends = 0;
    await page.route("**/api/send", (route) => {
      sends++;
      route.fulfill({ status: 200, contentType: "application/json", body: JSON.stringify({ ok: true, id: "x", threadId: null }) });
    });
    await page.keyboard.press("c");
    await page.waitForSelector(".composer.show");
    await page.fill(".composer [data-field=to] .rcpt-input", "x@client.test");
    await page.keyboard.press("Enter");
    await page.fill(".composer .subject", "双击测试");
    await page.locator(".composer .send-btn").dblclick();
    await page.waitForTimeout(1500);
    assert.equal(sends, 1);
    await page.context().close();
  });

  test("Resend 还在验证域名时发信：说明会自动发出，草稿里显示「等待验证」", async () => {
    const verified = (ok) => fetch(`${process.env.TEST_MOCK}/__verified`, { method: "POST", body: JSON.stringify({ domain: "example.com", ok }) });
    sql("UPDATE domains SET send_status = 'pending' WHERE name = 'example.com'");
    await verified(false);
    const page = await open();
    try {
      await page.keyboard.press("c");
      await page.waitForSelector(".composer.show");
      await page.fill(".composer [data-field=to] .rcpt-input", "wait@client.test");
      await page.keyboard.press("Enter");
      await page.fill('.composer .subject', "验证期间从网页发");
      await page.click(".composer .send-btn");
      await page.waitForSelector("text=通过后自动发出");
      await page.goto(BASE + "/#/drafts");
      const row = page.locator(".row.draft", { hasText: "验证期间从网页发" });
      await row.waitFor();
      assert.match(await row.innerText(), /等待验证/);
    } finally {
      await verified(true);
      sql("UPDATE domains SET send_status = 'active' WHERE name = 'example.com'");
      sql("DELETE FROM scheduled");
      await page.context().close();
    }
  });
});

describe("设置", () => {
  test("保存失败时不提示已保存，选项恢复原样", async () => {
    const page = await open();
    await page.goto(BASE + "/#/settings/general");
    await page.waitForSelector("[data-seg=images]");
    await page.route("**/api/settings", (route) => (route.request().method() === "PUT" ? route.fulfill({ status: 500, contentType: "application/json", body: '{"error":"模拟失败"}' }) : route.continue()));
    const before = await page.locator("[data-seg=images] button.on").getAttribute("data-v");
    await page.click(`[data-seg=images] button:not(.on)`);
    await page.waitForSelector(".toast", { hasText: "模拟失败" });
    assert.equal(await page.locator(".toast", { hasText: "已保存" }).count(), 0);
    assert.equal(await page.locator("[data-seg=images] button.on").getAttribute("data-v"), before);
    await page.context().close();
  });

  test("域名卡片提醒被其他路由规则接管的地址", async () => {
    const [{ name }] = sql("SELECT name FROM domains ORDER BY name LIMIT 1");
    sql(`UPDATE domains SET route_intercepts = '[{"to":"contact@${name}","action":"forward","target":["x@elsewhere.test"]}]' WHERE name = '${name}'`);
    try {
      const page = await open();
      await page.goto(BASE + "/#/domains");
      const notice = page.locator(`.domain-card[data-domain="${name}"] .dc-intercepts`);
      await notice.waitFor();
      assert.match(await notice.innerText(), new RegExp(`contact@${name.replace(/\./g, "\\.")}\\s+转发到 x@elsewhere\\.test，不会进入本应用`));
      await page.context().close();
    } finally {
      sql(`UPDATE domains SET route_intercepts = NULL WHERE name = '${name}'`);
    }
  });

  test("系统状态页可以打开", async () => {
    const page = await open();
    await page.goto(BASE + "/#/settings/system");
    await page.waitForSelector(".set-card", { hasText: "今日用量" });
    await page.context().close();
  });

  test("登录设备：列出这台设备，能显示登录二维码", async () => {
    const page = await open();
    await page.goto(BASE + "/#/settings/devices");
    await page.waitForSelector(".id-row .status.ok");
    await page.click("[data-pair]");
    await page.waitForSelector(".pair svg.qr path");
    await page.context().close();
  });

  test("登录页：手机扫码确认后自动登录；应用开通的邮箱直接显示二维码", async () => {
    const ctx = await browser.newContext({ viewport: { width: 1280, height: 900 }, locale: "zh-CN" });
    const page = await ctx.newPage();
    page.setDefaultTimeout(10000);
    page.on("pageerror", (e) => errors.push(e.message));
    await page.goto(BASE);
    await page.click("[data-scan]");
    await page.waitForSelector(".web-login svg.qr path");
    const url = new URL(await page.locator(".web-login").getAttribute("data-url"));
    assert.equal(url.searchParams.get("u"), BASE);
    assert.match(url.searchParams.get("d"), /Chrome/);
    const phone = await new Client().login();
    await phone.api("/web-login", { body: { code: url.searchParams.get("c") } });
    await page.waitForSelector(".row:not(.skeleton)");
    await ctx.close();

    const managed = await browser.newContext({ viewport: { width: 1280, height: 900 }, locale: "zh-CN" });
    const p2 = await managed.newPage();
    p2.on("pageerror", (e) => errors.push(e.message));
    await p2.route("**/api/me", async (r) => {
      const res = await r.fetch();
      await r.fulfill({ response: res, json: { ...(await res.json()), appManaged: true, passwordLogin: false, passkeyLogin: false, devLogin: false, oauthConfigured: false, memberLogin: false, canManage: false } });
    });
    await p2.goto(BASE);
    await p2.waitForSelector(".web-login svg.qr path");
    // 域名页不再说授权过期、也不给点了没用的登录链接
    await managed.request.get(BASE + "/auth/login");
    await p2.goto(BASE + "/#/domains");
    await p2.reload();
    await p2.waitForSelector("text=请在手机上的 Mailcabin 里操作");
    assert.equal(await p2.locator('a[href="/auth/login"]').count(), 0);
    await managed.close();
  });

  test("导入 mbox 文件", async () => {
    const page = await open();
    await page.goto(BASE + "/#/settings/data");
    await page.waitForSelector("[data-import-files]");
    const one = mail({ to: HR, subject: "从 mbox 导入 1" }).raw.replace(/\r\n/g, "\n");
    const two = mail({ to: HR, subject: "从 mbox 导入 2" }).raw.replace(/\r\n/g, "\n");
    const mbox = `From a@b Mon Jan  5 08:00:00 2026\n${one}\nFrom a@b Mon Jan  5 09:00:00 2026\n${two}\n`;
    await page.setInputFiles("[data-import-files]", { name: "test.mbox", mimeType: "application/mbox", buffer: Buffer.from(mbox) });
    await page.click("[data-import-start]");
    await page.waitForSelector(".import-progress", { hasText: "导入 2" });
    assert.equal(sql("SELECT COUNT(*) AS n FROM messages WHERE subject LIKE '从 mbox 导入%'")[0].n, 2);
    await page.context().close();
  });
});

describe("新邮件提示", () => {
  // 用假时钟快进轮询间隔（30 秒），不用真的等
  async function openWithClock({ init, ctxOpts } = {}) {
    const ctx = await browser.newContext({ viewport: { width: 1440, height: 900 }, locale: "zh-CN", ...ctxOpts });
    await ctx.addInitScript(() => localStorage.setItem("cfm:undoSeconds", "0"));
    if (init) await ctx.addInitScript(init);
    const page = await ctx.newPage();
    page.setDefaultTimeout(10000);
    page.on("pageerror", (e) => errors.push(e.message));
    await page.clock.install();
    await page.goto(BASE + "/auth/login");
    await page.waitForSelector(".row:not(.skeleton)");
    await settle(page);
    return page;
  }
  // 等请求和随后的渲染完成（页面里的定时器是假的，这里用真实时间）
  const settle = async (page) => {
    await page.waitForLoadState("networkidle").catch(() => {});
    await sleep(400);
  };
  const poll = async (page, ms = 31000) => {
    const res = page.waitForResponse((r) => r.url().endsWith("/api/poll"));
    await page.clock.fastForward(ms);
    await res;
    await sleep(700);
  };
  const newMailToast = (page) => page.locator(".toast", { hasText: "收到新邮件" });
  const post = (page, path, body) =>
    page.evaluate(([path, body]) => fetch("/api" + path, { method: "POST", headers: { "Content-Type": "application/json" }, body: JSON.stringify(body) }).then((r) => r.status), [path, body]);
  const tidOf = (subject) => sql(`SELECT thread_id FROM messages WHERE subject = '${subject}' ORDER BY created_at DESC LIMIT 1`)[0].thread_id;
  const setHidden = (page, hidden) =>
    page.evaluate((hidden) => {
      Object.defineProperty(document, "hidden", { configurable: true, get: () => hidden });
      Object.defineProperty(document, "visibilityState", { configurable: true, get: () => (hidden ? "hidden" : "visible") });
      document.dispatchEvent(new Event("visibilitychange"));
    }, hidden);

  test("真的来了新邮件：提示，列表里出现", async () => {
    const page = await openWithClock();
    await deliver(mail({ to: HR, subject: "真的新邮件" }), HR);
    await poll(page);
    assert.equal(await newMailToast(page).count(), 1);
    assert.equal(await page.locator(".row", { hasText: "真的新邮件" }).count(), 1);
    await page.context().close();
  });

  test("最近那封邮件早就看过并删掉了：打开页面后不提示收到新邮件", async () => {
    const box = "once@example.com";
    await sleep(1100);
    await deliver(mail({ to: box, subject: "看完就删" }), box);
    const page0 = await openWithClock();
    await post(page0, "/threads/action", { threadIds: [tidOf("看完就删")], action: "read" });
    await post(page0, "/threads/action", { threadIds: [tidOf("看完就删")], action: "trash" });
    await page0.context().close();
    const page = await openWithClock();
    await poll(page);
    assert.equal(await newMailToast(page).count(), 0);
    await page.context().close();
  });

  test("在别的设备上已经看过的邮件不提示，列表照常更新", async () => {
    const page = await openWithClock();
    await sleep(1100);
    await deliver(mail({ to: HR, subject: "手机上看过了" }), HR);
    await post(page, "/threads/action", { threadIds: [tidOf("手机上看过了")], action: "read" });
    await poll(page);
    assert.equal(await page.locator(".row", { hasText: "手机上看过了" }).count(), 1, "列表更新了");
    assert.equal(await newMailToast(page).count(), 0);
    await page.context().close();
  });

  test("关掉通知的地址来信不提示", async () => {
    const box = "muted@example.com";
    await deliver(mail({ to: box, subject: "静音前" }), box);
    sql(`UPDATE addresses SET muted = 1 WHERE address = '${box}'`);
    const page = await openWithClock();
    await sleep(1100);
    await deliver(mail({ to: box, subject: "静音后" }), box);
    await poll(page);
    assert.equal(await page.locator(".row", { hasText: "静音后" }).count(), 1);
    assert.equal(await newMailToast(page).count(), 0);
    await page.context().close();
  });

  test("页面在后台时系统通知已经提醒过的邮件，切回来不再提示一遍", async () => {
    const page = await openWithClock({
      init: () => {
        localStorage.setItem("cfm:notify", "true");
        Object.defineProperty(window, "Notification", { configurable: true, value: { permission: "granted", requestPermission: async () => "granted" } });
      },
    });
    await setHidden(page, true);
    await sleep(1100);
    await deliver(mail({ to: HR, subject: "后台时来的" }), HR);
    await page.clock.fastForward(3600000);
    const res = page.waitForResponse((r) => r.url().endsWith("/api/poll"));
    await setHidden(page, false);
    await res;
    await sleep(700);
    assert.equal(await page.locator(".row", { hasText: "后台时来的" }).count(), 1, "列表更新了");
    assert.equal(await newMailToast(page).count(), 0);
    await page.context().close();
  });

  test("页面开着过了零点：昨天的邮件不再显示在「今天」下面，阅读页的时间也更新", async () => {
    const page = await openWithClock();
    await page.locator(".row", { hasText: "长会话" }).first().click();
    await page.waitForSelector(".reader-pane .thread-subject", { hasText: "长会话" });
    const time = page.locator(".reader-pane .msg time").first();
    const before = await time.textContent();
    assert.ok(await page.locator(".group-head", { hasText: "今天" }).count());
    await poll(page, 86400000);
    assert.equal(await page.locator(".group-head", { hasText: "今天" }).count(), 0);
    assert.ok(await page.locator(".group-head", { hasText: "昨天" }).count());
    assert.notEqual(await time.textContent(), before);
    await page.context().close();
  });

  test("勾选着邮件时来了新邮件：先不动列表，取消勾选后补上", async () => {
    const page = await openWithClock();
    await page.locator(".row").first().hover();
    await page.locator(".row .check").first().click();
    await sleep(1100);
    await deliver(mail({ to: HR, subject: "勾选期间到达" }), HR);
    await poll(page);
    assert.equal(await page.locator(".row", { hasText: "勾选期间到达" }).count(), 0);
    await page.locator(".row.selected .check").first().click();
    await poll(page);
    assert.equal(await page.locator(".row", { hasText: "勾选期间到达" }).count(), 1);
    await page.context().close();
  });

  test("正在看的会话来了新回复：出现提示，点一下显示出来", async () => {
    const first = mail({ to: HR, subject: "进行中的对话" });
    await deliver(first, HR);
    const page = await openWithClock();
    await page.locator(".row", { hasText: "进行中的对话" }).click();
    await page.waitForSelector(".reader-pane .thread-subject", { hasText: "进行中的对话" });
    await sleep(1100);
    await deliver(mail({ to: HR, subject: "Re: 进行中的对话", text: "这是刚到的回复", inReplyTo: first.messageId }), HR);
    await poll(page);
    assert.equal(await page.locator(".reader-pane .msg").count(), 1, "正在看的内容不会自己变");
    await page.click(".reader-pane .thread-newer");
    await page.waitForSelector(".reader-pane .msg:nth-child(2)");
    assert.equal(await page.locator(".reader-pane .msg").count(), 2);
    assert.equal(await page.locator(".reader-pane .thread-newer").count(), 0);
    await page.context().close();
  });

  test("草稿箱开着时定时邮件已经发出：那一行自动消失", async () => {
    const page = await openWithClock();
    const owner = sql("SELECT user_id AS u FROM sessions ORDER BY created_at DESC LIMIT 1")[0].u;
    const t = Math.floor(Date.now() / 1000);
    sql(`INSERT INTO scheduled (id, owner, payload, send_at, status, created_at) VALUES ('sched-ui', '${owner}', '{"from":"${HR}","to":["x@y.test"],"subject":"马上发出的定时邮件"}', ${t + 40}, 'pending', ${t})`);
    await page.goto(BASE + "/#/drafts");
    await page.locator(".row", { hasText: "马上发出的定时邮件" }).waitFor();
    sql("UPDATE scheduled SET status = 'sent' WHERE id = 'sched-ui'");
    await poll(page, 61000);
    assert.equal(await page.locator(".row", { hasText: "马上发出的定时邮件" }).count(), 0);
    await page.context().close();
  });

  test("从系统通知直接点进一封新邮件：未读数马上更新，不用等下一次检查", async () => {
    sql("UPDATE messages SET is_read = 1");
    const page = await openWithClock();
    await deliver(mail({ to: HR, subject: "从通知点进来" }), HR);
    await page.evaluate(() => window.dispatchEvent(new Event("online"))); // 切回来时的检查和打开邮件几乎同时发生
    await page.evaluate((tid) => (location.hash = `#/inbox/t/${encodeURIComponent(tid)}`), tidOf("从通知点进来"));
    await page.waitForSelector(".reader-pane .thread-subject", { hasText: "从通知点进来" });
    await page.clock.runFor(1000);
    await settle(page);
    assert.doesNotMatch(await page.title(), /^\(/, "标题里没有未读数");
    assert.equal(await page.locator(".row.unread", { hasText: "从通知点进来" }).count(), 0);
    await page.context().close();
  });

  test("退出登录时取消这台设备的推送，不会退出后还弹通知", async () => {
    const page = await open();
    await page.evaluate(() => {
      const sub = { endpoint: "https://push.example.test/abc" };
      navigator.serviceWorker.getRegistration = async () => ({ getNotifications: async () => [], pushManager: { getSubscription: async () => sub } });
    });
    await page.click("[data-user]");
    const req = page.waitForRequest((r) => r.url().endsWith("/api/push/unsubscribe"));
    await page.click(".menu-item:has-text('退出登录')");
    assert.deepEqual((await req).postDataJSON(), { endpoint: "https://push.example.test/abc" });
    await page.context().close();
  });

  test("归档一封没看过的邮件再撤销：仍然是未读", async () => {
    await deliver(mail({ to: HR, subject: "归档后撤销" }), HR);
    const page = await open();
    const row = page.locator(".row", { hasText: "归档后撤销" });
    await row.hover();
    await row.locator('[data-act="archive"]').click();
    await page.click(".toast button:has-text('撤销')");
    await page.locator(".row.unread", { hasText: "归档后撤销" }).waitFor();
    assert.equal(sql("SELECT is_read FROM messages WHERE subject = '归档后撤销'")[0].is_read, 0);
    await page.context().close();
  });
});

// Service Worker 的系统通知：用调试协议模拟浏览器收到推送。
// 精简版无头浏览器（chromium_headless_shell）不支持通知，这里用完整版
describe("系统通知", () => {
  let full, ctx, page, cdp, regId;
  const tidOf = (subject) => sql(`SELECT thread_id FROM messages WHERE subject = '${subject}' ORDER BY created_at DESC LIMIT 1`)[0].thread_id;
  const act = (tid, action) =>
    ctx.request.post(BASE + "/api/threads/action", { data: { threadIds: [tid], action }, headers: { Origin: BASE } }).then((r) => assert.equal(r.status(), 200));
  const worker = () => ctx.serviceWorkers().find((w) => w.url().endsWith("/sw.js"));
  const shown = () => worker().evaluate(async () => (await self.registration.getNotifications()).map((n) => ({ title: n.title, body: n.body, silent: n.silent, url: n.data?.url })));
  // 每次推送之后弹过哪些通知（马上收起的也算）
  const push = async () => {
    await worker().evaluate(() => {
      self.shownLog = [];
      self.origShow ??= self.registration.showNotification.bind(self.registration);
      self.registration.showNotification = (title, opts) => (self.shownLog.push({ title, body: opts.body, silent: Boolean(opts.silent) }), self.origShow(title, opts));
    });
    await cdp.send("ServiceWorker.deliverPushMessage", { origin: BASE, registrationId: regId, data: "" });
    await sleep(1000);
    return worker().evaluate(() => self.shownLog);
  };

  before(async () => {
    sql("UPDATE messages SET is_read = 1");
    full = await chromium.launch({ channel: "chromium" });
    ctx = await full.newContext({ locale: "zh-CN" });
    await ctx.grantPermissions(["notifications"], { origin: BASE });
    page = await ctx.newPage();
    await page.goto(BASE + "/auth/login");
    await page.waitForSelector(".row:not(.skeleton)");
    const started = ctx.waitForEvent("serviceworker");
    await page.evaluate(async () => {
      await navigator.serviceWorker.register("/sw.js");
      await navigator.serviceWorker.ready;
      await (await caches.open("cfm-meta")).put("/__cfm/lang", new Response("zh"));
    });
    await started;
    cdp = await ctx.newCDPSession(page);
    const got = new Promise((resolve) =>
      cdp.on("ServiceWorker.workerRegistrationUpdated", (e) => {
        const r = e.registrations.find((x) => x.scopeURL.startsWith(BASE) && !x.isDeleted);
        if (r) resolve(r.registrationId);
      }),
    );
    await cdp.send("ServiceWorker.enable");
    regId = await got;
    // 离开应用：没有可见的应用窗口时，推送才弹系统通知
    await page.goto("about:blank");
  });
  after(() => full?.close());

  test("新邮件：显示发件人和主题，点开就是这封", async () => {
    await deliver(mail({ to: HR, subject: "推送的邮件" }), HR);
    const log = await push();
    assert.deepEqual(log, [{ title: "Alice", body: `推送的邮件\n发到 ${HR}`, silent: false }]);
    assert.equal((await shown())[0].url, `/#/inbox/t/${encodeURIComponent(tidOf("推送的邮件"))}`);
  });

  test("推送重复或晚到，没有更新的邮件：不再响", async () => {
    const log = await push();
    assert.deepEqual(log.map((x) => x.silent), [true]);
    assert.equal((await shown()).length, 1, "还没看的那条留着");
  });

  test("邮件已经在别的设备上看过，推送才送到：不说收到新邮件，旧通知一起收起", async () => {
    await act(tidOf("推送的邮件"), "read");
    await deliver(mail({ to: HR, subject: "推送晚到的邮件" }), HR);
    await act(tidOf("推送晚到的邮件"), "read");
    const log = await push();
    assert.ok(log.every((x) => x.silent && !/收到新邮件|推送/.test(x.body)), JSON.stringify(log));
    assert.deepEqual(await shown(), []);
  });

  test("离线几小时后才收到推送：显示没看过的那封，不是笼统的「收到新邮件」", async () => {
    await deliver(mail({ to: HR, subject: "几小时前的邮件" }), HR);
    sql("UPDATE messages SET created_at = created_at - 18000 WHERE subject = '几小时前的邮件'");
    // 这台设备上次提醒是昨天
    await worker().evaluate(async () => (await caches.open("cfm-meta")).put("/__cfm/notified", new Response(JSON.stringify({ since: Math.floor(Date.now() / 1000) - 80000, ids: [] }))));
    const log = await push();
    assert.equal(log[0].body, `几小时前的邮件\n发到 ${HR}`);
  });

  test("打开应用后收起通知；之后的推送不再提页面里已经列出来的旧邮件", async () => {
    assert.equal((await shown()).length, 1);
    await page.addInitScript(() => localStorage.setItem("cfm:notify", "true"));
    // 测试环境连不上推送服务：订阅会失败，不影响这里要检查的内容
    await page.goto(BASE + "/#/inbox");
    await page.waitForSelector(".row:not(.skeleton)");
    await sleep(800);
    assert.deepEqual(await shown(), []);
    await page.evaluate(() => import("/js/push-client.js").then((m) => m.markMailSeen()));
    await page.goto("about:blank");
    await sleep(1100);
    await deliver(mail({ to: HR, subject: "这封马上在手机上看" }), HR);
    await act(tidOf("这封马上在手机上看"), "read");
    const log = await push();
    assert.ok(log.every((x) => x.silent && !x.body.includes("几小时前的邮件")), JSON.stringify(log));
  });
});

describe("英文界面", () => {
  test("标签名、写信窗口里的主题不会被翻译", async () => {
    const id = "label-backup";
    sql(`INSERT OR IGNORE INTO labels (id, name, color, sort) VALUES ('${id}', '备用', '#888888', 0)`);
    const page = await open({ lang: "en", locale: "en-US" });
    await page.waitForSelector(".sidebar .nav-label", { hasText: "备用" });
    assert.equal(await page.locator(".sidebar .nav-label", { hasText: "Backup" }).count(), 0);
    await page.keyboard.press("c");
    await page.waitForSelector(".composer.show");
    await page.fill(".composer .subject", "状态：已发货");
    await page.waitForTimeout(300);
    assert.equal(await page.locator(".composer-title").textContent(), "状态：已发货");
    await page.context().close();
  });
});
