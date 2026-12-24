-- 已登录的设备：显示设备名和最近使用时间，可以单独移除；移除时那台设备的推送登记一起删
ALTER TABLE sessions ADD COLUMN device TEXT;
ALTER TABLE sessions ADD COLUMN last_seen_at INTEGER;
ALTER TABLE push_subs ADD COLUMN session_id TEXT;

-- 扫码登录：二维码里的一次性代码（只存哈希），两分钟有效，用一次就删
CREATE TABLE pairings (
  hash TEXT PRIMARY KEY,
  user_id TEXT NOT NULL,
  email TEXT,
  expires_at INTEGER NOT NULL
);
