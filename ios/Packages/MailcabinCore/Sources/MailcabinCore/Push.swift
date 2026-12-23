import Foundation

/// 推送中转：把手机的推送标识换成一个网址。邮箱服务收到新邮件时访问这个网址，中转再通知手机。
/// 中转看不到邮件内容，也不保存任何东西（标识加密后就在网址里），见 relay/
public struct PushRelay: Sendable {
    public enum Environment: String, Sendable { case sandbox, production }
    let base: URL
    let http: any HTTPTransport

    public init(base: URL, http: any HTTPTransport) {
        self.base = base
        self.http = http
    }

    public func endpoint(for deviceToken: Data, environment: Environment) async throws -> String {
        struct Body: Encodable { var token: String; var env: String }
        struct Reply: Decodable { var endpoint: String }
        let body = Body(token: deviceToken.map { String(format: "%02x", $0) }.joined(), env: environment.rawValue)
        let (data, response) = try await http.send(
            URLRequest("POST", base.appending(path: "register"), headers: ["Content-Type": "application/json"], body: JSONEncoder().encode(body))
        )
        guard response.statusCode < 300 else { throw MailboxError(status: response.statusCode, message: "暂时没能打开通知，请稍后再试。", code: nil) }
        return try JSONDecoder().decode(Reply.self, from: data).endpoint
    }
}

/// 通知上显示的文字
public struct NotificationText: Sendable, Equatable {
    public var title: String
    public var body: String

    /// 取最新的一封；多封时说明还有几封
    public init?(_ recent: [NewMail]) {
        guard let mail = recent.max(by: { $0.created_at < $1.created_at }) else { return nil }
        title = mail.from_name?.nonEmpty ?? mail.from_addr
        body = mail.subject?.nonEmpty ?? "（没有主题）"
        if recent.count > 1 { body += "\n还有 \(recent.count - 1) 封新邮件" }
    }
}
