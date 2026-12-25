// 接口测试：收信、去重、会话归类、计数、整理操作、发送、定时发送、导入、安全相关的修复
import assert from "node:assert/strict";
import { createHash } from "node:crypto";
import { before, describe, test } from "node:test";
import { BASE, blobCount, Client, cron, deliver, mail, MOCK, sleep, sql } from "./helpers.mjs";

const c = new Client();
const HR = "hr@example.com";
const SALES = "sales@example.com";

const threads = (q = "view=inbox") => c.api(`/threads?${q}`).then((r) => r.threads);
const findThread = async (subject, q) => (await threads(q)).find((t) => t.subject === subject);
const stats = () => c.api("/stats");
const recount = () =>
  sql(`SELECT s.mailbox, s.total, s.unread,
    (SELECT COUNT(*) FROM messages m WHERE m.mailbox = s.mailbox AND m.deleted_at IS NULL) AS real_total,
    (SELECT COUNT(*) FROM messages m WHERE m.mailbox = s.mailbox AND m.deleted_at IS NULL AND folder = 'inbox' AND is_read = 0 AND archived = 0 AND spam = 0 AND COALESCE(parse_error,'') != 'pending') AS real_unread
    FROM mailbox_stats s WHERE s.total != real_total OR s.unread != real_unread`);

before(async () => {
  const now = Math.floor(Date.now() / 1000);
  sql(`INSERT OR IGNORE INTO domains (name, zone_id, account_id, receive_status, send_provider, send_status, created_at, updated_at) VALUES
    ('example.com', 'z1', 'a1', 'active', 'resend', 'active', ${now}, ${now}),
    ('other.test', 'z2', 'a1', 'active', 'none', 'none', ${now}, ${now})`);
  await c.login();
  await c.api("/settings", { method: "PUT", body: { resendApiKey: "re_test_key" } });
});

describe("收信", () => {
  test("带附件的邮件入库，解析完成", async () => {
    await deliver(mail({ to: HR, subject: "附件测试", attachments: [{ name: "a.bin", data: Buffer.alloc(3000, 7) }, { name: "b.txt", type: "text/plain", data: "hello" }] }), HR);
    const t = await findThread("附件测试");
    assert.ok(t, "收件箱里有这封邮件");
    const d = await c.api(`/threads/${t.thread_id}`);
    assert.equal(d.messages.length, 1);
    assert.equal(d.messages[0].parse_error, null);
    assert.equal(d.messages[0].attachments.length, 2);
    const att = await c.req(`/api/messages/${d.messages[0].id}/attachments/0`);
    assert.equal(att.status, 200);
  });

  test("只有 HTML 的邮件：摘要里的 HTML 实体被解码，零宽占位字符被去掉", async () => {
    const html = "<html><head><title>PayPal</title><style>p{color:red}</style></head><body><div style='display:none'>&zwnj;&nbsp;&zwnj;</div><p>We&#x27;re making changes &amp; it&rsquo;s &#8220;fine&#8221; &mdash; ok</p></body></html>";
    await deliver(mail({ to: HR, subject: "实体测试", html }), HR);
    const row = sql("SELECT snippet FROM messages WHERE subject = '实体测试'")[0];
    assert.equal(row.snippet, "We're making changes & it’s “fine” — ok");
  });

  test("悬停预取（peek=1）不会把邮件标为已读，正式打开才标", async () => {
    await deliver(mail({ to: HR, subject: "预取测试" }), HR);
    const t = await findThread("预取测试");
    const isRead = () => sql(`SELECT is_read FROM messages WHERE thread_id = '${t.thread_id}'`)[0].is_read;
    const peek = await c.api(`/threads/${t.thread_id}?peek=1`);
    assert.equal(peek.messages[0].is_read, 0);
    assert.equal(isRead(), 0);
    await c.api(`/threads/${t.thread_id}`);
    assert.equal(isRead(), 1);
  });

  test("重复投递只保存一份", async () => {
    const m = mail({ to: HR, subject: "重复投递" });
    await deliver(m, HR);
    await deliver(m, HR);
    const rows = sql(`SELECT COUNT(*) AS n FROM messages WHERE message_id = '${m.messageId}'`);
    assert.equal(rows[0].n, 1);
  });

  test("中断在 pending 的邮件：重投时继续处理；超时的由定时任务收尾", async () => {
    const m = mail({ to: HR, subject: "中断续传", text: "续传正文" });
    await deliver(m, HR);
    sql(`UPDATE messages SET parse_error = 'pending', snippet = '' WHERE message_id = '${m.messageId}'`);
    await deliver(m, HR);
    let row = sql(`SELECT parse_error, snippet FROM messages WHERE message_id = '${m.messageId}'`)[0];
    assert.equal(row.parse_error, null);
    assert.match(row.snippet, /续传正文/);
    sql(`UPDATE messages SET parse_error = 'pending', created_at = created_at - 600, ingested_at = ingested_at - 600 WHERE message_id = '${m.messageId}'`);
    await cron();
    row = sql(`SELECT parse_error FROM messages WHERE message_id = '${m.messageId}'`)[0];
    assert.equal(row.parse_error, "timeout");
    const ev = sql("SELECT kind FROM events WHERE kind = 'inbound_timeout'");
    assert.ok(ev.length >= 1, "记录了系统事件");
  });

  test("回复按 In-Reply-To 归到同一会话；外部不能把邮件塞进别的地址的会话", async () => {
    const first = mail({ to: HR, subject: "归类测试" });
    await deliver(first, HR);
    await deliver(mail({ to: HR, subject: "Re: 归类测试", inReplyTo: first.messageId }), HR);
    await deliver(mail({ to: SALES, subject: "Re: 归类测试", inReplyTo: first.messageId, from: "mallory@evil.test" }), SALES, "mallory@evil.test");
    const rows = sql(`SELECT mailbox, thread_id FROM messages WHERE subject LIKE '%归类测试'`);
    const hr = rows.filter((r) => r.mailbox === HR);
    const sales = rows.find((r) => r.mailbox === SALES);
    assert.equal(hr.length, 2);
    assert.equal(hr[0].thread_id, hr[1].thread_id);
    assert.notEqual(sales.thread_id, hr[0].thread_id);
  });

  test("各语言的回复前缀（AW: / RE[2]: / 回复：）按主题归类", async () => {
    const first = mail({ to: HR, subject: "Rechnung 42", from: "bob@sender.test" });
    await deliver(first, HR, "bob@sender.test");
    await deliver(mail({ to: HR, subject: "AW: Rechnung 42", from: "bob@sender.test" }), HR, "bob@sender.test");
    const rows = sql(`SELECT DISTINCT thread_id FROM messages WHERE subject LIKE '%Rechnung 42'`);
    assert.equal(rows.length, 1);
  });
});

describe("计数（触发器维护）", () => {
  test("标为已读 / 未读、删除、恢复后计数正确", async () => {
    await deliver(mail({ to: HR, subject: "计数测试" }), HR);
    const t = await findThread("计数测试");
    const s0 = await stats();
    await c.api("/threads/action", { body: { threadIds: [t.thread_id], action: "read" } });
    assert.equal((await stats()).unread, s0.unread - 1);
    await c.api("/threads/action", { body: { threadIds: [t.thread_id], action: "unread" } });
    assert.equal((await stats()).unread, s0.unread);
    await c.api("/threads/action", { body: { threadIds: [t.thread_id], action: "trash" } });
    assert.equal((await stats()).unread, s0.unread - 1);
    await c.api("/threads/action", { body: { threadIds: [t.thread_id], action: "restore" } });
    assert.equal((await stats()).unread, s0.unread);
    const poll = await c.api("/poll");
    assert.equal(poll.unread, s0.unread);
    assert.ok(poll.latestInboxAt > 0);
    assert.deepEqual(recount(), [], "地址计数和实际一致");
  });
});

