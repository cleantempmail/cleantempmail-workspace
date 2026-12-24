import Foundation
import os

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
    public var fallback_provider: String?
    public var fallback_status: String?
    public var fallback_detail: String?
    public var message_count: Int?
    var route_intercepts: String?
    public var id: String { name }
}

public struct SetupStep: Decodable, Sendable, Equatable {
    public var step: String
    public var ok: Bool
    public var detail: String?

    public init(step: String, ok: Bool, detail: String? = nil) { (self.step, self.ok, self.detail) = (step, ok, detail) }
}

/// 和用户自己的邮箱服务通信
public struct MailboxClient: Sendable {
    public let url: URL
    let session: String?
    let http: any HTTPTransport
    var cloudflare: String?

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
        if let json {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONEncoder().encode(json)
        }
        let (data, response) = try await http.send(authorized(request))
        guard response.statusCode < 300 else { throw failure(data, response.statusCode) }
        // 旧版本没有的接口会返回网页（状态码也是 200）
        if data.first == UInt8(ascii: "<") { throw MailboxError(status: 404, message: String(localized: "这个邮箱的版本太旧，还没有这个功能。请先更新邮箱服务。", bundle: .app), code: nil) }
        return try JSONDecoder().decode(T.self, from: data)
    }

    func authorized(_ request: URLRequest) -> URLRequest {
        var request = request
        if let cloudflare { request.setValue(cloudflare, forHTTPHeaderField: "X-Cloudflare-Token") }
        if let device = Self.device { request.setValue(device, forHTTPHeaderField: "X-Device") }
        guard let session else { return request }
        request.setValue("Bearer \(session)", forHTTPHeaderField: "Authorization")
        // 用户自己部署的邮箱可能还是旧版本，只认网页用的 Cookie；会话本身是同一种
        request.setValue("__Host-sid=\(session)", forHTTPHeaderField: "Cookie")
        return request
    }

    /// 设备列表里显示的名字（"iPhone; iOS 27.3"），应用启动时设置
    public static var device: String? {
        get { deviceName.withLock { $0 } }
        set { deviceName.withLock { $0 = newValue } }
    }
    private static let deviceName = OSAllocatedUnfairLock<String?>(initialState: nil)

    func failure(_ data: Data, _ status: Int) -> MailboxError {
        let failure = try? JSONDecoder().decode(Failure.self, from: data)
        return MailboxError(status: status, message: failure?.error ?? String(localized: "邮箱服务出错（\(status)）", bundle: .app), code: failure?.code)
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
            throw MailboxError(status: response.statusCode, message: failure?.error ?? String(localized: "这个网址不是 Mailcabin 能连接的邮箱，请检查后再试。", bundle: .app), code: failure?.code)
        }
        guard let session = Self.session(in: response, for: target) else {
            throw MailboxError(status: 400, message: String(localized: "这个网址不是 Mailcabin 能连接的邮箱，请检查后再试。", bundle: .app), code: nil)
        }
        return session
    }

    static func session(in response: HTTPURLResponse, for url: URL) -> String? {
        let headers = response.allHeaderFields as? [String: String] ?? [:]
        let cookies = HTTPCookie.cookies(withResponseHeaderFields: headers, for: url)
        guard let session = cookies.first(where: { $0.name == "__Host-sid" || $0.name == "sid" })?.value, session.count == 64, session.allSatisfy(\.isHexDigit) else { return nil }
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
        public struct Conflict: Decodable, Sendable { public struct MX: Decodable, Sendable { public var content: String }
            public var mx: [MX]
            /// 「所有地址」已经转发到别处，或交给了别的程序
            public var catchAll: String?
            public var destinations: [String] { mx.map(\.content) + [catchAll].compactMap(\.self) }
        }
        public var ok: Bool
        public var domain: String?
        public var steps: [SetupStep]
        /// 正在用别的邮箱服务：要用户同意替换才继续
        public var conflict: Conflict?
        public var intercepts: [RouteIntercept]?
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

    public func connectResend(domain: String, resend: String, cloudflare: String?) async throws -> ResendResult {
        var headers = ["X-Resend-Token": resend]
        headers["X-Cloudflare-Token"] = cloudflare
        return try await call("POST", "api/domains/\(domain)/resend/connect", json: Empty(), headers: headers)
    }

    public func refreshSending(domain: String, resend: String) async throws {
        let _: Empty = try await call("POST", "api/domains/\(domain)/refresh", json: Empty(), headers: ["X-Resend-Token": resend])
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
