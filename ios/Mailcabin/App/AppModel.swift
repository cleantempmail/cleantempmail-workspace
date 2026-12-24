import MailcabinCore
import Observation
import SwiftUI
import UserNotifications

/// 打开系统的授权网页，返回回调网址
typealias Authenticate = @MainActor (_ url: URL, _ scheme: String) async throws -> URL

/// 整个应用共用的状态：连着哪个邮箱、Cloudflare 授权
@MainActor @Observable
final class AppModel {
    let config: AppConfig
    @ObservationIgnored let http: any HTTPTransport = URLSessionTransport()
    /// 演示邮箱：每次进入都从头开始
    @ObservationIgnored private lazy var demo = DemoTransport(chinese: Self.inChinese)
    @ObservationIgnored private var cloudflare: OAuthSession?
    @ObservationIgnored let store = SharedStore()
    @ObservationIgnored let cache = MailCache()
    @ObservationIgnored private let cloudflareItem = KeychainItem<OAuthTokens>(service: "mailcabin", account: "cloudflare")

    private(set) var account: MailboxAccount?
    /// 会话失效（改了密码、在别处退出），要重新登录
    private(set) var loginExpired = false
    /// 域名还没生效：收件箱顶部提示正在等
    var waitingForDomain = UserDefaults.standard.bool(forKey: "waitingForDomain") {
        didSet { UserDefaults.standard.set(waitingForDomain, forKey: "waitingForDomain") }
    }

    init(config: AppConfig = .current) {
        self.config = config
        forgetPreviousInstall()
        account = store.mailbox.load()
        MailboxClient.device = "\(UIDevice.current.model); \(UIDevice.current.systemName) \(UIDevice.current.systemVersion)"
    }

    /// 界面用的是中文还是英文
    nonisolated static var inChinese: Bool { Bundle.main.preferredLocalizations.first?.hasPrefix("zh") ?? true }

    /// 删除应用时 iOS 不会清除钥匙串。重装后第一次打开先清掉旧的登录，和用户以为的「删了就退出了」一致。
    /// 手机重启后还没解锁时读不到设置，这时不能误判成刚安装
    private func forgetPreviousInstall() {
        guard UIApplication.shared.isProtectedDataAvailable, !UserDefaults.standard.bool(forKey: "installed") else { return }
        store.mailbox.delete()
        cloudflareItem.delete()
        UserDefaults.standard.set(true, forKey: "installed")
    }

    // MARK: 邮箱

    func connect(_ account: MailboxAccount) {
        store.mailbox.save(account)
        store.lastSeen = Date()
        loginExpired = false
        self.account = account
    }

    /// 要不要自动显示邮件里的图片（经用户自己的邮箱代理）
    var remoteImages: Bool { UserDefaults.standard.object(forKey: "remoteImages") as? Bool ?? true }

    func noticeLogin(_ error: any Error) {
        if (error as? MailboxError)?.needsLogin == true { loginExpired = true }
    }

    /// 用网址（或这个邮箱里的任意地址）和管理员密码连接已有的邮箱
    func connectExisting(address: String, password: String) async throws {
        let url = try await findServer(address)
        try await enter(url, session: MailboxClient(url: url, session: nil, http: http).login(password: password))
    }

    /// 扫码登录：二维码是另一台已登录的设备上生成的
    func connect(_ pairing: PairingCode) async throws {
        let login = try await MailboxClient(url: pairing.server, session: nil, http: http).login(pairing: pairing.code)
        try await enter(pairing.server, session: login.session, email: login.email)
    }

    /// 成员：登录邮件里的链接
    func connect(link: (server: URL, token: String)) async throws {
        try await enter(link.server, session: MailboxClient(url: link.server, session: nil, http: http).login(link: link.token))
    }

    func sendLoginLink(address: String, email: String) async throws {
        try await MailboxClient(url: findServer(address.isEmpty ? email : address), session: nil, http: http).sendLoginLink(to: email)
    }

