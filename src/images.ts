// 收信时就取好正文里的远程图片。
// 图片代理能藏住你的 IP、位置和设备，但藏不住时间：给每个收件人不同图片网址的邮件（看起来是普通的 logo，认不出是追踪像素），
// 打开时才去取，对方就知道你什么时候看了。所以改为收信时统一取好存下来，打开时只读存好的，和你什么时候看、看没看都无关。
//   - 收信入库时记下要取的图片（planImages），随后在后台取（fetchImages）；中断的、对方服务器临时出错的由定时任务接着取
//   - 第一遍取完之后，没取到的图片不会在打开时自动去取：否则对方只要第一次故意返回错误，就又能知道你何时打开。阅读页给一个手动加载的按钮
//   - 垃圾邮件不取：取了等于告诉对方这个地址有人用
import { deleteBlobs } from "./mail";
import type { Env } from "./env";
import { imageError, imageResponse, imageTarget, imageType, protectHtml, proxyUrl, relayImage, requestImage, verifyProxy } from "./privacy";
import { blobs, liteDbSize, putMany, storageMode, type PutItem } from "./storage";
import { chunk, now, placeholders, sha256hex } from "./util";

interface Item {
  h: string; // 网址的哈希，也是存储位置的一部分
  u?: string; // 还要取的网址（取到了或不再重试时去掉）
  n?: number; // 试过几次
  ok?: 1; // 已存好
  bad?: 1; // 地址本身打不开或不是图片：再加载也没用，阅读页不提示
}

const MAX_ITEMS = 120; // 一封邮件最多取这么多张
const PER_RUN = 40; // 免费版每次调用最多 50 个外部请求：多的留给下一分钟
const PARALLEL = 6; // Workers 同时最多 6 个连接
const RUN_MS = 18_000; // 收完信的后台任务大约只有 30 秒，每批最多等 10 秒：到这个时间就不再开始下一批，剩下的交给定时任务
const LEASE = 120; // 处理中途被中断的，过这么多秒由定时任务接手
const RETRY_AFTER = [300, 3600]; // 第 1、2 次没取到之后隔多久再试
const MAX_URL = 4096;

// 免绑卡模式存在 D1 / KV 里，空间小得多（免费版 D1 每个库 500 MB，还要留给邮件本身）
const LIMITS = {
  r2: { image: 10 * 1024 * 1024, message: 30 * 1024 * 1024, total: 2 * 1024 ** 3 },
  lite: { image: 3 * 1024 * 1024, message: 15 * 1024 * 1024, total: 150 * 1024 * 1024 },
};

// 免绑卡模式的图片和邮件存在同一个数据库里（免费版 500 MB）：快满时图片让位，不能因为它们收不进新邮件
const LITE_DB_SOFT = 400 * 1024 * 1024;
const LITE_DB_FREE_MAX = 500 * 1024 * 1024;
// 超出多少要让出来。大过免费版上限的一定是付费版（上限 10 GB），不用让
const crowded = (size: number) => (size > LITE_DB_SOFT && size <= LITE_DB_FREE_MAX ? size - LITE_DB_SOFT : 0);

const imageHash = async (url: string) => (await sha256hex(url)).slice(0, 24);
const imageKey = (id: string, h: string) => `msg/${id}/img/${h}`;
export const imageKeys = (id: string, items: string) => (JSON.parse(items) as Item[]).map((i) => imageKey(id, i.h));

// ---------- 收信时 ----------

// 正文里要取的图片（不含追踪像素），返回写入数据库的语句；没有图片时返回 null
export async function planImages(env: Env, id: string, html: string): Promise<D1PreparedStatement | null> {
  const urls = new Set<string>();
  await protectHtml(html, async (url) => {
    if (url.length <= MAX_URL && imageTarget(url)) urls.add(url);
    return url;
  });
  if (!urls.size) return null;
  const items: Item[] = await Promise.all([...urls].slice(0, MAX_ITEMS).map(async (u) => ({ h: await imageHash(u), u })));
  return env.DB.prepare("INSERT OR IGNORE INTO message_images (message_id, next_at, items, created_at) VALUES (?, ?, ?, ?)").bind(id, now() + LEASE, JSON.stringify(items), now());
}

// 要不要在收信时取：和阅读页「自动显示图片」的条件一致。设为「先询问」的，没点之前不联系发件人
export function wantsImages(pref: string | null, trustedSenders: string | null, from: string): boolean {
  if ((pref ?? "always") === "always") return true;
  try {
    return (JSON.parse(trustedSenders ?? "[]") as string[]).includes(from);
  } catch {
    return false;
  }
}

// ---------- 取图 ----------

type Got = { data: Uint8Array; type: string } | { fail: "retry" | "big" | "bad" | "quota" };

