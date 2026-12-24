import Foundation

// 管理邮箱：域名、地址、成员、防垃圾、投递、存储、系统状态、设备

/// 数据库里用 0/1 存的开关；有的接口给 true/false，缺字段时按关闭算
@propertyWrapper
public struct Flag01: Codable, Sendable, Hashable {
    public var wrappedValue: Bool
    public init(wrappedValue: Bool) { self.wrappedValue = wrappedValue }
    public init(from decoder: any Decoder) throws {
        let c = try decoder.singleValueContainer()
        wrappedValue = (try? c.decode(Bool.self)) ?? ((try? c.decode(Double.self)) ?? 0 != 0)
    }
    public func encode(to encoder: any Encoder) throws {
        var c = encoder.singleValueContainer()
        try c.encode(wrappedValue)
    }
}

extension KeyedDecodingContainer {
    func decode(_: Flag01.Type, forKey key: Key) throws -> Flag01 { try decodeIfPresent(Flag01.self, forKey: key) ?? Flag01(wrappedValue: false) }
}

/// 登录的是谁、能做什么
public struct Me: Codable, Sendable, Equatable {
    public var role: String?
    public var email: String?
    /// 服务器上有可用的 Cloudflare 授权，能管理域名
    public var canManage: Bool?
    public var ai: Bool?
    /// 1.3.0 起才有
    public var version: String?
    public var isAdmin: Bool { role != "member" }

    /// 设备列表和扫码登录是 1.3.0 加的
    public var hasDevices: Bool { version.map { $0.compare("1.3.0", options: .numeric) != .orderedAscending } ?? false }
    /// 网页版登录页能不能显示二维码
    public var hasWebLogin: Bool { version.map { $0.compare("1.4.0", options: .numeric) != .orderedAscending } ?? false }
}

/// 没登录时能看到的信息，用来判断一个网址是不是能连接的邮箱
public struct MailboxGreeting: Decodable, Sendable, Equatable {
    public var loggedIn: Bool
    public var unclaimed: Bool
    public var passwordLogin: Bool
    public var memberLogin: Bool
}

// MARK: 域名

public struct MailZone: Decodable, Sendable, Identifiable, Hashable {
    public var id: String
    public var name: String
    public var configured: Bool
}

/// 优先于「所有地址」的规则：这些地址的邮件不会进来
public struct RouteIntercept: Codable, Sendable, Hashable {
    public var to: String
    public var action: String
    public var target: [String]?
}

public struct HealthItem: Decodable, Sendable, Hashable {
    public var key: String
    public var label: String
    public var ok: Bool
    public var detail: String?
    public var fixable: Bool?
}

extension MailDomain {
    public var intercepts: [RouteIntercept] { route_intercepts.flatMap { try? JSONDecoder().decode([RouteIntercept].self, from: Data($0.utf8)) } ?? [] }
}

public enum SendProvider: String, Sendable, CaseIterable { case cloudflare, resend }

// MARK: 地址

public struct MailboxAddress: Codable, Sendable, Identifiable, Hashable {
    public var address: String
    public var domain: String
    public var note: String?
    public var color: String?
    /// 不发通知
    @Flag01 public var muted: Bool
    /// 停用：以后的来信直接拒收
    @Flag01 public var blocked: Bool
    public var total: Int
    public var unread: Int
    public var spam_count: Int
    public var last_at: Double
    public var id: String { address }

    public init(address: String, domain: String, note: String? = nil, color: String? = nil, muted: Bool = false, blocked: Bool = false, total: Int = 0, unread: Int = 0, spam_count: Int = 0, last_at: Double = 0) {
        (self.address, self.domain, self.note, self.color) = (address, domain, note, color)
        (self.muted, self.blocked) = (muted, blocked)
        (self.total, self.unread, self.spam_count, self.last_at) = (total, unread, spam_count, last_at)
    }
}

// MARK: 成员

public struct MailMember: Codable, Sendable, Identifiable, Hashable {
    public struct Scope: Codable, Sendable, Hashable {
        public var all: Bool
        public var domains: [String]
        public var addresses: [String]
        public init(all: Bool = false, domains: [String] = [], addresses: [String] = []) { (self.all, self.domains, self.addresses) = (all, domains, addresses) }
        public var isEmpty: Bool { !all && domains.isEmpty && addresses.isEmpty }
    }
    public var id: String
    public var email: String
    public var name: String?
    public var scope: Scope
    @Flag01 public var disabled: Bool
    public var last_login_at: Double?

