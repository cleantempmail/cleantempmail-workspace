import AuthenticationServices
import MailcabinCore
import SwiftUI

struct SetupView: View {
    @Environment(AppModel.self) private var app
    @State private var setup: SetupModel?

    var body: some View {
        NavigationStack {
            if let setup {
                SetupPageView(setup: setup)
            }
        }
        .task { if setup == nil { setup = SetupModel(app: app) } }
    }
}

struct SetupPageView: View {
    let setup: SetupModel

    var body: some View {
        switch setup.page {
        case .welcome: WelcomeView(setup: setup)
        case .chooseAccount(let accounts): ChooseAccountView(setup: setup, accounts: accounts)
        case .mailboxes(let mailboxes): MailboxesView(setup: setup, mailboxes: mailboxes)
        case .unreachable(let problem): UnreachableView(setup: setup, problem: problem)
        case .chooseDomain(let zones): ChooseDomainView(setup: setup, zones: zones)
        case .noDomain: NoDomainView(setup: setup)
        case .confirm(let zone, let check): ConfirmReplaceView(setup: setup, zone: zone, check: check)
        case .working(let zone): SetupProgressView(setup: setup, domain: zone.name)
        }
    }
}

/// 页面底部的大按钮
struct PrimaryButton: View {
    let title: LocalizedStringKey
    var busy = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.headline)
                .opacity(busy ? 0 : 1)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 6)
                .overlay { if busy { ProgressView() } } // 放在上层，转圈时按钮高度不变
        }
        .prominentButton()
        .controlSize(.large)
        .disabled(busy)
    }
}

struct ErrorText: View {
    let message: String?

    var body: some View {
        if let message {
            Label(message, systemImage: "exclamationmark.triangle.fill")
                .font(.subheadline)
                .foregroundStyle(.red)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

private struct WelcomeView: View {
    let setup: SetupModel
    @Environment(AppModel.self) private var app
    @State private var connecting = false
    @Environment(\.webAuthenticationSession) private var web

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 38) {
                    WelcomeHeader()
                    VStack(alignment: .leading, spacing: 26) {
                        FeatureRow(icon: "at", title: "任意名字都能收信", detail: "你的域名下，@ 前面随便起")
                        FeatureRow(icon: "hand.tap", title: "授权一下就开通", detail: "不用懂技术，应用替你全部配好")
                        FeatureRow(icon: "lock", title: "邮件只在你自己那里", detail: "邮箱建在你的 Cloudflare 账户里，我们看不到")
                    }
                }
                .padding(28)
                .frame(maxWidth: 560)
                .frame(maxWidth: .infinity)
            }
            VStack(spacing: 14) {
                ErrorText(message: setup.error)
                if app.config.canOpenMailbox {
                    PrimaryButton(title: "用 Cloudflare 开始", busy: setup.busy) {
                        Task { await setup.start(web.authenticate) }
                    }
                    Text("需要一个 Cloudflare 账户，免费的就行")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                    Button("连接已有的邮箱") { connecting = true }
                        .padding(.top, 4)
                        .disabled(setup.busy)
                    Button("先看看演示") { app.enterDemo() }.disabled(setup.busy)
                } else {
                    PrimaryButton(title: "连接已有的邮箱") { connecting = true }
                    Text("这个测试版只能连接已有的邮箱，还不能开通新的")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                    Button("先看看演示") { app.enterDemo() }.padding(.top, 4)
                }
            }
            .multilineTextAlignment(.center)
            .padding(24)
            .frame(maxWidth: 560)
            .overlay(alignment: .bottom) { Link("隐私政策", destination: HelpPage.privacy.url).font(.footnote).foregroundStyle(.secondary).padding(.bottom, -6) }
        }
        // 看不懂当前语言的人也认得出：中文界面写 English，英文界面写 中文
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                let other = AppModel.inChinese ? AppLanguage.english : .chinese
                Button { LanguageSwitch.shared.choice = other } label: { Text(verbatim: AppModel.inChinese ? "English" : "中文") }.disabled(setup.busy)
            }
        }
        .sheet(isPresented: $connecting) { ConnectView() }
        .modifier(PairingWhenFronted(covered: connecting))
    }
}