    private func findServer(_ address: String) async throws -> URL {
        if let url = await MailboxClient.discover(address, http: http) { return url }
        throw MailboxError(status: 400, message: String(localized: "没有找到你的邮箱。请填平时打开网页版邮箱的网址，例如 mail.example.com。"), code: nil)
    }

    func enterDemo() {
        demo = DemoTransport(chinese: Self.inChinese)
        connect(DemoTransport.account)
    }
    var isDemo: Bool { account?.isDemo == true }

    private func enter(_ url: URL, session: String, email: String? = nil) async throws {
        let domains = try await MailboxClient(url: url, session: session, http: http).domains()
        // 默认用能发信的域名。自己部署的邮箱怎么发信由网页版设置，这里不判断限制，发不出去时服务端会说明原因
        let domain = domains.first { $0.send_provider != "none" } ?? domains.first
        connect(MailboxAccount(deployment: .existing(url), domain: domain?.name, email: email, canSendToAnyone: true, session: session))
    }

    /// 请求放在独立的任务里：SwiftUI 重画或切换页面时会取消视图的任务，
    /// 请求跟着断掉的话，页面回来后不会重新加载，就一直转圈
    func call<T: Sendable>(_ body: @escaping @Sendable (MailboxClient) async throws -> T) async throws -> T {
        guard let account else { throw OAuthError.expired }
        let http: any HTTPTransport = account.isDemo ? demo : http
        return try await Task { try await account.withClient(http, body) }.value
    }

    /// 管理域名要用 Cloudflare 授权：手机里有就带上，没有时由邮箱用它自己保存的令牌
    func manage<T: Sendable>(_ body: @escaping @Sendable (MailboxClient) async throws -> T) async throws -> T {
        let token = try? await cloudflareSession()?.accessToken()
        return try await call { try await body($0.authorizing(cloudflare: token)) }
    }

    /// 进收件箱时域名还没生效：继续查，生效后去掉提示
    func checkDomainIsLive() async {
        guard waitingForDomain, let domain = account?.domain else { return }
        let api = CloudflareAPI(base: config.services.cloudflareAPI, http: http) { throw OAuthError.expired } // 只查公共 DNS，用不到授权
        if await DomainInspector(api: api, services: config.services, http: http).isLive(domain: domain) { waitingForDomain = false }
    }

    func disconnect() async {
        if let endpoint = pushEndpoint { try? await call { try await $0.unsubscribePush(endpoint: endpoint) } }
        try? await call { try await $0.logout() }
        pushEndpoint = nil
        // 没网时上面的取消登记会失败：让推送标识失效，邮箱下次推送会发现并自己删掉登记
        UIApplication.shared.unregisterForRemoteNotifications()
        MailNotifications.clearAll()
        let session = cloudflareSession()
        forget()
        await cache.clear()
        await session?.revoke()
    }

    private func forget() {
        store.mailbox.delete()
        cloudflareItem.delete()
        cloudflare = nil
        account = nil
        loginExpired = false
        waitingForDomain = false
    }

    // MARK: 授权

    func cloudflareSession() -> OAuthSession? {
        if cloudflare == nil { cloudflare = cloudflareItem.load().map { makeSession($0) } }
        return cloudflare
    }

    private func makeSession(_ tokens: OAuthTokens) -> OAuthSession {
        OAuthSession(client: OAuthClient(provider: config.cloudflare, http: http), tokens: tokens) { [cloudflareItem] in cloudflareItem.save($0) }
    }

    func authorizeCloudflare(_ authenticate: Authenticate) async throws -> OAuthSession {
        let tokens = try await authorize(config.cloudflare, authenticate)
        cloudflareItem.save(tokens)
        let session = makeSession(tokens)
        cloudflare = session
        return session
    }

    // MARK: 应用自己开通的邮箱：更新和移除

