#!/usr/bin/env node
// 往本地邮箱投递一批样例邮件，用来检查界面：
//   node ios/dev/seed.mjs http://127.0.0.1:8788 example-mail.com [handler|local]
// 第三个参数是本地投递接口的路径：wrangler dev 用 handler，假 Cloudflare 用 local（默认）
import { deflateSync } from "node:zlib";

const [base = "http://127.0.0.1:8788", domain = "example-mail.com", route = "local"] = process.argv.slice(2);
const b64 = (s) => Buffer.from(s).toString("base64").replace(/(.{76})/g, "$1\r\n");
const word = (s) => `=?UTF-8?B?${Buffer.from(s).toString("base64")}?=`;
let seq = 0;

async function deliver({ name, from, to = `hello@${domain}`, cc, subject, text, html, files = [], headers = {}, id, reply, minutes = 0, pass = true }) {
  const mid = id ?? `<seed-${Date.now()}-${++seq}@${from.split("@")[1]}>`;
  const auth = pass === null ? {} : { "Authentication-Results": `mx.cloudflare.net; dkim=${pass ? "pass" : "fail"} header.d=${from.split("@")[1]}; dmarc=${pass ? "pass" : "fail"} header.from=${from.split("@")[1]}; spf=${pass ? "pass" : "fail"}` };
  const head = { From: `${word(name)} <${from}>`, To: to, ...(cc ? { Cc: cc } : {}), Subject: word(subject), "Message-ID": mid, Date: new Date(Date.now() - minutes * 60000).toUTCString(), ...(reply ? { "In-Reply-To": reply, References: reply } : {}), ...auth, ...headers, "MIME-Version": "1.0" };
  const part = (type, body, extra = "") => `Content-Type: ${type}\r\nContent-Transfer-Encoding: base64\r\n${extra}\r\n${b64(body)}`;
  const bodies = [part("text/plain; charset=utf-8", text ?? "")];
  if (html) bodies.push(part("text/html; charset=utf-8", html));
  let content;
  const alt = `multipart/alternative; boundary="alt${seq}"\r\n\r\n${bodies.map((b) => `--alt${seq}\r\n${b}`).join("\r\n")}\r\n--alt${seq}--`;
  if (files.length) {
    const parts = files.map((f) => part(`${f.type}; name="${word(f.name)}"`, f.data, `Content-Disposition: ${f.cid ? "inline" : "attachment"}; filename="${word(f.name)}"\r\n${f.cid ? `Content-ID: <${f.cid}>\r\n` : ""}`));
    content = `Content-Type: multipart/mixed; boundary="mix${seq}"\r\n\r\n--mix${seq}\r\nContent-Type: ${alt}\r\n${parts.map((p) => `--mix${seq}\r\n${p}`).join("\r\n")}\r\n--mix${seq}--`;
  } else content = `Content-Type: ${alt}`;
  const raw = `${Object.entries(head).map(([k, v]) => `${k}: ${v}`).join("\r\n")}\r\n${content}\r\n`;
  const rcpt = to.match(/[\w.+-]+@[\w.-]+/)[0];
  const r = await fetch(`${base}/cdn-cgi/${route}/email?from=${encodeURIComponent(from)}&to=${encodeURIComponent(rcpt)}`, { method: "POST", body: raw });
  if (!r.ok) throw new Error(`${subject}：${r.status} ${await r.text()}`);
  return mid;
}

// 一张渐变色 PNG
function png(w, h, [r1, g1, b1], [r2, g2, b2]) {
  const crc = (buf) => {
    let c = ~0;
    for (const x of buf) for (let k = (c ^= x, 0); k < 8; k++) c = c & 1 ? (c >>> 1) ^ 0xedb88320 : c >>> 1;
    return ~c >>> 0;
  };
  const chunk = (type, data) => {
    const body = Buffer.concat([Buffer.from(type), data]);
    const out = Buffer.alloc(body.length + 8);
    out.writeUInt32BE(data.length);
    body.copy(out, 4);
    out.writeUInt32BE(crc(body), body.length + 4);
    return out;
  };
  const rows = Buffer.alloc((w * 3 + 1) * h);
  for (let y = 0; y < h; y++) for (let x = 0; x < w; x++) {
    const t = (x / w + y / h) / 2;
    rows.set([r1 + (r2 - r1) * t, g1 + (g2 - g1) * t, b1 + (b2 - b1) * t].map(Math.round), y * (w * 3 + 1) + 1 + x * 3);
  }
  const ihdr = Buffer.alloc(13);
  ihdr.writeUInt32BE(w);
  ihdr.writeUInt32BE(h, 4);
  ihdr.set([8, 2, 0, 0, 0], 8);
  return Buffer.concat([Buffer.from([137, 80, 78, 71, 13, 10, 26, 10]), chunk("IHDR", ihdr), chunk("IDAT", deflateSync(rows)), chunk("IEND", Buffer.alloc(0))]);
}
const pdf = Buffer.from(`%PDF-1.4\n1 0 obj<</Type/Catalog/Pages 2 0 R>>endobj\n2 0 obj<</Type/Pages/Kids[3 0 R]/Count 1>>endobj\n3 0 obj<</Type/Page/Parent 2 0 R/MediaBox[0 0 420 300]/Contents 4 0 R/Resources<</Font<</F1 5 0 R>>>>>>endobj\n4 0 obj<</Length 60>>stream\nBT /F1 28 Tf 60 180 Td (Quotation No. 2026-118) Tj ET\nendstream endobj\n5 0 obj<</Type/Font/Subtype/Type1/BaseFont/Helvetica>>endobj\ntrailer<</Root 1 0 R>>\n%%EOF`);

