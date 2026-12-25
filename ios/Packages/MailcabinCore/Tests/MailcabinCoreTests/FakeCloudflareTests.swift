import CryptoKit
import Foundation
import Testing
@testable import MailcabinCore

/// 对着本地的假 Cloudflare 走完整流程。由 ios/scripts/test.mjs 启动并设置 FAKE_CLOUDFLARE；直接 swift test 时跳过
private let fakeOrigin = ProcessInfo.processInfo.environment["FAKE_CLOUDFLARE"].flatMap(URL.init(string:))
private let serverDirectory = ProcessInfo.processInfo.environment["SERVER_BUNDLE"].map { URL(filePath: $0) }

struct Fake {
    let origin: URL
    let http = URLSessionTransport()
    var services: Services { .fake(origin: origin) }

    @discardableResult
    func control(_ path: String, _ query: [String: String] = [:], json: [String: Any]? = nil, text: String? = nil) async throws -> [String: Any] {
        var url = origin.appending(path: path)
        url.append(queryItems: query.map { .init(name: $0.key, value: $0.value) })
        let body = try json.map { try JSONSerialization.data(withJSONObject: $0) } ?? text.map { Data($0.utf8) }
        let (data, response) = try await http.send(URLRequest(body == nil ? "GET" : "POST", url, body: body))
        #expect(response.statusCode < 300, "\(path) → \(response.statusCode) \(String(decoding: data, as: UTF8.self))")
        return (try JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
    }

    /// 查部署出来的数据库，返回第一行
    func sql(_ query: String) async throws -> [String: Any] {
        let (data, _) = try await http.send(URLRequest("POST", origin.appending(path: "__sql"), body: Data(query.utf8)))
        let out = try #require(try JSONSerialization.jsonObject(with: data) as? [[String: Any]])
        return try #require((out.last?["results"] as? [[String: Any]])?.first)
    }

    /// 走一遍真实的授权流程：打开授权页，跟着跳转拿到回调网址
    func authorize(_ provider: OAuthProvider) async throws -> OAuthSession {
        let client = OAuthClient(provider: provider, http: http)
        let request = client.newRequest()
        var callback = try await Redirect.location(of: request.url.appending(queryItems: [.init(name: "auto", value: "1")]))
        // Cloudflare：先到中转，再跳回应用
        if callback.scheme != provider.callbackScheme { callback = try await Redirect.location(of: callback) }
        #expect(callback.scheme == provider.callbackScheme)
        return OAuthSession(client: client, tokens: try await client.finish(request, callback: callback))
    }

    func cloudflare(scopes: [String] = CloudflareScopes.all) async throws -> OAuthSession {
        try await authorize(OAuthProvider(
            name: "Cloudflare", authorize: services.cloudflareAuthorize, token: services.cloudflareToken, revoke: services.cloudflareRevoke,
            clientID: "dev-client", redirectURI: origin.appending(path: "relay/oauth/cloudflare").absoluteString, callbackScheme: "com.cleantempmail.mailcabin", scopes: scopes
        ))
    }

    func api(_ session: OAuthSession) -> CloudflareAPI { CloudflareAPI(base: services.cloudflareAPI, http: http) { try await session.accessToken() } }

    func deployer(_ api: CloudflareAPI) throws -> Deployer {
        Deployer(api: api, services: services, http: http, server: try ServerBundle(directory: serverDirectory!))
    }
}

/// 不跟随跳转，只取跳转地址
final class Redirect: NSObject, URLSessionTaskDelegate {
    func urlSession(_: URLSession, task _: URLSessionTask, willPerformHTTPRedirection _: HTTPURLResponse, newRequest _: URLRequest) async -> URLRequest? { nil }
    static func location(of url: URL) async throws -> URL {
        let (_, response) = try await URLSession.shared.data(for: URLRequest(url: url), delegate: Redirect())
        return URL(string: try #require((response as? HTTPURLResponse)?.value(forHTTPHeaderField: "Location")))!
    }
}

@Suite("完整流程（假 Cloudflare）", .serialized, .enabled(if: fakeOrigin != nil && serverDirectory != nil))
struct FakeCloudflareTests {
    let fake = Fake(origin: fakeOrigin ?? URL(string: "http://127.0.0.1")!)

    private struct Ready { var deployment: Deployment; var mailbox: MailboxClient; var session: OAuthSession; var zone: CloudflareZone }

    /// 授权 → 部署 → 认领 → 接通收信
    private func open(zone name: String = "example-mail.com", replaceMX: Bool = false) async throws -> Ready {
        let session = try await fake.cloudflare()
        let api = fake.api(session)
        let account = try #require(try await api.accounts().first)
        let deployment = try await fake.deployer(api).deploy(account: account.id)
        let login = try await MailboxClient(url: deployment.url, session: nil, http: fake.http).login(cloudflare: session.accessToken())
        let mailbox = MailboxClient(url: deployment.url, session: login.session, http: fake.http)
        let zone = try #require(try await api.zones(account: account.id).first { $0.name == name })
        let result = try await mailbox.addDomain(zone: zone.id, replaceMX: replaceMX, cloudflare: session.accessToken())
        #expect(result.ok, "\(result.steps)")
        return Ready(deployment: deployment, mailbox: mailbox, session: session, zone: zone)
    }