    private func deployer(_ authenticate: Authenticate) async throws -> Deployer {
        var session = cloudflareSession()
        if (try? await session?.accessToken()) == nil { session = try await authorizeCloudflare(authenticate) }
        guard let session, let directory = Bundle.main.url(forResource: "Server", withExtension: nil) else { throw CocoaError(.fileNoSuchFile) }
        let api = CloudflareAPI(base: config.services.cloudflareAPI, http: http) { try await session.accessToken() }
        return Deployer(api: api, services: config.services, http: http, server: try ServerBundle(directory: directory))
    }

    /// 应用里自带的邮箱服务版本
    var bundledVersion: String? {
        Bundle.main.url(forResource: "Server", withExtension: nil).flatMap { try? ServerBundle(directory: $0).manifest.version }
    }
    var serviceNeedsUpdate: Bool {
        guard let deployment = account?.deployment, deployment.isManaged, let bundledVersion else { return false }
        return deployment.version.compare(bundledVersion, options: .numeric) == .orderedAscending
    }

    func updateService(_ authenticate: Authenticate) async throws {
        guard var account, account.deployment.isManaged else { return }
        let deployer = try await deployer(authenticate)
        let id = account.deployment.accountID
        account.deployment = try await Task { try await deployer.deploy(account: id) }.value
        store.mailbox.save(account)
        self.account = account
    }

    /// 从 Cloudflare 账户里删掉整个邮箱，然后回到欢迎页
    func removeService(_ authenticate: Authenticate, progress: @escaping @Sendable (Deployer.RemovalStage) -> Void) async throws {
        guard let account, account.deployment.isManaged else { return }
        let deployer = try await deployer(authenticate)
        let token = try await cloudflareSession()?.accessToken()
        let mailbox = MailboxClient(url: account.deployment.url, session: account.session, http: http).authorizing(cloudflare: token)
        try await Task { try await deployer.remove(account.deployment, mailbox: mailbox, progress: progress) }.value
        UIApplication.shared.unregisterForRemoteNotifications()
        MailNotifications.clearAll()
        pushEndpoint = nil
        let session = cloudflareSession()
        forget()
        await cache.clear()
        await session?.revoke()
    }

    private func authorize(_ provider: OAuthProvider, _ authenticate: Authenticate) async throws -> OAuthTokens {
        let client = OAuthClient(provider: provider, http: http)
        let request = client.newRequest()
        return try await client.finish(request, callback: authenticate(request.url, provider.callbackScheme))
    }

    // MARK: 发信

    /// 连接 Resend：授权 → 自动配好 → 撤销授权，只在邮箱里留一个只能发信的密钥
    func connectResend(domain: String, _ authenticate: Authenticate) async throws -> ResendConnector.Outcome {
        let connector = ResendConnector(services: config.services, http: http)
        let clientID: String
        if let saved = UserDefaults.standard.string(forKey: "resendClient") {
            clientID = saved
        } else {
            clientID = try await connector.register(redirectURI: config.resendRedirect)
            UserDefaults.standard.set(clientID, forKey: "resendClient")
        }
        let provider = connector.provider(clientID: clientID, redirectURI: config.resendRedirect)
        let resend = OAuthSession(client: OAuthClient(provider: provider, http: http), tokens: try await authorize(provider, authenticate))
        // 写域名记录要用 Cloudflare 授权；已经过期就再授权一次
        var cloudflare = try? await cloudflareSession()?.accessToken()
        if cloudflare == nil { cloudflare = try await authorizeCloudflare(authenticate).accessToken() }
        let token = cloudflare!
        do {
            let outcome = try await call { try await connector.connect(domain: domain, mailbox: $0, resend: resend, cloudflare: token) }
            await resend.revoke()
            if var account {
                account.canSendToAnyone = true
                store.mailbox.save(account)
                self.account = account
            }
            return outcome
        } catch {
            await resend.revoke()
            throw error
        }
    }

    // MARK: 通知

