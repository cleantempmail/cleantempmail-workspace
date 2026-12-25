// 定时任务：每分钟（定时发送、稍后提醒到期、收尾中断的收信、清理、投递状态、数据回填）+ 每天（临时附件、会话、计数校准）
// 免费版每次调用最多 50 次 D1 查询：每分钟的任务按优先级执行，处理了定时发送的那一分钟跳过较重的维护任务
import { ownerCf, purgeExpiredSessions } from "./auth";
import type { Env } from "./env";
import { finalizeStale, purgeMessages, retryBlobTrash } from "./mail";
import { fetchDueImages, trimImages } from "./images";
import { runScheduled } from "./routes/compose";
import { refreshNextIntercepts, refreshPendingSending } from "./provision";
import { refreshDelivery } from "./routes/org";
import { backfillPending, backfillStep, indexFilesStep, reconcileStats, repairMissingThreads, touch } from "./threads";
import { getSetting, logEventOnce, now, placeholders, setSetting } from "./util";
import { blobs, storageMode } from "./storage";

// 单个任务出错不影响其他任务；错误记进系统事件（设置 → 系统状态里能看到原因）
const guard = <T>(env: Env, task: string, fallback: T) => async (e: any): Promise<T> => {
  console.error(task, e);
  await logEventOnce(env, "cron_error", { task, error: String(e?.message ?? e).slice(0, 500) });
  return fallback;
};

export async function everyMinute(env: Env): Promise<void> {
  const sent = await runScheduled(env).catch(guard(env, "scheduled-send", 0));
  await wakeSnoozed(env).catch(guard(env, "snooze", undefined));
  await finalizeStale(env).catch(guard(env, "finalize", 0));
  if (sent) return;

  await purgeExpired(env).catch(guard(env, "purge", undefined));
  await repairMissingThreads(env).catch(guard(env, "thread-repair", 0));
  await retryBlobTrash(env).catch(guard(env, "blob-trash", undefined));
  const last = Number((await getSetting(env, "delivery_checked_at")) ?? 0);
  const checkDelivery = now() - last > 900;
  // 收信时没取完的图片。取了的这一分钟跳过后面较重的任务，不超过每次调用的请求次数上限
  if (!checkDelivery && (await fetchDueImages(env).catch(guard(env, "images", false)))) return;
  if (await backfillPending(env)) await backfillStep(env, 40).catch(guard(env, "backfill", undefined));
  else await indexFilesStep(env).catch(guard(env, "index-files", undefined));

  // 每 15 分钟查一次投递状态（需要管理员登录过且 OAuth 勾选了 analytics.read）
  if (checkDelivery) {
    await setSetting(env, "delivery_checked_at", String(now()));
    if (storageMode(env) === "lite") await trimImages(env).catch(guard(env, "images-trim", undefined));
    await refreshPendingSending(env).catch((e) => console.warn("refresh sending", e?.message));
    const owner = await ownerCf(env).catch(() => null);
    if (owner && (owner.scope === undefined || owner.scope.split(/\s+/).includes("analytics.read"))) {
      await refreshDelivery(env, owner.cf).catch((e) => console.warn("delivery refresh", e?.message));
    }
    // 轮流检查一个域名上抢在 catch-all 前面的路由规则（域名卡片据此提醒）
    if (owner) await refreshNextIntercepts(env, owner.cf).catch((e) => console.warn("route rules", e?.message));
  }
}

// "稍后提醒"到期：回到收件箱顶部并标为未读
async function wakeSnoozed(env: Env): Promise<void> {
  const t = now();
  const { results } = await env.DB.prepare("SELECT thread_id FROM threads WHERE snooze_until IS NOT NULL AND snooze_until <= ? LIMIT 50").bind(t).all<{ thread_id: string }>();
  if (!results.length) return;
  const ids = results.map((r) => r.thread_id);
  await env.DB.batch([
    env.DB.prepare(`UPDATE threads SET snooze_until = NULL, unsnoozed_at = ?, sort_at = ? WHERE thread_id IN (${placeholders(ids.length)})`).bind(t, t, ...ids),
    env.DB.prepare(
      `UPDATE messages SET is_read = 0, archived = 0 WHERE id IN (SELECT id FROM (SELECT id, ROW_NUMBER() OVER (PARTITION BY thread_id ORDER BY created_at DESC) rn
         FROM messages WHERE folder = 'inbox' AND deleted_at IS NULL AND thread_id IN (${placeholders(ids.length)})) WHERE rn = 1)`,
    ).bind(...ids),
  ]);
  await touch(env, { threads: ids });
}

// 废纸篓和垃圾邮件超过 30 天的彻底删除：每分钟小批量，catch-all 垃圾邮件多也不会积压
// 垃圾邮件按标为垃圾的时间（spam_at）算，不按收信时间：把一封旧邮件标为垃圾，不能下一分钟就被彻底删除。
// spam_at 为空的（新版本上线前旧代码刚标的）不删，由每天的任务补上时间
async function purgeExpired(env: Env): Promise<void> {
  const cutoff = now() - 30 * 86400;
  const trash = await env.DB.prepare("SELECT id FROM messages WHERE deleted_at IS NOT NULL AND deleted_at < ? LIMIT 40").bind(cutoff).all<{ id: string }>();
  let ids = trash.results.map((r) => r.id);
  if (ids.length < 40) {
    const spam = await env.DB.prepare("SELECT id FROM messages WHERE spam = 1 AND deleted_at IS NULL AND spam_at < ? LIMIT ?").bind(cutoff, 40 - ids.length).all<{ id: string }>();
    ids = ids.concat(spam.results.map((r) => r.id));
  }
  if (ids.length) await purgeMessages(env, ids);
}

export async function daily(env: Env): Promise<void> {
  try {
    await dailyTasks(env);
  } catch (e: any) {
    await guard(env, "daily", undefined)(e);
    throw e;
  }
}

async function dailyTasks(env: Env): Promise<void> {
  // 没有标记时间的垃圾邮件（升级过程中旧代码标的）从现在开始计时，30 天后清理
  await env.DB.prepare("UPDATE messages SET spam_at = ? WHERE spam = 1 AND deleted_at IS NULL AND spam_at IS NULL").bind(now()).run();

  // 超过 7 天、且没有被草稿或定时发送引用的临时附件
  const [drafts, scheduled] = await Promise.all([
    env.DB.prepare("SELECT data FROM drafts").all<{ data: string }>(),
    env.DB.prepare("SELECT payload FROM scheduled WHERE status IN ('pending', 'sending', 'failed')").all<{ payload: string }>(),
  ]);
  const referenced = new Set<string>();
  for (const d of drafts.results) for (const a of JSON.parse(d.data).attachments ?? []) if (a.uploadId) referenced.add(a.uploadId);
  for (const s of scheduled.results) for (const a of JSON.parse(s.payload).attachments ?? []) if (a.uploadId) referenced.add(a.uploadId);
  let cursor: string | undefined;
  let rounds = 0;
  do {
    const listed = await blobs(env).list({ prefix: "uploads/", cursor });
    const stale = listed.objects.filter((o) => o.uploaded.getTime() < Date.now() - 7 * 86400_000 && !referenced.has(o.key.slice(8))).map((o) => o.key);
    if (stale.length) await blobs(env).delete(stale);
    cursor = listed.truncated ? listed.cursor : undefined;
  } while (cursor && ++rounds < 10);

  await purgeExpiredSessions(env);
  // 地址计数由触发器维护，每天全量校准一次
  await reconcileStats(env);
  if (storageMode(env) === "r2") await trimImages(env);
}
