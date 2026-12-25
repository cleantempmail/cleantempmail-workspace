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
    @AppStorage("aiOff") private var aiOff = false

    var body: some View {
        NavigationStack {
            Form {
                if let account = app.account { AccountSection(account: account, mail: mail, connect: { connecting = true }) }
                if mail.isAdmin {
                    Section("收信") {
                        NavigationLink { RuleList(mail: mail) } label: { SettingsLabel(title: "收信规则", icon: "wand.and.stars", color: .indigo, value: mail.rules.isEmpty ? "" : String(localized: "\(mail.rules.count) 条")) }
                        NavigationLink { BlockList(mail: mail) } label: { SettingsLabel(title: "屏蔽名单", icon: "hand.raised.fill", color: .red, value: mail.blocked.isEmpty ? "" : String(localized: "\(mail.blocked.count) 个")) }
                        NavigationLink { SpamSettings(mail: mail) } label: { SettingsLabel(title: "防垃圾", icon: "xmark.bin.fill", color: .orange) }
                    }
                }
                Section("写信") {
                    NavigationLink { IdentityList(mail: mail) } label: { SettingsLabel(title: "名字和签名", icon: "person.text.rectangle.fill", color: .blue) }
                    NavigationLink { TemplateList() } label: { SettingsLabel(title: "模板", icon: "doc.on.doc.fill", color: .teal) }
                    if mail.isAdmin { NavigationLink { DeliveryView() } label: { SettingsLabel(title: "投递", icon: "paperplane.fill", color: .cyan) } }
                    Picker(selection: $undoSeconds) {
                        Text("关闭").tag(0)
                        ForEach([5, 10, 20, 30], id: \.self) { Text("\($0) 秒内").tag($0) }
                    } label: {
                        SettingsLabel(title: "撤销发送", icon: "arrow.uturn.backward", color: .gray)
                    }
                }
                Section {
                    Toggle(isOn: $remoteImages) { SettingsLabel(title: "自动显示图片", icon: "photo.fill", color: .green) }
                    Picker(selection: $appearance) { ForEach(Appearance.allCases) { Text($0.title).tag($0) } } label: { SettingsLabel(title: "外观", icon: "circle.lefthalf.filled", color: .black) }
                    Picker(selection: Bindable(LanguageSwitch.shared).choice) { ForEach(AppLanguage.allCases) { $0.title.tag($0) } } label: { SettingsLabel(title: "语言", icon: "character.bubble.fill", color: .blue) }
                    NavigationLink { LabelList(mail: mail) } label: { SettingsLabel(title: "标签", icon: "tag.fill", color: .purple) }
                    if mail.me?.ai != false { Toggle(isOn: Binding(get: { !aiOff }, set: { aiOff = !$0 })) { SettingsLabel(title: "AI 功能", icon: "sparkles", color: .pink) } }
                } header: {
                    Text("阅读")
                } footer: {
                    if mail.stats.remoteImages == "ask" {
                        Text("图片由你的邮箱代为加载，发件人看不到你的位置和设备。你的邮箱在网页版里设成了「先询问」，除了信任的发件人，图片要点一下才显示。")
                    } else {
                        Text("图片由你的邮箱代为加载，发件人看不到你的位置和设备。邮箱服务 1.6 起，新邮件的图片在收信时就已取好，发件人也不知道你什么时候看了邮件。垃圾邮件的图片不自动显示。")
                    }
                }
                if app.config.pushRelay != nil, !app.isDemo { NotificationSection() }
                Section {
                    if AppLock.available { Toggle(isOn: $lockEnabled) { SettingsLabel(title: AppLock.title, icon: AppLock.icon, color: .green) } }
                    if mail.me?.hasDevices == true { NavigationLink { DeviceList() } label: { SettingsLabel(title: "登录设备", icon: "iphone.gen3", color: .blue) } }
                    if mail.isAdmin { NavigationLink { SecurityView() } label: { SettingsLabel(title: "密码和安全", icon: "key.fill", color: .gray) } }
                    CacheRow()
                } header: {
                    Text("安全和隐私")
                } footer: {
                    Text("看过的邮件会加密存一份在手机里，没有网络时也能看。")
                }
                Section("邮箱服务") {
                    NavigationLink { StorageView() } label: { SettingsLabel(title: "存储和导出", icon: "externaldrive.fill", color: .gray) }
                    if mail.isAdmin { NavigationLink { SystemView() } label: { SettingsLabel(title: "系统状态", icon: "waveform.path.ecg", color: .pink) } }
                    if app.account?.deployment.isManaged == true {
                        NavigationLink { ServiceView() } label: { SettingsLabel(title: "更新和移除", icon: "arrow.triangle.2.circlepath", color: .blue, value: app.serviceNeedsUpdate ? String(localized: "有新版本") : "") }
                    }
                }
                AboutSection()
                Section {
                    Button(app.isDemo ? "退出演示" : "退出登录", role: .destructive) { confirmingLogout = true }
                        .confirmationDialog(app.isDemo ? "退出演示？" : "退出登录？", isPresented: $confirmingLogout) {
                            Button(app.isDemo ? "退出演示" : "退出登录", role: .destructive) {
                                dismiss()
                                Task { await app.disconnect() }
                            }
                        }
                } footer: {
                    if app.isDemo { Text(verbatim: "Mailcabin \(Bundle.main.version)") } else { Text("邮件都在你自己的 Cloudflare 账户里，不会删除，重新登录就能看到。\n\nMailcabin \(Bundle.main.version)") }
                }
            }
            .navigationTitle("设置")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("完成") { dismiss() } } }
        }
        .sheet(isPresented: $connecting) {
            ConnectResendView(domain: app.account?.domain ?? "").presentationDetents([.medium, .large])
        }
        .task { await mail.refreshDirectory() }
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
    let mail: MailModel
    let connect: () -> Void
    @Environment(AppModel.self) private var app

    var body: some View {
        Section("我的邮箱") {
            if account.isDemo { LabeledContent("账户", value: String(localized: "演示邮箱")) } else {
                if let email = mail.me?.email ?? account.email { LabeledContent("账户", value: email) }
                if let url = account.urls.first { NavigationLink { WebVersionView(url: url, mail: mail) } label: { SettingsLabel(title: "网页版", icon: "desktopcomputer", color: .indigo, value: url.host() ?? "") } }
            }
            if !mail.domains.isEmpty || (mail.isAdmin && mail.domainsLoaded) { NavigationLink { DomainList(mail: mail) } label: { SettingsLabel(title: "域名", icon: "globe", color: .blue, value: mail.domains.isEmpty ? "" : String(localized: "\(mail.domains.count) 个")) } }
            NavigationLink { AddressList(mail: mail) } label: { SettingsLabel(title: "地址", icon: "at", color: .green, value: mail.addresses.isEmpty ? "" : String(localized: "\(mail.addresses.count) 个")) }
            if mail.isAdmin { NavigationLink { MemberList(mail: mail) } label: { SettingsLabel(title: "团队成员", icon: "person.2.fill", color: .orange) } }
        }
        if let domain = account.domain, let stage = app.resend.stages[domain] {
            Section { ResendStageRow(stage: stage, reconnect: connect) } footer: { if stage == .configuring || stage == .verifying { ResendStageRow.footer } }
        } else if account.deployment.isManaged, !account.canSendToAnyone {
            Section {
                Button("连接 Resend", action: connect)
            } footer: {
                Text("连接后可以发给任何人。也可以等第一次写信时再连接。")
            }
        }
    }
}

private struct CacheRow: View {
    @Environment(AppModel.self) private var app
    @State private var size: Int?

    var body: some View {
        LabeledContent {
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
        } label: {
            SettingsLabel(title: "手机里存的邮件", icon: "internaldrive.fill", color: .orange)
        }
        .task { size = await app.cache.size() }
    }
}

private struct NotificationSection: View {
    @Environment(AppModel.self) private var app
    @State private var preview = SharedStore().showsPreview

    var body: some View {
        Section {
            Toggle(isOn: Binding(get: { app.pushEndpoint != nil || app.pushWorking }, set: { on in Task { if on { await app.enablePush() } else { await app.disablePush() } } })) {
                SettingsLabel(title: "新邮件通知", icon: "bell.badge.fill", color: .red)
            }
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
