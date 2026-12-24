// 会话汇总表与地址计数的维护：任何改动邮件的操作之后调用 touch()
import type { Env } from "./env";
import { ftsStatement, peopleText, withFiles } from "./search";
import { chunk, getSetting, now, placeholders, setSetting } from "./util";
import { getMany } from "./storage";

// 刷新会话汇总时每个会话只取回少数几行（最新一封、标题那封、每个参与人第一次出现的那封、每个地址第一次出现的那封、
// 最近一封发件），计数用窗口函数在 SQL 里算好附在每行上。
// 之前把会话里的每封邮件都读进 JS：GitHub 通知这类共用 References 的超长会话会超出免费版的 CPU 时间。
// 结果必须和逐封计算完全一致：
//   scope = 会话里有未删除的邮件时只看未删除的，全部在废纸篓时看废纸篓里的（scoped 列）
//   last  = scope 里按 (created_at, rowid) 最后一封；标题 = scope 里最早一封非退信且有主题的，没有就用 scope 里最早一封
//   参与人 = scope 里按时间顺序、按发件地址去重；mailboxes / domains = 全部邮件里按首次出现的顺序去重
interface SummaryRow {
  id: string;
  thread_id: string;
  folder: string;
  mailbox: string;
  domain: string;
  from_addr: string;
  from_name: string | null;
  to_addrs: string;
  subject: string | null;
  snippet: string | null;
  created_at: number;
  delivery_status: string | null;
  auth: string | null;
  live: number;
  scoped: number;
  rn_last: number;
  rn_title: number;
  rn_person: number;
  rn_box: number;
  rn_sent: number;
  cnt: number;
  n_live: number;
  n_trash: number;
  trash_at: number | null;
  unread: number;
  has_att: number;
  starred: number;
  n_inbox: number;
  n_archive: number;
  n_sent: number;
  n_spam: number;
}

const summarySql = (n: number) => `
  SELECT * FROM (
    SELECT id, thread_id, folder, mailbox, domain, from_addr, from_name, to_addrs, subject, snippet, created_at, delivery_status, auth, live, scoped, rid,
      ROW_NUMBER() OVER (PARTITION BY thread_id ORDER BY live DESC, created_at DESC, rid DESC) AS rn_last,
      ROW_NUMBER() OVER (PARTITION BY thread_id ORDER BY live DESC, titled DESC, created_at, rid) AS rn_title,
      ROW_NUMBER() OVER (PARTITION BY thread_id, scoped, from_addr ORDER BY created_at, rid) AS rn_person,
      ROW_NUMBER() OVER (PARTITION BY thread_id, mailbox, domain ORDER BY created_at, rid) AS rn_box,
      ROW_NUMBER() OVER (PARTITION BY thread_id, live AND folder = 'sent' ORDER BY created_at DESC, rid DESC) AS rn_sent,
      SUM(scoped) OVER t AS cnt,
      SUM(live) OVER t AS n_live,
      SUM(1 - live) OVER t AS n_trash,
      MAX(deleted_at) OVER t AS trash_at,
      SUM(live AND folder = 'inbox' AND is_read = 0 AND spam = 0) OVER t AS unread,
      MAX(scoped AND has_attachments != 0) OVER t AS has_att,
      MAX(live AND starred != 0) OVER t AS starred,
      SUM(live AND folder = 'inbox' AND archived = 0 AND spam = 0) OVER t AS n_inbox,
      SUM(live AND folder = 'inbox' AND archived != 0 AND spam = 0) OVER t AS n_archive,
      SUM(live AND folder = 'sent') OVER t AS n_sent,
      SUM(live AND spam != 0) OVER t AS n_spam
    FROM (
      SELECT id, thread_id, folder, mailbox, domain, from_addr, from_name, to_addrs, subject, snippet, created_at, deleted_at, delivery_status, auth,
        is_read, spam, archived, starred, has_attachments, rowid AS rid,
        deleted_at IS NULL AS live,
        (deleted_at IS NULL) = MAX(deleted_at IS NULL) OVER (PARTITION BY thread_id) AS scoped,
        is_bounce = 0 AND subject IS NOT NULL AND subject != '' AS titled
      FROM messages WHERE thread_id IN (${placeholders(n)})
    )
    WINDOW t AS (PARTITION BY thread_id)
  )
  WHERE rn_last = 1 OR rn_title = 1 OR (scoped AND rn_person = 1) OR rn_box = 1 OR (live AND folder = 'sent' AND rn_sent = 1)
  ORDER BY thread_id, created_at, rid`;