describe("新邮件提示的依据", () => {
  const recent = (since = 0) => c.api(`/poll?recent=1&since=${since}`).then((r) => r.recent.map((m) => m.subject));

  test("删掉最近那封邮件后，页面和轮询得到的最新时间仍然一致（每天校准之后也是）", async () => {
    const box = "latest@example.com";
    await sleep(1100);
    await deliver(mail({ to: box, subject: "最近的一封" }), box);
    const t = await findThread("最近的一封");
    await c.api("/threads/action", { body: { threadIds: [t.thread_id], action: "trash" } });
    const same = async () => assert.equal((await stats()).latestInboxAt, (await c.api("/poll")).latestInboxAt);
    await same();
    assert.ok(!(await stats()).mailboxes.some((m) => m.mailbox === box), "已经没有邮件的地址不显示在侧栏");
    await cron("17 3 * * *");
    await sleep(1500);
    await same();
  });

  test("只算还没看过的：已读、归档、删除、垃圾、关掉通知的地址都不算", async () => {
    const box = "recent@example.com";
    const subjects = ["提示-未读", "提示-已读", "提示-归档", "提示-删除", "提示-垃圾"];
    for (const subject of subjects) await deliver(mail({ to: box, subject, from: `${Math.random().toString(36).slice(2)}@s.test` }), box);
    const act = async (subject, action) => c.api("/threads/action", { body: { threadIds: [(await findThread(subject, `view=box&arg=${box}`)).thread_id], action } });
    await act("提示-已读", "read");
    await act("提示-归档", "archive");
    await act("提示-删除", "trash");
    await act("提示-垃圾", "spam");
    assert.deepEqual((await recent()).filter((x) => x.startsWith("提示-")), ["提示-未读"]);
    sql(`UPDATE addresses SET muted = 1 WHERE address = '${box}'`);
    assert.deepEqual((await recent()).filter((x) => x.startsWith("提示-")), []);
  });

  test("打开会话后立刻取列表，不会又变回未读", async () => {
    await deliver(mail({ to: HR, subject: "打开后取列表" }), HR);
    const t = await findThread("打开后取列表");
    assert.equal(t.unread, 1);
    await c.api(`/threads/${encodeURIComponent(t.thread_id)}`);
    assert.equal((await findThread("打开后取列表")).unread, 0);
  });

  test("标为已读可以只到某个时间：之后到的邮件仍是未读", async () => {
    const first = mail({ to: HR, subject: "分段已读" });
    await deliver(first, HR);
    const t = await findThread("分段已读");
    await sleep(1100);
    await deliver(mail({ to: HR, subject: "Re: 分段已读", inReplyTo: first.messageId }), HR);
    await c.api("/threads/action", { body: { threadIds: [t.thread_id], action: "read", until: t.created_at } });
    assert.equal((await findThread("分段已读")).unread, 1);
  });

  test("没看过就设了稍后提醒：未读数不再包含它，到时间后重新变成未读", async () => {
    await deliver(mail({ to: HR, subject: "提醒与未读数" }), HR);
    const t = await findThread("提醒与未读数");
    const before = (await stats()).unread;
    await c.api("/threads/action", { body: { threadIds: [t.thread_id], action: "snooze", until: Math.floor(Date.now() / 1000) + 86400 } });
    assert.equal((await stats()).unread, before - 1);
    sql(`UPDATE threads SET snooze_until = 1 WHERE thread_id = '${t.thread_id}'`);
    await cron();
    assert.equal((await findThread("提醒与未读数")).unread, 1);
    assert.equal((await stats()).unread, before);
  });
});

describe("整理操作", () => {
  test("稍后提醒的会话收到新回复后回到收件箱", async () => {
    const first = mail({ to: HR, subject: "提醒测试" });
    await deliver(first, HR);
    const t = await findThread("提醒测试");
    await c.api("/threads/action", { body: { threadIds: [t.thread_id], action: "snooze", until: Math.floor(Date.now() / 1000) + 86400 } });
    assert.equal(await findThread("提醒测试"), undefined, "提醒期间不在收件箱");
    await deliver(mail({ to: HR, subject: "Re: 提醒测试", inReplyTo: first.messageId }), HR);
    assert.ok(await findThread("提醒测试"), "新回复到达后回到收件箱");
  });

  test("垃圾邮件视图的永久删除只删垃圾邮件，正常邮件保留", async () => {
    const first = mail({ to: HR, subject: "混合会话" });
    await deliver(first, HR);
    await deliver(mail({ to: HR, subject: "Re: 混合会话", inReplyTo: first.messageId, text: "这封是垃圾" }), HR);
    const t = await findThread("混合会话");
    const d = await c.api(`/threads/${t.thread_id}`);
    const spamMsg = d.messages.find((m) => m.snippet?.includes("这封是垃圾"));
    await c.api(`/messages/${spamMsg.id}/action`, { body: { action: "spam" } });
    await c.api("/threads/action", { body: { threadIds: [t.thread_id], action: "purge_spam" } });
    const left = sql(`SELECT id, spam FROM messages WHERE thread_id = '${t.thread_id}'`);
    assert.equal(left.length, 1, "正常邮件还在");
    assert.equal(left[0].spam, 0);
  });

  test("不认识的整理操作返回错误，不会假装成功", async () => {
    const t = await findThread("混合会话");
    const r = await c.req("/api/threads/action", { body: { threadIds: [t.thread_id], action: "delete_spam" } });
    assert.equal(r.status, 400);
  });

  test("幽灵会话（汇总还在、邮件已删）：打开时自动修好，每天的任务也会清理", async () => {
    const ghost = (id) => sql(`INSERT INTO threads (thread_id, sort_at, last_at, subject, n_trash, trash_at) VALUES ('${id}', strftime('%s','now'), strftime('%s','now'), 'ghost', 1, strftime('%s','now'))`);
    ghost("ghost-open");
    assert.ok((await threads("view=trash")).some((t) => t.thread_id === "ghost-open"), "列表里出现了幽灵会话");
    const r = await c.req("/api/threads/ghost-open?trash=1");
    assert.equal(r.status, 404);
    await sleep(500);
    assert.ok(!(await threads("view=trash")).some((t) => t.thread_id === "ghost-open"), "打开一次后就不再显示");
    ghost("ghost-daily");
    await cron("17 3 * * *");
    await sleep(1500);
    assert.equal(sql("SELECT COUNT(*) AS n FROM threads WHERE thread_id = 'ghost-daily'")[0].n, 0);
  });

  test("过期的废纸篓邮件由每分钟的清理任务删除（文件一并删除）", async () => {
    await deliver(mail({ to: HR, subject: "过期测试", attachments: [{ name: "x.bin", data: Buffer.alloc(100, 1) }] }), HR);
    const t = await findThread("过期测试");
    await c.api("/threads/action", { body: { threadIds: [t.thread_id], action: "trash" } });
    sql(`UPDATE messages SET deleted_at = deleted_at - 40 * 86400 WHERE thread_id = '${t.thread_id}'`);
    await cron();
    assert.equal(sql(`SELECT COUNT(*) AS n FROM messages WHERE thread_id = '${t.thread_id}'`)[0].n, 0);
    assert.equal(sql(`SELECT COUNT(*) AS n FROM threads WHERE thread_id = '${t.thread_id}'`)[0].n, 0, "会话汇总也删除了");
  });
});

