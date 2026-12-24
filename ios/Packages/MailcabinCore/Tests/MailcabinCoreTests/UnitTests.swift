import Foundation
import Testing
@testable import MailcabinCore

/// 按顺序返回准备好的结果，并记下收到的请求
final class StubTransport: HTTPTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var replies: [(Int, String)]
    private(set) var requests: [URLRequest] = []
    let delay: Duration

    init(_ replies: [(Int, String)], delay: Duration = .zero) {
        self.replies = replies
        self.delay = delay
    }

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        try await Task.sleep(for: delay)
        let (status, body) = lock.withLock {
            requests.append(request)
            return replies.isEmpty ? (500, "{}") : replies.removeFirst()
        }
        return (Data(body.utf8), HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!)
    }
}

private func provider() -> OAuthProvider {
    OAuthProvider(
        name: "测试", authorize: URL(string: "https://auth.test/authorize")!, token: URL(string: "https://auth.test/token")!, revoke: URL(string: "https://auth.test/revoke")!,
        clientID: "client", redirectURI: "com.example.app:/oauth/x", scopes: ["zone.read", "offline_access"]
    )
}

@Suite("授权") struct OAuthTests {
    @Test("PKCE 按标准示例计算") func pkce() {
        // RFC 7636 附录 B
        #expect(OAuthClient.challenge(for: "dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk") == "E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM")
    }

    @Test("授权网址不带密钥，每次的 state 和校验码都不同") func url() throws {
        let client = OAuthClient(provider: provider(), http: StubTransport([]))
        let (a, b) = (client.newRequest(), client.newRequest())
        let items = try #require(URLComponents(url: a.url, resolvingAgainstBaseURL: false)?.queryItems)
        #expect(items.contains(.init(name: "code_challenge_method", value: "S256")))
        #expect(items.contains(.init(name: "scope", value: "zone.read offline_access")))
        #expect(!items.contains { $0.name.contains("secret") || $0.value == a.verifier })
        #expect(a.state != b.state && a.verifier != b.verifier)
        #expect(provider().callbackScheme == "com.example.app")
    }

