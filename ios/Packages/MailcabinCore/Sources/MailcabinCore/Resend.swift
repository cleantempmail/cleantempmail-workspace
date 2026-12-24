import Foundation

/// 连接 Resend：免费账户用它给任何人发信。
/// 授权需要「完整权限」才能添加域名，所以用完就撤销，邮箱服务里只留一个只能发信的密钥
public struct ResendConnector: Sendable {
    public static let scopes = ["full_access"]
    let services: Services
    let http: any HTTPTransport

    public init(services: Services, http: any HTTPTransport) {
        self.services = services
        self.http = http
    }

    /// 手机应用自行登记，拿到授权用的 client_id（登记一次后保存，以后重复使用）
    public func register(redirectURI: String) async throws -> String {
        struct Body: Encodable {
            var client_name = "Mailcabin"
            var redirect_uris: [String]
            var grant_types = ["authorization_code", "refresh_token"]
            var response_types = ["code"]
            var token_endpoint_auth_method = "none"
            var scope: String
        }
        struct Reply: Decodable { var client_id: String }
        let body = try JSONEncoder().encode(Body(redirect_uris: [redirectURI], scope: Self.scopes.joined(separator: " ")))
        let (data, response) = try await http.send(URLRequest("POST", services.resend.appending(path: "oauth/register"), headers: ["Content-Type": "application/json"], body: body))
        guard response.statusCode < 300, let reply = try? JSONDecoder().decode(Reply.self, from: data) else {
            throw OAuthError.server(String(localized: "Resend 暂时不能授权（\(response.statusCode)）", bundle: .app))
        }
        return reply.client_id
    }

    public func provider(clientID: String, redirectURI: String) -> OAuthProvider {
        OAuthProvider(
            name: "Resend",
            authorize: services.resend.appending(path: "oauth/authorize"),
            token: services.resend.appending(path: "oauth/token"),
            revoke: services.resend.appending(path: "oauth/revoke"),
            clientID: clientID, redirectURI: redirectURI, scopes: Self.scopes
        )
    }

    /// 授权之后的第一步：添加域名、写验证记录、换好只能发信的密钥。返回域名是不是已经验证通过。
    /// 没通过时邮箱服务会保管这期间发的邮件，所以这一步做完用户就可以写信了
    public func configure(domain: String, mailbox: MailboxClient, resend: OAuthSession, cloudflare: String?) async throws -> Bool {
        let result = try await mailbox.connectResend(domain: domain, resend: resend.accessToken(), cloudflare: cloudflare)
        guard result.ok else {
            throw MailboxError(status: 400, message: result.steps.first { !$0.ok }?.detail ?? String(localized: "没能连接 Resend", bundle: .app), code: nil)
        }
        return try verified(result.status)
    }

    /// 第二步：查一次有没有验证通过。通常几分钟，偶尔要几个小时
    public func check(domain: String, mailbox: MailboxClient, resend: OAuthSession) async throws -> Bool {
        try await mailbox.refreshSending(domain: domain, resend: resend.accessToken())
        return try await verified(mailbox.domains().first { $0.name == domain }?.send_status ?? "pending")
    }

    private func verified(_ status: String) throws -> Bool {
        if status == "error" { throw MailboxError(status: 400, message: String(localized: "Resend 没能验证这个域名，请重新连接一次。", bundle: .app), code: nil) }
        return status == "active"
    }
}

/// 一个还没做完的连接。存在钥匙串里，应用被关掉后下次打开接着做；做完就删掉并撤销授权
public struct ResendJob: Codable, Sendable, Equatable {
    public var domain: String
    public var clientID: String
    public var tokens: OAuthTokens
    public var started: Date
    /// 第一步做完了，只差等 Resend 验证
    public var configured = false

    public init(domain: String, clientID: String, tokens: OAuthTokens, started: Date = Date()) {
        (self.domain, self.clientID, self.tokens, self.started) = (domain, clientID, tokens, started)
    }

    /// 等太久就不再查了：之后第一封信发成功时，邮箱服务会自己把状态改过来
    public var isStale: Bool { Date().timeIntervalSince(started) > 48 * 3600 }
    /// 刚开始查得勤一些，越往后越慢
    public var interval: Duration {
        switch Date().timeIntervalSince(started) {
        case ..<300: .seconds(4)
        case ..<1800: .seconds(15)
        default: .seconds(60)
        }
    }
}