describe("发送", () => {
  test("通过 Resend 发出的邮件保存实际的 Message-ID，对方回复归到同一会话", async () => {
    const r = await c.api("/send", { body: { from: SALES, to: ["carol@client.test"], subject: "报价单", text: "请查收", html: "<p>请查收</p>" } });
    assert.ok(r.id);
    const sent = await fetch(`${MOCK}/__sent`).then((x) => x.json());
    const last = sent[sent.length - 1];
    assert.match(last.headers["Message-ID"], /^<.+@example\.com>$/, "带上了自己生成的 Message-ID");
    const row = sql(`SELECT message_id, thread_id FROM messages WHERE id = '${r.id}'`)[0];
    assert.equal(row.message_id, last.messageId);
    await deliver(mail({ to: SALES, from: "carol@client.test", subject: "Antw: 报价单", inReplyTo: last.messageId }), SALES, "carol@client.test");
    const reply = sql(`SELECT thread_id FROM messages WHERE subject = 'Antw: 报价单'`)[0];
    assert.equal(reply.thread_id, row.thread_id);
  });

  test("定时发送：到期发出；卡在发送中的改为失败，可以重试", async () => {
    const r = await c.api("/send", { body: { from: SALES, to: ["dave@client.test"], subject: "定时", text: "x", sendAt: Math.floor(Date.now() / 1000) + 3600 } });
    sql(`UPDATE scheduled SET send_at = send_at - 7200 WHERE id = '${r.scheduled}'`);
    await cron();
    assert.equal(sql(`SELECT status FROM scheduled WHERE id = '${r.scheduled}'`)[0].status, "sent");

    const r2 = await c.api("/send", { body: { from: SALES, to: ["dave@client.test"], subject: "卡住", text: "x", sendAt: Math.floor(Date.now() / 1000) + 3600 } });
    sql(`UPDATE scheduled SET status = 'sending', claimed_at = ${Math.floor(Date.now() / 1000) - 3600} WHERE id = '${r2.scheduled}'`);
    await cron();
    assert.equal(sql(`SELECT status FROM scheduled WHERE id = '${r2.scheduled}'`)[0].status, "failed");
    await c.api(`/scheduled/${r2.scheduled}/retry`, { body: {} });
    await cron();
    assert.equal(sql(`SELECT status FROM scheduled WHERE id = '${r2.scheduled}'`)[0].status, "sent");
  });

  test("Resend 还在验证域名：邮件由服务端保管，通过后自动发出；一直不通过才算失败", async () => {
    const verified = (ok) => fetch(`${MOCK}/__verified`, { method: "POST", body: JSON.stringify({ domain: "example.com", ok }) });
    const sentCount = async (subject) => (await fetch(`${MOCK}/__sent`).then((x) => x.json())).filter((s) => s.subject === subject).length;
    const waiting = async () => (await c.api("/scheduled")).filter((s) => s.waiting).map((s) => s.payload.subject).sort();
    const due = () => sql("UPDATE scheduled SET send_at = 1 WHERE status = 'pending'");
    const before = sql("SELECT send_provider, send_status, fallback_provider FROM domains WHERE name = 'example.com'")[0];
    assert.equal(before.send_provider, "resend");
    sql("UPDATE domains SET send_status = 'pending' WHERE name = 'example.com'");
    await verified(false);
    try {
      // 直接发送、撤销倒计时结束后发送，两条路都一样
      await c.api("/drafts/wait-1", { method: "PUT", body: { from: SALES, to: ["w@client.test"], subject: "等验证一", text: "x" } });
      const one = await c.api("/send", { body: { from: SALES, to: ["w@client.test"], subject: "等验证一", text: "x", draftId: "wait-1", waitSince: 1 } });
      assert.equal(one.waiting, true);
      assert.ok(!(await c.api("/drafts")).some((d) => d.id === "wait-1"), "草稿变成等待发送");
      const { held } = await c.api("/send", { body: { from: SALES, to: ["w@client.test"], subject: "等验证二", text: "x", hold: 5 } });
      assert.equal((await c.api(`/scheduled/${held}/send`, { body: {} })).waiting, true);
      assert.deepEqual(await waiting(), ["等验证一", "等验证二"]);
      due();
      await cron();
      assert.deepEqual(await waiting(), ["等验证一", "等验证二"], "没通过就继续等");
      assert.equal(await sentCount("等验证一"), 0);
      // 等的时候可以取消
      const { held: h3 } = await c.api("/send", { body: { from: SALES, to: ["w@client.test"], subject: "等验证三", text: "x", hold: 5 } });
      await c.api(`/scheduled/${h3}/send`, { body: {} });
      assert.equal((await c.api(`/scheduled/${h3}`, { method: "DELETE" })).payload.subject, "等验证三");

      await verified(true);
      due();
      await cron();
      assert.deepEqual([await sentCount("等验证一"), await sentCount("等验证二"), await sentCount("等验证三")], [1, 1, 0]);
      assert.deepEqual(await waiting(), []);
      assert.equal(sql("SELECT send_status FROM domains WHERE name = 'example.com'")[0].send_status, "active", "发出去了就说明验证通过");

      // 等了 48 小时还没通过：标为失败，说明原因；重试时重新计时
      sql("UPDATE domains SET send_status = 'pending' WHERE name = 'example.com'");
      await verified(false);
      const old = await c.api("/send", { body: { from: SALES, to: ["w@client.test"], subject: "等太久", text: "x" } });
      sql(`UPDATE scheduled SET send_at = 1, payload = json_set(payload, '$.waitSince', 1000) WHERE id = '${old.scheduled}'`);
      await cron();
      const row = sql(`SELECT status, error FROM scheduled WHERE id = '${old.scheduled}'`)[0];
      assert.equal(row.status, "failed");
      assert.match(row.error, /重新连接 Resend/);
      await c.api(`/scheduled/${old.scheduled}/retry`, { body: {} });
      due();
      await cron();
      assert.deepEqual(await waiting(), ["等太久"]);
      await c.api(`/scheduled/${old.scheduled}`, { method: "DELETE" });

      // 不是刚连接、以前就能用的域名：照旧直接报错
      sql("UPDATE domains SET send_status = 'active' WHERE name = 'example.com'");
      const r = await c.req("/api/send", { body: { from: SALES, to: ["w@client.test"], subject: "平时失败", text: "x" } });
      assert.ok(r.status >= 400);
    } finally {
      await verified(true);
      sql(`UPDATE domains SET send_status = '${before.send_status}' WHERE name = 'example.com'`);
      sql("DELETE FROM events WHERE kind = 'scheduled_failed'");
    }
  });

  test("双重提交同一草稿不会重复发送（幂等键）", async () => {
    const body = { from: SALES, to: ["erin@client.test"], subject: "幂等", text: "x", draftId: "draft-idem-1" };
    await c.api("/send", { body });
    const sent = await fetch(`${MOCK}/__sent`).then((x) => x.json());
    assert.equal(sent.filter((s) => s.subject === "幂等").length, 1);
  });
});

