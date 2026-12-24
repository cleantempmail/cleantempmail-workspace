import Foundation
import MailcabinCore
import Observation

/// 开通流程：授权 → 选域名 → 开通。每一步都可以重试，已经完成的部分不会重复做
@MainActor @Observable
final class SetupModel {
    enum Page: Equatable {
        case welcome
        case chooseAccount([CloudflareAccount])
        case chooseDomain([CloudflareZone])
        case noDomain
        case confirm(CloudflareZone, DomainCheck)
        case working(CloudflareZone)
    }

    enum Step: Int, CaseIterable, Identifiable {
        case build, receive, live
        var id: Int { rawValue }
    }

    enum StepState: Equatable { case waiting, running, done, failed }

    private(set) var page: Page = .welcome
    /// 正在和 Cloudflare 通信（授权后读取账户、检查域名）
    private(set) var busy = false
    var error: String?
    private(set) var steps: [Step: StepState] = [:]
    /// 已经能进收件箱了，只是域名还没生效
    private(set) var canEnter = false

    @ObservationIgnored private let app: AppModel
    @ObservationIgnored private var session: OAuthSession?
    @ObservationIgnored private var accountID: String?
    @ObservationIgnored private var replaceExisting = false
    @ObservationIgnored private var ready: MailboxAccount?
    @ObservationIgnored private var work: Task<Void, Never>?

    init(app: AppModel) { self.app = app }

    #if DEBUG
    /// 商店截图：开通完成的样子
    init(app: AppModel, finished zone: CloudflareZone) {
        self.app = app
        page = .working(zone)
        steps = [.build: .done, .receive: .done, .live: .running]
        canEnter = true
    }
    #endif

    private var api: CloudflareAPI? {
        session.map { session in CloudflareAPI(base: app.config.services.cloudflareAPI, http: app.http) { try await session.accessToken() } }
    }

    private func inspector(_ api: CloudflareAPI) -> DomainInspector { DomainInspector(api: api, services: app.config.services, http: app.http) }

    private func deployer(_ api: CloudflareAPI) throws -> Deployer {
        guard let directory = Bundle.main.url(forResource: "Server", withExtension: nil) else { throw CocoaError(.fileNoSuchFile) }
        return Deployer(api: api, services: app.config.services, http: app.http, server: try ServerBundle(directory: directory))
    }

    private func perform(_ body: () async throws -> Void) async {
        busy = true
        error = nil
        defer { busy = false }
        do {
            try await body()
        } catch is CancellationError {
        } catch OAuthError.cancelled {
            // 用户自己取消的，不用报错
        } catch {
            self.error = Self.explain(error)
        }
    }

    static func explain(_ error: any Error) -> String {
        isConnectivityError(error) ? String(localized: "网络连不上，请检查网络后再试。") : ServerText.shown(error.localizedDescription)
    }

    // MARK: 授权和选择

    func start(_ authenticate: Authenticate) async {
        guard app.config.canOpenMailbox else {
            error = String(localized: "这个版本还没有配置 Cloudflare 授权。")
            return
        }
        await perform {
            session = try await app.authorizeCloudflare(authenticate)
            let accounts = try await api!.accounts()
            guard let only = accounts.first else {
                error = String(localized: "这个 Cloudflare 登录里没有可用的账户。")
                return
            }
            if accounts.count == 1 { try await open(account: only.id) } else { page = .chooseAccount(accounts) }
        }
    }

    func choose(_ account: CloudflareAccount) async { await perform { try await open(account: account.id) } }

    private func open(account: String) async throws {
        accountID = account
        let api = api!
        // 换手机或重装：邮箱已经在了，直接连上
        if let found = try await deployer(api).existingDeployment(account: account), try await reconnect(found, api) { return }
        let zones = try await api.zones(account: account)
        page = zones.isEmpty ? .noDomain : .chooseDomain(zones)
    }

