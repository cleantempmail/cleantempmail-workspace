-- 收信时就把正文里的远程图片取好存下来：打开邮件时不再联系发件人，对方无法从取图时间推断你什么时候看了邮件。
-- 每封需要取图的邮件一行；没有这一行的（以前收到的、设为「先询问」的、垃圾邮件、存满后清理掉的）仍在显示时经代理加载
CREATE TABLE message_images (
  message_id TEXT PRIMARY KEY,
  state INTEGER NOT NULL DEFAULT 0, -- 0 还没取完第一遍；1 有几张没取到，等着重试；2 处理完了
  tries INTEGER NOT NULL DEFAULT 0, -- 处理过几次（每次都中断的不会无限重来）
  next_at INTEGER,                  -- 下次处理的时间，处理完为空
  items TEXT NOT NULL,              -- [{h: 网址的哈希, u: 还要取的网址, n: 试过几次, ok: 已存好}]
  bytes INTEGER NOT NULL DEFAULT 0, -- 占用的存储空间
  created_at INTEGER NOT NULL
);
CREATE INDEX idx_message_images_next ON message_images (next_at) WHERE next_at IS NOT NULL;
