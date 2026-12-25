import Foundation
import MailcabinCore
import Observation

/// 开通流程：授权 → 选域名 → 开通。每一步都可以重试，已经完成的部分不会重复做
@MainActor @Observable
final class SetupModel {
    enum Page: Equatable {
        case welcome
        case chooseAccount([CloudflareAccount])
        /// 账户里有自己部署的邮箱：不止一个，或者没能直接登录
        case mailboxes([SelfHosted])
        /// 应用开通过的邮箱，这次没能连上
        case unreachable(Problem)
        case chooseDomain([CloudflareZone])
        case noDomain
        case confirm(CloudflareZone, DomainCheck)
        case working(CloudflareZone)
    }

    struct Problem: Equatable {
        var deployment: Deployment
        /// 这次试的网址：自己域名下的，或 workers.dev
        var url: URL
        var reason: String
        /// 同一个账户里自己部署的邮箱
        var own: [SelfHosted] = []
        /// 邮箱或 Cloudflare 不认这份授权：重新设置解决不了
        var refused = false
        /// 管理员是另一个 Cloudflare 用户
        var othersMailbox = false
    }

    enum Step: Int, CaseIterable, Identifiable {
        case build, receive, live
        var id: Int { rawValue }
    }

    enum StepState: Equatable { case waiting, running, done, failed }

    private(set) var page: Page = .welcome
    /// 走过的页面，返回时用
    @ObservationIgnored private var trail: [Page] = []
    /// 正在和 Cloudflare 通信（授权后读取账户、检查域名）
    private(set) var busy = false
    var error: String?
    private(set) var steps: [Step: StepState] = [:]
    /// 已经能进收件箱了，只是域名还没生效
    private(set) var canEnter = false

    @ObservationIgnored private let app: AppModel
    @ObservationIgnored private var session: OAuthSession?
    @ObservationIgnored private var accountID: String?
    @ObservationIgnored private var accounts: [CloudflareAccount] = []
    @ObservationIgnored private var replaceExisting = false
    @ObservationIgnored private var ready: MailboxAccount?
    @ObservationIgnored private var work: Task<Void, Never>?

    init(app: AppModel) { self.app = app }