    @Test("全新免费账户：授权一次就能收信") func freshAccount() async throws {
        try await fake.control("__reset")
        let stages = Stages()
        let session = try await fake.cloudflare()
        let api = fake.api(session)
        let account = try #require(try await api.accounts().first)
        let deployment = try await fake.deployer(api).deploy(account: account.id) { stages.add($0) }
        #expect(stages.all == DeployStage.allCases)
        #expect(deployment.storage == .lite, "没开通 R2 时用免绑卡存储")
        #expect(deployment.worker == "mailcabin")

        // 网页文件和安全设置也要完整
        let (page, response) = try await fake.http.send(URLRequest("GET", deployment.url))
        #expect(response.statusCode == 200 && String(decoding: page, as: UTF8.self).contains("<html"))
        #expect(response.value(forHTTPHeaderField: "Content-Security-Policy")?.contains("default-src 'self'") == true)

        // 没登录什么都看不到；认领后可以
        let anonymous = MailboxClient(url: deployment.url, session: nil, http: fake.http)
        await #expect { try await anonymous.threads() } throws: { ($0 as? MailboxError)?.needsLogin == true }
        let login = try await anonymous.login(cloudflare: session.accessToken())
        #expect(login.claimed && login.email == "owner@example-mail.com")
        let mailbox = MailboxClient(url: deployment.url, session: login.session, http: fake.http)

        let zone = try #require(try await api.zones(account: account.id).first { $0.name == "example-mail.com" })
        let inspector = DomainInspector(api: api, services: fake.services, http: fake.http)
        #expect(try await !inspector.check(zone: zone, worker: deployment.worker).needsConfirmation)
        #expect(try await mailbox.addDomain(zone: zone.id, replaceMX: false, cloudflare: session.accessToken()).ok)

        // 配置好了但外网还没生效：不能提前说「已开通」
        #expect(await !inspector.isLive(domain: zone.name))
        try await Task.sleep(for: .seconds(3.2))
        #expect(await inspector.isLive(domain: zone.name))
        #expect(await inspector.attachAddress(zone: zone, deployment: deployment)?.host() == "mail.example-mail.com")

        try await fake.control("__deliver", ["to": "anything@example-mail.com", "subject": "欢迎"])
        let first = try #require(try await mailbox.threads().threads.first)
        #expect(first.subject == "欢迎" && first.isUnread && first.mailbox == "anything@example-mail.com")
        let poll = try await mailbox.poll(since: .distantPast)
        #expect(poll.unread == 1 && poll.recent.count == 1)
        // 通知扩展：发件人、主题和正文开头；看过通知不等于看过邮件
        let phone = MailboxAccount(deployment: .existing(deployment.url), domain: "example-mail.com", canSendToAnyone: true, session: login.session)
        let store = SharedStore(testing: "test-\(UUID().uuidString)")
        let (notice, unread) = try await phone.newMailNotice(store: store, http: fake.http)
        #expect(unread == 1 && notice?.title == "OpenAI" && notice?.subtitle == "欢迎" && notice?.body.contains("482913") == true && notice?.thread == first.id)
        #expect(store.shown == [try #require(poll.recent.first).id])
        store.showsPreview = false
        let hidden = try await phone.newMailNotice(store: store, http: fake.http).notice
        #expect(hidden?.title == "" && hidden?.thread == first.id, "关掉预览后只剩会话编号，文字用推送自带的")
        #expect(try await mailbox.threads().threads.first?.isUnread == true)
        let messages = try await mailbox.thread(first.id).messages
        #expect(messages.first?.text.contains("482913") == true)
        #expect(try await mailbox.threads().threads.first?.isUnread == false, "打开后变成已读")

        // 所有权限都申请到了，也没有申请不存在的
        let state = try await fake.control("__state")
        #expect((state["denied"] as? [String] ?? []) == [])
        // Cloudflare 授权只在请求里用过，没有留在邮箱服务的数据库里（保存时会加密，所以看有没有对应的记录）
        let left = try await fake.sql("SELECT (SELECT COUNT(*) FROM sessions WHERE tokens IS NOT NULL) + (SELECT COUNT(*) FROM settings WHERE key IN ('cf_api_token', 'resend_api_key')) AS n, (SELECT COUNT(*) FROM sessions) AS sessions")
        #expect(left["n"] as? Int == 0)
        #expect(left["sessions"] as? Int == 1)
    }

    @Test("少给一项权限：停下来说明要重新授权，不会装出部署成功的样子") func missingScope() async throws {
        for scope in ["d1.write", "workers-scripts.admin", "workers-kv-storage.write"] {
            try await fake.control("__reset")
            let session = try await fake.cloudflare(scopes: CloudflareScopes.all.filter { $0 != scope })
            let api = fake.api(session)
            let account = try #require(try await api.accounts().first)
            await #expect("\(scope)") { try await fake.deployer(api).deploy(account: account.id) } throws: { ($0 as? CloudflareError)?.isPermission == true }
        }
    }

    @Test("中途断掉再重试：从头再跑一遍，不会重复创建") func resume() async throws {
        for step in ["PUT /accounts/\(String(repeating: "a", count: 32))/workers/scripts/mailcabin", "storage/kv/namespaces", "/schedules"] {
            try await fake.control("__reset")
            // 每个请求自动重试 2 次，所以失败 3 次才会真的断掉
            try await fake.control("__set", json: ["fail": [step: 3]])
            let session = try await fake.cloudflare()
            let api = fake.api(session)
            let account = try #require(try await api.accounts().first)
            let deployer = try fake.deployer(api)
            await #expect(throws: CloudflareError.self, "\(step)") { try await deployer.deploy(account: account.id) }
            _ = try await deployer.deploy(account: account.id)
            let state = try await fake.control("__state")
            #expect((state["d1"] as? [Any])?.count == 2, "\(step)：主库和文件库各一个")
            #expect((state["kv"] as? [Any])?.count == 1)
            #expect((state["scripts"] as? [String: Any])?.count == 1)
        }
    }

    @Test("再次部署（更新）：邮件、登录状态和加密密钥都保留") func redeploy() async throws {
        try await fake.control("__reset")
        let first = try await open()
        try await fake.control("__deliver", ["subject": "更新前的邮件"])
        let secret = try await secretOf(first.deployment.worker)
        let api = fake.api(first.session)
        #expect(try await fake.deployer(api).existingDeployment(account: first.deployment.accountID) == first.deployment)
        let again = try await fake.deployer(api).deploy(account: first.deployment.accountID)
        #expect(again == first.deployment)
        #expect(try await secretOf(again.worker) == secret && secret != nil)
        #expect(try await first.mailbox.threads().threads.map(\.subject) == ["更新前的邮件"])
        // 换手机：重新授权就能登录回来，不会再认领一次
        let login = try await MailboxClient(url: again.url, session: nil, http: fake.http).login(cloudflare: first.session.accessToken())
        #expect(!login.claimed)
    }