    public init(id: String = UUID().uuidString.lowercased(), email: String = "", name: String? = nil, scope: Scope = Scope(), disabled: Bool = false) {
        (self.id, self.email, self.name, self.scope) = (id, email, name, scope)
        self.disabled = disabled
    }
}

// MARK: 设置

public struct MailboxSettings: Codable, Sendable, Equatable {
    public var resendConfigured: Bool?
    /// 保存的密钥只能发信：再接一个域名要重新授权
    public var resendSendOnly: Bool?
    public var trustedSenders: [String]
    public var spamScore: String?
    public var aiSpam: Bool?
    public var systemFrom: String?
    public var memberLogin: Bool?
    public var analyticsScope: Bool?
}

/// 只带要改的那一项
public enum SettingChange: Encodable, Sendable {
    case spamScore(String?), aiSpam(Bool), memberLogin(Bool), systemFrom(String), trust(String), untrust(String)
    private enum Keys: String, CodingKey { case spamScore, aiSpam, memberLogin, systemFrom, trustSender, untrustSender }
    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: Keys.self)
        switch self {
        case .spamScore(let v): try c.encode(v, forKey: .spamScore)
        case .aiSpam(let on): try c.encode(on, forKey: .aiSpam)
        case .memberLogin(let on): try c.encode(on, forKey: .memberLogin)
        case .systemFrom(let v): try c.encode(v, forKey: .systemFrom)
        case .trust(let v): try c.encode(v, forKey: .trustSender)
        case .untrust(let v): try c.encode(v, forKey: .untrustSender)
        }
    }
}

// MARK: 投递、存储、系统

/// 因为退信或投诉，Cloudflare 不再投递的收件人
public struct Suppression: Decodable, Sendable, Identifiable, Hashable {
    public var id: String
    public var address: String
    public var reason: String
    private enum Keys: String, CodingKey { case id, email, address, recipient, reason, type }
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: Keys.self)
        func text(_ keys: Keys...) -> String { keys.lazy.compactMap { try? c.decodeIfPresent(String.self, forKey: $0) }.first ?? "" }
        address = text(.email, .address, .recipient)
        id = text(.id).nonEmpty ?? address
        reason = text(.reason, .type)
    }
    public init(id: String, address: String, reason: String) { (self.id, self.address, self.reason) = (id, address, reason) }
}

public struct StorageUsage: Decodable, Sendable, Equatable {
    public struct Domain: Decodable, Sendable, Identifiable, Equatable {
        public var domain: String
        public var n: Int
        public var bytes: Int64
        public var trash: Int?
        public var spam: Int?
        public var id: String { domain }
    }
    public struct Lite: Decodable, Sendable, Equatable { public var d1Bytes: Int64; public var kvBytes: Int64 }
    public var mode: String
    public var domains: [Domain]
    /// 免绑卡存储的用量，只有管理员看得到
    public var lite: Lite?
}

public struct SystemStatus: Decodable, Sendable, Equatable {
    public struct Version: Decodable, Sendable, Equatable { public var version: String; public var latest: String?; public var updateAvailable: Bool }
    public struct Event: Decodable, Sendable, Identifiable, Equatable {
        public struct Detail: Decodable, Sendable, Equatable { public var from, to, subject, error, task, path: String? }
        public var id: Int
        public var kind: String
        public var detail: Detail?
        public var created_at: Double
    }
    public struct Usage: Decodable, Sendable, Equatable {
        public var error: String?
        public var d1RowsRead: Int?
        public var d1RowsWritten: Int?
        public var workersRequests: Int?
    }
    public struct Limits: Decodable, Sendable, Equatable { public var d1RowsRead, d1RowsWritten, workersRequests: Int }
    public var version: Version
    public var pending: Int
    public var events: [Event]
    public var usage: Usage?
    public var limits: Limits
}

public struct SystemAlert: Decodable, Sendable, Identifiable, Equatable {
    public var key: String
    public var level: String
    public var text: String
    public var id: String { key }
}

// MARK: 账户

