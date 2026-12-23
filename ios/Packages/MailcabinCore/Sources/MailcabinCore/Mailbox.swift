import Foundation

public struct MailboxError: LocalizedError, Equatable {
    public var status: Int
    public var message: String
    public var code: String?

    public init(status: Int, message: String, code: String?) {
        self.status = status
        self.message = message
        self.code = code
    }

    public var errorDescription: String? { message }
    /// 登录失效，需要重新用 Cloudflare 授权一次
    public var needsLogin: Bool { status == 401 && code != "reauth" }
}

/// 登录后保存在钥匙串里的邮箱
public struct MailboxAccount: Codable, Sendable, Equatable {
    public var deployment: Deployment
    /// 自己域名下的网址（可能要等几分钟才生效）
    public var customURL: URL?
    /// 写信时默认用的域名
    public var domain: String?
    public var email: String?
    /// 能不能发给任何人：付费账户，或已经连接 Resend
    public var canSendToAnyone: Bool
    public var session: String

    public init(deployment: Deployment, customURL: URL? = nil, domain: String? = nil, email: String? = nil, canSendToAnyone: Bool = false, session: String) {
        self.deployment = deployment
        self.customURL = customURL
        self.domain = domain
        self.email = email
        self.canSendToAnyone = canSendToAnyone
        self.session = session
    }
}

public struct MailThread: Decodable, Sendable, Identifiable, Hashable {
    public var id: String
    public var subject: String?
    public var snippet: String?
    public var sender: String
    public var mailbox: String?
    public var date: Date
    public var unread: Bool
}

public struct MailMessage: Decodable, Sendable, Identifiable, Hashable {
    public var id: String
    public var folder: String
    public var from_addr: String
    public var from_name: String?
    public var mailbox: String
    public var subject: String?
    public var text: String?
    public var created_at: Double
    public var date: Date { Date(timeIntervalSince1970: created_at) }
}

public struct NewMail: Decodable, Sendable, Equatable {
    public var id: String
    public var from_name: String?
    public var from_addr: String
    public var subject: String?
    public var mailbox: String
    public var thread_id: String
    public var created_at: Double
}

public struct MailDomain: Decodable, Sendable, Identifiable, Equatable {
    public var name: String
    public var send_provider: String
    public var send_status: String
    public var send_detail: String?
    public var id: String { name }
}

public struct SetupStep: Decodable, Sendable, Equatable {
    public var step: String
    public var ok: Bool
    public var detail: String?
}

/// 和用户自己的邮箱服务通信
public struct MailboxClient: Sendable {
    public let url: URL
    let session: String?
    let http: any HTTPTransport

    public init(url: URL, session: String?, http: any HTTPTransport) {
        self.url = url
        self.session = session
        self.http = http
    }

    private struct Failure: Decodable { var error: String?; var code: String? }
    struct Empty: Codable {}

    func call<T: Decodable>(
        _ method: String, _ path: String, query: [String: String] = [:], json: (any Encodable)? = nil, headers: [String: String] = [:]
    ) async throws -> T {
        var target = url.appending(path: path)
        if !query.isEmpty { target.append(queryItems: query.sorted { $0.key < $1.key }.map { URLQueryItem(name: $0.key, value: $0.value) }) }
        var request = URLRequest(method, target, headers: headers)
        if let session {
            request.setValue("Bearer \(session)", forHTTPHeaderField: "Authorization")
            // 用户自己部署的邮箱可能还是旧版本，只认网页用的 Cookie；会话本身是同一种
            request.setValue("__Host-sid=\(session)", forHTTPHeaderField: "Cookie")
        }
        if let json {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONEncoder().encode(json)
        }
        let (data, response) = try await http.send(request)
        guard response.statusCode < 300 else {
            let failure = try? JSONDecoder().decode(Failure.self, from: data)
            throw MailboxError(status: response.statusCode, message: failure?.error ?? "邮箱服务出错（\(response.statusCode)）", code: failure?.code)
        }
        return try JSONDecoder().decode(T.self, from: data)
    }

    // MARK: 登录

    public struct Login: Decodable, Sendable {
        public var session: String
        public var email: String?
        public var claimed: Bool
    }

    /// 用刚拿到的 Cloudflare 授权登录（刚部署好时顺便认领）。授权只在这次请求里使用，邮箱服务不保存
    public func login(cloudflare token: String) async throws -> Login {
        try await call("POST", "auth/app/session", json: Empty(), headers: ["X-Cloudflare-Token": token])
    }

    /// 用管理员密码登录已有的邮箱。返回会话；旧版本的邮箱也支持
    public func login(password: String) async throws -> String {
        struct Body: Encodable { var password: String }
        let target = url.appending(path: "auth/password")
        let (data, response) = try await http.send(URLRequest("POST", target, headers: ["Content-Type": "application/json"], body: JSONEncoder().encode(Body(password: password))))
        guard response.statusCode < 300 else {
            let failure = try? JSONDecoder().decode(Failure.self, from: data)
            throw MailboxError(status: response.statusCode, message: failure?.error ?? "这个网址不是 Mailcabin 能连接的邮箱，请检查后再试。", code: failure?.code)
        }
        let headers = response.allHeaderFields as? [String: String] ?? [:]
        let cookies = HTTPCookie.cookies(withResponseHeaderFields: headers, for: target)
        guard let session = cookies.first(where: { $0.name == "__Host-sid" || $0.name == "sid" })?.value, session.count == 64, session.allSatisfy(\.isHexDigit) else {
            throw MailboxError(status: 400, message: "这个网址不是 Mailcabin 能连接的邮箱，请检查后再试。", code: nil)
        }
        return session
    }