/// 和系统应用第一次打开时的欢迎页一样：图标、大标题，下面三条介绍
private struct WelcomeHeader: View {
    var body: some View {
        VStack(spacing: 18) {
            Image("Logo").resizable().frame(width: 92, height: 92).accessibilityHidden(true)
                .shadow(color: .black.opacity(0.08), radius: 12, y: 5)
            VStack(spacing: 8) {
                Text("欢迎使用 Mailcabin").font(.largeTitle.bold())
                Text("用你自己的域名收发邮件").font(.title3).foregroundStyle(.secondary)
            }
            .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 4)
    }
}

private struct FeatureRow: View {
    let icon: String
    let title: LocalizedStringKey
    let detail: LocalizedStringKey

    var body: some View {
        HStack(alignment: .center, spacing: 16) {
            Image(systemName: icon)
                .font(.system(size: 28, weight: .regular))
                .foregroundStyle(.tint)
                .frame(width: 44)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.headline)
                Text(detail).font(.subheadline).foregroundStyle(.secondary)
            }
        }
        .accessibilityElement(children: .combine)
    }
}

/// 连接页开着时由它来问，免得两层页面同时弹窗
private struct PairingWhenFronted: ViewModifier {
    let covered: Bool
    func body(content: Content) -> some View { if covered { content } else { content.pairingPrompt() } }
}

private struct SetupBackButton: ViewModifier {
    let setup: SetupModel
    let action: () -> Void

    func body(content: Content) -> some View {
        content.toolbar {
            ToolbarItem(placement: .topBarLeading) { Button("返回", systemImage: "chevron.backward", action: action).disabled(setup.busy) }
        }
    }
}

private extension View {
    func setupBack(_ setup: SetupModel) -> some View { modifier(SetupBackButton(setup: setup) { setup.back() }) }
}

/// 自己部署的邮箱列表。管理员不是自己的，点了只打开密码登录，不把授权发过去
private struct MailboxRows: View {
    let setup: SetupModel
    let mailboxes: [SelfHosted]
    @State private var password: SelfHosted?

    var body: some View {
        ForEach(mailboxes) { mailbox in
            Button {
                if mailbox.needsPassword { password = mailbox } else { Task { await setup.connect(mailbox) } }
            } label: {
                Label {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(mailbox.host)
                        if let note = Self.note(mailbox.owner) { Text(note).font(.footnote).foregroundStyle(Color.secondary) }
                    }
                } icon: { Image(systemName: "envelope") }
            }
        }
        .sheet(item: $password) { ConnectView(address: $0.host) }
    }

    static func note(_ owner: SelfHosted.Owner) -> LocalizedStringKey? {
        switch owner {
        case .me: nil
        case .nobody: "还没有管理员，登录后你就是管理员"
        case .other: "管理员是另一个 Cloudflare 用户，要用密码、扫码或成员登录"
        case .token: "是用 API 令牌设置的，请用管理员密码登录"
        case .unknown: "只登录你自己的邮箱"
        }
    }
}

private struct MailboxesView: View {
    let setup: SetupModel
    let mailboxes: [SelfHosted]
    @State private var password = false

    var body: some View {
        List {
            Section {
                MailboxRows(setup: setup, mailboxes: mailboxes)
            } footer: {
                Text("这个 Cloudflare 账户里已经有邮箱，点一下就能登录。")
            }
            if setup.error != nil { Section { ErrorText(message: setup.error) } }
            Section {
                Button("用管理员密码登录") { password = true }
                Button("另外开通一个新邮箱") { Task { await setup.reloadDomains() } }
            }
        }
        .disabled(setup.busy)
        .overlay { if setup.busy { ProgressView() } }
        .navigationTitle("账户里的邮箱")
        .setupBack(setup)
        .sheet(isPresented: $password) { ConnectView(address: mailboxes.first?.host ?? "") }
    }
}

/// 应用开通过的邮箱这次没连上：说明原因，可以重试；建到一半的可以重新设置
private struct UnreachableView: View {
    let setup: SetupModel
    let problem: SetupModel.Problem
    @State private var joining = false
    @State private var password = false