public struct AccountSecurity: Decodable, Sendable, Equatable {
    public struct Passkey: Decodable, Sendable, Identifiable, Equatable { public var id: String; public var name: String?; public var created_at: Double; public var last_used_at: Double? }
    public var hasPassword: Bool
    public var passkeys: [Passkey]
    public var cfToken: Bool
    public var cfTokenMissing: [String]
}

public struct SignedInDevice: Decodable, Sendable, Identifiable, Equatable {
    public var id: String
    public var device: String?
    public var created_at: Double
    public var last_seen_at: Double?
    public var push: Bool
    public var current: Bool
}

/// 登录二维码里的内容：邮箱网址和一次性代码
public struct PairingCode: Sendable, Equatable, Identifiable {
    public var server: URL
    public var code: String
    public var id: String { code }

    public init?(_ text: String) {
        guard let parts = URLComponents(string: text.trimmingCharacters(in: .whitespacesAndNewlines)), parts.scheme?.lowercased() == "mailcabin", parts.host == "pair" else { return nil }
        func value(_ name: String) -> String { parts.queryItems?.first { $0.name == name }?.value ?? "" }
        guard let server = MailboxClient.address(from: value("u")), value("c").wholeMatch(of: /[0-9a-f]{64}/) != nil else { return nil }
        (self.server, code) = (server, value("c"))
    }
}

/// 网页版登录页上的二维码：手机确认后，那个页面就登录。code 是页面随机数的哈希，看到二维码的人不能用它登录
public struct WebLoginCode: Sendable, Equatable, Identifiable {
    public var server: URL
    public var code: String
    /// 例如「Chrome · macOS」。二维码里的字谁都能写，只认得出的名字才显示
    public var browser: String?
    public var id: String { code }

    private static let known: Set<String> = ["Chrome", "Safari", "Firefox", "Edge", "macOS", "Windows", "Linux", "iPhone", "Android"]

    public init?(_ text: String) {
        guard let parts = URLComponents(string: text.trimmingCharacters(in: .whitespacesAndNewlines)), parts.scheme?.lowercased() == "mailcabin", parts.host == "web" else { return nil }
        func value(_ name: String) -> String { parts.queryItems?.first { $0.name == name }?.value ?? "" }
        guard let server = MailboxClient.address(from: value("u")), value("c").wholeMatch(of: /[0-9a-f]{64}/) != nil else { return nil }
        let names = value("d").split(separator: ";").map { $0.trimmingCharacters(in: .whitespaces) }.filter(Self.known.contains)
        (self.server, code, browser) = (server, value("c"), names.isEmpty ? nil : names.joined(separator: " · "))
    }

    /// 是不是这个邮箱的网页版（自己域名的网址或 workers.dev 都算）
    public func belongs(to account: MailboxAccount) -> Bool {
        account.urls.contains { $0.host()?.lowercased() == server.host()?.lowercased() && $0.port == server.port }
    }
}

extension MailboxClient {
    /// 管理域名时带上手机里的 Cloudflare 授权；网页版部署的邮箱用它自己保存的令牌，不需要
    public func authorizing(cloudflare token: String?) -> MailboxClient {
        var copy = self
        copy.cloudflare = token
        return copy
    }

    public func me() async throws -> Me { try await call("GET", "api/me") }
    public func greeting() async throws -> MailboxGreeting { try await call("GET", "api/me") }

    // MARK: 域名

