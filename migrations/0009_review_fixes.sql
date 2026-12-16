-- 标为垃圾邮件的时间。垃圾邮件按这个时间满 30 天才清理。
-- 之前按收信时间计算，把旧邮件标为垃圾后，下一分钟就会被彻底删除
ALTER TABLE messages ADD COLUMN spam_at INTEGER;
UPDATE messages SET spam_at = created_at WHERE spam = 1;
DROP INDEX IF EXISTS idx_messages_spam_live;
CREATE INDEX idx_messages_spam_live ON messages (spam_at) WHERE spam = 1 AND deleted_at IS NULL;

-- 写入数据库的时间。导入的邮件 created_at 是信头日期，判断"解析超时"要用这个时间
ALTER TABLE messages ADD COLUMN ingested_at INTEGER;
UPDATE messages SET ingested_at = created_at WHERE parse_error = 'pending';

-- 按用户 / 成员查会话和登录链接（重设密码、删除成员、修改成员邮箱）
CREATE INDEX IF NOT EXISTS idx_sessions_user ON sessions (user_id);
CREATE INDEX IF NOT EXISTS idx_login_tokens_member ON login_tokens (member_id);
-- 域名列表的地址数、未读数统计
CREATE INDEX IF NOT EXISTS idx_mailbox_stats_domain ON mailbox_stats (domain);
