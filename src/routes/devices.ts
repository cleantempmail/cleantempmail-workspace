// 已登录的设备和扫码登录：每个人（管理员和成员）只能看到、移除自己的
import { Hono } from "hono";
import type { AppEnv } from "../env";
import { now, randomId, sha256hex } from "../util";

export const devices = new Hono<AppEnv>();

const PAIR_TTL = 120;

devices.get("/devices", async (c) => {
  const s = c.get("session");
  const { results } = await c.env.DB.prepare(
    `SELECT s.id, s.device, s.created_at, s.last_seen_at, EXISTS (SELECT 1 FROM push_subs p WHERE p.session_id = s.id) AS push
     FROM sessions s WHERE s.user_id = ? AND s.expires_at > ? ORDER BY COALESCE(s.last_seen_at, s.created_at) DESC LIMIT 100`,
  ).bind(s.userId, now()).all<{ id: string; device: string | null; created_at: number; last_seen_at: number | null; push: number }>();
  // id 是会话编号的哈希，不能拿来登录
  return c.json(results.map((r) => ({ ...r, push: Boolean(r.push), current: r.id === s.id })));
});

// 移除：立即退出，那台设备也不再收到通知
devices.delete("/devices/:id", async (c) => {
  const id = c.req.param("id");
  const user = c.get("session").userId;
  await c.env.DB.batch([
    c.env.DB.prepare("DELETE FROM push_subs WHERE session_id = ? AND user_id = ?").bind(id, user),
    c.env.DB.prepare("DELETE FROM sessions WHERE id = ? AND user_id = ?").bind(id, user),
  ]);
  return c.json({ ok: true });
});

devices.post("/devices/revoke-others", async (c) => {
  const s = c.get("session");
  await c.env.DB.batch([
    c.env.DB.prepare("DELETE FROM push_subs WHERE user_id = ? AND session_id IS NOT NULL AND session_id != ?").bind(s.userId, s.id),
    c.env.DB.prepare("DELETE FROM sessions WHERE user_id = ? AND id != ?").bind(s.userId, s.id),
  ]);
  return c.json({ ok: true });
});

// 手机扫了网页登录页上的二维码并确认：让那个页面登录（见 auth.ts 的 /web-login）
devices.post("/web-login", async (c) => {
  const s = c.get("session");
  const { code } = await c.req.json<{ code?: string }>().catch(() => ({}) as { code?: string });
  if (!/^[0-9a-f]{64}$/.test(String(code ?? ""))) return c.json({ error: "二维码不对，请重新扫一次" }, 400);
  await c.env.DB.batch([
    c.env.DB.prepare("DELETE FROM pairings WHERE expires_at < ?").bind(now()),
    c.env.DB.prepare("INSERT INTO pairings (hash, user_id, email, expires_at) VALUES (?, ?, ?, ?) ON CONFLICT(hash) DO NOTHING").bind("web:" + code, s.userId, s.email, now() + PAIR_TTL),
  ]);
  return c.json({ ok: true });
});

// 生成扫码登录的一次性代码。同一个人再次生成时，之前没用的作废
devices.post("/pair", async (c) => {
  const s = c.get("session");
  const code = randomId(32);
  await c.env.DB.batch([
    c.env.DB.prepare("DELETE FROM pairings WHERE (user_id = ? AND hash NOT LIKE 'web:%') OR expires_at < ?").bind(s.userId, now()),
    c.env.DB.prepare("INSERT INTO pairings (hash, user_id, email, expires_at) VALUES (?, ?, ?, ?)").bind(await sha256hex(code), s.userId, s.email, now() + PAIR_TTL),
  ]);
  const origin = new URL(c.req.url).origin;
  return c.json({ url: `mailcabin://pair?u=${encodeURIComponent(origin)}&c=${code}`, expiresIn: PAIR_TTL });
});
