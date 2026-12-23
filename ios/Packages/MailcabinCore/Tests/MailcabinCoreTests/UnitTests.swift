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

    @Test func text() {
        #expect(NotificationText([]) == nil)
        #expect(NotificationText([mail("你好", at: 1)]) == NotificationText([mail("你好", at: 1)]))
        let many = NotificationText([mail("旧", at: 1), mail("新", at: 3), mail("中", at: 2)])
        #expect(many?.title == "小明" && many?.body == "新\n还有 2 封新邮件")
        let bare = NotificationText([mail("", at: 1, name: nil)])
        #expect(bare?.title == "a@b.c" && bare?.body == "（没有主题）")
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