// 发件人通过 DMARC 验证：列表里才显示品牌头像，防止冒充的邮件显示官方 logo
const verified = (m: { auth: string | null }) => {
  try {
    return m.auth ? JSON.parse(m.auth).dmarc === "pass" : false;
  } catch {
    return false;
  }
};

// D1 偶尔会返回临时的内部错误（D1_ERROR: internal error），重试一次
async function retry<T>(fn: () => Promise<T>): Promise<T> {
  try {
    return await fn();
  } catch (e) {
    await new Promise((r) => setTimeout(r, 200));
    return fn();
  }
}

export async function refreshThreads(env: Env, threadIds: string[]): Promise<void> {
  const ids = [...new Set(threadIds.filter(Boolean))];
  for (const part of chunk(ids, 80)) await retry(() => refreshPart(env, part));
}

async function refreshPart(env: Env, part: string[]): Promise<void> {
  const { results } = await env.DB.prepare(summarySql(part.length)).bind(...part).all<SummaryRow>();
  const byThread = new Map<string, SummaryRow[]>();
  for (const m of results) {
    const list = byThread.get(m.thread_id) ?? [];
    list.push(m);
    byThread.set(m.thread_id, list);
  }
  const stmts: D1PreparedStatement[] = [];
  const gone = part.filter((t) => !byThread.has(t));
  if (gone.length) {
    stmts.push(env.DB.prepare(`DELETE FROM threads WHERE thread_id IN (${placeholders(gone.length)})`).bind(...gone));
    stmts.push(env.DB.prepare(`DELETE FROM thread_labels WHERE thread_id IN (${placeholders(gone.length)})`).bind(...gone));
  }
  for (const [tid, rows] of byThread) stmts.push(upsertThread(env, tid, rows));
  if (stmts.length) await env.DB.batch(stmts);
}

// rows：同一会话取回的几行，按 (created_at, rowid) 排好序；计数列每行都一样
function upsertThread(env: Env, tid: string, rows: SummaryRow[]): D1PreparedStatement {
  const agg = rows[0];
  const last = rows.find((m) => m.rn_last === 1)!;
  // 会话标题用最早那封（不是退信通知）的主题，和 Gmail 一致；摘要用最新一封
  const titleMsg = rows.find((m) => m.rn_title === 1)!;
  const people: { name: string; address: string; me: boolean }[] = [];
  for (const m of rows) {
    if (!m.scoped || m.rn_person !== 1) continue;
    people.push(m.folder === "sent" ? { name: "我", address: m.from_addr, me: true } : { name: m.from_name || m.from_addr.split("@")[0], address: m.from_addr, me: false });
  }
  const boxes = new Set<string>();
  const domains = new Set<string>();
  for (const m of rows) {
    if (m.rn_box !== 1) continue;
    boxes.add(m.mailbox);
    domains.add(m.domain);
  }
  const lastSent = rows.find((m) => m.live && m.folder === "sent" && m.rn_sent === 1);
  const lastAt = last.created_at;
  return env.DB.prepare(
    `INSERT INTO threads (thread_id, sort_at, last_at, last_id, last_folder, last_mailbox, last_from_addr, last_from_name, last_to_addrs,
       subject, snippet, participants, mailboxes, domains, cnt, unread, has_att, starred, n_inbox, n_archive, n_sent, n_spam, n_trash, n_live,
       trash_at, delivery, last_verified)
     VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
     ON CONFLICT(thread_id) DO UPDATE SET
       sort_at = MAX(excluded.last_at, COALESCE(threads.unsnoozed_at, 0)),
       last_at = excluded.last_at, last_id = excluded.last_id, last_folder = excluded.last_folder, last_mailbox = excluded.last_mailbox,
       last_from_addr = excluded.last_from_addr, last_from_name = excluded.last_from_name, last_to_addrs = excluded.last_to_addrs,
       subject = excluded.subject, snippet = excluded.snippet, participants = excluded.participants,
       mailboxes = excluded.mailboxes, domains = excluded.domains, cnt = excluded.cnt, unread = excluded.unread,
       has_att = excluded.has_att, starred = excluded.starred, n_inbox = excluded.n_inbox, n_archive = excluded.n_archive,
       n_sent = excluded.n_sent, n_spam = excluded.n_spam, n_trash = excluded.n_trash, n_live = excluded.n_live,
       trash_at = excluded.trash_at, delivery = excluded.delivery, last_verified = excluded.last_verified`,
  ).bind(
    tid,
    lastAt,
    lastAt,
    last.id,
    last.folder,
    last.mailbox,
    last.from_addr,
    last.from_name,
    last.to_addrs,
    titleMsg.subject,
    last.snippet,
    JSON.stringify(people),
    "," + [...boxes].join(",") + ",",
    "," + [...domains].join(",") + ",",
    agg.cnt,
    agg.unread,
    agg.has_att ? 1 : 0,
    agg.starred ? 1 : 0,
    agg.n_inbox,
    agg.n_archive,
    agg.n_sent,
    agg.n_spam,
    agg.n_trash,
    agg.n_live,
    agg.trash_at ?? null,
    lastSent?.delivery_status ?? null,
    last.folder === "inbox" && verified(last) ? 1 : 0,
  );
}