    #if DEBUG
    /// 截图检查用：直接停在某一页
    init(app: AppModel, page: Page, error: String? = nil) { (self.app, self.page, self.error) = (app, page, error) }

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
            accounts = try await api!.accounts()
            guard let only = accounts.first else {
                error = String(localized: "这个 Cloudflare 登录里没有可用的账户。")
                return
            }
            if accounts.count == 1 { try await open(account: only.id) } else { go(.chooseAccount(accounts)) }
        }
    }

    func choose(_ account: CloudflareAccount) async { await perform { try await open(account: account.id) } }

    private func open(account: String) async throws {
        accountID = account
        let api = api!
        let deployer = try deployer(api)
        // 换手机或重装：邮箱已经在了，直接连上。连不上要说明原因，不能当成新用户再开通一个
        var unfinished = false
        if let found = try await deployer.existingDeployment(account: account) {
            // workers.dev 在有些地区打不开，先试自己域名下的网址
            let url = await MailboxClient.firstReachable(deployer.urls(of: found), http: app.http) ?? found.url
            do {
                if try await reconnect(found, url, api) { return }
                unfinished = true // 上次只做到一半，还没有域名
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                var problem = Problem(deployment: found, url: url, reason: Self.explain(error), own: (try? await deployer.selfHosted(account: account)) ?? [])
                problem.refused = (error as? MailboxError)?.status == 403 || (error as? CloudflareError)?.isPermission == true || error as? OAuthError == .expired
                // 1.6.2 以前的邮箱没有 code，只能认原文
                let refusal = error as? MailboxError
                problem.othersMailbox = refusal?.code == "other_owner" || refusal?.message.contains("已绑定到另一个 Cloudflare 用户") == true
                return go(.unreachable(problem))
            }
        }
        // 自己用命令行部署的邮箱。只有一个是自己的就直接登录，别的情况让用户选
        let own = try await deployer.selfHosted(account: account)
        if own.isEmpty { return try await showDomains() }
        let mine = own.filter { $0.owner == .me }
        guard mine.count == 1, !unfinished else { return go(.mailboxes(own)) }
        do {
            try await app.connect(mine[0], cloudflare: session!.accessToken())
        } catch {
            go(.mailboxes(own))
            throw error
        }
    }

    private func showDomains() async throws {
        let zones = try await api!.zones(account: accountID!)
        go(zones.isEmpty ? .noDomain : .chooseDomain(zones))
    }

    func connect(_ mailbox: SelfHosted) async { await perform { try await app.connect(mailbox, cloudflare: session!.accessToken()) } }

    /// 再连一次刚才没连上的邮箱
    func reopen() async { await perform { try await open(account: accountID!) } }

    // MARK: 前进和返回

    private func go(_ next: Page) {
        if !page.sameStep(as: next) { trail.append(page) }
        page = next
    }

    func back() {
        error = nil
        page = trail.popLast() ?? .welcome
        if page == .welcome { restart() }
    }

    /// 回到欢迎页。授权没有用上，不留在手机里
    func restart() {
        work?.cancel()
        trail = []
        error = nil
        page = .welcome
        session = nil
        accounts = []
        app.forgetAuthorization()
    }

    /// 从确认页或开通失败的地方回到选域名。用已经取到的列表，不用联网
    func backToDomains() {
        work?.cancel()
        error = nil
        while let last = trail.popLast() {
            if case .chooseDomain = last { return page = last }
        }
        restart()
    }

    private func reconnect(_ deployment: Deployment, _ url: URL, _ api: CloudflareAPI) async throws -> Bool {
        let login = try await MailboxClient(url: url, session: nil, http: app.http).login(cloudflare: session!.accessToken())
        let domains = try await MailboxClient(url: url, session: login.session, http: app.http).domains()
        guard let domain = domains.first else { return false } // 上次只做到一半：继续选域名
        let inspector = inspector(api)
        let anyone = await inspector.canSendToAnyone(account: deployment.accountID)
        // 已经靠自己的域名打开了就用它；刚挂上的新网址要等几分钟才生效，不能拿来顶替
        var address: URL? = url == deployment.url ? nil : url
        if address == nil, let zone = try? await api.zones(account: deployment.accountID).first(where: { $0.name == domain.name }) {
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
        guard accountID != nil else { return }
        await perform { try await showDomains() }
    }

    /// 选好域名：原来有别的邮箱在用就先说明，否则直接开通
    func open(_ zone: CloudflareZone) async {
        await perform {
            let api = api!
            let worker = try await deployer(api).existingDeployment(account: accountID!)?.worker
            let check = try await inspector(api).check(zone: zone, worker: worker)
            if check.needsConfirmation { go(.confirm(zone, check)) } else { run(zone, replacing: false) }
        }
    }

    func confirm(_ zone: CloudflareZone) { run(zone, replacing: true) }

    // MARK: 开通

    func retry() {
        if case .working(let zone) = page { run(zone, replacing: replaceExisting) }
    }

    private func run(_ zone: CloudflareZone, replacing: Bool) {
        replaceExisting = replacing
        go(.working(zone))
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
            let deployer = try deployer(api)
            // 账户里已经有一个：先确认自己能登录，不去覆盖同事正在用的。打不开的照常重新部署，那正是要修的
            var login: MailboxClient.Login?
            if let old = try await deployer.existingDeployment(account: accountID!), let url = await MailboxClient.firstReachable(deployer.urls(of: old), http: app.http) {
                do {
                    login = try await MailboxClient(url: url, session: nil, http: app.http).login(cloudflare: session!.accessToken())
                } catch let error as MailboxError where error.status == 403 { throw error } catch {}
            }
            try Task.checkCancellation()
            let deployment = try await deployer.deploy(account: accountID!)
            let url = await MailboxClient.firstReachable(deployer.urls(of: deployment), http: app.http) ?? deployment.url
            let token = try await session!.accessToken()
            // 刚才登录过就沿用：再登录一次，设备列表里会多出一台一样的手机
            if login == nil { login = try await MailboxClient(url: url, session: nil, http: app.http).login(cloudflare: token) }
            let (session, email) = (login!.session, login!.email)
            try Task.checkCancellation()
            steps[.build] = .done

            current = .receive
            steps[.receive] = .running
            let client = MailboxClient(url: url, session: session, http: app.http)
            let result = try await client.addDomain(zone: zone.id, replaceMX: replaceExisting, cloudflare: token)
            guard result.ok else { throw MailboxError(status: 400, message: result.steps.last { !$0.ok }?.detail ?? String(localized: "没能接通收信"), code: nil) }
            let inspector = inspector(api)
            async let anyone = inspector.canSendToAnyone(account: deployment.accountID)
            async let address = inspector.attachAddress(zone: zone, deployment: deployment)
            let attached = await address
            let account = await MailboxAccount(deployment: deployment, customURL: url == deployment.url ? attached : url, domain: zone.name, email: email, canSendToAnyone: anyone, session: session)
            // 用户已经换了域名重来：这一轮的结果不能写进新的一轮
            try Task.checkCancellation()
            ready = account
            steps[.receive] = .done

            // 到这里邮箱已经能用；域名在外网生效的时间不由我们控制，不让用户干等
            current = .live
            steps[.live] = .running
            canEnter = true
            while await !inspector.isLive(domain: zone.name) { try await Task.sleep(for: .seconds(5)) }
            try Task.checkCancellation()
            steps[.live] = .done
            try await Task.sleep(for: .seconds(0.8))
            enter()
        } catch is CancellationError {
        } catch {
            guard !Task.isCancelled else { return }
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

private extension SetupModel.Page {
    /// 同一步里的变化（重试、换列表）不算前进，返回时不用重复经过
    func sameStep(as other: Self) -> Bool {
        switch (self, other) {
        case (.welcome, .welcome), (.chooseAccount, .chooseAccount), (.mailboxes, .mailboxes), (.unreachable, .unreachable), (.confirm, .confirm), (.working, .working): true
        case (.chooseDomain, .chooseDomain), (.noDomain, .noDomain), (.chooseDomain, .noDomain), (.noDomain, .chooseDomain): true
        default: false
        }
    }
}