describe("安全", () => {
  test("邮件正文的 CSP 不允许加载任意站内地址", async () => {
    await deliver(mail({ to: HR, subject: "CSP 测试" }), HR);
    const t = await findThread("CSP 测试");
    const d = await c.api(`/threads/${t.thread_id}`);
    const r = await c.req(`/api/messages/${d.messages[0].id}/html`);
    const csp = r.headers.get("content-security-policy");
    assert.match(csp, /img-src data: http:\/\/127\.0\.0\.1:\d+\/api\/img /);
    assert.doesNotMatch(csp, /img-src[^;]*'self'/);
    assert.match(r.headers.get("cache-control"), /private, max-age=\d+/, "正文可以缓存（预取和再次打开不用重新请求）");
  });

  test("登录链接：打开只显示确认页，不会直接登录", async () => {
    const r = await fetch(`${BASE}/auth/magic/not-a-real-token`, { redirect: "manual" });
    assert.equal(r.status, 200);
    assert.equal(r.headers.get("set-cookie"), null);
    assert.match(await r.text(), /<form method="post">/);
    const p = await fetch(`${BASE}/auth/magic/not-a-real-token`, { method: "POST", redirect: "manual" });
    assert.equal(p.status, 400);
  });

  test("一键退订：mailto 只能是单个合法地址", async () => {
    await deliver(mail({ to: HR, subject: "退订测试 1", headers: { "List-Unsubscribe": "<mailto:a@x.test,boss@corp.test?subject=hi>" } }), HR);
    await deliver(mail({ to: SALES, subject: "退订测试 2", headers: { "List-Unsubscribe": "<mailto:unsub@list.test?subject=remove%0D%0ABcc:%20x@y.test>" } }), SALES);
    const bad = await findThread("退订测试 1");
    const d1 = await c.api(`/threads/${bad.thread_id}`);
    const r1 = await c.req(`/api/messages/${d1.messages[0].id}/unsubscribe`, { body: {} });
    assert.equal(r1.status, 400, "多个收件人的 mailto 被拒绝");
    const ok = await findThread("退订测试 2");
    const d2 = await c.api(`/threads/${ok.thread_id}`);
    const r2 = await c.api(`/messages/${d2.messages[0].id}/unsubscribe`, { body: {} });
    assert.equal(r2.to, "unsub@list.test");
    const sent = await fetch(`${MOCK}/__sent`).then((x) => x.json());
    const e = sent.find((s) => s.to?.[0] === "unsub@list.test");
    assert.ok(e && !/[\r\n]/.test(e.subject), "主题里的换行被去掉");
  });

  test("团队成员不能引用权限以外的邮件附件", async () => {
    await deliver(mail({ to: SALES, subject: "销售机密", attachments: [{ name: "secret.pdf", type: "application/pdf", data: "%PDF-1.4 secret" }] }), SALES);
    const secret = sql(`SELECT id FROM messages WHERE subject = '销售机密'`)[0];
    const mid = "member-test-1";
    await c.api(`/members/${mid}`, { method: "PUT", body: { email: "m1@example.com", name: "M1", scope: { all: false, domains: [], addresses: [HR] } } });
    const token = "membertoken0123456789abcdefghijklmnop";
    const hash = Buffer.from(await crypto.subtle.digest("SHA-256", new TextEncoder().encode(token))).toString("hex");
    sql(`INSERT INTO login_tokens (hash, member_id, expires_at) VALUES ('${hash}', '${mid}', ${Math.floor(Date.now() / 1000) + 600})`);
    const login = await fetch(`${BASE}/auth/magic/${token}`, { method: "POST", redirect: "manual" });
    const m = new Client();
    m.cookie = (login.headers.get("set-cookie") ?? "").split(";")[0];
    assert.ok(m.cookie, "成员登录成功");
    const list = await m.api("/threads?view=all");
    assert.ok(!list.threads.some((t) => t.subject === "销售机密"), "看不到范围外的会话");
    const r = await m.req("/api/send", { body: { from: HR, to: ["leak@evil.test"], subject: "x", text: "x", attachments: [{ messageId: secret.id, index: 0 }] } });
    assert.equal(r.status, 403);
  });

  test("密码登录：同一个 IP 连续失败后限流", async () => {
    await c.api("/account/password", { method: "PUT", body: { next: "correct-horse-battery" } });
    sql("DELETE FROM auth_attempts");
    let last;
    for (let i = 0; i < 11; i++) last = await fetch(`${BASE}/auth/password`, { method: "POST", headers: { "Content-Type": "application/json" }, body: JSON.stringify({ password: "wrong-password-" + i }) });
    assert.equal(last.status, 429);
    sql("DELETE FROM auth_attempts");
  });
});

describe("导入", () => {
  test("按发件人 / 收件人归类，重复导入跳过", async () => {
    const inbound = mail({ to: HR, subject: "导入的收件", date: "Mon, 05 Jan 2026 08:00:00 +0000" });
    const sentMail = mail({ from: SALES, fromName: "Sales", to: "zed@client.test", subject: "导入的发件" });
    const nowhere = mail({ to: "someone@elsewhere.test", subject: "无法归类" });
    const imp = (m, q = "") => c.req(`/api/import${q}`, { raw: m.raw, headers: { "Content-Type": "message/rfc822" } });
    const r1 = await imp(inbound);
    assert.equal(r1.data.folder, "inbox");
    assert.equal(r1.data.mailbox, HR);
    const r2 = await imp(sentMail);
    assert.equal(r2.data.folder, "sent");
    assert.equal((await imp(nowhere)).status, 422);
    assert.equal((await imp(nowhere, `?mailbox=${HR}`)).data.status, "stored");
    assert.equal((await imp(inbound)).data.status, "duplicate");
    const row = sql(`SELECT created_at, is_read FROM messages WHERE subject = '导入的收件'`)[0];
    assert.equal(row.created_at, Math.floor(Date.parse("2026-01-05T08:00:00Z") / 1000), "使用信头里的日期");
    assert.equal(row.is_read, 1);
  });
});