async function fetchOne(target: string, max: number): Promise<Got> {
  const url = imageTarget(target);
  if (!url) return { fail: "bad" };
  try {
    const res = await requestImage(url);
    const type = imageType(res.headers.get("Content-Type"));
    const big = Number(res.headers.get("Content-Length") ?? 0) > max;
    if (!res.ok || !type || big) {
      await res.body?.cancel().catch(() => {});
      if (res.status >= 500 || [408, 425, 429].includes(res.status)) return { fail: "retry" };
      return { fail: res.ok && type ? "big" : "bad" };
    }
    // 没有 Content-Length 的边读边数，超过上限就停
    const parts: Uint8Array[] = [];
    let size = 0;
    const reader = (res.body ?? new Response("").body!).getReader();
    for (;;) {
      const { done, value } = await reader.read();
      if (done) break;
      size += value.byteLength;
      if (size > max) {
        await reader.cancel().catch(() => {});
        return { fail: "big" };
      }
      parts.push(value);
    }
    if (!size) return { fail: "bad" };
    const data = new Uint8Array(size);
    let at = 0;
    for (const p of parts) {
      data.set(p, at);
      at += p.byteLength;
    }
    return { data, type };
  } catch (e: any) {
    // 这次调用的外部请求次数用完了（免费版 50 次，每次跳转也算一次），不是对方的问题
    if (/subrequest/i.test(String(e?.message))) return { fail: "quota" };
    return { fail: "retry" }; // 超时、连不上
  }
}

// 取一封邮件还没取到的图片。到了 deadline 就不再开始下一批
export async function fetchImages(env: Env, id: string, deadline = Date.now() + RUN_MS): Promise<void> {
  const t = now();
  // 存储快满了：不存图片。删掉记录，这封邮件的图片和以前一样在显示时经代理加载
  if (storageMode(env) === "lite" && crowded(await liteDbSize(env)) > 0) {
    const gone = await env.DB.prepare("DELETE FROM message_images WHERE message_id = ? RETURNING items").bind(id).first<{ items: string }>();
    if (gone) await deleteBlobs(env, imageKeys(id, gone.items));
    return;
  }
  // 先占住：处理期间定时任务不会再取同一封
  const row = await env.DB.prepare("UPDATE message_images SET tries = tries + 1, next_at = ? WHERE message_id = ? AND state < 2 RETURNING tries, items, bytes")
    .bind(t + LEASE, id)
    .first<{ tries: number; items: string; bytes: number }>();
  if (!row) return;
  const items = JSON.parse(row.items) as Item[];
  const limit = LIMITS[storageMode(env)];
  let bytes = row.bytes;
  // 记下进度。取图期间邮件被彻底删除了（这一行没了）：刚存的图片也删掉，返回 false
  const save = async (done?: { state: number; nextAt: number | null; tries: number }): Promise<boolean> => {
    const json = JSON.stringify(items);
    const res = await (done
      ? env.DB.prepare("UPDATE message_images SET items = ?, bytes = ?, state = ?, next_at = ?, tries = ? WHERE message_id = ?").bind(json, bytes, done.state, done.nextAt, done.tries, id)
      : env.DB.prepare("UPDATE message_images SET items = ?, bytes = ? WHERE message_id = ?").bind(json, bytes, id)
    ).run();
    if (res.meta.changes) return true;
    await deleteBlobs(env, items.map((i) => imageKey(id, i.h)));
    return false;
  };

  // 没试过的排在前面；反复中断的（tries 太多）不再取
  const todo = row.tries > 8 ? [] : items.filter((i) => i.u).sort((a, b) => (a.n ?? 0) - (b.n ?? 0)).slice(0, PER_RUN);
  if (row.tries > 8) for (const i of items) delete i.u;
  let quota = false;
  let progress = false;
  for (const [g, group] of chunk(todo, PARALLEL).entries()) {
    if (quota || Date.now() > deadline) break;
    // 每批取完就记进度：中途被打断（免费版 CPU 时间很紧）时，已经存好的不用重来
    if (g > 0 && !(await save())) return;
    const got = await Promise.all(group.map((i) => fetchOne(i.u!, limit.image)));
    const puts: PutItem[] = [];
    const saved = new Map<string, Item>();
    for (const [k, i] of group.entries()) {
      const r = got[k];
      if ("fail" in r && r.fail === "quota") {
        quota = true; // 不算试过：下一分钟接着取
        continue;
      }
      progress = true;
      i.n = (i.n ?? 0) + 1;
      if ("fail" in r) {
        if (r.fail === "bad") i.bad = 1;
        if (r.fail !== "retry" || i.n > RETRY_AFTER.length) delete i.u;
      } else if (bytes + r.data.byteLength > limit.message) {
        delete i.u;
      } else {
        bytes += r.data.byteLength;
        puts.push({ key: imageKey(id, i.h), value: r.data, opts: { httpMetadata: { contentType: r.type } } });
        saved.set(imageKey(id, i.h), i);
      }
    }
    const failed = new Set(await putMany(env, puts));
    for (const p of puts) {
      const i = saved.get(p.key)!;
      if (!failed.has(p.key)) {
        i.ok = 1;
        delete i.u;
      } else {
        bytes -= (p.value as Uint8Array).byteLength;
        if (i.n! > RETRY_AFTER.length) delete i.u;
      }
    }
  }

  const left = items.filter((i) => i.u);
  const untried = left.some((i) => !i.n);
  const state = untried ? 0 : left.length ? 1 : 2;
  const nextAt = untried || quota ? now() : left.length ? now() + RETRY_AFTER[Math.min(...left.map((i) => i.n!)) - 1] : null;
  await save({ state, nextAt, tries: quota && progress ? row.tries - 1 : row.tries });
}