    @Test("命令行部署的邮箱：授权后直接认出来并登录，不当成新用户") func selfHosted() async throws {
        try await fake.control("__reset")
        let ready = try await open()
        let deployer = try fake.deployer(fake.api(ready.session))
        let account = ready.deployment.accountID
        #expect(try await deployer.selfHosted(account: account).isEmpty, "应用自己开通的不算")

        // 改成命令行部署的样子：名字不同、没有应用的标记、关了 workers.dev、用自己的域名
        try await fake.control("__selfhost", ["name": "cf-mailbox", "host": "web.example-mail.com"])
        #expect(try await deployer.existingDeployment(account: account) == nil)
        let found = try #require(try await deployer.selfHosted(account: account).first)
        #expect(found.worker == "cf-mailbox" && found.urls == [ready.deployment.url] && found.owner == .me)
        let (url, login) = try await found.login(cloudflare: ready.session.accessToken(), http: fake.http)
        #expect(!login.claimed)
        #expect(try await MailboxClient(url: url, session: login.session, http: fake.http).domains().map(\.name) == ["example-mail.com"])

        // 先看管理员是谁再决定发不发授权
        for (value, owner) in [("someone-else", SelfHosted.Owner.other), ("token:abc", .token)] {
            _ = try await fake.http.send(URLRequest("POST", fake.origin.appending(path: "__sql"), body: Data("UPDATE settings SET value = '\(value)' WHERE key = 'owner_user_id'".utf8)))
            let mailbox = try #require(try await deployer.selfHosted(account: account).first)
            #expect(mailbox.owner == owner && mailbox.needsPassword)
            await #expect { try await mailbox.login(cloudflare: ready.session.accessToken(), http: fake.http) } throws: {
                ($0 as? MailboxError)?.status == 403 && ($0 as? MailboxError)?.code == (owner == .other ? "other_owner" : nil)
            }
        }
        _ = try await fake.http.send(URLRequest("POST", fake.origin.appending(path: "__sql"), body: Data("DELETE FROM settings WHERE key = 'owner_user_id'".utf8)))
        #expect(try await deployer.selfHosted(account: account).first?.owner == .nobody)

        // 没有自己的域名、也关了 workers.dev：打不开，不列出来
        try await fake.control("__selfhost", ["name": "cf-mailbox"])
        #expect(try await deployer.selfHosted(account: account).isEmpty)
        // 别的网站：不把授权发给它
        let other = SelfHosted(worker: "x", urls: [fake.origin])
        await #expect { try await other.login(cloudflare: "t", http: fake.http) } throws: { ($0 as? MailboxError)?.status == 0 }
    }

    @Test("workers.dev 打不开的地区：换手机和更新都改用自己域名下的网址") func blockedWorkersDev() async throws {
        try await fake.control("__reset")
        let ready = try await open()
        let inspector = DomainInspector(api: fake.api(ready.session), services: fake.services, http: fake.http)
        #expect(await inspector.attachAddress(zone: ready.zone, deployment: ready.deployment) != nil)
        var blocked = fake.services
        blocked.mailboxURL = { _, _ in URL(string: "http://127.0.0.1:9")! }
        let deployer = Deployer(api: fake.api(ready.session), services: blocked, http: fake.http, server: try ServerBundle(directory: serverDirectory!))
        let found = try #require(try await deployer.existingDeployment(account: ready.deployment.accountID))
        let urls = await deployer.urls(of: found)
        #expect(urls.count == 2 && urls.last == found.url)
        #expect(await MailboxClient.firstReachable(urls, http: fake.http) == ready.deployment.url)
        _ = try await deployer.deploy(account: ready.deployment.accountID) // 不会卡在等 workers.dev
    }

    private func secretOf(_ worker: String) async throws -> String? {
        let scripts = try await fake.control("__state")["scripts"] as? [String: [String: Any]]
        return (scripts?[worker]?["bindings"] as? [[String: Any]])?.first { $0["name"] as? String == "APP_SECRET" }?["text"] as? String
    }

    @Test("开通了 R2 的账户用 R2") func r2() async throws {
        try await fake.control("__reset")
        try await fake.control("__set", json: ["r2": true])
        let ready = try await open()
        #expect(ready.deployment.storage == .r2)
        try await fake.control("__deliver", ["subject": "存在 R2"])
        let thread = try #require(try await ready.mailbox.threads().threads.first)
        #expect(try await ready.mailbox.thread(thread.id).messages.first?.text.contains("482913") == true)
    }

    @Test("名字被用户自己的 Worker 占用：换一个名字，绝不覆盖") func nameTaken() async throws {
        try await fake.control("__reset")
        let theirs: [String: Any] = ["id": "mailcabin", "meta": ["bindings": [["type": "plain_text", "name": "X", "text": "1"]], "assets": ["config": [:]]], "crons": [], "dev": false]
        try await fake.control("__set", json: ["scripts": ["mailcabin": theirs]])
        let ready = try await open()
        #expect(ready.deployment.worker == "mailcabin-mail")
        let scripts = try await fake.control("__state")["scripts"] as? [String: [String: Any]]
        #expect((scripts?["mailcabin"]?["bindings"] as? [Any])?.count == 1, "原来的 Worker 没有被动过")
        try await fake.control("__deliver")
        #expect(try await ready.mailbox.threads().threads.count == 1, "收信规则指向实际的名字")
    }