    /// 账户里全部域名，标明哪些已经接通
    public func zones() async throws -> [MailZone] { try await call("GET", "api/zones") }
    public func addDomain(zone: String, replaceMX: Bool) async throws -> DomainResult {
        struct Body: Encodable { var zoneId: String; var replaceMx: Bool }
        return try await call("POST", "api/domains", json: Body(zoneId: zone, replaceMx: replaceMX))
    }
    /// 以前设置的转发恢复原样，已收到的邮件保留
    public func removeDomain(_ name: String, releaseResend: Bool) async throws {
        let _: Empty = try await call("DELETE", "api/domains/\(name)", query: releaseResend ? ["resend": "1"] : [:])
    }
    public func setSending(domain: String, provider: SendProvider) async throws -> [SetupStep] {
        struct Body: Encodable { var provider: String }
        struct Reply: Decodable { var steps: [SetupStep] }
        let reply: Reply = try await call("POST", "api/domains/\(domain)/sending", json: Body(provider: provider.rawValue))
        return reply.steps
    }
    public func setFallback(domain: String, enabled: Bool) async throws {
        struct Body: Encodable { var enabled: Bool }
        struct Reply: Decodable { var ok: Bool; var detail: String? }
        let reply: Reply = try await call("POST", "api/domains/\(domain)/fallback", json: Body(enabled: enabled))
        if !reply.ok { throw MailboxError(status: 400, message: reply.detail ?? "", code: nil) }
    }
    public func releaseResend(domain: String) async throws -> String {
        struct Reply: Decodable { var detail: String }
        let reply: Reply = try await call("POST", "api/domains/\(domain)/resend/release", json: Empty())
        return reply.detail
    }
    public func refreshSending(domain: String) async throws { let _: Empty = try await call("POST", "api/domains/\(domain)/refresh", json: Empty()) }
    public func health(domain: String) async throws -> [HealthItem] { try await call("GET", "api/domains/\(domain)/health") }
    public func fix(domain: String) async throws -> [HealthItem] { try await call("POST", "api/domains/\(domain)/fix", json: Empty()) }

    // MARK: 地址

    public func addresses() async throws -> [MailboxAddress] { try await call("GET", "api/addresses") }
    public func save(_ address: MailboxAddress, admin: Bool) async throws {
        struct Body: Encodable {
            var note, color: String?
            var muted: Bool
            var blocked: Bool?
            enum Keys: String, CodingKey { case note, color, muted, blocked }
            func encode(to encoder: any Encoder) throws {
                var c = encoder.container(keyedBy: Keys.self)
                try c.encode(note, forKey: .note) // 清空时要明确传 null
                try c.encode(color, forKey: .color)
                try c.encode(muted, forKey: .muted)
                try c.encodeIfPresent(blocked, forKey: .blocked)
            }
        }
        let _: Empty = try await call("PATCH", "api/addresses/\(address.address)", json: Body(note: address.note?.nonEmpty, color: address.color, muted: address.muted, blocked: admin ? address.blocked : nil))
    }

    // MARK: 模板

    public func save(_ template: MailTemplate) async throws { let _: Empty = try await call("PUT", "api/templates/\(template.id)", json: template) }
    public func deleteTemplate(_ id: String) async throws { let _: Empty = try await call("DELETE", "api/templates/\(id)") }

    // MARK: 成员

    public func members() async throws -> [MailMember] { try await call("GET", "api/members") }
    public func save(_ member: MailMember) async throws { let _: Empty = try await call("PUT", "api/members/\(member.id)", json: member) }
    public func deleteMember(_ id: String) async throws { let _: Empty = try await call("DELETE", "api/members/\(id)") }
    /// 发一封带登录链接的邀请邮件，7 天有效
    public func invite(member id: String) async throws { let _: Empty = try await call("POST", "api/members/\(id)/invite", json: Empty()) }

    // MARK: 设置和投递

    public func settings() async throws -> MailboxSettings { try await call("GET", "api/settings") }
    public func change(_ setting: SettingChange) async throws { let _: Empty = try await call("PUT", "api/settings", json: setting) }

    public struct DeliveryRefresh: Decodable, Sendable { public var updated: Int; public var needsScope: Bool? }
    public func refreshDelivery() async throws -> DeliveryRefresh { try await call("POST", "api/delivery/refresh", json: Empty()) }
    public func suppressions() async throws -> [Suppression] { try await call("GET", "api/suppressions") }
    public func deleteSuppression(_ id: String) async throws { let _: Empty = try await call("DELETE", "api/suppressions/\(id)") }

    // MARK: 存储、导出、系统

    public func storage() async throws -> StorageUsage { try await call("GET", "api/storage") }

    public struct ExportSummary: Decodable, Sendable, Equatable { public var total: Int; public var bytes: Int64; public var pages: Int }
    public func exportSummary() async throws -> ExportSummary { try await call("GET", "api/export") }
    /// mbox 的一份（每份最多 300 封）
    public func exportPage(_ page: Int) async throws -> Data { try await bytes("api/export.mbox", query: ["page": "\(page)"]).data }

