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

    public enum Outcome: Sendable, Equatable { case ready, stillVerifying }

    /// 授权之后的全部工作：添加域名、写验证记录、等 Resend 验证通过。
    /// 验证通常几分钟；超过 timeout 还没好就先返回，第一封信发送成功时会自动变成可用
    public func connect(
        domain: String, mailbox: MailboxClient, resend: OAuthSession, cloudflare: String, timeout: Duration = .seconds(180), interval: Duration = .seconds(5)
    ) async throws -> Outcome {
        let result = try await mailbox.connectResend(domain: domain, resend: resend.accessToken(), cloudflare: cloudflare)
        guard result.ok else {
            throw MailboxError(status: 400, message: result.steps.first { !$0.ok }?.detail ?? String(localized: "没能连接 Resend", bundle: .app), code: nil)
        }
        let clock = ContinuousClock()
        let deadline = clock.now + timeout
        var status = result.status
        while status == "pending", clock.now < deadline {
            try await Task.sleep(for: interval)
            try await mailbox.refreshSending(domain: domain, resend: resend.accessToken())
            status = try await mailbox.domains().first { $0.name == domain }?.send_status ?? status
        }
        if status == "error" { throw MailboxError(status: 400, message: String(localized: "Resend 没能验证这个域名，请重新连接一次。", bundle: .app), code: nil) }
        return status == "active" ? .ready : .stillVerifying
    }
}