    private func reconnect(_ deployment: Deployment, _ api: CloudflareAPI) async throws -> Bool {
        let client = MailboxClient(url: deployment.url, session: nil, http: app.http)
        guard let login = try? await client.login(cloudflare: session!.accessToken()) else { return false }
        let domains = try await MailboxClient(url: deployment.url, session: login.session, http: app.http).domains()
        guard let domain = domains.first else { return false } // 上次只做到一半：继续选域名
        let inspector = inspector(api)
        let anyone = await inspector.canSendToAnyone(account: deployment.accountID)
        var address: URL?
        if let zone = try? await api.zones(account: deployment.accountID).first(where: { $0.name == domain.name }) {
            address = await inspector.attachAddress(zone: zone, deployment: deployment) // 已经有了就直接返回它
        }
        app.connect(MailboxAccount(
            deployment: deployment, customURL: address, domain: domain.name, email: login.email,
            canSendToAnyone: anyone || domain.send_provider == "resend", session: login.session
        ))
        return true
    }

    /// 没有域名的人在 Cloudflare 加好以后回来继续
    func reloadDomains() async {
        guard let accountID else { return }
        await perform {
            let zones = try await api!.zones(account: accountID)
            page = zones.isEmpty ? .noDomain : .chooseDomain(zones)
        }
    }

    /// 选好域名：原来有别的邮箱在用就先说明，否则直接开通
    func open(_ zone: CloudflareZone) async {
        await perform {
            let api = api!
            let worker = try await deployer(api).existingDeployment(account: accountID!)?.worker
            let check = try await inspector(api).check(zone: zone, worker: worker)
            if check.needsConfirmation { page = .confirm(zone, check) } else { run(zone, replacing: false) }
        }
    }

    func confirm(_ zone: CloudflareZone) { run(zone, replacing: true) }
    func backToDomains() async { await reloadDomains() }

    // MARK: 开通

    func retry() {
        if case .working(let zone) = page { run(zone, replacing: replaceExisting) }
    }

    private func run(_ zone: CloudflareZone, replacing: Bool) {
        replaceExisting = replacing
        page = .working(zone)
        error = nil
        canEnter = false
        steps = [:]
        work?.cancel()
        work = Task { await setUp(zone) }
    }

    private func setUp(_ zone: CloudflareZone) async {
        var current = Step.build
        do {
            let api = api!
            steps[.build] = .running
            let deployment = try await deployer(api).deploy(account: accountID!)
            let token = try await session!.accessToken()
            let login = try await MailboxClient(url: deployment.url, session: nil, http: app.http).login(cloudflare: token)
            steps[.build] = .done

            current = .receive
            steps[.receive] = .running
            let client = MailboxClient(url: deployment.url, session: login.session, http: app.http)
            let result = try await client.addDomain(zone: zone.id, replaceMX: replaceExisting, cloudflare: token)
            guard result.ok else { throw MailboxError(status: 400, message: result.steps.last { !$0.ok }?.detail ?? String(localized: "没能接通收信"), code: nil) }
            let inspector = inspector(api)
            async let anyone = inspector.canSendToAnyone(account: deployment.accountID)
            async let address = inspector.attachAddress(zone: zone, deployment: deployment)
            ready = await MailboxAccount(deployment: deployment, customURL: address, domain: zone.name, email: login.email, canSendToAnyone: anyone, session: login.session)
            steps[.receive] = .done

            // 到这里邮箱已经能用；域名在外网生效的时间不由我们控制，不让用户干等
            current = .live
            steps[.live] = .running
            canEnter = true
            while await !inspector.isLive(domain: zone.name) { try await Task.sleep(for: .seconds(5)) }
            steps[.live] = .done
            try await Task.sleep(for: .seconds(0.8))
            enter()
        } catch is CancellationError {
        } catch {
            steps[current] = .failed
            self.error = Self.explain(error)
        }
    }

    func enter() {
        guard let ready else { return }
        work?.cancel()
        app.waitingForDomain = steps[.live] != .done
        app.connect(ready)
    }
}
