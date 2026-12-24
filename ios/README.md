# Mailcabin（iOS）

用自己的域名收发邮件的原生客户端：用 Cloudflare 授权一次，手机就把本仓库的邮箱服务部署到用户自己的账户，然后开始收信。

现在的功能：开通或连接已有的邮箱；收件箱、星标、稍后提醒、归档、标签、按域名和地址查看；搜索、筛选、左右滑、多选；网页格式正文和附件预览；回复、转发、附件、草稿、撤销发送、定时发送；AI 总结、翻译和起草回复；离线查看；新邮件通知；收信规则、屏蔽名单和防垃圾；域名（添加、检查、修复、备用发信、移除）、地址备注和停用、团队成员、模板；拍照和扫描文件作附件；投递状态、存储和导出、系统状态、密码和安全、登录设备；扫码登录、成员用邮件登录；更新或整个移除应用开通的邮箱；内置演示邮箱；中文和英文界面；面容 ID 锁；iPad 分栏。

只在网页版里有的：导入 mbox、添加通行密钥、更换 Cloudflare 令牌、快捷键。

设备列表和扫码登录需要邮箱服务 1.3.0 以上，连着旧版本时应用里不显示。用手机扫码登录网页版（设置 → 网页版）需要 1.4.0 以上。Resend 验证期间代管邮件需要 1.5.0，旧版本会直接报错，草稿还在。其他功能从 1.1.12 起都能用。

收到的和自己发出的邮件分开显示：收件箱等文件夹只看收到的，「已发送」只看自己发的，删除也互不影响。服务端按会话返回，拆分在 `Sides.swift`。

## 目录

| 位置 | 内容 |
| --- | --- |
| `Packages/MailcabinCore` | 授权、部署、收发、推送登记。不含界面，可以在 Mac 上直接测试 |
| `Mailcabin` | 应用界面 |
| `NotificationService` | 通知扩展：显示前先向用户自己的邮箱取发件人和主题 |
| `store` | App Store 上架材料：介绍、审核说明、隐私政策、截图脚本 |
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

投递一批样例邮件（营销邮件、附件、多人会话、仿冒邮件等），用来检查界面：

```bash
node ios/dev/seed.mjs http://127.0.0.1:8788 example-mail.com
```

启动时设置 `SIM_UDID=<模拟器编号>`，来信会推送到那台模拟器。注意 `simctl push` 不会触发通知扩展，所以只显示「有新邮件」；要看到发件人和主题，必须用真实的苹果推送。

测试：

```bash
npm run ios:test        # 手机端核心：单元测试 + 对着假 Cloudflare 走完整流程
npm run relay:test      # 推送中转
npm run ios:strings     # 英文界面有没有漏翻
```

对着某个版本的邮箱服务检查兼容性：在本地跑起那个版本，设置 `MAILBOX_URL` 和 `MAILBOX_SESSION`（登录后的 `sid`），运行 `swift test --package-path ios/Packages/MailcabinCore --filter olderServer`。

批量截图（只有 Debug 版支持，页面名见 `App/DebugScreens.swift`）：

```bash
ios/dev/screens.sh <模拟器UDID> /tmp/shots en dark settings domains members
```

## 中英文

界面语言默认跟随手机，中文以外的语言显示英文；在欢迎页右上角或「设置 → 语言」里可以改，当场生效（见 `App/AppLanguage.swift`）。取文字用 `String(localized:)`、写日期用 `.locale(.app)`，不要直接用 `Locale.current`。

折叠屏（iPhone Duo）、分屏和转屏：不要写死屏幕尺寸、方向和机型。分栏时正文的按钮放在上面，不放底部（窗口从窄变宽后系统会漏掉正文栏的底部按钮）；宽度不够并排两栏时，打开邮件后要收起列表（`Mail/MailView.swift`）。改了布局要在 Duo 模拟器上合着、半开、展开、转屏各看一遍，也要开着应用时来回折叠。

代码里直接写中文，英文在 `Mailcabin/en.lproj`（带数量的在 `.stringsdict`）。邮箱服务返回的说明也是中文，英文界面下用网页版的词典翻译（`App/ServerText.swift`）。核心包和通知扩展的文字也放在主应用里，用 `bundle: .app` 读取。

## 演示邮箱

欢迎页的「先看看演示」不需要账户和网络：`Demo.swift` 在手机里模拟邮箱服务的接口。给还没有域名的人看，也给应用商店审核用。

## 连接真实的 Cloudflare

1. 在 Cloudflare 控制台「管理账户 → OAuth 客户端」创建一个客户端：
   - 令牌认证方式：None (PKCE)，没有密钥
   - Response Type：Code；Grant type：Authorization Code 和 Refresh Token
   - 回调地址：`https://<推送中转的域名>/oauth/cloudflare`。Cloudflare 只接受 http(s) 地址，所以由中转跳回应用
   - 权限：和 `CloudflareScopes.swift` 里的一致。控制台里 `workers-scripts.admin` 显示为 Workers → Admin，其余的 `write` 显示为 Edit；`offline_access` 选了 Refresh Token 会自动加上
2. 复制 `Config/Local.example.xcconfig` 为 `Config/Local.xcconfig`，填上客户端 ID 和自己的开发者团队 ID。
3. 新客户端默认是**私有**的，只有创建它的那个账户的成员能授权。要让任何人使用，需要验证网址的域名归属后改为公开；**公开以后不能改回，验证过的域名也不能再换**。

应用只会使用自己部署的 Worker（带 `DEPLOYED_BY = mailcabin-app` 标记，名字从 `mailcabin` 开始找），不会改动账户里其他 Worker。

## 图标和界面

图标是 `Mailcabin/AppIcon.icon`（Icon Composer 格式，用 Xcode 自带的 Icon Composer 打开修改），系统会据此生成浅色、深色和透明样式。欢迎页和锁屏用的 `Logo` 图片由它导出，改图标后要重新导出。界面只用系统颜色和控件，共同样式在 `App/Style.swift`。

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