    @Test("域名正在用别的邮箱：先问用户，同意后才替换") func otherMail() async throws {
        try await fake.control("__reset")
        let session = try await fake.cloudflare()
        let api = fake.api(session)
        let account = try #require(try await api.accounts().first)
        let deployment = try await fake.deployer(api).deploy(account: account.id)
        let login = try await MailboxClient(url: deployment.url, session: nil, http: fake.http).login(cloudflare: session.accessToken())
        let mailbox = MailboxClient(url: deployment.url, session: login.session, http: fake.http)
        let zones = try await api.zones(account: account.id)
        let inspector = DomainInspector(api: api, services: fake.services, http: fake.http)

        let busy = try #require(zones.first { $0.name == "busy.example" })
        #expect(try await inspector.check(zone: busy, worker: deployment.worker).otherMail == ["aspmx.l.google.com"])
        #expect(try await !mailbox.addDomain(zone: busy.id, replaceMX: false, cloudflare: session.accessToken()).ok, "没同意之前不动原来的记录")
        #expect(try await inspector.check(zone: busy, worker: deployment.worker).otherMail == ["aspmx.l.google.com"])
        #expect(try await mailbox.addDomain(zone: busy.id, replaceMX: true, cloudflare: session.accessToken()).ok)
        #expect(try await !inspector.check(zone: busy, worker: deployment.worker).needsConfirmation)

        let taken = try #require(zones.first { $0.name == "taken.example" })
        #expect(try await inspector.check(zone: taken, worker: deployment.worker).currentCatchAll == "other-worker")
    }

    @Test("连接 Resend：授权一次就能发给任何人，邮箱里只留只能发信的密钥") func resend() async throws {
        try await fake.control("__reset")
        let ready = try await open()
        let connector = ResendConnector(services: fake.services, http: fake.http)
        let redirect = "com.cleantempmail.mailcabin:/oauth/resend"
        let client = try await connector.register(redirectURI: redirect)
        let resend = try await fake.authorize(connector.provider(clientID: client, redirectURI: redirect))
        let domain = ready.zone.name
        #expect(try await !connector.configure(domain: domain, mailbox: ready.mailbox, resend: resend, cloudflare: ready.session.accessToken()), "刚写好记录，Resend 还没验证")

        // 还在验证时就可以写信：邮箱服务保管着，能看到，也能取消
        let early = try await ready.mailbox.send(.init(from: "me@example-mail.com", to: ["early@gmail.com"], subject: "验证期间写的", text: "你好"), draft: "d0")
        #expect(early.waiting == true && early.id == nil)
        #expect(try await ready.mailbox.scheduled().map { [$0.mail.subject, "\($0.waiting)"] } == [["验证期间写的", "true"]])

        while try await !connector.check(domain: domain, mailbox: ready.mailbox, resend: resend) {}
        await resend.revoke()
        // 应用不用开着：定时任务自己发出去
        try await fake.control("__sql", text: "UPDATE scheduled SET send_at = 1")
        try await fake.control("__cron")
        #expect(try await ready.mailbox.scheduled().isEmpty)
        let sent = try await ready.mailbox.send(.init(from: "me@example-mail.com", to: ["friend@gmail.com"], subject: "第一封", text: "你好"), draft: "d1")
        #expect(sent.id != nil && sent.warning == nil)
        let state = try #require(try await fake.control("__state")["resend"] as? [String: Any])
        #expect((state["sent"] as? [[String: Any]])?.map { $0["to"] as? [String] } == [["early@gmail.com"], ["friend@gmail.com"]])
        #expect((state["keys"] as? [[String: Any]])?.map { $0["permission"] as? String } == ["sending_access"])
        // 再连一次：换新密钥，旧的删掉，不会越积越多
        let second = try await fake.authorize(connector.provider(clientID: client, redirectURI: redirect))
        #expect(try await connector.configure(domain: domain, mailbox: ready.mailbox, resend: second, cloudflare: ready.session.accessToken()), "已经验证过的域名马上可用")
        let after = try #require(try await fake.control("__state")["resend"] as? [String: Any])
        #expect((after["keys"] as? [Any])?.count == 1)
        _ = try await ready.mailbox.send(.init(from: "me@example-mail.com", to: ["b@gmail.com"], subject: "第二封", text: "你好"), draft: "d2")
    }

    @Test("用网址和管理员密码连接已有的邮箱；密码不对时说明原因") func existingMailbox() async throws {
        try await fake.control("__reset")
        let ready = try await open()
        let anonymous = MailboxClient(url: ready.deployment.url, session: nil, http: fake.http)
        await #expect { try await anonymous.login(password: "whatever-123") } throws: { $0.localizedDescription.contains("还没有设置管理员密码") }
        struct Password: Encodable { var next = "correct-horse-9" }
        let _: MailboxClient.Empty = try await ready.mailbox.call("PUT", "api/account/password", json: Password())
        await #expect { try await anonymous.login(password: "wrong-horse-9") } throws: { $0.localizedDescription.contains("密码不正确") }
        let session = try await anonymous.login(password: "correct-horse-9")
        try await fake.control("__deliver", ["subject": "老邮箱里的信"])
        #expect(try await MailboxClient(url: ready.deployment.url, session: session, http: fake.http).threads().threads.map(\.subject) == ["老邮箱里的信"])
    }

    @Test("自己域名的网址还没生效时自动改用备用网址；退出登录后会话立即失效") func fallbackAndLogout() async throws {
        try await fake.control("__reset")
        let ready = try await open()
        // 这个网址连不上（域名不存在）
        let account = MailboxAccount(
            deployment: ready.deployment, customURL: URL(string: "http://mail.not-live.invalid")!, domain: ready.zone.name, session: try #require(ready.mailbox.session)
        )
        try await fake.control("__deliver")
        #expect(try await account.withClient(fake.http) { try await $0.threads() }.threads.count == 1)
        try await account.withClient(fake.http) { try await $0.logout() }
        await #expect { try await ready.mailbox.threads() } throws: { ($0 as? MailboxError)?.needsLogin == true }
    }