    public func systemStatus(fresh: Bool = false) async throws -> SystemStatus { try await call("GET", "api/system/status", query: fresh ? ["fresh": "1"] : [:]) }
    public func systemAlerts() async throws -> [SystemAlert] {
        struct Reply: Decodable { var alerts: [SystemAlert] }
        let reply: Reply = try await call("GET", "api/system/alerts")
        return reply.alerts
    }
    public func clearEvents() async throws { let _: Empty = try await call("POST", "api/system/events/clear", json: Empty()) }

    // MARK: 账户和设备

    public func security() async throws -> AccountSecurity { try await call("GET", "api/account") }
    /// 其他设备会退出登录
    public func setPassword(current: String, next: String) async throws {
        struct Body: Encodable { var current, next: String }
        let _: Empty = try await call("PUT", "api/account/password", json: Body(current: current, next: next))
    }
    public func deletePasskey(_ id: String) async throws { let _: Empty = try await call("DELETE", "api/account/passkeys/\(id)") }
    /// 在 Cloudflare 里给令牌补上权限后重新检查，返回还缺少的
    public func recheckToken() async throws -> [String] {
        struct Reply: Decodable { var missing: [String] }
        let reply: Reply = try await call("POST", "api/account/cf-token/check", json: Empty())
        return reply.missing
    }

    public func devices() async throws -> [SignedInDevice] { try await call("GET", "api/devices") }
    public func removeDevice(_ id: String) async throws { let _: Empty = try await call("DELETE", "api/devices/\(id)") }
    public func removeOtherDevices() async throws { let _: Empty = try await call("POST", "api/devices/revoke-others", json: Empty()) }

    public struct Pairing: Decodable, Sendable, Equatable { public var url: String; public var expiresIn: Double }
    public func newPairing() async throws -> Pairing { try await call("POST", "api/pair", json: Empty()) }

    /// 让网页版的登录页登录
    public func confirmWebLogin(_ code: String) async throws {
        struct Body: Encodable { var code: String }
        let _: Empty = try await call("POST", "api/web-login", json: Body(code: code))
    }

    // MARK: 登录

    /// 用二维码里的一次性代码登录
    public func login(pairing code: String) async throws -> (session: String, email: String?) {
        struct Body: Encodable { var code: String }
        struct Reply: Decodable { var session: String; var email: String? }
        let reply: Reply = try await call("POST", "auth/pair", json: Body(code: code))
        return (reply.session, reply.email)
    }

    /// 给成员发登录邮件。不管这个人是不是成员，服务端都返回成功
    public func sendLoginLink(to email: String) async throws {
        struct Body: Encodable { var email: String }
        let _: Empty = try await call("POST", "auth/magic", json: Body(email: email))
    }

    /// 登录邮件里的链接：https://网址/auth/magic/代码
    public static func loginLink(from text: String) -> (server: URL, token: String)? {
        guard let match = text.firstMatch(of: /https?:\/\/[^\s\/]+\/auth\/magic\/([0-9a-f]{64})/), let server = address(from: String(match.0)) else { return nil }
        return (server, String(match.1))
    }
    public func login(link token: String) async throws -> String {
        let target = url.appending(path: "auth/magic/\(token)")
        let (data, response) = try await http.send(URLRequest("POST", target))
        if let session = Self.session(in: response, for: target) { return session }
        throw MailboxError(status: response.statusCode, message: response.statusCode < 500 ? String(decoding: data.prefix(300), as: UTF8.self) : "", code: nil)
    }

    /// 邮箱地址或网址都行：先试用户写的，再试这个域名下常用的网址，返回真正能连接的那个
    public static func discover(_ input: String, http: any HTTPTransport) async -> URL? {
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let domain = text.contains("@") ? String(text.split(separator: "@").last ?? "") : nil
        let hosts = domain.map { d in ["mail", "mailcabin", "inbox", "web", "webmail", "email", "box"].map { "\($0).\(d)" } + [d] } ?? [text]
        let candidates = hosts.compactMap(address(from:))
        return await withTaskGroup(of: (Int, URL)?.self) { group in
            for (i, url) in candidates.enumerated() {
                group.addTask { (try? await MailboxClient(url: url, session: nil, http: http).greeting()) == nil ? nil : (i, url) }
            }
            var best: (Int, URL)?
            for await found in group { if let found, found.0 < best?.0 ?? .max { best = found } }
            return best?.1
        }
    }
}
