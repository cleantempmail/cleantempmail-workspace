import MailcabinCore
import SwiftUI

struct SettingsView: View {
    let mail: MailModel
    @Environment(AppModel.self) private var app
    @Environment(\.dismiss) private var dismiss
    @State private var connecting = false
    @State private var confirmingLogout = false
    @AppStorage("undoSeconds") private var undoSeconds = 5
    @AppStorage("appearance") private var appearance = Appearance.system
    @AppStorage("remoteImages") private var remoteImages = true
    @AppStorage("lockEnabled") private var lockEnabled = false

    var body: some View {
        NavigationStack {
            Form {
                if let account = app.account { AccountSection(account: account, domains: mail.domains, connect: { connecting = true }) }
                Section("收信") {
                    NavigationLink { RuleList(mail: mail) } label: { LabeledContent("收信规则", value: mail.rules.isEmpty ? "" : String(localized: "\(mail.rules.count) 条")) }
                    NavigationLink { BlockList(mail: mail) } label: { LabeledContent("屏蔽名单", value: mail.blocked.isEmpty ? "" : String(localized: "\(mail.blocked.count) 个")) }
                }
                Section("写信") {
                    NavigationLink("名字和签名") { IdentityList(mail: mail) }
                    Picker("撤销发送", selection: $undoSeconds) {
                        Text("关闭").tag(0)
                        ForEach([5, 10, 20, 30], id: \.self) { Text("\($0) 秒内").tag($0) }
                    }
                }
                Section {
                    Toggle("自动显示图片", isOn: $remoteImages)
                    Picker("外观", selection: $appearance) { ForEach(Appearance.allCases) { Text($0.title).tag($0) } }
                    NavigationLink("标签") { LabelList(mail: mail) }
                } header: {
                    Text("阅读")
                } footer: {
                    Text("图片由你的邮箱代为加载，发件人看不到你的位置和设备，也不知道你什么时候看了邮件。")
                }
                if app.config.pushRelay == nil {
                    Section { LabeledContent("新邮件通知", value: String(localized: "这个测试版还没有")) }
                } else {
                    NotificationSection()
                }
                Section {
                    if AppLock.available { Toggle(AppLock.title, isOn: $lockEnabled) }
                    CacheRow()
                } header: {
                    Text("隐私")
                } footer: {
                    Text("看过的邮件会加密存一份在手机里，没有网络时也能看。")
                }
                Section {
                    Button("退出登录", role: .destructive) { confirmingLogout = true }
                        .confirmationDialog("退出登录？", isPresented: $confirmingLogout) {
                            Button("退出登录", role: .destructive) {
                                dismiss()
                                Task { await app.disconnect() }
                            }
                        }
                } footer: {
                    Text("邮件都在你自己的 Cloudflare 账户里，不会删除，重新登录就能看到。\n\nMailcabin \(Bundle.main.version)")
                }
            }
            .navigationTitle("设置")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("完成") { dismiss() } } }
        }
        .sheet(isPresented: $connecting) {
            ConnectResendView(domain: app.account?.domain ?? "") {}.presentationDetents([.medium, .large])
        }
    }
}

extension Bundle {
    var version: String { "\(infoDictionary?["CFBundleShortVersionString"] ?? "") (\(infoDictionary?["CFBundleVersion"] ?? ""))" }
}

enum Appearance: String, CaseIterable, Identifiable {
    case system, light, dark
    var id: Self { self }
    var title: LocalizedStringKey {
        switch self {
        case .system: "跟随系统"
        case .light: "浅色"
        case .dark: "深色"
        }
    }
    var scheme: ColorScheme? {
        switch self {
        case .system: nil
        case .light: .light
        case .dark: .dark
        }
    }
}

private struct AccountSection: View {
    let account: MailboxAccount
    let domains: [MailDomain]
    let connect: () -> Void

    var body: some View {
        Section("邮箱") {
            if let url = account.urls.first { LabeledContent("网页版") { Link(url.host() ?? "", destination: url) } }
            if let email = account.email { LabeledContent("Cloudflare", value: email) }
            if !domains.isEmpty { NavigationLink { DomainList(domains: domains) } label: { LabeledContent("域名", value: String(localized: "\(domains.count) 个")) } }
            if account.deployment.isManaged, account.canSendToAnyone { LabeledContent("发信", value: String(localized: "可以发给任何人")) }
        }
        if account.deployment.isManaged, !account.canSendToAnyone {
            Section {
                Button("连接 Resend", action: connect)
            } footer: {
                Text("连接后可以发给任何人。也可以等第一次写信时再连接。")
            }
        }
    }
}

private struct DomainList: View {
    let domains: [MailDomain]

    var body: some View {
        List(domains) { domain in
            VStack(alignment: .leading, spacing: 3) {
                Text(domain.name).font(.headline)
                Label(state(domain).text, systemImage: state(domain).icon).font(.footnote).foregroundStyle(state(domain).color)
            }
        }
        .navigationTitle("域名")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func state(_ d: MailDomain) -> (text: LocalizedStringKey, icon: String, color: Color) {
        if d.send_provider == "none" { return ("只能收信", "tray.and.arrow.down", .secondary) }
        return d.send_status == "active" ? ("收信和发信正常", "checkmark.circle.fill", .green) : ("能收信，发信还在验证", "clock", .orange)
    }
}

private struct CacheRow: View {
    @Environment(AppModel.self) private var app
    @State private var size: Int?

    var body: some View {
        LabeledContent("手机里存的邮件") {
            HStack(spacing: 12) {
                if let size { Text(Int64(size), format: .byteCount(style: .file)) }
                Button("清除") {
                    Task {
                        await app.cache.clear()
                        AvatarLoader.shared.reset()
                        size = 0
                    }
                }
                .buttonStyle(.borderless)
                .disabled(size == 0)
            }
        }
        .task { size = await app.cache.size() }
    }
}

private struct NotificationSection: View {
    @Environment(AppModel.self) private var app
    @State private var preview = SharedStore().showsPreview

    var body: some View {
        Section {
            Toggle("新邮件通知", isOn: Binding(get: { app.pushEndpoint != nil || app.pushWorking }, set: { on in Task { if on { await app.enablePush() } else { await app.disablePush() } } }))
                .disabled(app.pushWorking)
            if app.pushEndpoint != nil {
                Toggle("显示发件人和内容", isOn: $preview).onChange(of: preview) { _, on in SharedStore().showsPreview = on }
            }
            ErrorText(message: app.pushError)
        } footer: {
            Text("通知经过的服务器只知道「有新邮件」，看不到内容。发件人、主题和正文由手机直接从你的邮箱取。")
        }
    }
}
