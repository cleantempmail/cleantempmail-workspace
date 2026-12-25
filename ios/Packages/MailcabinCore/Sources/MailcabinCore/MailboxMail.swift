import Foundation

// 收发和整理邮件的接口

extension MailboxClient {
    // MARK: 列表和阅读

    public struct ThreadPage: Codable, Sendable {
        public var threads: [MailThread]
        public var next: String?

        public init(threads: [MailThread], next: String?) {
            self.threads = threads
            self.next = next
        }
    }

    public func threads(_ folder: MailFolder = .inbox, search: String = "", filter: ThreadFilter? = nil, before: String? = nil) async throws -> ThreadPage {
        var query = folder.query
        if !search.isEmpty { query["q"] = search }
        if let filter { query["filter"] = filter.rawValue }
        if let before { query["before"] = before }
        return try await call("GET", "api/threads", query: query)
    }

    /// peek：只看不标已读
    public func thread(_ id: String, trash: Bool = false, peek: Bool = false) async throws -> ThreadDetail {
        var query: [String: String] = [:]
        if trash { query["trash"] = "1" }
        if peek { query["peek"] = "1" }
        return try await call("GET", "api/threads/\(id)", query: query)
    }

    /// 正文里网上的图片怎么处理
    public enum RemoteImages: String, Sendable {
        case blocked = "0"
        case shown = "1"
        /// 收信时没取到的也现在去取：发件人可能知道你看了邮件，用户点了才用
        case live = "2"
    }

    /// 服务端处理过的网页正文：去掉脚本，图片改由用户自己的邮箱提供
    public func html(message id: String, images: RemoteImages) async throws -> String {
        String(decoding: try await bytes("api/messages/\(id)/html", query: ["images": images.rawValue]).data, as: UTF8.self)
    }

    /// 原始正文，回复和转发时引用
    public func body(message id: String) async throws -> (html: String?, text: String) {
        struct Body: Decodable { var html: String?; var text: String? }
        let body: Body = try await call("GET", "api/messages/\(id)/body")
        return (body.html, body.text ?? "")
    }

    public func attachment(message id: String, index: Int) async throws -> Data { try await bytes("api/messages/\(id)/attachments/\(index)").data }
    public func raw(message id: String) async throws -> Data { try await bytes("api/messages/\(id)/raw").data }

    /// 正文里的图片：只允许隐私代理和邮件自己的附件，别的站内地址一律不取
    public func embedded(path: String, query: String?) async throws -> (data: Data, type: String) {
        guard path == "/api/img" || path.wholeMatch(of: /\/api\/messages\/[\w-]+\/attachments\/\d+/) != nil else { throw URLError(.unsupportedURL) }
        var parts = URLComponents(url: url, resolvingAgainstBaseURL: false)!
        parts.path = path
        parts.percentEncodedQuery = query
        return try await fetch(URLRequest("GET", parts.url!))
    }

    /// 通过验证的发件人的品牌图标，没有时服务端返回 404
    public func avatar(domain: String) async throws -> Data { try await bytes("api/avatar/\(domain)").data }

    func bytes(_ path: String, query: [String: String] = [:]) async throws -> (data: Data, type: String) {
        var target = url.appending(path: path)
        if !query.isEmpty { target.append(queryItems: query.map { URLQueryItem(name: $0.key, value: $0.value) }) }
        return try await fetch(URLRequest("GET", target))
    }

    private func fetch(_ request: URLRequest) async throws -> (data: Data, type: String) {
        let (data, response) = try await http.send(authorized(request))
        guard response.statusCode < 300 else { throw failure(data, response.statusCode) }
        return (data, response.value(forHTTPHeaderField: "Content-Type") ?? "application/octet-stream")
    }

    // MARK: 整理

    public func act(_ action: ThreadAction, on threads: [String], until: Date? = nil, label: String? = nil, blockSender: Bool = false) async throws {
        struct Body: Encodable { var threadIds: [String]; var action: String; var until: Int?; var labelId: String?; var blockSender: Bool? }
        let body = Body(threadIds: threads, action: action.rawValue, until: until.map { Int($0.timeIntervalSince1970) }, labelId: label, blockSender: blockSender ? true : nil)
        let _: Empty = try await call("POST", "api/threads/action", json: body)
    }

    public func act(_ action: ThreadAction, onMessage id: String) async throws {
        struct Body: Encodable { var action: String }
        let _: Empty = try await call("POST", "api/messages/\(id)/action", json: Body(action: action.rawValue))
    }

    /// 清空废纸篓或垃圾邮件。服务端每次最多处理 200 封，循环到清空为止
    public func empty(spam: Bool) async throws {
        struct Body: Encodable { var which: String }
        struct Reply: Decodable { var remaining: Int; var deleted: Int }
        while true {
            let reply: Reply = try await call("POST", "api/trash/empty", json: Body(which: spam ? "spam" : "trash"))
            if reply.remaining == 0 || reply.deleted == 0 { return }
        }
    }

    public enum UnsubscribeResult: Sendable, Equatable { case done, open(URL) }
    public func unsubscribe(message id: String) async throws -> UnsubscribeResult {
        struct Reply: Decodable { var method: String?; var url: String? }
        let reply: Reply = try await call("POST", "api/messages/\(id)/unsubscribe", json: Empty())
        if reply.method == "open", let url = reply.url.flatMap(URL.init(string:)) { return .open(url) }
        return .done
    }