// 收信 / 发件时邮件已经写入、但随后刷新会话汇总失败（D1 临时出错）：收信流程已经返回，会话行一直缺失，列表里看不到这封邮件。
// 每分钟从上次检查到的位置（rowid）往后看新写入的邮件，补上缺失的会话汇总（reconcileStats 只删多余的会话，这里补缺失的）。
// 按 rowid 游标而不是"最近 2 天"扫描：每分钟只读新邮件，不会每次都把两天的邮件读一遍（免费版每天读取行数有限）
const REPAIR_KEY = "thread_repair_rowid";
const REPAIR_SETTLE = 120; // 写入 2 分钟后收信流程肯定已经结束（和 finalizeStale 一致）
export async function repairMissingThreads(env: Env): Promise<number> {
  const t = now();
  const stored = await getSetting(env, REPAIR_KEY);
  let cursor = Number(stored ?? NaN);
  if (!Number.isFinite(cursor)) {
    // 第一次运行：从最近 2 天的邮件开始检查
    const row = await env.DB.prepare("SELECT MIN(rowid) AS r FROM messages WHERE folder IN ('inbox', 'sent') AND created_at > ?").bind(t - 2 * 86400).first<{ r: number | null }>();
    cursor = row?.r ? row.r - 1 : ((await env.DB.prepare("SELECT MAX(rowid) AS r FROM messages").first<{ r: number | null }>())?.r ?? 0);
  }
  const { results } = await env.DB.prepare(
    `SELECT m.rowid AS rid, m.thread_id, m.parse_error, COALESCE(m.ingested_at, m.created_at) AS at,
       EXISTS (SELECT 1 FROM threads t WHERE t.thread_id = m.thread_id) AS has_thread
     FROM messages m WHERE m.rowid > ? ORDER BY m.rowid LIMIT 200`,
  ).bind(cursor).all<{ rid: number; thread_id: string; parse_error: string | null; at: number; has_thread: number }>();
  const missing = new Set<string>();
  let next = cursor;
  for (const r of results) {
    // 还在处理中的（pending 由 finalizeStale 收尾）或刚写入的：下次再看，游标不越过它
    if (r.parse_error === "pending" || r.at > t - REPAIR_SETTLE) break;
    if (!r.has_thread && !missing.has(r.thread_id)) {
      if (missing.size >= 50) break;
      missing.add(r.thread_id);
    }
    next = r.rid;
  }
  if (missing.size) await refreshThreads(env, [...missing]);
  if (next !== cursor || stored === null) await setSetting(env, REPAIR_KEY, String(next));
  return missing.size;
}

// 地址计数由 messages 上的触发器增量维护（见 migrations/0007）；每天全量校准一次，防止意外偏差
export async function reconcileStats(env: Env): Promise<void> {
  const visible = "folder = 'inbox' AND spam = 0 AND archived = 0 AND COALESCE(parse_error, '') != 'pending'";
  await env.DB.batch([
    // 没有任何邮件的会话汇总（中途出错留下的"幽灵会话"）
    env.DB.prepare("DELETE FROM thread_labels WHERE NOT EXISTS (SELECT 1 FROM messages m WHERE m.thread_id = thread_labels.thread_id)"),
    env.DB.prepare("DELETE FROM threads WHERE NOT EXISTS (SELECT 1 FROM messages m WHERE m.thread_id = threads.thread_id)"),
    env.DB.prepare("DELETE FROM mailbox_stats"),
    env.DB.prepare(
      `INSERT INTO mailbox_stats (mailbox, domain, total, unread, spam, last_at)
       SELECT mailbox, domain, COUNT(*), SUM(CASE WHEN ${visible} AND is_read = 0 THEN 1 ELSE 0 END), SUM(spam),
         COALESCE(MAX(CASE WHEN ${visible} THEN created_at END), 0)
       FROM messages WHERE deleted_at IS NULL GROUP BY mailbox`,
    ),
    env.DB.prepare(
      // INSERT … SELECT 后面接 ON CONFLICT 时，SELECT 必须带 WHERE，否则 SQLite 会把 ON 当成 JOIN 条件而报语法错误
      `INSERT INTO stats_total (id, unread, last_at) SELECT 1, COALESCE(SUM(unread), 0), COALESCE(MAX(last_at), 0) FROM mailbox_stats WHERE 1
       ON CONFLICT (id) DO UPDATE SET unread = excluded.unread, last_at = MAX(stats_total.last_at, excluded.last_at)`,
    ),
  ]);
}