    private(set) var pushEndpoint: String? = UserDefaults.standard.string(forKey: "pushEndpoint") {
        didSet { UserDefaults.standard.set(pushEndpoint, forKey: "pushEndpoint") }
    }
    private(set) var pushError: String?
    /// 正在打开通知（等系统授权、等登记）
    private(set) var pushWorking = false
    /// 收件箱顶部要不要提示打开通知；用户关掉提示后不再出现
    private(set) var pushPromptDismissed = UserDefaults.standard.bool(forKey: "pushPromptDismissed") {
        didSet { UserDefaults.standard.set(pushPromptDismissed, forKey: "pushPromptDismissed") }
    }
    var suggestsPush: Bool { config.pushRelay != nil && !isDemo && pushEndpoint == nil && !pushPromptDismissed }
    func dismissPushPrompt() { pushPromptDismissed = true }

    /// 扫到（或在相机里点开）的登录二维码，等用户确认
    var pairing: PairingCode?
    /// 用系统相机扫了网页版登录页的二维码，等用户确认
    var webLogin: WebLoginCode?

    /// 点了通知：主界面看到后打开这个会话
    var pendingThread: String?
    /// 应用开着时来了推送，主界面看到变化后马上刷新
    private(set) var pushCount = 0
    func pushArrived() { pushCount += 1 }

    /// 用户点「打开通知」后才询问系统权限
    func enablePush() async {
        pushError = nil
        pushWorking = true
        do {
            guard try await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge]) else {
                pushError = String(localized: "通知被关闭了。可以在系统「设置 → 通知 → Mailcabin」里打开。")
                pushWorking = false
                return
            }
            UIApplication.shared.registerForRemoteNotifications()
        } catch {
            pushRegistrationFailed(error)
        }
    }

    /// 推送标识偶尔会变（换手机、恢复备份）：每天打开应用时重新登记一次。中转对同一台手机总是给同一个网址，不会重复
    func refreshPush() async {
        guard pushEndpoint != nil, config.pushRelay != nil else { return }
        guard await UNUserNotificationCenter.current().notificationSettings().authorizationStatus != .denied else {
            pushError = String(localized: "通知在系统里被关闭了。可以在「设置 → 通知 → Mailcabin」里打开。")
            return
        }
        pushError = nil
        if Date().timeIntervalSince(UserDefaults.standard.object(forKey: "pushRegisteredAt") as? Date ?? .distantPast) > 86400 { UIApplication.shared.registerForRemoteNotifications() }
    }

    func disablePush() async {
        guard let endpoint = pushEndpoint else { return }
        do {
            try await call { try await $0.unsubscribePush(endpoint: endpoint) }
            pushEndpoint = nil
            pushPromptDismissed = true // 自己关掉的，不再提示打开
        } catch {
            pushError = SetupModel.explain(error)
        }
    }

    /// 系统给出推送标识：换成中转网址，登记到用户自己的邮箱
    func registerPush(deviceToken: Data) async {
        defer { pushWorking = false }
        guard account != nil else { return }
        guard let base = config.pushRelay else {
            pushError = String(localized: "这个版本还没有配置推送服务。")
            return
        }
        #if DEBUG
        let environment = PushRelay.Environment.sandbox
        #else
        let environment = PushRelay.Environment.production
        #endif
        do {
            let endpoint = try await PushRelay(base: base, http: http).endpoint(for: deviceToken, environment: environment)
            try await call { try await $0.subscribePush(endpoint: endpoint) }
            // 推送标识变了：删掉旧的登记
            if let old = pushEndpoint, old != endpoint { try? await call { try await $0.unsubscribePush(endpoint: old) } }
            pushEndpoint = endpoint
            UserDefaults.standard.set(Date(), forKey: "pushRegisteredAt")
        } catch {
            pushError = SetupModel.explain(error)
        }
    }

    func pushRegistrationFailed(_ error: any Error) {
        pushWorking = false
        pushError = error.localizedDescription
    }
}