    /// 用户输入的网址：可以只写域名，也可以粘贴浏览器地址栏里的整串。必须是 https（本机地址除外）
    public static func address(from input: String) -> URL? {
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, let parts = URLComponents(string: text.contains("://") ? text : "https://\(text)"), let host = parts.host?.lowercased(), !host.isEmpty else { return nil }
        let local = host == "127.0.0.1" || host == "localhost"
        guard local || (host.contains(".") && parts.scheme?.lowercased() != "ftp") else { return nil }
        var clean = URLComponents()
        clean.scheme = local ? parts.scheme : "https"
        clean.host = host
        clean.port = parts.port
        return clean.url
    }

    /// 让服务端的会话失效。失败要抛出来，调用方才会换另一个网址再试
    public func logout() async throws { let _: Empty = try await call("POST", "auth/logout", json: Empty()) }

    // MARK: 域名

    public struct DomainResult: Decodable, Sendable {
        public var ok: Bool
        public var domain: String?
        public var steps: [SetupStep]
    }

    /// 接通收信。replaceMX：用户已经同意替换原来的邮箱服务
    public func addDomain(zone: String, replaceMX: Bool, cloudflare token: String) async throws -> DomainResult {
        struct Body: Encodable { var zoneId: String; var replaceMx: Bool }
        return try await call("POST", "api/domains", json: Body(zoneId: zone, replaceMx: replaceMX), headers: ["X-Cloudflare-Token": token])
    }

    public func domains() async throws -> [MailDomain] { try await call("GET", "api/domains") }

    // MARK: 发信

    public struct ResendResult: Decodable, Sendable {
        public var ok: Bool
        public var status: String
        public var steps: [SetupStep]
    }

    public func connectResend(domain: String, resend: String, cloudflare: String) async throws -> ResendResult {
        try await call("POST", "api/domains/\(domain)/resend/connect", json: Empty(), headers: ["X-Resend-Token": resend, "X-Cloudflare-Token": cloudflare])
    }

    public func refreshSending(domain: String, resend: String) async throws {
        let _: Empty = try await call("POST", "api/domains/\(domain)/refresh", json: Empty(), headers: ["X-Resend-Token": resend])
    }

    public struct Draft: Encodable, Sendable {
        public var from: String
        public var to: [String]
        public var subject: String
        public var text: String
        public var replyToId: String?
        /// 重复提交同一封时，服务端按它去重
        public var draftId: String

        public init(from: String, to: [String], subject: String, text: String, replyToId: String? = nil, draftId: String = UUID().uuidString.lowercased()) {
            self.from = from
            self.to = to
            self.subject = subject
            self.text = text
            self.replyToId = replyToId
            self.draftId = draftId
        }
    }
    public struct Sent: Decodable, Sendable { public var id: String?; public var warning: String?; public var via: String? }

    public func send(_ draft: Draft) async throws -> Sent { try await call("POST", "api/send", json: draft) }

    // MARK: 收信

    public func threads() async throws -> [MailThread] {
        struct Page: Decodable { var threads: [Row] }
        struct Row: Decodable {
            var thread_id: String
            var subject: String?
            var snippet: String?
            var from_name: String?
            var from_addr: String?
            var mailbox: String?
            var sort_at: Double?
            var created_at: Double?
            var unread: Int?
        }
        let page: Page = try await call("GET", "api/threads", query: ["view": "inbox"])
        return page.threads.map {
            MailThread(
                id: $0.thread_id, subject: $0.subject, snippet: $0.snippet, sender: $0.from_name?.nonEmpty ?? $0.from_addr ?? "",
                mailbox: $0.mailbox, date: Date(timeIntervalSince1970: $0.sort_at ?? $0.created_at ?? 0), unread: ($0.unread ?? 0) > 0
            )
        }
    }

    public func messages(thread: String) async throws -> [MailMessage] {
        struct Page: Decodable { var messages: [MailMessage] }
        let page: Page = try await call("GET", "api/threads/\(thread)")
        return page.messages
    }

    public struct Poll: Decodable, Sendable {
        public var unread: Int
        public var latestInboxAt: Double
        public var recent: [NewMail]
    }

    /// since 之后到达、还没看过的邮件。通知扩展用它取发件人和主题
    public func poll(since: Date) async throws -> Poll {
        try await call("GET", "api/poll", query: ["recent": "1", "since": "\(Int(since.timeIntervalSince1970))"])
    }

    // MARK: 推送

    private struct Endpoint: Encodable { var endpoint: String }
    public func subscribePush(endpoint: String) async throws { let _: Empty = try await call("POST", "api/push/subscribe", json: Endpoint(endpoint: endpoint)) }
    public func unsubscribePush(endpoint: String) async throws { let _: Empty = try await call("POST", "api/push/unsubscribe", json: Endpoint(endpoint: endpoint)) }
}