    @Test("别人的 Cloudflare 授权不能登录这个邮箱；乱写的授权被拒绝") func strangers() async throws {
        try await fake.control("__reset")
        let ready = try await open()
        let anonymous = MailboxClient(url: ready.deployment.url, session: nil, http: fake.http)
        await #expect(throws: MailboxError.self) { try await anonymous.login(cloudflare: "not-a-token") }
        await #expect(throws: MailboxError.self) { try await MailboxClient(url: ready.deployment.url, session: String(repeating: "0", count: 64), http: fake.http).threads() }
    }

    @Test("推送：来信时通知登记过的手机，内容里没有发件人和主题；退订后不再通知") func push() async throws {
        try await fake.control("__reset")
        let ready = try await open()
        let token = Data((0..<32).map { UInt8($0) })
        let endpoint = try await PushRelay(base: fake.origin.appending(path: "relay"), http: fake.http).endpoint(for: token, environment: .sandbox)
        try await ready.mailbox.subscribePush(endpoint: endpoint)
        try await fake.control("__deliver", ["subject": "机密主题", "name": "机密发件人"])
        func pushes() async throws -> [[String: Any]] {
            // 推送在邮件入库之后异步发出
            for _ in 0..<20 {
                let list = try await fake.control("__state")["pushes"] as? [[String: Any]] ?? []
                if !list.isEmpty { return list }
                try await Task.sleep(for: .milliseconds(100))
            }
            return []
        }
        let first = try await pushes()
        #expect(first.map { $0["token"] as? String } == [token.map { String(format: "%02x", $0) }.joined()])
        #expect(!String(describing: first).contains("机密"))
        try await ready.mailbox.unsubscribePush(endpoint: endpoint)
        try await fake.control("__set", json: ["pushes": [Any]()])
        try await fake.control("__deliver")
        try await Task.sleep(for: .milliseconds(500))
        #expect((try await fake.control("__state")["pushes"] as? [Any])?.isEmpty == true)
    }

