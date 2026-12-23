# Mailcabin 推送中转

苹果的推送密钥只属于应用开发者，不能发给每个用户的邮箱服务，所以需要这个中转。它**不保存任何东西**：手机的推送标识加密后写在网址里，用户的邮箱服务收到新邮件时访问这个网址（和浏览器的 Web Push 是同一个接口），中转通知手机「有新邮件」。它看不到邮件、发件人、主题和邮箱地址。

## 部署

需要苹果开发者账号里的推送密钥（Certificates, Identifiers & Profiles → Keys → 勾选 Apple Push Notifications service）。

```bash
cd relay
npx wrangler deploy
npx wrangler secret put APNS_KEY       # 粘贴 .p8 文件的全部内容
npx wrangler secret put APNS_KEY_ID
npx wrangler secret put APNS_TEAM_ID
openssl rand -hex 32 | npx wrangler secret put SEAL_KEY
```

- `SEAL_KEY` 换掉后，所有手机都要重新打开一次应用才能收到通知，所以设好就不要改。
- 建议再绑定一个 KV（名字 `CACHE`），让各处共用同一个推送签名。
- 部署后把地址填进 `ios/Config/Local.xcconfig` 的 `PUSH_RELAY_URL`。

> 还没有在线上验证过：苹果推送服务器只接受 HTTP/2，本地的 Workers 运行时只会用 HTTP/1.1，所以本地连不上真实的苹果服务器。部署后要先用一台真机确认。

测试：在仓库根目录运行 `npm run relay:test`（用假的苹果服务器）。
