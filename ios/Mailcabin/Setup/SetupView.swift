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

private struct SetupPageView: View {
    let setup: SetupModel

    var body: some View {
        switch setup.page {
        case .welcome: WelcomeView(setup: setup)
        case .chooseAccount(let accounts): ChooseAccountView(setup: setup, accounts: accounts)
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
                VStack(alignment: .leading, spacing: 44) {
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
                } else {
                    PrimaryButton(title: "连接已有的邮箱") { connecting = true }
                    Text("这个测试版只能连接已有的邮箱，还不能开通新的")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
            .padding(24)
            .frame(maxWidth: 560)
        }
        .sheet(isPresented: $connecting) { ConnectExistingView() }
    }
}

/// 已经在用网页版的人：填网址和管理员密码，不会重新部署
private struct ConnectExistingView: View {
    @Environment(AppModel.self) private var app
    @Environment(\.dismiss) private var dismiss
    @State private var address = ""
    @State private var password = ""
    @State private var busy = false
    @State private var error: String?

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("网址，例如 mail.example.com", text: $address)
                        .keyboardType(.URL)
                        .textContentType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    SecureField("管理员密码", text: $password).textContentType(.password)
                } footer: {
                    Text("填你平时打开网页版邮箱的地址。还没有管理员密码的话，先在网页版「设置 → 账户与安全」里设置一个。")
                }
                if let error { Section { ErrorText(message: error) } }
                Section {
                    PrimaryButton(title: "连接", busy: busy) { Task { await connect() } }
                        .disabled(address.isEmpty || password.isEmpty)
                        .listRowInsets(EdgeInsets())
                        .listRowBackground(Color.clear)
                }
            }
            .navigationTitle("连接已有的邮箱")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } } }
        }
        .interactiveDismissDisabled(busy)
    }

    private func connect() async {
        busy = true
        error = nil
        defer { busy = false }
        do {
            try await app.connectExisting(address: address, password: password)
        } catch {
            self.error = SetupModel.explain(error)
        }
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
        .padding(.top, 56)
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
                Button("换一个域名") { Task { await setup.backToDomains() } }
            } footer: {
                Text("原来的设置会先备份。")
            }
        }
        .navigationTitle("先确认一下")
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