    @Test("写信：附件、草稿、撤销、定时发送；发出后原草稿删除，附件完整") func writing() async throws {
        try await fake.control("__reset")
        try await fake.control("__set", json: ["free": false]) // 付费账户：直接用 Cloudflare 发
        let ready = try await open()
        let box = ready.mailbox
        let file = Data((0..<5000).map { UInt8($0 % 251) })
        let attachment = try await box.upload(file, filename: "报价 单.pdf", type: "application/pdf")
        #expect(attachment.size == 5000)
        let mail = OutgoingMail(from: "me@example-mail.com", fromName: "我", to: ["friend@gmail.com"], subject: "报价", html: "<p>见附件</p>", text: "见附件", attachments: [attachment])
        try await box.save(mail, draft: "draft-a")
        #expect(try await box.drafts().map(\.mail) == [mail], "草稿原样存回来")

        // 撤销：倒计时内取消，信没有发出，草稿还在
        let held = try #require(try await box.send(mail, draft: "draft-a", hold: 5).held)
        #expect(try await box.scheduled().isEmpty, "倒计时里的不算定时发送")
        try await box.cancelScheduled(held)
        #expect(try await box.threads(.sent).threads.isEmpty)
        #expect(try await box.drafts().count == 1)

        // 真的发出
        let again = try #require(try await box.send(mail, draft: "draft-a", hold: 5).held)
        let sent = try await box.sendHeld(again)
        #expect(try await box.drafts().isEmpty)
        let detail = try await box.thread(try #require(sent.threadId))
        let message = try #require(detail.messages.first)
        #expect(message.isSent && message.to.map(\.address) == ["friend@gmail.com"] && message.files.map(\.filename) == ["报价 单.pdf"])
        #expect(try await box.attachment(message: message.id, index: 0) == file)
        #expect(try await box.html(message: message.id, images: .blocked).contains("见附件"))

        // 定时
        let later = try await box.send(OutgoingMail(from: "me@example-mail.com", to: ["a@b.co"], subject: "明天发", text: "x"), draft: "draft-b", at: Date().addingTimeInterval(86400))
        #expect(later.scheduled != nil)
        #expect(try await box.scheduled().map(\.mail.subject) == ["明天发"])
        try await box.cancelScheduled(try #require(later.scheduled))
        #expect(try await box.scheduled().isEmpty)
    }

    @Test("整理：归档、星标、标签、稍后提醒、删除和搜索") func organizing() async throws {
        try await fake.control("__reset")
        let box = try await open().mailbox
        for subject in ["发票 2026", "周末爬山", "Weekly report"] { try await fake.control("__deliver", ["subject": subject, "from": "a\(subject.count)@sender.test"]) }
        func find(_ subject: String, _ folder: MailFolder = .inbox) async throws -> MailThread? { try await box.threads(folder).threads.first { $0.subject == subject } }
        let invoice = try #require(try await find("发票 2026")).id
        let hike = try #require(try await find("周末爬山")).id

        try await box.act(.star, on: [invoice])
        #expect(try await find("发票 2026", .starred)?.starred == true)
        let label = MailLabel(name: "财务", color: "#12a150")
        try await box.save(label)
        try await box.act(.label, on: [invoice], label: label.id)
        #expect(try await box.threads(.label(label.id)).threads.map(\.id) == [invoice])
        #expect(try await box.labels() == [label])

        try await box.act(.archive, on: [invoice])
        #expect(try await find("发票 2026") == nil)
        #expect(try await find("发票 2026", .archive) != nil)
        try await box.act(.snooze, on: [hike], until: Date().addingTimeInterval(3600))
        #expect(try await find("周末爬山", .snoozed)?.snoozeUntil != nil)
        try await box.act(.unsnooze, on: [hike])
        try await box.act(.trash, on: [hike])
        #expect(try await box.threads(.trash).threads.map(\.id) == [hike])
        #expect(try await box.thread(hike, trash: true).messages.count == 1)

        #expect(try await box.threads(search: "发票").threads.map(\.id) == [invoice])
        #expect(try await box.threads(filter: .unread).threads.map(\.subject) == ["Weekly report"])
        let stats = try await box.stats()
        #expect(stats.unread == 1 && stats.labels.first?.n == 1)
        try await box.empty(spam: false)
        #expect(try await box.threads(.trash).threads.isEmpty)
    }

    @Test("收到的和回复的分开：各看各的，删一边不影响另一边，可以撤销") func sides() async throws {
        try await fake.control("__reset")
        try await fake.control("__set", json: ["free": false])
        let box = try await open().mailbox
        try await fake.control("__deliver", ["from": "jack@friend.test", "name": "Jack", "subject": "你好", "text": "在吗"])
        let first = try #require(try await box.threads().threads.first)
        #expect(!first.isMixed)
        let original = try #require(try await box.thread(first.id).messages.first)
        var reply = ReplyBuilder.build(original, mode: .reply, quoteBody: "").mail
        (reply.html, reply.text) = ("<p>哈哈</p>", "哈哈")
        _ = try await box.send(reply, draft: "side-1")

        let row = try #require(try await box.threads().threads.first)
        #expect(row.isMixed && row.lastFolder == "sent", "服务端给的是整个会话的最新一封")
        let detail = try await box.thread(first.id)
        #expect(detail.messages(for: .received).map(\.snippet) == ["在吗"] && detail.messages(for: .sent).count == 1)
        #expect(detail.answers(to: original).map(\.isSent) == [true] && detail.opening.isEmpty)
        let sides = ThreadSides(detail, version: row.version)
        #expect(sides.isAnswered)
        let inbox = row.showing(.received, sides)
        #expect(inbox.snippet == "在吗" && inbox.count == 1 && inbox.senderAddress == "jack@friend.test" && inbox.date == original.date)
        #expect(row.showing(.received, nil).snippet == "", "没算好之前不显示自己写的话")
        #expect(row.showing(.sent, sides).snippet.hasPrefix("哈哈") && row.showing(.sent, sides).title(sentView: true) == "Jack", "收件人显示来信上的名字")

        // 收件箱里删掉，「已发送」还在；撤销后回来
        let removed = try await box.trash(thread: first.id, side: .received)
        #expect(removed == [original.id])
        #expect(try await box.threads().threads.isEmpty)
        #expect(try await box.threads(.sent).threads.count == 1)
        #expect(try await box.thread(first.id).messages.map(\.isSent) == [true])
        try await box.restore(messages: removed)
        #expect(try await box.threads().threads.count == 1)
        // 反过来也一样
        _ = try await box.trash(thread: first.id, side: .sent)
        #expect(try await box.threads(.sent).threads.isEmpty)
        #expect(try await box.threads().threads.first?.snippet == "在吗")
    }

    @Test("收信规则：保存后原样读回；新来信自动打标签、归档；关掉后不再处理") func rules() async throws {
        try await fake.control("__reset")
        let box = try await open().mailbox
        let label = MailLabel(name: "开发", color: "#2f7bff")
        try await box.save(label)
        var rule = MailRule(name: "GitHub", conditions: [.init(.from, .ends, "@github.test"), .init(.subject, .excludes, "安全")])
        rule.labels = [label.id]
        rule.flags = [.archive, .read]
        try await box.save(rule)
        #expect(try await box.rules() == [rule])

        try await fake.control("__deliver", ["from": "bot@github.test", "subject": "Run failed"])
        try await fake.control("__deliver", ["from": "bot@github.test", "subject": "安全提醒"])
        let archived = try #require(try await box.threads(.archive).threads.first)
        #expect(archived.subject == "Run failed" && archived.labels == [label.id] && !archived.isUnread)
        #expect(try await box.threads().threads.map(\.subject) == ["安全提醒"], "排除条件生效，照常进收件箱")
        #expect(try await box.rules().first?.hits == 1)

        rule.enabled = false
        try await box.save(rule)
        try await fake.control("__deliver", ["from": "bot@github.test", "subject": "Run fixed"])
        #expect(try await box.threads().threads.contains { $0.subject == "Run fixed" })
        try await box.deleteRule(rule.id)
        #expect(try await box.rules().isEmpty)
    }

    @Test("屏蔽：单个地址和整个域名都进垃圾邮件；解除后恢复正常") func blocking() async throws {
        try await fake.control("__reset")
        let box = try await open().mailbox
        try await box.block("ads+news@shop.test")
        try await box.block("@spam.test")
        #expect(Set(try await box.blocked().map(\.pattern)) == ["ads+news@shop.test", "@spam.test"])
        try await box.unblock("ads+news@shop.test")
        try await box.block("ads@shop.test")
        for (from, subject) in [("ads@shop.test", "促销"), ("any@spam.test", "中奖"), ("service@shop.test", "订单")] { try await fake.control("__deliver", ["from": from, "subject": subject]) }
        #expect(Set(try await box.threads(.spam).threads.map(\.subject)) == ["促销", "中奖"])
        #expect(try await box.threads().threads.map(\.subject) == ["订单"])

        try await box.block("@spam.test", action: .reject)
        #expect(try await box.blocked().first { $0.pattern == "@spam.test" }?.action == .reject)
        try await box.unblock("@spam.test")
        try await box.unblock("ads@shop.test")
        #expect(try await box.blocked().isEmpty)
        try await fake.control("__deliver", ["from": "any@spam.test", "subject": "解除后"])
        #expect(try await box.threads().threads.contains { $0.subject == "解除后" })
    }

    @Test("管理域名：列出、检查、修复、再加一个、移除后恢复原来的收信设置") func manageDomains() async throws {
        try await fake.control("__reset")
        let ready = try await open()
        let token = try await ready.session.accessToken()
        // 没带手机里的授权时说明原因，不会当成登录失效
        await #expect { try await ready.mailbox.zones() } throws: { ($0 as? MailboxError)?.code == "reauth" && ($0 as? MailboxError)?.needsLogin == false }
        let mailbox = ready.mailbox.authorizing(cloudflare: token)
        #expect(try await mailbox.zones().filter(\.configured).map(\.name) == ["example-mail.com"])

        let before = try await mailbox.health(domain: "example-mail.com")
        #expect(before.first { $0.key == "catchall" }?.ok == true)
        #expect(before.contains { $0.key == "dmarc" && !$0.ok && $0.fixable == true })
        #expect(try await mailbox.fix(domain: "example-mail.com").first { $0.key == "dmarc" }?.ok == true)

        // 正在用别的邮箱服务：先说明，同意后才替换
        let busy = try await mailbox.addDomain(zone: "z2", replaceMX: false)
        #expect(!busy.ok && busy.conflict?.mx.map(\.content) == ["aspmx.l.google.com"])
        #expect(try await mailbox.addDomain(zone: "z2", replaceMX: true).ok)
        func busyMX() async throws -> [String] {
            let zone = (try await fake.control("__state")["zones"] as? [[String: Any]])?.first { $0["name"] as? String == "busy.example" }
            return (zone?["dns"] as? [[String: Any]] ?? []).filter { $0["type"] as? String == "MX" }.compactMap { $0["content"] as? String }
        }
        #expect(try await busyMX().allSatisfy { $0.hasSuffix("mx.cloudflare.net") })
        try await mailbox.removeDomain("busy.example", releaseResend: false)
        #expect(try await busyMX() == ["aspmx.l.google.com"], "移除后放回原来的邮箱服务")
        #expect(try await mailbox.addDomain(zone: "z2", replaceMX: true).ok, "之后还能再加回来")
        // 原来的「所有地址」交给另一个程序：也要先问，移除后还回去
        #expect(try await mailbox.addDomain(zone: "z3", replaceMX: false).conflict?.destinations == ["other-worker"])
        #expect(try await mailbox.addDomain(zone: "z3", replaceMX: true).ok)
        #expect(try await mailbox.domains().count == 3)
        try await mailbox.removeDomain("taken.example", releaseResend: false)
        #expect(try await mailbox.domains().map(\.name).sorted() == ["busy.example", "example-mail.com"])
        let zones = try #require(try await fake.control("__state")["zones"] as? [[String: Any]])
        let rule = zones.first { $0["name"] as? String == "taken.example" }?["catchAll"] as? [String: Any]
        #expect((rule?["actions"] as? [[String: Any]])?.first?["value"] as? [String] == ["other-worker"])
    }

    @Test("地址备注、停用；模板；成员和邀请；防垃圾设置；存储、导出和系统状态") func manageMailbox() async throws {
        try await fake.control("__reset")
        let ready = try await open()
        let mailbox = ready.mailbox
        try await fake.control("__deliver", ["to": "shop@example-mail.com", "subject": "订单"])
        var address = try #require(try await mailbox.addresses().first { $0.address == "shop@example-mail.com" })
        #expect(address.total == 1 && !address.blocked)
        (address.note, address.color, address.muted, address.blocked) = ("网店", "#2f6bff", true, true)
        try await mailbox.save(address, admin: true)
        let saved = try #require(try await mailbox.addresses().first { $0.id == address.id })
        #expect(saved.note == "网店" && saved.color == "#2f6bff" && saved.muted && saved.blocked)
        address.note = nil
        address.blocked = false
        try await mailbox.save(address, admin: true)
        #expect(try await mailbox.addresses().first { $0.id == address.id }?.note == nil, "备注可以清空")

        var template = MailTemplate(name: "收到", subject: "回复", html: "<p>已收到</p>")
        try await mailbox.save(template)
        template.name = "收到了"
        try await mailbox.save(template)
        #expect(try await mailbox.templates() == [template])
        try await mailbox.deleteTemplate(template.id)
        #expect(try await mailbox.templates().isEmpty)

        var member = MailMember(email: "li@partner.test", name: "小李", scope: .init(addresses: ["shop@example-mail.com"]))
        try await mailbox.save(member)
        member.disabled = true
        try await mailbox.save(member)
        let members = try await mailbox.members()
        #expect(members.count == 1 && members[0].disabled && members[0].scope == member.scope)
        await #expect(throws: MailboxError.self) { try await mailbox.save(MailMember(email: "li2@partner.test")) }
        try await mailbox.deleteMember(member.id)

        try await mailbox.change(.spamScore("5"))
        try await mailbox.change(.trust("news@digest.test"))
        try await mailbox.change(.aiSpam(true))
        var settings = try await mailbox.settings()
        #expect(settings.spamScore == "5" && settings.trustedSenders == ["news@digest.test"] && settings.aiSpam == true)
        try await mailbox.change(.untrust("news@digest.test"))
        try await mailbox.change(.spamScore(nil))
        settings = try await mailbox.settings()
        #expect(settings.spamScore == "" && settings.trustedSenders.isEmpty)

        let storage = try await mailbox.storage()
        #expect(storage.mode == "lite" && storage.domains.first?.n == 1 && storage.lite != nil)
        #expect(try await mailbox.exportSummary().total == 1)
        #expect(String(decoding: try await mailbox.exportPage(0), as: UTF8.self).hasPrefix("From "))
        let status = try await mailbox.systemStatus()
        #expect(!status.version.version.isEmpty && status.limits.d1RowsRead == 5_000_000)
        try await mailbox.clearEvents()
        let security = try await mailbox.security()
        #expect(!security.hasPassword && !security.cfToken)
        try await mailbox.setPassword(current: "", next: "a-long-password")
        #expect(try await mailbox.security().hasPassword)
    }

    @Test("扫网页版登录页的二维码：手机确认后网页才能登录") func webLogin() async throws {
        try await fake.control("__reset")
        let ready = try await open()
        #expect(try await ready.mailbox.me().hasWebLogin)
        let secret = String(repeating: "7e", count: 32)
        let hash = SHA256.hash(data: Data(secret.utf8)).map { String(format: "%02x", $0) }.joined()
        let code = try #require(WebLoginCode("mailcabin://web?u=\(ready.deployment.url.absoluteString)&c=\(hash)"))
        #expect(code.server.host() == ready.deployment.url.host())
        func page() async throws -> String {
            var request = URLRequest(url: ready.deployment.url.appending(path: "auth/web-login"))
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = Data(#"{"secret":"\#(secret)"}"#.utf8)
            return String(decoding: try await fake.http.send(request).0, as: UTF8.self)
        }
        #expect(try await page().contains("false"))
        try await ready.mailbox.confirmWebLogin(code.code)
        #expect(try await page().contains("true"))
        #expect(try await ready.mailbox.devices().count == 2)
    }

    @Test("扫码登录另一台手机；设备列表里移除后立即退出；粘贴成员的登录链接") func devices() async throws {
        try await fake.control("__reset")
        let ready = try await open()
        #expect(try await ready.mailbox.me().hasDevices)
        let text = try await ready.mailbox.newPairing().url
        let pairing = try #require(PairingCode(text))
        #expect(pairing.server.host() == ready.deployment.url.host() && pairing.server.port == ready.deployment.url.port)
        let anonymous = MailboxClient(url: pairing.server, session: nil, http: fake.http)
        let login = try await anonymous.login(pairing: pairing.code)
        #expect(login.email == "owner@example-mail.com")
        await #expect(throws: MailboxError.self, "二维码只能用一次") { try await anonymous.login(pairing: pairing.code) }

        let second = MailboxClient(url: ready.deployment.url, session: login.session, http: fake.http)
        let list = try await second.devices()
        #expect(list.count == 2 && list.count(where: \.current) == 1)
        try await second.removeDevice(try #require(list.first { !$0.current }).id)
        await #expect { try await ready.mailbox.threads() } throws: { ($0 as? MailboxError)?.needsLogin == true }

        // 成员：把登录邮件里的链接粘贴进来
        let member = MailMember(email: "li@partner.test", scope: .init(all: true))
        try await second.save(member)
        let token = String(repeating: "ab", count: 32)
        let hash = SHA256.hash(data: Data(token.utf8)).map { String(format: "%02x", $0) }.joined()
        try await fake.control("__sql", text: "INSERT INTO login_tokens (hash, member_id, expires_at) VALUES ('\(hash)', '\(member.id)', 9999999999)")
        let link = try #require(MailboxClient.loginLink(from: "点击登录：\(ready.deployment.url)/auth/magic/\(token) 谢谢"))
        let session = try await MailboxClient(url: link.server, session: nil, http: fake.http).login(link: link.token)
        let me = try await MailboxClient(url: link.server, session: session, http: fake.http).me()
        #expect(!me.isAdmin && me.email == "li@partner.test")
        await #expect(throws: MailboxError.self, "链接只能用一次") { try await MailboxClient(url: link.server, session: nil, http: fake.http).login(link: link.token) }

        #expect(await MailboxClient.discover(ready.deployment.url.absoluteString, http: fake.http)?.port == ready.deployment.url.port)
        #expect(await MailboxClient.discover("127.0.0.1:1", http: fake.http) == nil)
    }

    @Test("从 Cloudflare 移除：应用建的全部删掉，域名恢复，中断后可以接着删", arguments: [false, true]) func removal(r2: Bool) async throws {
        try await fake.control("__reset")
        try await fake.control("__set", json: ["r2": r2])
        let ready = try await open(zone: "taken.example", replaceMX: true)
        let api = fake.api(ready.session)
        _ = await DomainInspector(api: api, services: fake.services, http: fake.http).attachAddress(zone: ready.zone, deployment: ready.deployment)
        try await fake.control("__deliver", ["to": "a@taken.example"])
        let mailbox = ready.mailbox.authorizing(cloudflare: try await ready.session.accessToken())
        let deployer = try fake.deployer(api)
        // 删到一半断掉（接口连续失败）
        try await fake.control("__set", json: ["fail": ["DELETE /accounts/\(ready.deployment.accountID)/workers/scripts": 3]])
        await #expect(throws: CloudflareError.self) { try await deployer.remove(ready.deployment, mailbox: mailbox) }
        try await deployer.remove(ready.deployment, mailbox: mailbox)
        let state = try await fake.control("__state")
        #expect((state["d1"] as? [Any])?.isEmpty == true && (state["kv"] as? [Any])?.isEmpty == true && (state["buckets"] as? [Any])?.isEmpty == true)
        #expect((state["scripts"] as? [String: Any])?.isEmpty == true && (state["domains"] as? [Any])?.isEmpty == true)
        #expect((state["denied"] as? [String] ?? []) == [])
        let zone = (state["zones"] as? [[String: Any]])?.first { $0["name"] as? String == "taken.example" }
        #expect((((zone?["catchAll"] as? [String: Any])?["actions"] as? [[String: Any]])?.first?["value"] as? [String]) == ["other-worker"], "恢复原来的收信方式")
        // 已经删完再点一次也不报错
        try await deployer.remove(ready.deployment, mailbox: mailbox)
    }

    @Test("名字和签名、联系人；正文图片接口只能取图片") func directory() async throws {
        try await fake.control("__reset")
        let box = try await open().mailbox
        try await box.save(MailIdentity(address: "*", name: "小罗", signature: "<p>祝好</p>"))
        try await box.save(MailIdentity(address: "@example-mail.com", name: "Example"))
        let all = try await box.identities()
        #expect(MailIdentity.resolve("hi@example-mail.com", in: all).name == "Example")
        #expect(MailIdentity.resolve("hi@example-mail.com", in: all).signature == "<p>祝好</p>")
        try await fake.control("__deliver", ["from": "ming@friend.test", "name": "小明"])
        #expect(try await box.contacts(matching: "ming") == [MailAddress(name: "小明", address: "ming@friend.test")])
        await #expect(throws: URLError.self) { try await box.embedded(path: "/api/settings", query: nil) }
        await #expect(throws: URLError.self) { try await box.embedded(path: "/auth/logout", query: nil) }
    }

    final class Stages: @unchecked Sendable {
        private let lock = NSLock()
        private var items: [DeployStage] = []
        func add(_ s: DeployStage) { lock.withLock { items.append(s) } }
        var all: [DeployStage] { lock.withLock { items } }
    }
}