    public func stats() async throws -> MailStats { try await call("GET", "api/stats") }

    public func labels() async throws -> [MailLabel] { try await call("GET", "api/labels") }
    public func save(_ label: MailLabel) async throws { let _: Empty = try await call("PUT", "api/labels/\(label.id)", json: label) }
    public func deleteLabel(_ id: String) async throws { let _: Empty = try await call("DELETE", "api/labels/\(id)") }

    // MARK: 写信

    public func identities() async throws -> [MailIdentity] { try await call("GET", "api/identities") }
    public func save(_ identity: MailIdentity) async throws { let _: Empty = try await call("PUT", "api/identities", json: identity) }
    public func deleteIdentity(_ address: String) async throws { let _: Empty = try await call("DELETE", "api/identities/\(address)") }
    public func templates() async throws -> [MailTemplate] { try await call("GET", "api/templates") }

    public func contacts(matching text: String) async throws -> [MailAddress] {
        struct Row: Decodable { var address: String; var name: String? }
        let rows: [Row] = try await call("GET", "api/contacts", query: ["q": text])
        return rows.map { MailAddress(name: $0.name ?? "", address: $0.address) }
    }

    /// 上传一个附件，返回之后引用它的编号
    public func upload(_ data: Data, filename: String, type: String) async throws -> OutgoingAttachment {
        struct Reply: Decodable { var id: String; var size: Int }
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        let name = filename.addingPercentEncoding(withAllowedCharacters: allowed) ?? "file"
        let request = URLRequest("POST", url.appending(path: "api/uploads"), headers: ["Content-Type": type, "X-Filename": name], body: data)
        let reply = try JSONDecoder().decode(Reply.self, from: try await fetch(request).data)
        return OutgoingAttachment(uploadId: reply.id, filename: filename, size: reply.size, type: type)
    }

    public func deleteUpload(_ id: String) async throws { let _: Empty = try await call("DELETE", "api/uploads/\(id)") }

    public func drafts() async throws -> [SavedDraft] { try await call("GET", "api/drafts") }
    public func draft(_ id: String) async throws -> SavedDraft { try await call("GET", "api/drafts/\(id)") }
    public func save(_ mail: OutgoingMail, draft id: String) async throws { let _: Empty = try await call("PUT", "api/drafts/\(id)", json: mail) }
    public func deleteDraft(_ id: String) async throws { let _: Empty = try await call("DELETE", "api/drafts/\(id)") }

    public struct SendResult: Decodable, Sendable {
        public var id: String?
        public var threadId: String?
        /// 发出去了，但有需要告诉用户的情况
        public var warning: String?
        public var via: String?
        /// 定时发送的编号
        public var scheduled: String?
        /// 撤销倒计时期间由服务端代管的编号
        public var held: String?
        public var queued: Bool?
        /// Resend 还在验证域名：邮件由邮箱服务保管，通过后自动发出
        public var waiting: Bool?
    }

    private struct SendBody: Encodable {
        var mail: OutgoingMail
        var draftId: String
        var sendAt: Int?
        var hold: Int?
        enum Keys: String, CodingKey { case draftId, sendAt, hold }
        func encode(to encoder: any Encoder) throws {
            try mail.encode(to: encoder)
            var c = encoder.container(keyedBy: Keys.self)
            try c.encode(draftId, forKey: .draftId)
            try c.encodeIfPresent(sendAt, forKey: .sendAt)
            try c.encodeIfPresent(hold, forKey: .hold)
        }
    }

    /// hold：先由服务端代管几秒，期间可以撤销；应用被关掉也会照样发出
    @discardableResult
    public func send(_ mail: OutgoingMail, draft id: String, at date: Date? = nil, hold: Int? = nil) async throws -> SendResult {
        try await call("POST", "api/send", json: SendBody(mail: mail.styled(), draftId: id, sendAt: date.map { Int($0.timeIntervalSince1970) }, hold: hold))
    }

    public func sendHeld(_ id: String) async throws -> SendResult { try await call("POST", "api/scheduled/\(id)/send", json: Empty()) }

    public func scheduled() async throws -> [ScheduledMail] { try await call("GET", "api/scheduled") }
    /// 取消定时发送（或撤销倒计时）
    public func cancelScheduled(_ id: String) async throws { let _: Empty = try await call("DELETE", "api/scheduled/\(id)") }
    public func retryScheduled(_ id: String) async throws { let _: Empty = try await call("POST", "api/scheduled/\(id)/retry", json: Empty()) }

    // MARK: AI（在用户自己的 Cloudflare 账户里运行）

    public func summarize(thread id: String, language: String) async throws -> String {
        struct Body: Encodable { var threadId, lang: String }
        struct Reply: Decodable { var summary: String }
        let reply: Reply = try await call("POST", "api/ai/summarize", json: Body(threadId: id, lang: language))
        return reply.summary
    }

    public func translate(message id: String, language: String) async throws -> String {
        struct Body: Encodable { var messageId, lang: String }
        struct Reply: Decodable { var translation: String }
        let reply: Reply = try await call("POST", "api/ai/translate", json: Body(messageId: id, lang: language))
        return reply.translation
    }

    public func draftReply(message id: String, instruction: String) async throws -> String {
        struct Body: Encodable { var messageId, instruction: String }
        struct Reply: Decodable { var draft: String }
        let reply: Reply = try await call("POST", "api/ai/reply", json: Body(messageId: id, instruction: instruction))
        return reply.draft
    }
}