    @Test("state 对不上的回调一律拒绝，不会拿它的授权码去换") func state() async {
        let http = StubTransport([])
        let client = OAuthClient(provider: provider(), http: http)
        await #expect(throws: OAuthError.invalidCallback) {
            try await client.finish(client.newRequest(), callback: URL(string: "com.example.app:/oauth/x?code=abc&state=other")!)
        }
        #expect(http.requests.isEmpty)
    }

    @Test("用户点取消") func cancelled() async {
        let client = OAuthClient(provider: provider(), http: StubTransport([]))
        let request = client.newRequest()
        await #expect(throws: OAuthError.cancelled) {
            try await client.finish(request, callback: URL(string: "com.example.app:/oauth/x?error=access_denied&state=\(request.state)")!)
        }
    }

    @Test("同时有多个请求时只换新一次，并立刻保存") func singleRefresh() async throws {
        let http = StubTransport([(200, #"{"access_token":"new","refresh_token":"r2","expires_in":3600}"#)], delay: .milliseconds(50))
        let saved = Saved()
        let old = OAuthTokens(accessToken: "old", refreshToken: "r1", expiresAt: .distantPast)
        let session = OAuthSession(client: OAuthClient(provider: provider(), http: http), tokens: old) { saved.append($0) }
        let results = try await withThrowingTaskGroup(of: String.self) { group in
            for _ in 0..<8 { group.addTask { try await session.accessToken() } }
            return try await group.reduce(into: [String]()) { $0.append($1) }
        }
        #expect(results == Array(repeating: "new", count: 8))
        #expect(http.requests.count == 1)
        #expect(saved.all.map(\.refreshToken) == ["r2"])
    }

    final class Saved: @unchecked Sendable {
        private let lock = NSLock()
        private var items: [OAuthTokens] = []
        func append(_ t: OAuthTokens) { lock.withLock { items.append(t) } }
        var all: [OAuthTokens] { lock.withLock { items } }
    }
}

@Suite("Cloudflare 接口") struct APITests {
    private func api(_ http: StubTransport) -> CloudflareAPI { CloudflareAPI(base: URL(string: "https://api.test/v4")!, http: http) { "t" } }

    @Test("临时故障会自动重试") func retry() async throws {
        let http = StubTransport([(503, "oops"), (200, #"{"success":true,"result":[{"id":"1","name":"a"}]}"#)])
        #expect(try await api(http).accounts().map(\.id) == ["1"])
        #expect(http.requests.count == 2)
    }

    @Test("自动翻页") func pages() async throws {
        let http = StubTransport([
            (200, #"{"success":true,"result":[{"id":"1","name":"a"}],"result_info":{"total_pages":2}}"#),
            (200, #"{"success":true,"result":[{"id":"2","name":"b"}],"result_info":{"total_pages":2}}"#),
        ])
        #expect(try await api(http).accounts().map(\.id) == ["1", "2"])
    }

    @Test("权限不足时给出看得懂的说明；没开通 R2 不算权限问题") func errors() async {
        await #expect { try await api(StubTransport([(403, #"{"success":false,"errors":[{"code":10000,"message":"Authentication error"}]}"#)])).accounts() } throws: {
            ($0 as? CloudflareError)?.isPermission == true && $0.localizedDescription.contains("重新授权")
        }
        #expect(!CloudflareError(status: 403, items: [.init(code: 10042, message: "enable R2")]).isPermission)
    }
}

@Suite("通知文字") struct NotificationTests {
    private func mail(_ subject: String?, at: Double, name: String? = "小明") -> NewMail {
        NewMail(id: "\(at)", from_name: name, from_addr: "a@b.c", subject: subject, mailbox: "me@x.com", thread_id: "t", created_at: at)
    }

    @Test("每封信各提一次；离线攒下的说明还有几封") func choose() {
        let all = [mail("旧", at: 1), mail("新", at: 3), mail("中", at: 2)]
        #expect(NewMailNotice.choose(from: [], shown: []) == nil)
        let first = NewMailNotice.choose(from: all, shown: [])
        #expect(first?.mail.subject == "新" && first?.others == 2)
        let second = NewMailNotice.choose(from: all, shown: ["3.0"])
        #expect(second?.mail.subject == "中" && second?.others == 1)
        let repeated = NewMailNotice.choose(from: all, shown: ["1.0", "2.0", "3.0"])
        #expect(repeated?.mail.subject == "新" && repeated?.others == 0)
    }

    @Test("文字：有正文时主题在第二行；没有正文、没有主题、没有名字也能看懂") func text() {
        let full = NewMailNotice(mail("你的验证码", at: 1), others: 0, text: "你的验证码\n\n验证码是  482913\n> 引用的旧内容\nhttps://example.com/\(String(repeating: "x", count: 60))")
        #expect(full.title == "小明" && full.subtitle == "你的验证码" && full.body == "验证码是 482913")
        let bare = NewMailNotice(mail("", at: 1, name: nil), others: 1, text: nil)
        #expect(bare.title == "a@b.c" && bare.subtitle == "" && bare.body == "（没有主题）\n还有 1 封新邮件")
        #expect(NewMailNotice(mail("长信", at: 1), others: 0, text: String(repeating: "字", count: 500)).body.count == 181)
    }
}

@Test("用户填的网址：只写域名、粘贴整串都行；不安全或不像网址的不收", arguments: [
    ("mail.example.com", "https://mail.example.com"),
    ("  https://Web.Example.com/#/inbox  ", "https://web.example.com"),
    ("http://mail.example.com", "https://mail.example.com"),
    ("https://user:pw@mail.example.com/x?y=1", "https://mail.example.com"),
    ("example", nil), ("", nil), ("ftp://mail.example.com", nil),
] as [(String, String?)]) func address(input: String, expected: String?) {
    #expect(MailboxClient.address(from: input)?.absoluteString == expected)
}

@Test("识别 Cloudflare 的收信记录，不会被相似的域名骗过") func cloudflareMX() {
    #expect(DomainInspector.isCloudflareMX("route1.mx.cloudflare.net."))
    #expect(DomainInspector.isCloudflareMX("ROUTE3.MX.CLOUDFLARE.NET"))
    #expect(!DomainInspector.isCloudflareMX("mx.cloudflare.net.evil.com"))
    #expect(!DomainInspector.isCloudflareMX("fakemx.cloudflare.net"))
}

private func message(_ json: String) throws -> MailMessage { try JSONDecoder().decode(MailMessage.self, from: Data(json.utf8)) }

@Suite("回复和转发") struct ReplyTests {
    private let base = #"{"id":"m1","thread_id":"t1","folder":"inbox","mailbox":"me@x.com","from_addr":"ming@y.com","from_name":"小明 <VIP>","to_addrs":"[{\"name\":\"\",\"address\":\"me@x.com\"},{\"name\":\"Li\",\"address\":\"li@z.com\"}]","cc_addrs":"[{\"address\":\"boss@z.com\"}]","subject":"周末一起爬山吗","text":"周六早上八点南门见","created_at":1798000000,"attachments":[{"index":0,"filename":"a.pdf","mimeType":"application/pdf","size":10},{"index":1,"filename":"logo.png","mimeType":"image/png","size":5,"inline":true}]}"#

    @Test("回复只发给来信人；全部回复带上其他人，不包括自己") func recipients() throws {
        let m = try message(base)
        let reply = ReplyBuilder.build(m, mode: .reply, quoteBody: "<p>原文</p>")
        #expect(reply.mail.to == ["ming@y.com"] && reply.mail.cc.isEmpty && reply.mail.subject == "Re: 周末一起爬山吗" && reply.mail.replyToId == "m1" && reply.mail.from == "me@x.com")
        #expect(ReplyBuilder.build(m, mode: .replyAll, quoteBody: "").mail.cc == ["li@z.com", "boss@z.com"])
    }

    @Test("引用跟随原文语言，名字里的尖括号要转义") func quote() throws {
        let quote = ReplyBuilder.build(try message(base), mode: .reply, quoteBody: "<p>原文</p>", timeZone: TimeZone(identifier: "UTC")!).quote
        #expect(quote.contains("写道：") && quote.contains("小明 &lt;VIP&gt;") && quote.contains("<blockquote><p>原文</p></blockquote>"))
        #expect(!ReplyBuilder.quotesInChinese("Hello there, see you soon"))
        #expect(!ReplyBuilder.quotesInChinese("今日はいい天気ですね。会議資料"))
    }

    @Test("转发带上附件，正文里的图片不算；已经有 Re: 的不重复加") func forward() throws {
        let m = try message(base)
        let forward = ReplyBuilder.build(m, mode: .forward, quoteBody: "")
        #expect(forward.mail.to.isEmpty && forward.mail.replyToId == nil && forward.mail.subject == "Fwd: 周末一起爬山吗")
        #expect(forward.mail.attachments == [OutgoingAttachment(messageId: "m1", index: 0, filename: "a.pdf", size: 10, type: "application/pdf")])
        #expect(ReplyBuilder.build(try message(base.replacingOccurrences(of: "周末一起爬山吗", with: "RE：周末")), mode: .reply, quoteBody: "").mail.subject == "RE：周末")
    }

    @Test("回复自己发出的邮件：发给原来的收件人；对方指定了回复地址就用它") func special() throws {
        #expect(ReplyBuilder.build(try message(base.replacingOccurrences(of: "\"inbox\"", with: "\"sent\"")), mode: .reply, quoteBody: "").mail.to == ["me@x.com", "li@z.com"])
        #expect(ReplyBuilder.build(try message(base.replacingOccurrences(of: "\"thread_id\"", with: "\"reply_to\":\"support@y.com\",\"thread_id\"")), mode: .reply, quoteBody: "").mail.to == ["support@y.com"])
    }
}

@Suite("数据和缓存") struct DataTests {
    @Test("缺字段、类型不同的旧数据也能打开；存进缓存再取出来不变") func lenient() async throws {
        let json = #"{"threads":[{"thread_id":"t1","any_star":1,"unread":2,"spam":false,"to_addrs":"[\"a@b.c\"]","participants":[{"name":"我","address":"me@x.com","me":true},{"name":"小明","address":"ming@y.com"}],"created_at":1798000000.5},{"thread_id":"t2"}],"next":null}"#
        let page = try JSONDecoder().decode(MailboxClient.ThreadPage.self, from: Data(json.utf8))
        #expect(page.threads.count == 2 && page.threads[0].starred && page.threads[0].isUnread && page.threads[0].title(sentView: false) == "小明" && page.threads[0].title(sentView: true) == "a@b.c")
        #expect(page.threads[0].face.address == "ming@y.com")
        let cache = MailCache(directory: URL.temporaryDirectory.appending(path: UUID().uuidString), limit: 3)
        await cache.save(page, .list, "inbox")
        #expect(await cache.load(.list, "inbox", as: MailboxClient.ThreadPage.self)?.threads == page.threads)
        #expect(await cache.load(.thread, "inbox", as: MailboxClient.ThreadPage.self) == nil)
        for i in 0..<6 { await cache.save(data: Data([1]), .html, "\(i)") }
        await cache.prune()
        #expect(await cache.size() == 3, "只留最近的 3 个")
        await cache.clear()
        #expect(await cache.size() == 0)
    }

    @Test("地址解析", arguments: [
        ("小明 <Ming@Y.com>", "小明", "ming@y.com", true), ("\"Li, Lei\" <li@z.com>", "Li, Lei", "li@z.com", true), (" a@b.co, ", "", "a@b.co", true), ("not-an-address", "", "not-an-address", false),
    ]) func addresses(raw: String, name: String, address: String, valid: Bool) throws {
        let a = try #require(MailAddress(parsing: raw))
        #expect(a.name == name && a.address == address && a.isValid == valid)
    }

    @Test("常用时间：晚上不再提供「今天晚些时候」，下周一不会是今天") func presets() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        let monday = try #require(calendar.date(from: DateComponents(year: 2026, month: 12, day: 21, hour: 10)))
        let morning = TimePreset.all(.snooze, now: monday, calendar: calendar)
        #expect(morning.map(\.name) == [.inOneHour, .laterToday, .tomorrowMorning, .tomorrowAfternoon, .nextMonday])
        #expect(calendar.component(.day, from: morning.last!.date) == 28)
        #expect(!TimePreset.all(.snooze, now: monday.addingTimeInterval(9 * 3600), calendar: calendar).contains { $0.name == .laterToday })
        #expect(!TimePreset.all(.send, now: monday, calendar: calendar).contains { $0.name == .laterToday })
    }
}

@Suite("规则和屏蔽") struct RuleTests {
    @Test("用户填的屏蔽对象", arguments: [
        ("GitHub.com", "@github.com"), (" @github.com ", "@github.com"), ("A.b+c@GitHub.com", "a.b+c@github.com"), ("小明 <ming@y.com>", "ming@y.com"),
        ("mail.a-b.co.uk", "@mail.a-b.co.uk"), ("github", nil), ("a@b", nil), ("@", nil), ("", nil), ("a b@c.com", nil), ("a@@b.com", nil),
    ] as [(String, String?)]) func pattern(text: String, want: String?) { #expect(BlockedSender.pattern(from: text) == want) }

    @Test("域名屏蔽只管这个域名本身；公共邮箱不提供整域屏蔽") func covers() {
        let domain = BlockedSender(pattern: "@spam.com")
        #expect(domain.covers("a@SPAM.com") && !domain.covers("a@notspam.com") && !domain.covers("a@mail.spam.com"))
        #expect(BlockedSender(pattern: "a@b.com").covers("A@b.com") && !BlockedSender(pattern: "a@b.com").covers("c@b.com"))
        #expect(BlockedSender.isShared(domain: "Gmail.com") && !BlockedSender.isShared(domain: "shop.com"))
    }

    @Test("服务端多出来的条件类型不会让列表打不开，保存时原样带回；没填的条件去掉") func rule() throws {
        let json = #"[{"id":"r1","name":"旧规则","enabled":0,"match_all":1,"conditions":[{"field":"size","op":"over","value":"10"},{"field":"has_attachment","value":"true"}],"actions":{"star":true,"labels":["l1"],"forward":"a@b.co"},"sort":3,"hits":7}]"#
        let rule = try #require(try JSONDecoder().decode([MailRule].self, from: Data(json.utf8)).first)
        #expect(!rule.enabled && rule.matchAll && rule.flags == [.star] && rule.labels == ["l1"] && rule.forward == "a@b.co" && rule.hits == 7 && rule.hasAction)
        let sent = try #require(try JSONSerialization.jsonObject(with: JSONEncoder().encode(rule)) as? [String: Any])
        #expect(sent["enabled"] as? Bool == false && sent["sort"] as? Int == 3)
        #expect((sent["conditions"] as? [[String: String]])?.first == ["field": "size", "op": "over", "value": "10"])
        var draft = MailRule(conditions: [.init(.from, .contains, " x "), .init(.subject), .init(.attachment)])
        #expect(!draft.hasAction && draft.cleaned.conditions.map(\.value) == ["x", ""])
        draft.forward = " Me@B.co "
        #expect(draft.cleaned.forward == "me@b.co" && draft.hasAction)
    }
}

@Test("列表摘要去掉引用原文；整段都是引用时保留", arguments: [
    ("好的 On Wed, Dec 23, 2026 at 5:01 PM, Jack <a@b.c> wrote: 在吗", "好的"), ("可以，我开车。 在 2026年12月22日 10:00，王小明 <ming@friend.test> 写道： > 八点", "可以，我开车。"),
    ("收到 ------------------ 原始邮件 ------------------ 发件人", "收到"), ("On Monday we ship", "On Monday we ship"), ("On Wed, Dec 23, 2026 at 5:01 PM, Jack wrote: hi", "On Wed, Dec 23, 2026 at 5:01 PM, Jack wrote: hi"),
]) func snippet(raw: String, want: String) throws {
    let json = try JSONSerialization.data(withJSONObject: ["thread_id": "t", "snippet": raw])
    #expect(try JSONDecoder().decode(MailThread.self, from: json).plainSnippet == want)
}

@Suite("演示邮箱") struct DemoTests {
    let http = DemoTransport(chinese: true)
    var mailbox: MailboxClient { MailboxClient(url: DemoTransport.url, session: "demo", http: http) }

    @Test("每个页面用到的接口都有内容") func screens() async throws {
        #expect(try await mailbox.threads().threads.count >= 4)
        #expect(try await mailbox.stats().unread > 0)
        for folder in [MailFolder.sent, .archive, .spam, .starred, .label("label-work"), .address("hello@example.com")] { #expect(try await !mailbox.threads(folder).threads.isEmpty, "\(folder)") }
        #expect(try await mailbox.threads(search: "报价").threads.map(\.id) == ["quote"])
        #expect(try await [mailbox.labels().count, mailbox.rules().count, mailbox.templates().count, mailbox.members().count] == [2, 1, 1, 1])
        #expect(try await [mailbox.addresses().count, mailbox.domains().count, mailbox.identities().count, mailbox.blocked().count, mailbox.drafts().count, mailbox.scheduled().count] == [6, 1, 1, 0, 0, 0])
        #expect(try await mailbox.me().hasDevices)
        #expect(try await [mailbox.devices().count, mailbox.zones().count, mailbox.health(domain: "example.com").count] == [1, 1, 3])
        _ = try await (mailbox.settings(), mailbox.storage(), mailbox.systemStatus(), mailbox.systemAlerts(), mailbox.security(), mailbox.suppressions(), mailbox.exportPage(0), mailbox.poll(since: .now))
    }

    @Test("看信、回信、删信和撤销都能走通，邮件不会真的发出") func flow() async throws {
        let thread = try await mailbox.thread("quote")
        let last = try #require(thread.messages.last)
        #expect(thread.messages.count == 3 && last.sender.name == "李雯")
        #expect(try await mailbox.threads().threads.first { $0.id == "quote" }?.isUnread == false)
        #expect(try await mailbox.attachment(message: thread.messages[0].id, index: 0).starts(with: Data("%PDF".utf8)))
        let mail = OutgoingMail(from: "hello@example.com", to: ["wen@studio.example"], subject: "Re", html: "<p>好</p>", text: "好", replyToId: last.id)
        try await mailbox.save(mail, draft: "d1")
        #expect(try await mailbox.drafts().first?.mail == mail)
        let held = try #require(try await mailbox.send(mail, draft: "d1", hold: 5).held)
        #expect(try await mailbox.sendHeld(held).warning?.contains("没有真的发出") == true)
        #expect(try await [mailbox.thread("quote").messages.count, mailbox.drafts().count] == [4, 0])
        let removed = try await mailbox.trash(thread: "quote", side: .received)
        #expect(removed.count == 2)
        #expect(try await mailbox.threads(.sent).threads.contains { $0.id == "quote" })
        try await mailbox.restore(messages: removed)
        try await mailbox.act(.snooze, on: ["order"], until: .now.addingTimeInterval(3600))
        #expect(try await mailbox.stats().snoozed == 1)
        #expect(try await !mailbox.threads().threads.contains { $0.id == "order" })
        await #expect(throws: MailboxError.self) { try await mailbox.newPairing() }
    }
}

@Test("登录二维码和登录链接：别的网址、缺内容的一律不认") func loginCodes() {
    let code = String(repeating: "0f", count: 32)
    #expect(PairingCode("mailcabin://pair?u=https%3A%2F%2Fmail.example.com&c=\(code)")?.server.absoluteString == "https://mail.example.com")
    for bad in ["https://pair?u=https://a.com&c=\(code)", "mailcabin://pair?u=https://a.com&c=123", "mailcabin://pair?c=\(code)", "mailcabin://other?u=https://a.com&c=\(code)"] { #expect(PairingCode(bad) == nil, "\(bad)") }
    let web = WebLoginCode("mailcabin://web?u=https%3A%2F%2Fmail.example.com&c=\(code)&d=Chrome%3B%20macOS")
    #expect(web?.browser == "Chrome · macOS" && PairingCode("mailcabin://web?u=https%3A%2F%2Fmail.example.com&c=\(code)") == nil)
    #expect(WebLoginCode("mailcabin://web?u=https%3A%2F%2Fmail.example.com&c=\(code)&d=%E4%BD%A0%E7%9A%84%E7%94%B5%E8%84%91%3B%20Safari")?.browser == "Safari", "二维码里随便写的字不显示")
    for bad in ["mailcabin://pair?u=https://a.com&c=\(code)", "mailcabin://web?u=https://a.com&c=1", "https://web?u=https://a.com&c=\(code)"] { #expect(WebLoginCode(bad) == nil, "\(bad)") }
    let mine = MailboxAccount(deployment: .existing(URL(string: "https://mail.example.com")!), domain: "example.com", email: nil, canSendToAnyone: true, session: "x")
    #expect(web?.belongs(to: mine) == true)
    #expect(WebLoginCode("mailcabin://web?u=https%3A%2F%2Fevil.example.com&c=\(code)")?.belongs(to: mine) == false)
    #expect(MailboxClient.loginLink(from: "https://mail.example.com/auth/magic/\(code)")?.server.host() == "mail.example.com")
    #expect(MailboxClient.loginLink(from: "https://mail.example.com/") == nil)
}

private let otherServer = ProcessInfo.processInfo.environment["MAILBOX_URL"].flatMap(URL.init(string:))

/// 对着任意一个版本的邮箱服务检查：每个页面读取数据的接口都能解析。
/// 用户自己部署的邮箱可能很久不更新：MAILBOX_URL=http://127.0.0.1:8796 MAILBOX_SESSION=… swift test --filter olderServer
@Test("旧版本的邮箱：各个页面照样能打开，没有的功能认得出来", .enabled(if: otherServer != nil)) func olderServer() async throws {
    let url = try #require(otherServer)
    let http = URLSessionTransport()
    let mailbox = MailboxClient(url: url, session: ProcessInfo.processInfo.environment["MAILBOX_SESSION"], http: http)
    #expect(await MailboxClient.discover(url.absoluteString, http: http) != nil)
    let me = try await mailbox.me()
    #expect(me.isAdmin)
    if me.version == nil {
        #expect(!me.hasDevices)
        await #expect(throws: MailboxError.self) { try await mailbox.devices() }
    }
    _ = try await (mailbox.threads(), mailbox.stats(), mailbox.poll(since: .now), mailbox.labels(), mailbox.domains(), mailbox.identities(), mailbox.rules(), mailbox.blocked())
    _ = try await (mailbox.templates(), mailbox.addresses(), mailbox.members(), mailbox.settings(), mailbox.storage(), mailbox.exportSummary(), mailbox.systemStatus(), mailbox.systemAlerts(), mailbox.security())
    // 写操作：模板、地址备注、成员、信任的发件人
    let template = MailTemplate(name: "旧版本", html: "<p>1</p>")
    try await mailbox.save(template)
    #expect(try await mailbox.templates().contains { $0.id == template.id })
    try await mailbox.deleteTemplate(template.id)
    try await mailbox.save(MailboxAddress(address: "old@example.com", domain: "example.com", note: "备注"), admin: true)
    #expect(try await mailbox.addresses().first { $0.address == "old@example.com" }?.note == "备注")
    let member = MailMember(email: "old@partner.test", scope: .init(all: true))
    try await mailbox.save(member)
    try await mailbox.deleteMember(member.id)
    try await mailbox.change(.trust("old@partner.test"))
    try await mailbox.change(.untrust("old@partner.test"))
}