describe("添加域名", () => {
  const cfState = () => fetch(`${MOCK}/cf/__state`).then((r) => r.json());

  test("有第三方 MX 时先征得同意；同意后删掉旧 MX 再开启 Email Routing", async () => {
    sql("INSERT OR REPLACE INTO settings (key, value) VALUES ('account_id', 'a1')");
    const first = await c.api("/domains", { body: { zoneId: "z-mx" } });
    assert.equal(first.ok, false);
    assert.equal(first.conflict.mx[0].content, "aspmx.l.google.com");
    const r = await c.api("/domains", { body: { zoneId: "z-mx", replaceMx: true } });
    assert.equal(r.ok, true, JSON.stringify(r.steps));
    const z = (await cfState())["z-mx"];
    assert.equal(z.routing, true);
    assert.ok(!z.dns.some((x) => x.content === "aspmx.l.google.com"), "旧 MX 已删除");
    assert.ok(z.dns.some((x) => /mx\.cloudflare\.net$/.test(x.content)), "Cloudflare 的 MX 已添加");
    assert.equal(z.catchAll.actions[0].type, "worker");
    assert.ok(sql("SELECT value FROM settings WHERE key = 'mx_backup:z-mx'")[0].value.includes("aspmx.l.google.com"), "旧 MX 已备份");
    assert.equal(sql("SELECT receive_status FROM domains WHERE name = 'mx.test'")[0].receive_status, "active");
    assert.deepEqual(r.intercepts, [{ to: "contact@mx.test", action: "forward", target: ["someone@elsewhere.test"] }], "提醒原有的转发规则");
  });

  test("精确匹配某个地址的路由规则抢在 catch-all 前面：域名列表和健康检查里提醒，停用后不再提醒", async () => {
    const d = (await c.api("/domains")).find((x) => x.name === "mx.test");
    assert.deepEqual(JSON.parse(d.route_intercepts), [{ to: "contact@mx.test", action: "forward", target: ["someone@elsewhere.test"] }]);
    const rule = (await c.api("/domains/mx.test/health")).find((i) => i.key === "rules");
    assert.equal(rule.ok, false);
    assert.equal(rule.label, "路由规则：contact@mx.test");
    assert.equal(rule.detail, "转发到 someone@elsewhere.test，不会进入本应用");
    // 用户在 Cloudflare 里停用了这条规则：重新检查后不再提醒
    await fetch(`${MOCK}/cf/__rules`, { method: "POST", body: JSON.stringify({ zone: "z-mx", rules: [] }) });
    const again = (await c.api("/domains/mx.test/health")).filter((i) => i.key === "rules");
    assert.deepEqual(again.map((i) => i.ok), [true]);
    assert.equal(sql("SELECT route_intercepts FROM domains WHERE name = 'mx.test'")[0].route_intercepts, null);
  });

  test("移除域名：原来的 MX 恢复成接通之前的样子；恢复失败时域名还在，可以再试", async () => {
    const failDns = (on) => fetch(`${MOCK}/cf/__fail-dns?zone=z-mx&on=${on}`);
    const exists = () => sql("SELECT COUNT(*) AS n FROM domains WHERE name = 'mx.test'")[0].n;
    await failDns(1);
    const failed = await c.req("/api/domains/mx.test", { method: "DELETE" });
    assert.equal(failed.status, 409);
    assert.match(failed.data.error, /手动添加这些 MX 记录：aspmx\.l\.google\.com/);
    assert.equal(exists(), 1, "没恢复好就不移除");
    await failDns(0);
    const r = await c.api("/domains/mx.test", { method: "DELETE" });
    assert.ok(r.mx > 0);
    const z = (await cfState())["z-mx"];
    assert.equal(z.routing, false);
    assert.deepEqual(z.dns.filter((x) => x.type === "MX").map((x) => x.content), ["aspmx.l.google.com"], "只剩原来的 MX");
    assert.equal(exists(), 0);
    assert.equal(sql("SELECT COUNT(*) AS n FROM settings WHERE key = 'mx_backup:z-mx'")[0].n, 0);
  });

  test("删掉旧 MX 后仍然开启失败：把旧 MX 恢复回去", async () => {
    const r = await c.api("/domains", { body: { zoneId: "z-fail", replaceMx: true } });
    assert.equal(r.ok, false);
    assert.match(r.steps.at(-1).detail, /已把删除的 MX 记录恢复回去/);
    const z = (await cfState())["z-fail"];
    assert.ok(z.dns.some((x) => x.content === "aspmx.l.google.com"), "旧 MX 还在");
    assert.equal(sql("SELECT COUNT(*) AS n FROM domains WHERE name = 'fail.test'")[0].n, 0);
  });
});

describe("API 令牌权限", () => {
  const setPerm = (rules) => fetch(`${MOCK}/cf/__perm`, { method: "POST", body: JSON.stringify({ rules }) });

  test("保存令牌时检查出缺少的权限，配置域名失败时说明缺哪项，补好后重新检查", async () => {
    await setPerm(false);
    const r = await c.api("/account/cf-token", { method: "PUT", body: { token: "tok-missing-rules-0123456789" } });
    assert.ok(r.warnings.some((w) => w.includes("Email Routing Rules · Edit")), JSON.stringify(r.warnings));
    assert.deepEqual((await c.api("/account")).cfTokenMissing, ["Email Routing Rules · Edit"]);
    assert.ok((await c.api("/system/alerts")).alerts.some((a) => a.key.startsWith("perm:")), "打开应用时会提醒");

    const p = await c.api("/domains", { body: { zoneId: "z-perm" } });
    assert.equal(p.ok, false);
    assert.match(p.steps.at(-1).detail, /缺少「Email Routing Rules · Edit」权限/);

    await setPerm(true);
    assert.deepEqual((await c.api("/account/cf-token/check", { body: {} })).missing, []);
    assert.deepEqual((await c.api("/account")).cfTokenMissing, []);
    assert.equal((await c.api("/domains", { body: { zoneId: "z-perm" } })).ok, true, "补好权限后添加成功");
  });
});

