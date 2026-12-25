# App Store 上架材料

| 文件 | 内容 |
| --- | --- |
| `listing.json` | 名称、副标题、推广文字、关键词、介绍（简体中文、英文），网址和类别 |
| `review-notes.txt` | 给审核员的说明（英文） |
| `site/apps/mailcabin/` | 隐私政策和支持页，放到 yuncedria.com 的 `public/apps/mailcabin/` |
| `shots.sh`、`compose.mjs` | 生成商店截图，输出在 `ios/build/store/final`（不提交） |

重新生成截图：

```bash
npm run ios:build
ios/store/shots.sh <iPhone Pro Max 的 UDID> iphone
ios/store/shots.sh <iPad Pro 13 的 UDID> ipad
ios/store/shots.sh <iPhone Duo 的 UDID，先展开横放> duo
node ios/store/compose.mjs
```

审核用的测试邮箱和密码只填在 App Store Connect 里，**不要写进这个仓库**（仓库是公开的）。

## 发新版

```bash
npm run ios:testflight        # 打包上传，先在 TestFlight 实测
npm run ios:submit            # 只检查：列出会提交的版本、构建和更新说明
npm run ios:submit -- --yes   # 提交审核，通过后自动发布
npm run ios:status            # 查审核状态
```

版本号改 `ios/project.yml` 的 `MARKETING_VERSION`，更新说明写在 `listing.json` 的 `whatsNew`。都用 App Store Connect API 密钥，不用登录网页。密钥和编号放在 `ios/secrets/`（不提交），格式见 `ios/scripts/appstore.mjs` 开头。它对公司的所有 App 都有效，泄露了要马上到「用户和访问 → 集成」撤销。

## 申报内容的依据

**App 隐私：不收集数据。** 苹果说的「收集」指把数据传出设备，并且开发者或合作方能在处理完请求之后继续访问。

- 邮件只在用户自己的 Cloudflare 账户和手机之间传输。
- 推送中转 `push.cleantempmail.com` 收到推送标识后加密成网址还给手机，不保存，访问记录是关闭的（`scripts/deploy-relay.mjs` 里的 `observability`）。
- 没有统计、广告、崩溃报告组件。
- 以后加了会保存数据的功能，要先改隐私政策和这里的申报。

**年龄分级：** 各类内容都选「无」。「消息和聊天」选「有」（可以给别人发邮件）。「不受限制的网页访问」选「无」（邮件里的链接在系统浏览器打开）。没有广告、没有用户公开发布的内容。

**加密：** 只用系统自带的加密和 https，属于豁免范围，`Info.plist` 已声明 `ITSAppUsesNonExemptEncryption = false`。

**审核条款：** 逐条说明在 `review-notes.txt`。内置演示代替测试账号需要苹果事先同意（2.1(a)），所以要另外提供一个真实的测试邮箱。