for (let i = 45; i > 0; i--) await deliver({ name: `订阅 ${i}`, from: `news${i % 7}@digest${i % 5}.test`, subject: `第 ${i} 期每日摘要`, text: `这是第 ${i} 期的内容。`, to: `news@${domain}`, pass: null });
await deliver({ name: "PayPaI 安全中心", from: "service@paypa1-secure.test", subject: "您的账户已被限制，请立即验证", text: "请点击 http://paypa1-secure.test/login 输入密码。", pass: false });
await deliver({
  name: "山野户外", from: "hello@outdoor-shop.test", to: `shop@${domain}`, subject: "冬季新品上架，全场 8 折", headers: { "List-Unsubscribe": "<https://outdoor-shop.test/u?id=1>", "List-Unsubscribe-Post": "List-Unsubscribe=One-Click" },
  text: "冬季新品上架", html: `<html><body style="margin:0;background:#eef2ee"><table width="640" align="center" cellpadding="0" cellspacing="0" style="background:#fff;width:640px"><tr><td style="background:#1f4d3a;color:#fff;padding:28px 32px;font:700 28px Arial">山野户外</td></tr><tr><td><img src="cid:hero" width="640" style="display:block"></td></tr><tr><td style="padding:28px 32px;font:16px/1.7 Arial;color:#333"><h1 style="font-size:26px;margin:0 0 12px">冬季新品，全场 8 折</h1><p>抓绒衣、羽绒服、保暖靴都在这里。活动到 12 月 31 日。</p><table width="100%"><tr>${["羽绒服 ¥899", "抓绒衣 ¥299", "保暖靴 ¥599"].map((x) => `<td width="33%" style="padding:12px;background:#f4f7f4;text-align:center;border:4px solid #fff">${x}</td>`).join("")}</tr></table><p style="text-align:center"><a href="https://outdoor-shop.test/sale" style="display:inline-block;background:#d9622b;color:#fff;padding:14px 36px;text-decoration:none;border-radius:6px">去看看</a></p><img src="https://track.outdoor-shop.test/open.gif?u=1" width="1" height="1"></td></tr></table></body></html>`,
  files: [{ name: "hero.png", type: "image/png", cid: "hero", data: png(640, 260, [31, 77, 58], [217, 160, 90]) }],
});
const first = await deliver({ name: "王小明", from: "ming@friend.test", to: `me@${domain}`, cc: "li@friend.test", subject: "周末一起爬山吗", text: "周六早上 8 点，南门见？\n\n带点水和吃的，下午 3 点前能回来。" });
await deliver({ name: "李雷", from: "li@friend.test", to: `me@${domain}`, cc: "ming@friend.test", subject: "Re: 周末一起爬山吗", reply: first, text: "可以，我开车。\n\n在 2026年12月22日 10:00，王小明 <ming@friend.test> 写道：\n> 周六早上 8 点，南门见？\n>\n> 带点水和吃的，下午 3 点前能回来。" });
await deliver({ name: "王小明", from: "ming@friend.test", to: `me@${domain}`, cc: "li@friend.test", subject: "Re: 周末一起爬山吗", reply: first, text: "太好了", html: `<div>太好了！地图在这里：<a href="https://maps.example.com/south-gate">南门停车场</a></div><br><div class="gmail_quote"><div>李雷 写道：</div><blockquote class="gmail_quote" style="border-left:1px solid #ccc;padding-left:8px">可以，我开车。</blockquote></div>` });
await deliver({ name: "陈经理", from: "chen@supplier.test", to: `sales@${domain}`, subject: "报价单和产品照片", text: "您好，\n\n报价单和照片见附件，价格有效期到 1 月 15 日。\n有问题随时打电话 021-5555 0101。\n\n陈", files: [{ name: "报价单 2026-118.pdf", type: "application/pdf", data: pdf }, { name: "产品照片.png", type: "image/png", data: png(900, 600, [60, 90, 160], [230, 140, 90]) }, { name: "明细.csv", type: "text/csv", data: "品名,数量,单价\n螺丝,1000,0.12\n垫片,1000,0.05\n" }] });
await deliver({ name: "GitHub", from: "noreply@github.com", to: `dev@${domain}`, subject: "[mailcabin/app] Run failed: tests (main)", text: "The run failed.", html: `<div style="font-family:Arial;padding:16px;border:1px solid #d0d7de;border-radius:6px"><h3 style="margin-top:0">Run failed: tests (main)</h3><p>2 jobs were not successful.</p><p><a href="https://github.com">View workflow run</a></p></div>` });
await deliver({ name: "OpenAI", from: "noreply@tm.openai.com", to: `openai@${domain}`, subject: "你的 ChatGPT 验证码是 482913", text: "输入这个临时验证码继续：\n\n482913\n\n如果不是你本人操作，请忽略这封邮件。" });
console.log(`已投递到 ${base}（${domain}）`);
