-- 域名上优先于 catch-all 的其他 Email Routing 规则（JSON 数组，没有时为 NULL）。
-- 这些地址的邮件被转发、丢弃或交给别的 Worker，不会进入本应用；域名卡片据此提醒
ALTER TABLE domains ADD COLUMN route_intercepts TEXT;
