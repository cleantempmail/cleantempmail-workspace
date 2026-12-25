import Foundation

/// 用户自己用命令行或一键部署的邮箱：只登录使用，不更新、不移除它
public struct SelfHosted: Sendable, Hashable, Identifiable {
    /// 管理员是谁。多人共用一个 Cloudflare 账户时，认出来的邮箱可能是同事的
    public enum Owner: Sendable, Hashable {
        case me, nobody, other
        /// 首次设置时用的 API 令牌读不到用户信息，只能用密码登录
        case token
        case unknown
    }

    public var worker: String
    /// 能打开它的网址，自己的域名排在前面
    public var urls: [URL]
    public var owner: Owner
    public var id: String { worker }
    public var host: String { urls.first?.host() ?? worker }
    /// 不能用 Cloudflare 授权登录：不要把授权发给它
    public var needsPassword: Bool { owner == .other || owner == .token }

    public init(worker: String, urls: [URL], owner: Owner = .unknown) { (self.worker, self.urls, self.owner) = (worker, urls, owner) }

    /// 用刚拿到的 Cloudflare 授权登录。先确认网址打开的真是这种邮箱，才把授权发过去
    public func login(cloudflare token: String, http: any HTTPTransport) async throws -> (url: URL, login: MailboxClient.Login) {
        guard let url = await MailboxClient.firstReachable(urls, http: http) else {
            throw MailboxError(status: 0, message: String(localized: "\(host) 打不开。可能是网络问题，或者这个网址加了访问保护（例如 Cloudflare Access）。", bundle: .app), code: nil)
        }
        do {
            return (url, try await MailboxClient(url: url, session: nil, http: http).login(cloudflare: token))
        } catch let error as MailboxError where error.status == 404 || error.status == 405 {
            throw MailboxError(status: error.status, message: String(localized: "这个邮箱的版本太旧，不能用 Cloudflare 授权登录。请改用管理员密码。", bundle: .app), code: nil)
        }
    }
}

extension MailboxClient {
    /// 依次试各个网址，返回第一个打开后真是这种邮箱的
    public static func firstReachable(_ urls: [URL], http: any HTTPTransport) async -> URL? {
        struct Me: Decodable { var loggedIn: Bool; var memberLogin: Bool }
        for url in urls {
            if let (data, response) = try? await http.send(URLRequest("GET", url.appending(path: "api/me"))), response.statusCode == 200, (try? JSONDecoder().decode(Me.self, from: data)) != nil { return url }
        }
        return nil
    }
}

extension Deployer {
    /// 账户里不是由本应用开通的邮箱。名字可以随便起，所以按绑定辨认
    public func selfHosted(account: String) async throws -> [SelfHosted] {
        struct Script: Decodable { var id: String }
        let scripts: [Script] = try await api.get("accounts/\(account)/workers/scripts")
        var mailboxes: [(name: String, database: Binding)] = []
        // 每次查几个：Worker 多的账户一起查会被限流
        for start in stride(from: 0, to: scripts.count, by: 6) {
            let part = scripts[start..<min(start + 6, scripts.count)].map(\.id)
            try await withThrowingTaskGroup(of: (String, Binding)?.self) { group in
                for name in part { group.addTask { try await mailboxDatabase(account, name).map { (name, $0) } } }
                for try await found in group { if let found { mailboxes.append((found.0, found.1)) } }
            }
        }
        var out: [SelfHosted] = []
        for (name, database) in mailboxes.sorted(by: { $0.name < $1.name }) {
            var urls = try await customURLs(account, name)
            // 有自己的域名时 workers.dev 只是后备，查不到不影响登录
            if let url = urls.isEmpty ? try await workersDev(account, name) : try? await workersDev(account, name) { urls.append(url) }
            if !urls.isEmpty { out.append(SelfHosted(worker: name, urls: urls, owner: await owner(account, database: database.database_id ?? database.id))) }
        }
        return out
    }

    /// 应用开通的邮箱能用的网址。workers.dev 在有些地区打不开，自己的域名排在前面
    public func urls(of deployment: Deployment) async -> [URL] {
        ((try? await customURLs(deployment.accountID, deployment.worker)) ?? []) + [deployment.url]
    }

    func customURLs(_ account: String, _ worker: String) async throws -> [URL] {
        struct Attached: Decodable { var hostname: String; var enabled: Bool? }
        let hosts: [Attached] = try await api.get("accounts/\(account)/workers/domains", ["service": worker])
        return hosts.filter { $0.enabled != false }.map(\.hostname).sorted().map { services.customURL($0) }
    }

    private func mailboxDatabase(_ account: String, _ worker: String) async throws -> Binding? {
        struct Settings: Decodable { var bindings: [Binding]? }
        do {
            let settings: Settings = try await api.get("accounts/\(account)/workers/scripts/\(worker)/settings")
            let all = Dictionary((settings.bindings ?? []).map { ($0.name, $0) }) { first, _ in first }
            guard all["EMAIL"]?.type == "send_email", all["ASSETS"]?.type == "assets", all["WORKER_NAME"]?.type == "plain_text", all["DEPLOYED_BY"] == nil, let db = all["DB"], db.type == "d1" else { return nil }
            return db
        } catch let error as CloudflareError where error.status == 404 {
            return nil // 刚被删掉
        }
    }

    /// 发授权之前先看管理员是不是自己。查不出来时由用户决定
    private func owner(_ account: String, database: String?) async -> SelfHosted.Owner {
        struct User: Decodable { var id: String }
        struct Row: Decodable { var value: String }
        guard let database, let me = try? await api.get("user", as: User.self) else { return .unknown }
        guard let rows: [Row] = try? await query(account, database, "SELECT value FROM settings WHERE key = 'owner_user_id'") else { return .unknown }
        guard let owner = rows.first?.value else { return .nobody }
        return owner == me.id ? .me : owner.hasPrefix("token:") ? .token : .other
    }

    private func workersDev(_ account: String, _ worker: String) async throws -> URL? {
        struct Dev: Decodable { var enabled: Bool }
        let dev: Dev = try await api.get("accounts/\(account)/workers/scripts/\(worker)/subdomain")
        guard dev.enabled, let subdomain = try await accountSubdomain(account) else { return nil }
        return services.mailboxURL(worker, subdomain)
    }
}
