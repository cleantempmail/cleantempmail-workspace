# Mailcabin 推送中转

苹果的推送密钥只属于应用开发者，不能发给每个用户的邮箱服务，所以需要这个中转。它**不保存任何东西**：手机的推送标识加密后写在网址里，用户的邮箱服务收到新邮件时访问这个网址（和浏览器的 Web Push 是同一个接口），中转通知手机「有新邮件」。它看不到邮件、发件人、主题和邮箱地址。

## 部署

名字、网址和应用标识写在 `relay.json`。必须用自己域名下的网址：同一个 Cloudflare 账户里的 Worker 互相访问 workers.dev 会被拦下（错误 1042），自定义域名没有这个限制。

```bash
npx cf auth login        # 第一次使用
npm run relay:deploy     # 部署，自动建好 KV 和加密密钥
```

再到苹果开发者后台建推送密钥（Certificates, Identifiers & Profiles → Keys → 勾选 Apple Push Notifications service → Configure：环境选 Production，限制选 Topic Specific，只勾这个应用）。下载的 `.p8` 文件放进 `relay/secrets/`（不提交到 git），然后：

```bash
npm run relay:key        # 把密钥交给中转，并向苹果试推一次
```

- 密钥只能下载一次，请另存一份。限定单个应用的密钥只能选一个环境：TestFlight 和 App Store 都是 Production；从 Xcode 直接装到真机的调试版收不到通知。
- `SEAL_KEY` 换掉后，所有手机都要重新打开一次应用才能收到通知，所以不要改。
- KV 里只存一个值：发给苹果的签名。各地的实例要共用它，否则换得太频繁会被苹果限制。
- 部署后把地址填进 `ios/Config/Local.xcconfig` 的 `PUSH_RELAY_URL`。

中转还提供授权回调地址 `/oauth/cloudflare`：Cloudflare 的授权应用只接受 https 回调，授权完成后先到这里，再跳回手机应用。授权码要配合手机里的校验码才能使用，中转不保存也不记录。

测试：在仓库根目录运行 `npm run relay:test`（用假的苹果服务器）。