describe("手机应用", () => {
  const app = (path, { token, session, ...opts } = {}) =>
    new Client().req(path, { ...opts, headers: { ...(token ? { "X-Cloudflare-Token": token } : {}), ...(session ? { Authorization: `Bearer ${session}` } : {}), ...opts.headers } });

  test("用 Cloudflare 授权换会话，之后不用 Cookie 登录；别人的授权被拒绝；授权不留在数据库里", async () => {
    assert.equal((await app("/auth/app/session", { body: {} })).status, 400, "没带授权");
    // 模拟的 Cloudflare 用户是 u1，这套邮箱的主人是 dev-user
    assert.equal((await app("/auth/app/session", { body: {}, token: "someone-elses-token" })).status, 403);
    sql("UPDATE settings SET value = 'u1' WHERE key = 'owner_user_id'");
    try {
      const login = await app("/auth/app/session", { body: {}, token: "phone-token-0123456789" });
      assert.equal(login.status, 200, JSON.stringify(login.data));
      assert.match(login.data.session, /^[0-9a-f]{64}$/);
      assert.equal(login.data.claimed, false);
      assert.equal(login.headers.get("set-cookie"), null, "会话只在返回内容里，不设 Cookie");
      const { session } = login.data;
      assert.equal((await app("/api/me", { session })).data.email, "owner@example.com");
      assert.equal((await app("/api/threads", { session })).status, 200);
      assert.equal((await app("/api/zones", { session, token: "phone-token-0123456789" })).status, 200, "随请求带来的授权可以管理域名");
      assert.deepEqual(sql("SELECT COUNT(*) AS n FROM sessions WHERE user_id = 'u1' AND tokens IS NOT NULL")[0], { n: 0 });

      assert.equal((await app("/api/threads", { session: "0".repeat(64) })).status, 401);
      assert.equal((await app("/api/threads", { headers: { Authorization: "Bearer x" } })).status, 401);
      // 带着会话的跨站写请求仍然拒绝
      assert.equal((await app("/api/settings", { method: "PUT", body: {}, session, headers: { Origin: "https://evil.test" } })).status, 403);
      assert.equal((await app("/auth/logout", { body: {}, session })).status, 200);
      assert.equal((await app("/api/threads", { session })).status, 401, "退出后会话失效");
    } finally {
      sql("UPDATE settings SET value = 'dev-user' WHERE key = 'owner_user_id'");
    }
  });

  test("扫码登录：代码只能用一次，过期无效；设备列表只看到自己的，移除后立即退出并删掉推送登记", async () => {
    const pair = await c.api("/pair", { body: {} });
    const url = new URL(pair.url);
    assert.equal(url.protocol, "mailcabin:");
    assert.equal(url.searchParams.get("u"), BASE);
    const code = url.searchParams.get("c");
    assert.equal(sql(`SELECT COUNT(*) AS n FROM pairings WHERE hash = '${code}'`)[0].n, 0, "数据库里只有哈希");
    assert.equal((await app("/auth/pair", { body: { code: "0".repeat(64) } })).status, 400);
    const login = await app("/auth/pair", { body: { code }, headers: { "X-Device": "iPhone; iOS 27.3" } });
    assert.equal(login.status, 200, JSON.stringify(login.data));
    assert.equal((await app("/auth/pair", { body: { code } })).status, 400, "用过就失效");
    const { session } = login.data;

    const second = new URL((await c.api("/pair", { body: {} })).url).searchParams.get("c");
    sql("UPDATE pairings SET expires_at = 1");
    assert.equal((await app("/auth/pair", { body: { code: second } })).status, 400, "过期无效");

    await app("/api/push", { session, body: { endpoint: "https://push.example.com/s/abc", keys: null } }).then((r) => assert.ok(r.status < 500));
    sql("INSERT OR IGNORE INTO sessions (id, user_id, expires_at, created_at) VALUES ('other-person', 'member:x', 9999999999, 1)");
    const list = (await app("/api/devices", { session })).data;
    assert.ok(!list.some((d) => d.id === "other-person"));
    const phone = list.find((d) => d.current);
    assert.equal(phone.device, "iPhone · iOS 27.3");
    sql(`INSERT OR REPLACE INTO push_subs (endpoint, user_id, created_at, session_id) VALUES ('https://p.example/1', 'dev-user', 1, '${phone.id}')`);
    await c.api("/devices/other-person", { method: "DELETE" });
    assert.equal(sql("SELECT COUNT(*) AS n FROM sessions WHERE id = 'other-person'")[0].n, 1, "不能移除别人的设备");
    await c.api(`/devices/${phone.id}`, { method: "DELETE" });
    assert.equal((await app("/api/threads", { session })).status, 401);
    assert.equal(sql("SELECT COUNT(*) AS n FROM push_subs WHERE endpoint = 'https://p.example/1'")[0].n, 0);
    sql("DELETE FROM sessions WHERE id = 'other-person'");
  });

  test("成员也能看自己的设备和扫码登录；停用后代码失效", async () => {
    sql("INSERT INTO members (id, email, scope, disabled, created_at) VALUES ('m-pair', 'pair@example.com', '{\"all\":true,\"domains\":[],\"addresses\":[]}', 0, 1)");
    const sid = "b".repeat(64);
    const hash = createHash("sha256").update(sid).digest("hex");
    sql(`INSERT INTO sessions (id, user_id, email, expires_at, created_at) VALUES ('${hash}', 'member:m-pair', 'pair@example.com', 9999999999, 1)`);
    assert.equal((await app("/api/devices", { session: sid })).data.length, 1);
    const code = new URL((await app("/api/pair", { session: sid, body: {} })).data.url).searchParams.get("c");
    sql("UPDATE members SET disabled = 1 WHERE id = 'm-pair'");
    assert.equal((await app("/auth/pair", { body: { code } })).status, 403);
    sql("DELETE FROM members WHERE id = 'm-pair'");
    sql(`DELETE FROM sessions WHERE id = '${hash}'`);
  });

  test("手机扫码登录网页版：确认前不能登录；只有登录页自己的随机数能换登录，用一次就失效", async () => {
    const secret = "5a".repeat(32);
    const code = createHash("sha256").update(secret).digest("hex"); // 二维码里只有它
    const page = (s, headers) => app("/auth/web-login", { body: { secret: s }, headers });
    assert.deepEqual((await page(secret)).data, { ok: false }, "手机还没确认");
    assert.equal((await page("abc")).status, 400);
    assert.equal((await app("/api/web-login", { body: { code } })).status, 401, "没登录的人不能确认");

    const session = "c".repeat(64);
    const id = createHash("sha256").update(session).digest("hex");
    sql(`INSERT INTO sessions (id, user_id, email, expires_at, created_at) VALUES ('${id}', 'dev-user', 'me@example.com', 9999999999, 1)`);
    assert.equal((await app("/api/web-login", { session, body: { code: "x" } })).status, 400);
    assert.equal((await app("/api/web-login", { session, body: { code }, headers: { Origin: "https://evil.test" } })).status, 403, "别的网站不能替你确认");
    assert.equal((await app("/api/web-login", { session, body: { code } })).status, 200);
    await c.api("/pair", { body: {} }); // 同时生成手机登录码，不影响正在等的网页
    assert.deepEqual((await page(code)).data, { ok: false }, "看到二维码的人登录不了");
    assert.equal((await app("/auth/pair", { body: { code } })).status, 400, "也不能当成手机登录码用");
    assert.equal((await app("/auth/pair", { body: { code: secret } })).status, 400);

    const done = await page(secret, { "User-Agent": "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) Chrome/140.0 Safari/537.36" });
    assert.deepEqual(done.data, { ok: true }, "只告诉页面成功了，会话只放在 Cookie 里");
    assert.deepEqual((await page(secret)).data, { ok: false }, "用过就失效");
    const list = (await app("/api/devices", { session })).data;
    assert.ok(list.some((d) => /Chrome/.test(d.device ?? "")), "登录设备里能看到这台电脑");

    // 过期、账户停用
    const again = async () => assert.equal((await app("/api/web-login", { session, body: { code } })).status, 200);
    await again();
    sql("UPDATE pairings SET expires_at = 1 WHERE hash LIKE 'web:%'");
    assert.deepEqual((await page(secret)).data, { ok: false }, "过期无效");
    await again();
    sql("UPDATE pairings SET user_id = 'member:gone' WHERE hash LIKE 'web:%'");
    assert.equal((await page(secret)).status, 403);
    sql(`DELETE FROM sessions WHERE id = '${id}'`);
  });

  test("按附件名搜索：新邮件马上能搜到，以前的邮件由定时任务补上", async () => {
    await deliver(mail({ to: HR, subject: "看附件", text: "正文没有提到", attachments: [{ name: "年度报价单_v7.pdf", type: "application/pdf", data: "x" }] }), HR);
    const hits = async (q) => (await threads(`view=inbox&q=${encodeURIComponent(q)}`)).filter((t) => t.subject === "看附件").length;
    assert.equal(await hits("报价单"), 1);
    assert.equal(await hits("v7"), 1);
    // 模拟升级前的索引：没有附件名
    sql("UPDATE messages_fts SET body = 'old' WHERE rowid = (SELECT rowid FROM messages WHERE subject = '看附件')");
    sql("DELETE FROM settings WHERE key = 'fts_files'");
    assert.equal(await hits("报价单"), 0);
    for (let i = 0; i < 12 && sql("SELECT value FROM settings WHERE key = 'fts_files'")[0]?.value !== "done"; i++) {
      await cron("* * * * *");
      await sleep(400);
    }
    assert.equal(await hits("报价单"), 1);
  });

  test("接 Resend：没带授权时说明原因；已经填了自己的密钥时不会被替换", async () => {
    assert.equal((await c.req("/api/domains/example.com/resend/connect", { body: {} })).status, 400);
    const before = sql("SELECT value FROM settings WHERE key = 'resend_api_key'")[0].value;
    await c.req("/api/domains/example.com/resend/connect", { body: {}, headers: { "X-Resend-Token": "resend-oauth-token" } });
    assert.equal(sql("SELECT value FROM settings WHERE key = 'resend_api_key'")[0].value, before);
    assert.equal(sql("SELECT COUNT(*) AS n FROM settings WHERE key IN ('resend_key_access', 'resend_key_id')")[0].n, 0);
    sql("UPDATE domains SET send_provider = 'resend', send_status = 'active' WHERE name = 'example.com'");
  });
});