    var body: some View {
        List {
            Section {
                VStack(alignment: .leading, spacing: 8) {
                    Label("没能连上你的邮箱", systemImage: "exclamationmark.icloud").font(.headline)
                    Text(problem.url.host() ?? "").font(.footnote).foregroundStyle(.secondary)
                    Text(problem.reason)
                }
                .padding(.vertical, 4)
            }
            Section {
                Button("重试") { Task { await setup.reopen() } }
                if problem.othersMailbox { Button("我是团队成员") { joining = true } }
                if problem.refused { Button("重新授权") { setup.restart() } } else { Button("重新设置") { Task { await setup.reloadDomains() } } }
            } footer: {
                if !problem.refused { Text("重新设置会修复邮箱服务，已有的邮件会保留。") }
            }
            if !problem.own.isEmpty {
                Section("账户里的其他邮箱") {
                    MailboxRows(setup: setup, mailboxes: problem.own)
                    Button("用管理员密码登录") { password = true }
                }
            }
            if setup.error != nil { Section { ErrorText(message: setup.error) } }
        }
        .disabled(setup.busy)
        .overlay { if setup.busy { ProgressView() } }
        .setupBack(setup)
        .sheet(isPresented: $password) { ConnectView(address: problem.own.first?.host ?? "") }
        .sheet(isPresented: $joining) {
            NavigationStack {
                MemberLoginView(address: problem.url.host() ?? "")
                    .toolbar { ToolbarItem(placement: .cancellationAction) { Button("取消") { joining = false } } }
            }
        }
    }
}

private struct ChooseAccountView: View {
    let setup: SetupModel
    let accounts: [CloudflareAccount]

    var body: some View {
        List {
            Section {
                ForEach(accounts) { account in
                    Button(account.name) { Task { await setup.choose(account) } }
                }
            } footer: {
                Text("你的 Cloudflare 登录可以使用多个账户。请选域名所在的那个。")
            }
            ErrorText(message: setup.error)
        }
        .disabled(setup.busy)
        .overlay { if setup.busy { ProgressView() } }
        .navigationTitle("选择账户")
        .setupBack(setup)
    }
}

private struct ChooseDomainView: View {
    let setup: SetupModel
    let zones: [CloudflareZone]
    @State private var selected: CloudflareZone.ID?

    private var zone: CloudflareZone? { zones.first { $0.id == selected } }

    var body: some View {
        List {
            Section {
                ForEach(zones) { zone in
                    DomainRow(name: zone.name, selected: zone.id == selected) { selected = zone.id }
                }
            } footer: {
                Text("开通后，发到这个域名任意地址的邮件都会进来。以后可以再加其他域名。")
            }
        }
        .navigationTitle("选一个域名")
        .setupBack(setup)
        .safeAreaInset(edge: .bottom) {
            VStack(spacing: 12) {
                ErrorText(message: setup.error)
                PrimaryButton(title: "开通", busy: setup.busy) {
                    if let zone { Task { await setup.open(zone) } }
                }
                .disabled(zone == nil)
            }
            .padding(20)
        }
        // 只有一个域名时直接选好
        .onAppear { if zones.count == 1 { selected = zones[0].id } }
    }
}

private struct DomainRow: View {
    let name: String
    let selected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack {
                Text(name).foregroundStyle(Color.primary)
                Spacer()
                Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                    .foregroundStyle(selected ? AnyShapeStyle(.tint) : AnyShapeStyle(.tertiary))
                    .accessibilityHidden(true)
            }
        }
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

private struct NoDomainView: View {
    let setup: SetupModel

    var body: some View {
        ContentUnavailableView {
            Label("账户里还没有域名", systemImage: "globe")
        } description: {
            Text("先在 Cloudflare 网站上添加你的域名，等它显示为「有效」，再回到这里继续。")
        } actions: {
            Button("我加好了") { Task { await setup.reloadDomains() } }
                .buttonStyle(.borderedProminent)
                .disabled(setup.busy)
            ErrorText(message: setup.error)
        }
        .setupBack(setup)
    }
}

private struct ConfirmReplaceView: View {
    let setup: SetupModel
    let zone: CloudflareZone
    let check: DomainCheck

