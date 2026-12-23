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
    @ObservationIgnored let store = SharedStore()
    @ObservationIgnored private let cloudflareItem = KeychainItem<OAuthTokens>(service: "mailcabin", account: "cloudflare")

    private(set) var account: MailboxAccount?
    /// 域名还没生效：收件箱顶部提示正在等
    var waitingForDomain = UserDefaults.standard.bool(forKey: "waitingForDomain") {
        didSet { UserDefaults.standard.set(waitingForDomain, forKey: "waitingForDomain") }
    }

    init(config: AppConfig = .current) {
        self.config = config
        forgetPreviousInstall()
        account = store.mailbox.load()
    }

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
        self.account = account
    }

    /// 用网址和管理员密码连接已有的邮箱
    func connectExisting(address: String, password: String) async throws {
        guard let url = MailboxClient.address(from: address) else {
            throw MailboxError(status: 400, message: "网址不对。请填网页版邮箱的地址，例如 mail.example.com。", code: nil)
        }
        let session = try await MailboxClient(url: url, session: nil, http: http).login(password: password)
        let domains = try await MailboxClient(url: url, session: session, http: http).domains()
        // 默认用能发信的域名。自己部署的邮箱怎么发信由网页版设置，这里不判断限制，发不出去时服务端会说明原因
        let domain = domains.first { $0.send_provider != "none" } ?? domains.first
        connect(MailboxAccount(deployment: .existing(url), domain: domain?.name, canSendToAnyone: true, session: session))
    }

    func call<T: Sendable>(_ body: @Sendable (MailboxClient) async throws -> T) async throws -> T {
        guard let account else { throw OAuthError.expired }
        return try await account.withClient(http, body)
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
        store.mailbox.delete()
        let session = cloudflareSession()
        cloudflareItem.delete()
        account = nil
        waitingForDomain = false
        await session?.revoke()
    }

    // MARK: 授权

    func cloudflareSession() -> OAuthSession? {
        cloudflareItem.load().map { makeSession($0) }
    }

    private func makeSession(_ tokens: OAuthTokens) -> OAuthSession {
        OAuthSession(client: OAuthClient(provider: config.cloudflare, http: http), tokens: tokens) { [cloudflareItem] in cloudflareItem.save($0) }
    }

    func authorizeCloudflare(_ authenticate: Authenticate) async throws -> OAuthSession {
        let tokens = try await authorize(config.cloudflare, authenticate)
        cloudflareItem.save(tokens)
        return makeSession(tokens)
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

    /// 用户点「打开通知」后才询问系统权限
    func enablePush() async {
        pushError = nil
        do {
            guard try await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge]) else {
                pushError = "通知被关闭了。可以在系统「设置 → 通知 → Mailcabin」里打开。"
                return
            }
            UIApplication.shared.registerForRemoteNotifications()
        } catch {
            pushError = error.localizedDescription
        }
    }

    func disablePush() async {
        guard let endpoint = pushEndpoint else { return }
        do {
            try await call { try await $0.unsubscribePush(endpoint: endpoint) }
            pushEndpoint = nil
        } catch {
            pushError = error.localizedDescription
        }
    }

    /// 系统给出推送标识：换成中转网址，登记到用户自己的邮箱
    func registerPush(deviceToken: Data) async {
        guard let base = config.pushRelay else {
            pushError = "这个版本还没有配置推送服务。"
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
            // 中转每次给的网址都不同：删掉上一次登记的，否则一封信会响两次
            if let old = pushEndpoint, old != endpoint { try? await call { try await $0.unsubscribePush(endpoint: old) } }
            pushEndpoint = endpoint
        } catch {
            pushError = error.localizedDescription
        }
    }

    func pushRegistrationFailed(_ error: any Error) { pushError = error.localizedDescription }
}
