import MailcabinCore
import SwiftUI

/// 在后台连接 Resend：用户授权完就可以走开，写记录、等验证都在这里做。
/// 应用被关掉也没关系，下次打开接着做；验证期间写的邮件由邮箱服务保管，通过后自动发出
@MainActor @Observable
final class ResendSetup {
    enum Stage: Equatable {
        case configuring, verifying
        case failed(String)
    }

    private(set) var stages: [String: Stage] = [:]
    /// 刚配好的域名，主界面看到后提示一下
    var finished: String?
    @ObservationIgnored private var tasks: [String: Task<Void, Never>] = [:]
    @ObservationIgnored private let item = KeychainItem<[ResendJob]>(service: "mailcabin", account: "resend-jobs")
    @ObservationIgnored private unowned let app: AppModel

    init(app: AppModel) { self.app = app }

    /// 只有这一步要用户在场：打开授权网页。返回后其余的都在后台
    func start(domain: String, _ authenticate: Authenticate) async throws {
        let connector = connector
        let clientID: String
        if let saved = UserDefaults.standard.string(forKey: "resendClient") {
            clientID = saved
        } else {
            clientID = try await connector.register(redirectURI: app.config.resendRedirect)
            UserDefaults.standard.set(clientID, forKey: "resendClient")
        }
        let tokens: OAuthTokens
        do {
            tokens = try await app.authorize(connector.provider(clientID: clientID, redirectURI: app.config.resendRedirect), authenticate)
        } catch {
            // 也可能是登记失效、授权页打不开才关掉的：下次重新登记，不会一直卡住
            UserDefaults.standard.removeObject(forKey: "resendClient")
            throw error
        }
        // 写域名记录要用 Cloudflare 授权；已经过期就趁用户还在，再授权一次
        if (try? await app.cloudflareSession()?.accessToken()) == nil { _ = try await app.authorizeCloudflare(authenticate) }
        stop(domain)
        let job = ResendJob(domain: domain, clientID: clientID, tokens: tokens)
        save(job)
        run(job)
    }

    /// 打开应用时接着做上次没做完的
    func resume() {
        for job in item.load() ?? [] where tasks[job.domain] == nil { run(job) }
    }

    /// 退出登录或移除邮箱：停下来，撤销授权
    func cancelAll() {
        let jobs = item.load() ?? []
        for domain in tasks.keys { stop(domain) }
        item.delete()
        stages = [:]
        Task { [self] in for job in jobs { await session(job).revoke() } }
    }

    func isConfiguring(_ domain: String) -> Bool { stages[domain] == .configuring }

    /// 等第一步做完（几秒），做完就能把邮件交给邮箱服务
    func configured(_ domain: String) async throws {
        while stages[domain] == .configuring { try await Task.sleep(for: .milliseconds(200)) }
        if case .failed(let why) = stages[domain] { throw MailboxError(status: 400, message: why, code: nil) }
    }

    // MARK: 后台的工作

    private var connector: ResendConnector { ResendConnector(services: app.config.services, http: app.http) }

    private func session(_ job: ResendJob) -> OAuthSession {
        let provider = connector.provider(clientID: job.clientID, redirectURI: app.config.resendRedirect)
        return OAuthSession(client: OAuthClient(provider: provider, http: app.http), tokens: job.tokens) { [weak self] tokens in
            Task { @MainActor in self?.update(job.domain) { $0.tokens = tokens } }
        }
    }

    private func run(_ job: ResendJob) {
        stages[job.domain] = job.configured ? .verifying : .configuring
        tasks[job.domain] = Task { [self] in
            // 切到别的应用时系统再给一点时间，够把第一步做完
            var background = UIBackgroundTaskIdentifier.invalid
            background = UIApplication.shared.beginBackgroundTask {
                UIApplication.shared.endBackgroundTask(background)
                background = .invalid
            }
            await work(job)
            if background != .invalid { UIApplication.shared.endBackgroundTask(background) }
        }
    }

    private func work(_ job: ResendJob) async {
        let (domain, connector, resend) = (job.domain, connector, session(job))
        var configured = job.configured
        var stumbles = 0
        while !Task.isCancelled {
            do {
                let verified: Bool
                if configured {
                    verified = try await app.call { try await connector.check(domain: domain, mailbox: $0, resend: resend) }
                } else {
                    let cloudflare = try? await app.cloudflareSession()?.accessToken()
                    verified = try await app.call { try await connector.configure(domain: domain, mailbox: $0, resend: resend, cloudflare: cloudflare) }
                    guard !Task.isCancelled else { return }
                    configured = true
                    update(domain) { $0.configured = true }
                    app.canNowSendToAnyone()
                    stages[domain] = .verifying
                }
                guard !Task.isCancelled else { return }
                stumbles = 0
                if verified {
                    finish(domain)
                    finished = domain
                    return await resend.revoke()
                }
            } catch {
                guard !Task.isCancelled else { return }
                stumbles += 1
                // 没网、切到后台被系统断开、服务一时出错：过会儿再试
                let passing = isConnectivityError(error) || ((error as? MailboxError)?.status ?? 0) >= 500 && stumbles < 4
                if !passing {
                    finish(domain)
                    // 授权过期只影响查询，不影响结果：验证通过后邮箱服务照样会发信
                    if !(configured && error is OAuthError) { stages[domain] = .failed(SetupModel.explain(error)) }
                    return await resend.revoke()
                }
            }
            if job.isStale {
                finish(domain)
                return await resend.revoke()
            }
            try? await Task.sleep(for: job.interval)
        }
    }

    private func finish(_ domain: String) {
        tasks[domain] = nil
        stages[domain] = nil
        store((item.load() ?? []).filter { $0.domain != domain })
    }

    private func stop(_ domain: String) {
        tasks.removeValue(forKey: domain)?.cancel()
        stages[domain] = nil
    }

    private func save(_ job: ResendJob) { store((item.load() ?? []).filter { $0.domain != job.domain } + [job]) }
    private func update(_ domain: String, _ change: (inout ResendJob) -> Void) {
        guard var jobs = item.load(), let i = jobs.firstIndex(where: { $0.domain == domain }) else { return }
        change(&jobs[i])
        store(jobs)
    }
    private func store(_ jobs: [ResendJob]) { if jobs.isEmpty { item.delete() } else { item.save(jobs) } }
}

/// 设置和域名页里的一行：正在做什么；失败时说明原因，可以重来
struct ResendStageRow: View {
    let stage: ResendSetup.Stage
    let reconnect: () -> Void

    var body: some View {
        switch stage {
        case .configuring, .verifying:
            LabeledContent {
                ProgressView()
            } label: {
                Text("正在连接 Resend")
                Text(stage == .configuring ? "正在写入域名记录" : "等 Resend 验证域名")
            }
        case .failed(let why):
            ErrorText(message: why)
            Button("重新连接 Resend", action: reconnect)
        }
    }

    static var footer: Text { Text("通常几分钟，偶尔要几个小时。不用等在这里，关掉应用也可以。这期间写的邮件，验证通过后会自动发出。") }
}
