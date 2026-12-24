import Foundation

/// 收信规则：新邮件到达时由邮箱服务检查，符合条件就自动处理。只对之后收到的邮件生效。
/// 字段名和取值用服务端的原文保存：以后服务端多了新的条件或动作，旧版应用也能显示，保存时不会弄丢
public struct MailRule: Sendable, Identifiable, Equatable {
    public struct Condition: Codable, Sendable, Hashable {
        public var field: String
        public var op: String
        public var value: String

        public init(_ field: Field, _ op: Op = .contains, _ value: String = "") { (self.field, self.op, self.value) = (field.rawValue, op.rawValue, value) }

        public var kind: Field? { get { Field(rawValue: field) } set { field = newValue?.rawValue ?? field } }
        public var test: Op? { get { Op(rawValue: op) } set { op = newValue?.rawValue ?? op } }
        /// 「有附件」不需要填内容，其他都要
        public var isComplete: Bool { kind == .attachment || !value.trimmingCharacters(in: .whitespaces).isEmpty }

        private enum Keys: String, CodingKey { case field, op, value }
        public init(from decoder: any Decoder) throws {
            let c = try decoder.container(keyedBy: Keys.self)
            field = try c.decode(String.self, forKey: .field)
            op = (try? c.decode(String.self, forKey: .op)) ?? "contains"
            value = (try? c.decode(String.self, forKey: .value)) ?? ""
        }
        public func encode(to encoder: any Encoder) throws {
            var c = encoder.container(keyedBy: Keys.self)
            try c.encode(field, forKey: .field)
            try c.encode(op, forKey: .op)
            try c.encode(kind == .attachment && value.isEmpty ? "true" : value, forKey: .value)
        }
    }

    public enum Field: String, Sendable, CaseIterable { case from, to, subject, body, attachment = "has_attachment" }
    public enum Op: String, Sendable, CaseIterable { case contains, excludes = "not_contains", equals, starts, ends }
    public enum Flag: String, Sendable, CaseIterable { case archive, read, star, mute, spam }

    public var id: String
    public var name: String
    public var enabled: Bool
    /// 满足全部条件；false 是满足任意一个
    public var matchAll: Bool
    public var conditions: [Condition]
    public var labels: [String]
    public var flags: Set<Flag>
    /// 转发到这个地址，必须是 Cloudflare 里验证过的
    public var forward: String
    public var sort: Int
    public var hits: Int

    public init(id: String = UUID().uuidString.lowercased(), name: String = "", conditions: [Condition] = [Condition(.from)]) {
        (self.id, self.name, self.conditions) = (id, name, conditions)
        (enabled, matchAll, labels, flags, forward, sort, hits) = (true, true, [], [], "", 0, 0)
    }

    /// 从一封邮件建规则：默认按发件人
    public init(like message: MailMessage) { self.init(conditions: [Condition(.from, .equals, message.sender.address)]) }

    public var hasAction: Bool { !labels.isEmpty || !flags.isEmpty || !forward.trimmingCharacters(in: .whitespaces).isEmpty }

    /// 保存前整理：去掉没填的条件和多余空格
    public var cleaned: MailRule {
        var rule = self
        rule.conditions = conditions.filter(\.isComplete).map {
            var c = $0
            c.value = c.value.trimmingCharacters(in: .whitespaces)
            return c
        }
        rule.name = name.trimmingCharacters(in: .whitespaces)
        rule.forward = forward.trimmingCharacters(in: .whitespaces).lowercased()
        return rule
    }
}

