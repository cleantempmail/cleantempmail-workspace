import Foundation

/// 主应用和通知扩展共用的存储：钥匙串分组和 App Group 的名字写在各自的 Info.plist 里
public struct SharedStore: Sendable {
    public let mailbox: KeychainItem<MailboxAccount>
    private let group: String?

    public init(bundle: Bundle = .main) {
        let keychain = (bundle.object(forInfoDictionaryKey: "KeychainGroup") as? String)?.nonEmpty
        group = (bundle.object(forInfoDictionaryKey: "AppGroup") as? String)?.nonEmpty
        mailbox = KeychainItem(service: "mailcabin", account: "mailbox", group: keychain)
    }

    /// 测试用：单独的设置空间
    init(testing suite: String) {
        group = suite
        mailbox = KeychainItem(service: "mailcabin-test", account: suite, group: nil)
    }

    private var defaults: UserDefaults? { group.flatMap(UserDefaults.init(suiteName:)) }

    /// 上次在应用里看收件箱的时间：通知只说这之后到的邮件
    public var lastSeen: Date {
        get { defaults?.object(forKey: "lastSeen") as? Date ?? Date().addingTimeInterval(-3600) }
        nonmutating set { defaults?.set(newValue, forKey: "lastSeen") }
    }

    /// 主应用正在用的界面语言，通知扩展跟着用
    public var language: String? {
        get { defaults?.string(forKey: "language") }
        nonmutating set { defaults?.set(newValue, forKey: "language") }
    }

    /// 通知里显示发件人、主题和正文开头。关掉后只显示「有新邮件」
    public var showsPreview: Bool {
        get { defaults?.object(forKey: "showsPreview") as? Bool ?? true }
        nonmutating set { defaults?.set(newValue, forKey: "showsPreview") }
    }

    /// 已经发过通知的邮件，避免同一封提两次
    public var shown: Set<String> { Set(defaults?.stringArray(forKey: "shown") ?? []) }
    public func markShown(_ id: String) {
        defaults?.set(((defaults?.stringArray(forKey: "shown") ?? []).filter { $0 != id } + [id]).suffix(100).map(\.self), forKey: "shown")
    }
}

extension MailboxAccount {
    /// 按优先顺序：自己域名下的网址（在 workers.dev 打不开的地区也能用），然后是 workers.dev
    public var urls: [URL] { [customURL, deployment.url].compactMap(\.self) }

    /// 依次尝试各个网址，前一个连不上才换下一个。服务端明确返回的错误不换
    public func withClient<T: Sendable>(_ http: any HTTPTransport, _ body: @Sendable (MailboxClient) async throws -> T) async throws -> T {
        var last: any Error = URLError(.cannotConnectToHost)
        for url in urls {
            do {
                return try await body(MailboxClient(url: url, session: session, http: http))
            } catch let error as URLError where error.code != .cancelled {
                last = error
            } catch let error as MailboxError where url != deployment.url && (error.status == 404 || error.status >= 520) {
                last = error // 自己域名的网址刚加上，证书和路由还没生效
            }
        }
        throw last
    }
}

extension DomainInspector {
    /// Cloudflare 免费账户只能发给已验证的地址；付费账户可以发给任何人。查不到时按不受限处理，发送失败时服务端会说明原因
    public func canSendToAnyone(account: String) async -> Bool {
        struct Limits: Decodable { var recipient_mode: String? }
        guard let limits: Limits = try? await api.get("accounts/\(account)/email/sending/limits"), let mode = limits.recipient_mode else { return true }
        return mode == "arbitrary"
    }
}