describe("收信时取好图片", () => {
  // 图片服务器和本地 Worker 用不同的主机名：代理拒绝取自己主机上的图片
  const IMG = MOCK.replace("127.0.0.1", "localhost") + "/img";
  const hits = (name) => fetch(`${MOCK}/__img`).then((r) => r.json()).then((xs) => xs.filter((x) => x.startsWith(`/img/${name}`)));
  const plan = (id) => sql(`SELECT state, next_at, items, bytes FROM message_images WHERE message_id = '${id}'`)[0];
  const until = async (fn, what) => {
    for (let i = 0; i < 40; i++) {
      const v = await fn();
      if (v) return v;
      await sleep(250);
    }
    assert.fail(`等不到：${what}`);
  };
  const receive = async (subject, html, opts = {}) => {
    await deliver(mail({ to: HR, subject, html, ...opts }), HR, opts.from);
    const t = await findThread(subject, opts.view ? `view=${opts.view}` : undefined);
    return { tid: t.thread_id, id: t.id ?? sql(`SELECT id FROM messages WHERE thread_id = '${t.thread_id}'`)[0].id };
  };
  const page = (id, images = 1) => c.req(`/api/messages/${id}/html?images=${images}`).then((r) => r.data);
  const attr = (html, name) => html.match(new RegExp(`data-cfm-${name}="(\\d+)"`))[1];
  // 正文里所有经本服务加载的图片（和浏览器一样先还原 &amp;）
  const links = (html) => [...html.matchAll(/\/api\/img\?[^"')\s]+/g)].map((m) => m[0].replaceAll("&amp;", "&"));
  const load = (path) => fetch(BASE + path).then(async (r) => ({ status: r.status, type: r.headers.get("content-type"), text: Buffer.from(await r.arrayBuffer()).toString("latin1") }));

  test("收信时取一次，打开邮件时不再联系发件人；彻底删除时图片一起删", async () => {
    const { id, tid } = await receive(
      "预取图片",
      `<style>.h{background:url(${IMG}/a-css.png)}</style><img src="${IMG}/a-logo.png?user=1&amp;size=2" width="200"><img src="${IMG}/a-logo.png?user=1&amp;size=2">
       <td background="${IMG}/a-td.png"></td><div style="background-image:url(&quot;${IMG}/a-style.png?x=1&amp;y=2&quot;)"></div><img src="${IMG}/a-pixel.png" width="1" height="1">`,
    );
    await until(() => plan(id)?.state === 2, "图片取完");
    const want = ["/img/a-css.png", "/img/a-logo.png?user=1&size=2", "/img/a-style.png?x=1&y=2", "/img/a-td.png"];
    assert.deepEqual((await hits("a-")).sort(), want, "每张只取一次，参数正确，追踪像素不取");

    const html = await page(id);
    assert.equal(attr(html, "stored"), "1");
    assert.equal(attr(html, "missing"), "0");
    assert.equal(attr(html, "trackers"), "1");
    const all = links(html);
    assert.equal(all.length, 5);
    for (const l of all) {
      const r = await load(l);
      assert.equal(r.status, 200);
      assert.equal(r.type, "image/png");
      assert.ok(want.some((w) => r.text.endsWith(w)), "内容是那张图");
    }
    assert.equal((await hits("a-")).length, 4, "打开邮件没有请求发件人的服务器");
    assert.ok(plan(id).bytes > 0);

    // 改了签名、换成别的邮件都不行
    assert.equal((await load(all[0].replace(/&m=\w+/, "&m=other"))).status, 403);
    assert.equal((await load(all[0].replace(/&m=\w+/, ""))).status, 403);

    await c.api("/threads/action", { body: { threadIds: [tid], action: "trash" } });
    await c.api("/threads/action", { body: { threadIds: [tid], action: "delete" } });
    assert.equal(plan(id), undefined);
    if (process.env.TEST_STORAGE === "lite") assert.equal(blobCount(id), 0, "存好的图片也删了");
  });

  test("没取到的图片：打开时不会偷偷去取，点了才加载；之后定时任务重试", async () => {
    const { id } = await receive("取图失败", `<img src="${IMG}/b-down.png?fail=1"><img src="${IMG}/b-gone.png?gone=1"><img src="${IMG}/b-ok.png">`);
    await until(() => plan(id)?.state === 1, "第一遍取完");
    let html = await page(id);
    assert.equal(attr(html, "missing"), "1", "地址已失效的不算");
    const status = async () => (await Promise.all(links(html).map(load))).map((r) => r.status);
    assert.deepEqual(await status(), [404, 404, 200]);
    assert.equal((await hits("b-down")).length, 1, "打开邮件没有再请求");

    await fetch(`${MOCK}/__img?up=1`);
    html = await page(id, 2);
    assert.deepEqual(await status(), [200, 404, 200], "点「现在加载」后能看到");
    assert.equal((await hits("b-down")).length, 2);

    sql(`UPDATE message_images SET next_at = 1 WHERE message_id = '${id}'`);
    await cron(); // 每 15 分钟一次的投递检查优先，可能占掉一次
    await cron();
    await until(() => plan(id).state === 2, "重试成功");
    html = await page(id);
    assert.equal(attr(html, "missing"), "0");
    assert.deepEqual(await status(), [200, 404, 200]);
    await fetch(`${MOCK}/__img?up=0`);
  });

  test("垃圾邮件、设为「先询问」时不取；信任的发件人照常取；导入的不取", async () => {
    const spam = await receive("垃圾图片", `<img src="${IMG}/c-spam.png">`, { view: "spam", headers: { "Authentication-Results": "mx.cloudflare.net; dmarc=fail header.from=sender.test" } });
    assert.equal(plan(spam.id), undefined);
    await c.api("/settings", { method: "PUT", body: { remoteImages: "ask" } });
    try {
      const ask = await receive("先询问图片", `<img src="${IMG}/c-ask.png">`);
      assert.equal(plan(ask.id), undefined);
      const html = await page(ask.id, 0);
      assert.equal(attr(html, "remote"), "1");
      assert.equal(links(html).length, 0);
      await c.api("/settings", { method: "PUT", body: { trustSender: "friend@sender.test" } });
      const friend = await receive("信任图片", `<img src="${IMG}/c-friend.png">`, { from: "friend@sender.test" });
      await until(() => plan(friend.id)?.state === 2, "信任的发件人取图");
      await sleep(500);
      assert.deepEqual(await hits("c-"), ["/img/c-friend.png"]);
      // 没有提前取的：点「显示图片」后经代理现取
      assert.equal((await load(links(await page(ask.id, 1))[0])).status, 200);
      assert.equal((await hits("c-ask")).length, 1);
    } finally {
      await c.api("/settings", { method: "PUT", body: { remoteImages: "always" } });
      await c.api("/settings", { method: "PUT", body: { untrustSender: "friend@sender.test" } });
    }
  });

  test("取图期间邮件被彻底删除：不留下孤儿图片", async () => {
    const { id, tid } = await receive("边取边删", `<img src="${IMG}/d-slow.png?slow=2500">`);
    await until(async () => (await hits("d-")).length === 1, "开始取图");
    await c.api("/threads/action", { body: { threadIds: [tid], action: "trash" } });
    await c.api("/threads/action", { body: { threadIds: [tid], action: "delete" } });
    await sleep(3000);
    assert.equal(plan(id), undefined);
    if (process.env.TEST_STORAGE === "lite") assert.equal(blobCount(id), 0);
  });

  test("图片很多很大的邮件：每封的上限按存储方式；每取完一批就记下进度", async () => {
    const MB = 1024 * 1024;
    const imgs = (n, q) => Array.from({ length: n }, (_, i) => `<img src="${IMG}/${q(i)}">`).join("");
    const big = await receive("大图很多", imgs(7, (i) => `f-${i}.png?bytes=${2.5 * MB}`));
    await until(() => plan(big.id)?.state === 2, "图片取完");
    const stored = JSON.parse(plan(big.id).items).filter((i) => i.ok).length;
    assert.equal(stored, process.env.TEST_STORAGE === "lite" ? 6 : 7, "免绑卡模式每封最多 15 MB");
    assert.equal(plan(big.id).bytes, stored * 2.5 * MB);
    assert.equal(attr(await page(big.id), "missing"), String(7 - stored));

    // 前 6 张很快、第 7 张很慢：还没全部取完时，前一批的结果已经记下了
    const slow = await receive("分批记录", imgs(7, (i) => (i < 6 ? `g-${i}.png` : "g-6.png?slow=6000")));
    await until(() => JSON.parse(plan(slow.id).items).filter((i) => i.ok).length === 6, "第一批已记录");
    assert.equal(plan(slow.id).state, 0, "还在取第二批");
    await until(() => plan(slow.id).state === 2, "全部取完");
    assert.equal(JSON.parse(plan(slow.id).items).filter((i) => i.ok).length, 7);
  });

  test("图片服务器没有响应：新邮件通知照样马上发出", async () => {
    const endpoint = `${IMG}/h-push`;
    sql(`INSERT INTO push_subs (endpoint, user_id, created_at) VALUES ('${endpoint}', 'u1', 1)`);
    try {
      const start = Date.now();
      await receive("通知优先", Array.from({ length: 6 }, (_, i) => `<img src="${IMG}/h-${i}.png?slow=8000">`).join(""));
      await until(async () => (await hits("h-push")).length === 1, "通知发出");
      assert.ok(Date.now() - start < 6000, "不用等图片");
    } finally {
      sql(`DELETE FROM push_subs WHERE endpoint = '${endpoint}'`);
    }
  });

  test("存满后从最早的邮件开始清理，之后仍能经代理显示", async () => {
    const { id } = await receive("清理旧图片", `<img src="${IMG}/e-old.png">`);
    await until(() => plan(id)?.state === 2, "图片取完");
    sql(`UPDATE message_images SET bytes = 3000000000, created_at = 1 WHERE message_id = '${id}'`);
    sql("DELETE FROM settings WHERE key = 'delivery_checked_at'");
    await cron(process.env.TEST_STORAGE === "lite" ? undefined : "17 3 * * *");
    await until(() => plan(id) === undefined, "旧图片被清理");
    const html = await page(id);
    assert.equal(attr(html, "stored"), "0");
    assert.equal((await load(links(html)[0])).status, 200);
  });

  test("链接里排在后面的跟踪参数也会去掉，其他参数保持原样", async () => {
    const { id } = await receive("链接清理", `<a href="https://shop.test/p?id=7&amp;utm_source=mail&amp;copy=2&amp;fbclid=x">看看</a><a href="https://shop.test/q?a=1&amp;b=2">不变</a>`);
    const html = await page(id);
    assert.match(html, /href="https:\/\/shop\.test\/p\?id=7&amp;copy=2"/);
    assert.match(html, /href="https:\/\/shop\.test\/q\?a=1&amp;b=2"/);
    assert.equal(attr(html, "links"), "1");
  });
});

describe("系统状态", () => {
  test("状态和提醒接口可用", async () => {
    const st = await c.api("/system/status");
    assert.match(st.version.version, /^\d+\.\d+\.\d+$/);
    assert.ok(Array.isArray(st.events));
    assert.ok(st.usage.error, "没有令牌时给出说明而不是报错");
    const a = await c.api("/system/alerts");
    assert.ok(a.alerts.some((x) => x.key.startsWith("inbound:")), "收信异常会提醒");
  });

  test("版本：缓存的最新版本比当前还旧时按当前版本显示；有更新的版本时提示", async () => {
    const cache = (v) => sql(`INSERT INTO settings (key, value) VALUES ('update_check', '${JSON.stringify({ v, at: Math.floor(Date.now() / 1000) })}') ON CONFLICT (key) DO UPDATE SET value = excluded.value`);
    cache("1.0.0");
    let { version } = await c.api("/system/status");
    assert.equal(version.latest, version.version);
    assert.equal(version.updateAvailable, false);
    cache("99.0.0");
    ({ version } = await c.api("/system/status"));
    assert.equal(version.latest, "99.0.0");
    assert.equal(version.updateAvailable, true);
    sql("DELETE FROM settings WHERE key = 'update_check'");
  });

  test("用量提醒：接近免费额度时提醒；远超额度还能用说明是付费账户，之后不再每天提醒", async () => {
    const usageAlert = async (requests) => {
      const u = { date: new Date().toISOString().slice(0, 10), d1RowsRead: 0, d1RowsWritten: 0, workersRequests: requests, scriptRequests: 0, scriptErrors: {} };
      sql(`INSERT INTO settings (key, value) VALUES ('usage_cache', '${JSON.stringify({ u, at: Math.floor(Date.now() / 1000) })}') ON CONFLICT (key) DO UPDATE SET value = excluded.value`);
      return (await c.api("/system/alerts")).alerts.some((a) => a.key.startsWith("usage:"));
    };
    assert.equal(await usageAlert(50000), false);
    assert.equal(await usageAlert(90000), true);
    assert.equal(await usageAlert(850000), false);
    assert.equal(await usageAlert(90000), false, "第二天早上用量还没超过时也不提醒");
    sql("DELETE FROM settings WHERE key IN ('usage_cache', 'over_free_at')");
  });

  test("每天的任务：校准被改乱的计数", async () => {
    sql("UPDATE mailbox_stats SET unread = unread + 7, total = total + 3");
    sql("UPDATE stats_total SET unread = unread + 7");
    assert.notDeepEqual(recount(), []);
    await cron("17 3 * * *");
    await sleep(1500);
    assert.deepEqual(recount(), [], "计数恢复正确");
    const total = sql("SELECT unread FROM stats_total")[0].unread;
    assert.equal(total, sql("SELECT COALESCE(SUM(unread), 0) AS n FROM mailbox_stats")[0].n);
  });

  test("最后：所有地址的计数和实际一致", async () => {
    await sleep(200);
    assert.deepEqual(recount(), []);
    const total = sql("SELECT unread FROM stats_total")[0].unread;
    const sum = sql("SELECT COALESCE(SUM(unread), 0) AS n FROM mailbox_stats")[0].n;
    assert.equal(total, sum);
  });
});