    var body: some View {
        List {
            Section {
                VStack(alignment: .leading, spacing: 10) {
                    Label("\(zone.name) 正在用别的方式收信", systemImage: "exclamationmark.triangle.fill")
                        .font(.headline)
                        .foregroundStyle(.orange)
                    Text("继续之后，新邮件会改到 Mailcabin，原来的地方收不到新邮件。已经收到的旧邮件不受影响。")
                        .foregroundStyle(.secondary)
                }
                .padding(.vertical, 6)
            }
            Section("现在的邮件去了") {
                ForEach(check.otherMail, id: \.self) { Text($0).font(.callout.monospaced()) }
                if let target = check.currentCatchAll { Text(target).font(.callout.monospaced()) }
            }
            Section {
                Button("改用 Mailcabin 收信", role: .destructive) { setup.confirm(zone) }
                Button("换一个域名") { setup.backToDomains() }
            } footer: {
                Text("原来的设置会先备份。")
            }
        }
        .navigationTitle("先确认一下")
        .modifier(SetupBackButton(setup: setup) { setup.backToDomains() })
        .navigationBarTitleDisplayMode(.inline)
    }
}

private struct SetupProgressView: View {
    let setup: SetupModel
    let domain: String

    var body: some View {
        VStack(alignment: .leading, spacing: 30) {
            VStack(alignment: .leading, spacing: 8) {
                Text("正在开通").font(.largeTitle.bold())
                Text(domain).font(.title3).foregroundStyle(.secondary)
            }
            VStack(alignment: .leading, spacing: 24) {
                StepRow(title: "建邮箱", detail: "在你的 Cloudflare 账户里", state: setup.steps[.build] ?? .waiting)
                StepRow(title: "接通收信", detail: "让所有地址的邮件都进来", state: setup.steps[.receive] ?? .waiting)
                StepRow(title: "等域名生效", detail: "通常几分钟，刚注册的域名可能更久", state: setup.steps[.live] ?? .waiting)
            }
            Spacer()
            ErrorText(message: setup.error)
            if setup.error != nil {
                PrimaryButton(title: "重试") { setup.retry() }
                Button("换一个域名") { setup.backToDomains() }.frame(maxWidth: .infinity)
            } else if setup.canEnter {
                Text("邮箱已经建好。可以先进去，域名生效后邮件会自动进来。")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                Button("先进收件箱") { setup.enter() }
                    .buttonStyle(.bordered)
                    .controlSize(.large)
                    .frame(maxWidth: .infinity)
            }
        }
        .frame(maxWidth: 504, alignment: .leading)
        .padding(28)
        .padding(.top, 30)
        .navigationBarBackButtonHidden()
    }
}

private struct StepRow: View {
    let title: LocalizedStringKey
    let detail: LocalizedStringKey
    let state: SetupModel.StepState

    var body: some View {
        HStack(alignment: .top, spacing: 16) {
            StepIcon(state: state).frame(width: 28, height: 28)
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.headline).foregroundStyle(state == .waiting ? .secondary : .primary)
                Text(detail).font(.subheadline).foregroundStyle(.secondary)
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityValue(stateText)
    }

    private var stateText: Text {
        switch state {
        case .waiting: Text("未开始")
        case .running: Text("进行中")
        case .done: Text("已完成")
        case .failed: Text("失败")
        }
    }
}

private struct StepIcon: View {
    let state: SetupModel.StepState

    var body: some View {
        switch state {
        case .waiting: Image(systemName: "circle").font(.title2).foregroundStyle(.tertiary)
        case .running: ProgressView()
        case .done: Image(systemName: "checkmark.circle.fill").font(.title2).foregroundStyle(.green)
        case .failed: Image(systemName: "xmark.circle.fill").font(.title2).foregroundStyle(.red)
        }
    }
}

extension WebAuthenticationSession {
    /// 用系统的授权窗口打开网页。应用看不到用户在里面输入的内容
    @MainActor
    func authenticate(_ url: URL, _ scheme: String) async throws -> URL {
        do {
            return try await authenticate(using: url, callback: .customScheme(scheme), additionalHeaderFields: [:])
        } catch let error as ASWebAuthenticationSessionError where error.code == .canceledLogin {
            throw OAuthError.cancelled
        }
    }
}