extension MailRule: Codable {
    private enum Keys: String, CodingKey { case id, name, enabled, match_all, conditions, actions, sort, hits }
    private struct Name: CodingKey {
        var stringValue: String
        var intValue: Int? { nil }
        init(_ s: String) { stringValue = s }
        init?(stringValue s: String) { stringValue = s }
        init?(intValue _: Int) { nil }
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: Keys.self)
        // 服务端存的是 0/1，有的接口给 true/false
        func flag(_ key: Keys) -> Bool {
            if let on = try? c.decode(Bool.self, forKey: key) { return on }
            return (try? c.decode(Int.self, forKey: key)) != 0 // 缺这个字段时按开启算
        }
        id = try c.decode(String.self, forKey: .id)
        name = (try? c.decode(String.self, forKey: .name)) ?? ""
        enabled = flag(.enabled)
        matchAll = flag(.match_all)
        conditions = (try? c.decode([Condition].self, forKey: .conditions)) ?? []
        sort = (try? c.decode(Int.self, forKey: .sort)) ?? 0
        hits = (try? c.decode(Int.self, forKey: .hits)) ?? 0
        let a = try? c.nestedContainer(keyedBy: Name.self, forKey: .actions)
        labels = (try? a?.decode([String].self, forKey: Name("labels"))) ?? []
        forward = (try? a?.decode(String.self, forKey: Name("forward"))) ?? ""
        flags = Set(Flag.allCases.filter { (try? a?.decode(Bool.self, forKey: Name($0.rawValue))) == true })
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: Keys.self)
        try c.encode(id, forKey: .id)
        try c.encode(name, forKey: .name)
        try c.encode(enabled, forKey: .enabled)
        try c.encode(matchAll, forKey: .match_all)
        try c.encode(conditions, forKey: .conditions)
        try c.encode(sort, forKey: .sort)
        var a = c.nestedContainer(keyedBy: Name.self, forKey: .actions)
        try a.encode(labels, forKey: Name("labels"))
        for flag in Flag.allCases where flags.contains(flag) { try a.encode(true, forKey: Name(flag.rawValue)) }
        if !forward.isEmpty { try a.encode(forward, forKey: Name("forward")) }
    }
}

/// 屏蔽名单里的一条：完整地址，或「@域名」
public struct BlockedSender: Decodable, Sendable, Identifiable, Equatable {
    public enum Action: String, Codable, Sendable, CaseIterable { case spam, reject }
    public var pattern: String
    public var action: Action
    public var created_at: Double
    public var id: String { pattern }

    public init(pattern: String, action: Action = .spam, created_at: Double = Date().timeIntervalSince1970) {
        (self.pattern, self.action, self.created_at) = (pattern, action, created_at)
    }

    /// 用户输入的地址或域名：「github.com」「@github.com」「a@github.com」都行。看不懂的返回 nil
    public static func pattern(from text: String) -> String? {
        let raw = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let input = MailAddress(parsing: raw)?.address ?? raw
        let name = /[a-z0-9]([a-z0-9-]*[a-z0-9])?(\.[a-z0-9]([a-z0-9-]*[a-z0-9])?)+/
        if input.wholeMatch(of: name) != nil { return "@" + input }
        if input.hasPrefix("@"), input.dropFirst().wholeMatch(of: name) != nil { return input }
        let parts = input.split(separator: "@", omittingEmptySubsequences: false)
        guard parts.count == 2, !parts[0].isEmpty, !parts[0].contains(where: \.isWhitespace), parts[1].wholeMatch(of: name) != nil else { return nil }
        return input
    }

    public func covers(_ address: String) -> Bool {
        let a = address.lowercased()
        return pattern == a || (pattern.hasPrefix("@") && a.hasSuffix(pattern))
    }

    /// 很多人共用的邮箱服务：不提供「屏蔽整个域名」，否则会误伤一大片
    public static func isShared(domain: String) -> Bool { shared.contains(domain.lowercased()) }
    private static let shared: Set<String> = [
        "gmail.com", "googlemail.com", "outlook.com", "hotmail.com", "live.com", "msn.com", "icloud.com", "me.com", "mac.com", "yahoo.com", "ymail.com", "aol.com",
        "proton.me", "protonmail.com", "gmx.com", "gmx.de", "mail.com", "mail.ru", "yandex.com", "yandex.ru", "zoho.com", "naver.com", "daum.net",
        "qq.com", "foxmail.com", "163.com", "126.com", "yeah.net", "sina.com", "sina.cn", "sohu.com", "139.com", "189.cn", "aliyun.com",
    ]
}

extension MailboxClient {
    public func rules() async throws -> [MailRule] { try await call("GET", "api/rules") }
    public func save(_ rule: MailRule) async throws { let _: Empty = try await call("PUT", "api/rules/\(rule.id)", json: rule) }
    public func deleteRule(_ id: String) async throws { let _: Empty = try await call("DELETE", "api/rules/\(id)") }

    public func blocked() async throws -> [BlockedSender] { try await call("GET", "api/blocklist") }
    /// 已经在名单里的会改成新的处理方式
    public func block(_ pattern: String, action: BlockedSender.Action = .spam) async throws {
        struct Body: Encodable { var pattern: String; var action: BlockedSender.Action }
        let _: Empty = try await call("POST", "api/blocklist", json: Body(pattern: pattern, action: action))
    }
    public func unblock(_ pattern: String) async throws { let _: Empty = try await call("DELETE", "api/blocklist/\(pattern)") }
}
