# Mailcabin（iOS）

用自己的域名收发邮件的原生客户端：用 Cloudflare 授权一次，手机就把本仓库的邮箱服务部署到用户自己的账户，然后开始收信。

现在是**第一阶段（技术验证）**：开通、连接已有的邮箱、收信、看信、写信、连接 Resend、通知。界面是最简版。

## 目录

| 位置 | 内容 |
| --- | --- |
| `Packages/MailcabinCore` | 授权、部署、收发、推送登记。不含界面，可以在 Mac 上直接测试 |
| `Mailcabin` | 应用界面 |
| `NotificationService` | 通知扩展：显示前先向用户自己的邮箱取发件人和主题 |
| `scripts/bundle-server.mjs` | 把仓库根目录的 Worker 打包进应用 |
| `dev/fake-cloudflare.mjs` | 本地的假 Cloudflare 和假 Resend：真的执行手机上传的建表语句和程序 |
| `../relay` | 推送中转（应用开发者部署一份，所有用户共用） |

Xcode 工程由 [xcodegen](https://github.com/yonaskolb/XcodeGen) 生成，不提交：改 `project.yml` 或增删文件后重新生成。

## 本地开发（不需要 Cloudflare 账户）

在仓库根目录运行：

```bash
npm install && brew install xcodegen
npm run ios:project     # 打包邮箱服务，生成 ios/Mailcabin.xcodeproj
npm run ios:fake        # 启动假 Cloudflare（8787），部署出来的邮箱在 8788
```

用 Xcode 打开工程，在 Scheme → Run → Arguments 里勾上环境变量 `MAILCABIN_FAKE`，运行到模拟器。

假 Cloudflare 的测试接口：

```bash
curl "http://127.0.0.1:8787/__deliver?to=hi@example-mail.com&subject=hello"   # 投递一封信
curl http://127.0.0.1:8787/__state                                            # 查看部署出了什么
curl -X POST http://127.0.0.1:8787/__set -d '{"fail":{"/schedules":3}}'       # 让某个接口失败 3 次
```

启动时设置 `SIM_UDID=<模拟器编号>`，来信会推送到那台模拟器。注意 `simctl push` 不会触发通知扩展，所以只显示「有新邮件」；要看到发件人和主题，必须用真实的苹果推送。

测试：

```bash
npm run ios:test        # 手机端核心：单元测试 + 对着假 Cloudflare 走完整流程
npm run relay:test      # 推送中转
```

## 连接真实的 Cloudflare

1. 在 Cloudflare 控制台「管理账户 → OAuth 客户端」创建一个客户端：
   - 令牌认证方式：`none`（公开客户端，用 PKCE）
   - 授权类型：`authorization_code`、`refresh_token`
   - 回调地址：`com.cleantempmail.mailcabin:/oauth/cloudflare`
   - 权限：和 `CloudflareScopes.swift` 里的一致
2. 复制 `Config/Local.example.xcconfig` 为 `Config/Local.xcconfig`，填上客户端 ID 和自己的开发者团队 ID。
3. 新客户端默认是**私有**的，只有创建它的那个账户的成员能授权。要让任何人使用，需要验证网址的域名归属后改为公开；**公开以后不能改回，验证过的域名也不能再换**。

应用只会使用自己部署的 Worker（带 `DEPLOYED_BY = mailcabin-app` 标记，名字从 `mailcabin` 开始找），不会改动账户里其他 Worker。

## 上传到 TestFlight

```bash
npm run ios:testflight                  # 打包、用公司发布证书签名、上传
npm run ios:testflight -- --no-upload   # 只打包，得到 ios/build/testflight/export/Mailcabin.ipa
```

需要 Xcode 已经登录有权限的苹果开发者账号，`Config/Local.xcconfig` 里填好 `DEVELOPMENT_TEAM`。第一次上传前，要在 App Store Connect 网页上创建一次应用条目（平台 iOS，套装 ID `com.cleantempmail.mailcabin`），命令行不能创建。构建号用时间自动生成，不会重复。

没有填 `CLOUDFLARE_CLIENT_ID` 时，应用不显示「用 Cloudflare 开始」，只能用网址和管理员密码连接已有的邮箱；没有填 `PUSH_RELAY_URL` 时，不显示通知开关。

## 权限和凭证

- Cloudflare 授权只存在手机的钥匙串里。需要改域名设置时，手机在请求里带上短期凭证（`X-Cloudflare-Token`），邮箱服务用完即丢，不保存。
- Resend 授权是完整权限，配好后立即撤销，邮箱服务里只留一个只能发信的密钥。
- 登录邮箱用的会话存在主应用和通知扩展共用的钥匙串分组里，只留在本机。