// 定时任务：接着取中断的、没取到的。每分钟最多处理一封，返回是否处理了
export async function fetchDueImages(env: Env): Promise<boolean> {
  const due = await env.DB.prepare(
    `SELECT i.message_id AS id, COALESCE(m.spam, 0) AS spam FROM message_images i LEFT JOIN messages m ON m.id = i.message_id
     WHERE i.next_at IS NOT NULL AND i.next_at <= ? ORDER BY i.next_at LIMIT 1`,
  ).bind(now()).first<{ id: string; spam: number }>();
  if (!due) return false;
  // 之后被标为垃圾邮件的不再取
  if (due.spam) await env.DB.prepare("UPDATE message_images SET state = 2, next_at = NULL WHERE message_id = ?").bind(due.id).run();
  else await fetchImages(env, due.id);
  return true;
}

// 存的图片超过总量上限时，从最早的邮件开始清理（之后打开这些邮件时，图片和以前一样在显示时经代理加载）。
// R2 每天清理一次；免绑卡模式空间小，每 15 分钟一次，而且删文件要用 D1 查询，所以每次少删一点。
// urgent：存储已经满了、新邮件写不进去，不管总量多少都清掉一批
export async function trimImages(env: Env, urgent = false): Promise<void> {
  const mode = storageMode(env);
  const maxKeys = mode === "r2" ? 5000 : 900;
  const total = (await env.DB.prepare("SELECT COALESCE(SUM(bytes), 0) AS n FROM message_images").first<{ n: number }>())?.n ?? 0;
  let over = total - LIMITS[mode].total;
  // 小图片用 base64 存，占的空间比 bytes 多三分之一
  if (mode === "lite") over = Math.max(over, crowded(await liteDbSize(env)) * 0.75);
  if (urgent) over = Infinity;
  for (let round = 0; over > 0 && round < (mode === "r2" ? 20 : 1); round++) {
    const { results } = await env.DB.prepare("SELECT message_id, items, bytes FROM message_images WHERE bytes > 0 ORDER BY created_at LIMIT 90").all<{ message_id: string; items: string; bytes: number }>();
    if (!results.length) return;
    const drop: string[] = [];
    const keys: string[] = [];
    for (const r of results) {
      if (over <= 0 || keys.length >= maxKeys) break;
      over -= r.bytes;
      drop.push(r.message_id);
      keys.push(...imageKeys(r.message_id, r.items));
    }
    await env.DB.prepare(`DELETE FROM message_images WHERE message_id IN (${placeholders(drop.length)})`).bind(...drop).run();
    await deleteBlobs(env, keys);
  }
}

// ---------- 显示时 ----------

export interface ImagePlan {
  mapImage: (url: string) => Promise<string>;
  stored: boolean; // 收信时已经取过图：打开邮件不会联系发件人
  settled: boolean; // 不会再变（可以长时间缓存）
  missing: () => number; // 没取到、也不会自动去取，但手动加载也许能显示的图片数量
}

// live = 用户点了「现在加载」：没取到的直接经代理去取
export async function imagePlan(env: Env, id: string, live: boolean): Promise<ImagePlan> {
  const row = await env.DB.prepare("SELECT state, items FROM message_images WHERE message_id = ?").bind(id).first<{ state: number; items: string }>();
  if (!row) return { mapImage: (url) => proxyUrl(env, url), stored: false, settled: true, missing: () => 0 };
  const items = JSON.parse(row.items) as Item[];
  const done = new Set(items.filter((i) => i.ok || i.bad).map((i) => i.h));
  const missing = new Set<string>();
  return {
    mapImage: async (url) => {
      const h = await imageHash(url);
      if (!done.has(h) && row.state > 0) {
        if (live) return proxyUrl(env, url);
        missing.add(h);
      }
      return proxyUrl(env, url, id);
    },
    stored: row.state > 0,
    settled: row.state === 2,
    missing: () => missing.size,
  };
}

// 图片链接由服务端签名，只有本服务改写过的邮件图片才能通过
export async function serveImage(env: Env, q: { u?: string; s?: string; m?: string }, selfHost: string): Promise<Response> {
  if (!q.u || !q.s) return imageError(400);
  const target = await verifyProxy(env, q.u, q.s, q.m);
  if (!target) return imageError(403);
  if (q.m) {
    const obj = await blobs(env).get(imageKey(q.m, await imageHash(target)));
    if (obj) return imageResponse(obj.body, imageType(obj.httpMetadata?.contentType) ?? "image/png");
    const row = await env.DB.prepare("SELECT state FROM message_images WHERE message_id = ?").bind(q.m).first<{ state: number }>();
    // 刚收到、第一遍还没取完：和后台取图几乎同时，现在去取不会透露更多
    if (row && row.state > 0) return imageError(404);
  }
  return relayImage(target, selfHost);
}
