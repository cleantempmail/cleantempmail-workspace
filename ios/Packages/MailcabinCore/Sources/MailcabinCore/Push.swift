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
        guard response.statusCode < 300 else { throw MailboxError(status: response.statusCode, message: String(localized: "暂时没能打开通知，请稍后再试。", bundle: .app), code: nil) }
        return try JSONDecoder().decode(Reply.self, from: data).endpoint
    }
}

/// 一条通知要显示的内容。推送里只有「有新邮件」，手机显示之前自己向用户的邮箱取
public struct NewMailNotice: Sendable, Equatable {
    public var title: String
    public var subtitle: String
    public var body: String
    public var thread: String
    public var message: String

    /// 每封信各有一次推送：优先说还没提过的最新一封。手机离线时苹果只留最后一次推送，所以说明还有几封没提到
    public static func choose(from recent: [NewMail], shown: Set<String>) -> (mail: NewMail, others: Int)? {
        let newest = recent.sorted { $0.created_at > $1.created_at }
        let fresh = newest.filter { !shown.contains($0.id) }
        guard let mail = fresh.first ?? newest.first else { return nil }
        return (mail, max(0, fresh.count - 1))
    }

    public init(_ mail: NewMail, others: Int, text: String?) {
        title = mail.from_name?.nonEmpty ?? mail.from_addr
        let subject = mail.subject?.nonEmpty ?? String(localized: "（没有主题）", bundle: .app)
        let preview = Self.preview(text ?? "", subject: subject)
        (subtitle, body) = preview.isEmpty ? ("", subject) : (subject, preview)
        if others > 0 { body += "\n" + String(localized: "还有 \(others) 封新邮件", bundle: .app) }
        (thread, message) = (mail.thread_id, mail.id)
    }

    /// 正文开头：去掉引用、长网址和多余的空白。验证码通常就在里面
    static func preview(_ text: String, subject: String) -> String {
        let lines = text.prefix(4000).split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
        let kept = lines.filter { !$0.hasPrefix(">") && $0 != subject }.joined(separator: " ")
        let clean = kept.replacing(/https?:\/\/\S{40,}/, with: "").replacing(/[\s\u{00ad}\u{034f}\u{200b}-\u{200f}\u{2800}\u{feff}]+/, with: " ").trimmingCharacters(in: .whitespaces)
        return clean.count > 180 ? clean.prefix(180) + "…" : clean
    }
}

extension MailboxAccount {
    /// 通知扩展调用：取未读数和要提的那封信。取不到正文时只显示主题
    public func newMailNotice(store: SharedStore, http: any HTTPTransport) async throws -> (notice: NewMailNotice?, unread: Int) {
        let since = store.lastSeen
        let poll = try await withClient(http) { try await $0.poll(since: since) }
        guard let (mail, others) = NewMailNotice.choose(from: poll.recent, shown: store.shown) else { return (nil, poll.unread) }
        store.markShown(mail.id)
        guard store.showsPreview else { return (NewMailNotice(hidden: mail), poll.unread) }
        let text = try? await withClient(http) { try await $0.body(message: mail.id).text }
        return (NewMailNotice(mail, others: others, text: text), poll.unread)
    }
}

extension NewMailNotice {
    /// 用户选择了通知里不显示内容：文字留空，用推送自带的「有新邮件」
    public init(hidden mail: NewMail) { (title, subtitle, body, thread, message) = ("", "", "", mail.thread_id, mail.id) }
}