// 改动若干邮件后刷新会话汇总（地址计数由触发器维护，不需要再算）
export async function touch(env: Env, opts: { threads?: string[]; messageIds?: string[] }): Promise<void> {
  let threads = opts.threads ?? [];
  if (opts.messageIds?.length) {
    for (const part of chunk(opts.messageIds, 90)) {
      const { results } = await env.DB.prepare(`SELECT thread_id FROM messages WHERE id IN (${placeholders(part.length)})`)
        .bind(...part)
        .all<{ thread_id: string }>();
      threads = threads.concat(results.map((r) => r.thread_id));
    }
  }
  await refreshThreads(env, threads);
}

// ---------- 回填（升级到汇总表后，首次运行时分批处理已有数据） ----------

// 每批数量要小：免费版每次调用最多 50 次 D1 查询
export async function backfillStep(env: Env, budget = 40): Promise<{ done: boolean; processed: number }> {
  const state = (await getSetting(env, "backfill_v3")) ?? "0";
  if (state === "done") return { done: true, processed: 0 };
  const cursor = Number(state) || 0;
  const { results } = await env.DB.prepare(
    `SELECT rowid AS rid, id, thread_id, mailbox, subject, from_addr, from_name, to_addrs, cc_addrs, snippet
     FROM messages WHERE rowid > ? ORDER BY rowid LIMIT ?`,
  ).bind(cursor, budget).all<any>();
  if (!results.length) {
    await setSetting(env, "backfill_v3", "done");
    return { done: true, processed: 0 };
  }
  // 全文索引：正文从存储批量读取（读不到就用摘要），索引语句合并成一个 batch
  const bodies = await getMany(env, results.map((m) => `msg/${m.id}/body.json`)).catch(() => new Map());
  const stmts: D1PreparedStatement[] = [];
  for (const m of results) {
    let body = m.snippet ?? "";
    try {
      const obj = bodies.get(`msg/${m.id}/body.json`);
      if (obj) body = ((await obj.json()).text ?? body) as string;
    } catch {}
    stmts.push(ftsStatement(env, m.rid, { subject: m.subject ?? "", people: peopleText(m.from_name, m.from_addr, m.to_addrs, m.cc_addrs, m.mailbox), body }));
  }
  await env.DB.batch(stmts);
  await refreshThreads(env, results.map((r) => r.thread_id));
  await setSetting(env, "backfill_v3", String(results[results.length - 1].rid));
  return { done: false, processed: results.length };
}

// 按附件名搜索（1.3.0 加入）：给以前收到的、带附件的邮件重建索引。每分钟处理一小批，做完就不再运行
export async function indexFilesStep(env: Env, budget = 20): Promise<{ done: boolean; processed: number }> {
  const state = (await getSetting(env, "fts_files")) ?? "0";
  if (state === "done") return { done: true, processed: 0 };
  const { results } = await env.DB.prepare(
    `SELECT rowid AS rid, id, mailbox, subject, from_addr, from_name, to_addrs, cc_addrs, snippet
     FROM messages WHERE rowid > ? AND has_attachments = 1 ORDER BY rowid LIMIT ?`,
  ).bind(Number(state) || 0, budget).all<any>();
  if (!results.length) {
    await setSetting(env, "fts_files", "done");
    return { done: true, processed: 0 };
  }
  // 正文读取失败就整批留到下次，不能用空的正文覆盖原来的索引
  const bodies = await getMany(env, results.map((m) => `msg/${m.id}/body.json`));
  const stmts: D1PreparedStatement[] = [];
  for (const m of results) {
    const body = (await bodies.get(`msg/${m.id}/body.json`)?.json().catch(() => null)) as { text?: string; attachments?: { filename: string; inline?: boolean }[] } | null | undefined;
    if (!body?.attachments?.length) continue;
    stmts.push(ftsStatement(env, m.rid, { subject: m.subject ?? "", people: peopleText(m.from_name, m.from_addr, m.to_addrs, m.cc_addrs, m.mailbox), body: withFiles(body.text ?? m.snippet ?? "", body.attachments) }));
  }
  if (stmts.length) await env.DB.batch(stmts);
  await setSetting(env, "fts_files", String(results[results.length - 1].rid));
  return { done: false, processed: results.length };
}

export const backfillPending = async (env: Env) => (await getSetting(env, "backfill_v3")) !== "done";

export { now };
