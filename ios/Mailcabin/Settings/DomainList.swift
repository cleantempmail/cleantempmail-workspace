import MailcabinCore
import SwiftUI

struct DomainList: View {
    let mail: MailModel
    @State private var adding = false

    var body: some View {
        List {
            Section {
                ForEach(mail.domains) { domain in NavigationLink { DomainDetail(mail: mail, name: domain.name) } label: { DomainRow(domain: domain) } }
            } footer: {
                Text("每个域名下，@ 前面写什么都能收到信。")
            }
        }
        .overlay {
            if mail.domains.isEmpty {
                ContentUnavailableView {
                    Label("还没有域名", systemImage: "globe")
                } description: {
                    Text("接通一个域名后，发到它任意地址的邮件都会进来。")
                } actions: {
                    if mail.isAdmin { Button("添加域名") { adding = true }.buttonStyle(.borderedProminent) }
                }
            }
        }
        .navigationTitle("域名")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar { if mail.isAdmin { ToolbarItem(placement: .topBarTrailing) { Button("添加域名", systemImage: "plus") { adding = true } } } }
        .sheet(isPresented: $adding) { AddDomainView(mail: mail) }
        .refreshable { await mail.refreshDomains() }
        .task { await mail.refreshDomains() }
    }
}

private struct DomainRow: View {
    let domain: MailDomain

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(domain.name)
            let state = domain.state
            HStack(spacing: 5) {
                Image(systemName: state.icon).imageScale(.small)
                Text(state.text)
            }
            .font(.footnote)
            .foregroundStyle(state.color)
        }
    }
}

extension MailDomain {
    fileprivate var state: (text: LocalizedStringKey, icon: String, color: Color) {
        if !intercepts.isEmpty { return ("有些地址的邮件进不来", "exclamationmark.triangle.fill", .orange) }
        if send_provider == "none" { return ("只能收信", "tray.and.arrow.down", .secondary) }
        switch send_status {
        case "active": return ("收信和发信正常", "checkmark.circle.fill", .green)
        case "error": return ("能收信，发信有问题", "exclamationmark.triangle.fill", .orange)
        default: return ("能收信，发信还在验证", "clock", .orange)
        }
    }
}

extension SendProvider {
    var title: String {
        switch self {
        case .cloudflare: "Cloudflare"
        case .resend: "Resend"
        }
    }
}

struct DomainDetail: View {
    let mail: MailModel
    let name: String
    @Environment(AppModel.self) private var app
    @Environment(\.dismiss) private var dismiss
    @State private var working = false
    @State private var error: (any Error)?
    @State private var connecting = false
    @State private var removing = false

    private var domain: MailDomain? { mail.domains.first { $0.name == name } }

    var body: some View {
        Form {
            if let domain {
                Section {
                    LabeledContent("收信") { Text("正常") }
                    if mail.isAdmin {
                        Picker("发信", selection: Binding(get: { SendProvider(rawValue: domain.send_provider) }, set: { if let p = $0 { choose(p) } })) {
                            if domain.send_provider == "none" { Text("没有开通").tag(SendProvider?.none) }
                            ForEach(SendProvider.allCases, id: \.self) { Text($0.title).tag(Optional($0)) }
                        }
                        .disabled(working)
                    } else {
                        LabeledContent("发信", value: SendProvider(rawValue: domain.send_provider)?.title ?? String(localized: "没有开通"))
                    }
                    if let stage = app.resend.stages[name] {
                        ResendStageRow(stage: stage) { connecting = true }
                    } else if domain.send_status == "pending" { LabeledContent("状态") { Button("正在验证，点这里刷新") { run(authorized: false) { try await $0.refreshSending(domain: name) } }.disabled(working) } }
                } footer: {
                    if let stage = app.resend.stages[name] {
                        if stage == .configuring || stage == .verifying { ResendStageRow.footer }
                    } else if let detail = domain.send_detail, domain.send_status != "active" { Text(ServerText.shown(detail)) }
                }
                if mail.isAdmin, let other = domain.otherProvider {
                    Section {
                        Toggle("备用发信", isOn: Binding(get: { domain.fallback_provider != nil }, set: { on in run { try await $0.setFallback(domain: name, enabled: on) } })).disabled(working)
                    } footer: {
                        Text("平时用的服务发不出去时，自动改用 \(other.title)。")
                    }
                }
                InterceptSection(list: domain.intercepts)
                Section {
                    Button("查看这个域名的邮件") { mail.destination = .domain(name) }
                    if mail.isAdmin { NavigationLink("检查设置") { DomainHealth(name: name) } }
                }
                if mail.isAdmin {
                    Section {
                        Button("移除域名", role: .destructive) { removing = true }
                            .disabled(working)
                            .confirmationDialog("移除 \(name)？", isPresented: $removing, titleVisibility: .visible) {
                                Button("移除", role: .destructive) { remove(domain) }
                            } message: {
                                Text("之后这个域名的新邮件不再进来，原来的收信设置会恢复。已经收到的邮件保留。")
                            }
                    }
                }
            }
        }
        .overlay { if working { ProgressView().controlSize(.large) } }
        .navigationTitle(name)
        .navigationBarTitleDisplayMode(.inline)
        .errorAlert($error)
        .sheet(isPresented: $connecting, onDismiss: { Task { await mail.refreshDomains() } }) { ConnectResendView(domain: name).presentationDetents([.medium, .large]) }
    }

    private func choose(_ provider: SendProvider) {
        guard provider.rawValue != domain?.send_provider else { return }
        Task {
            // 还没有 Resend 密钥：能授权就走授权，不让人去找密钥
            if provider == .resend, app.config.canOpenMailbox, let settings = try? await app.call({ try await $0.settings() }), settings.resendConfigured == false || settings.resendSendOnly == true { return connecting = true }
            run {
                let steps = try await $0.setSending(domain: name, provider: provider)
                if let failed = steps.last(where: { !$0.ok }) { throw MailboxError(status: 400, message: failed.detail ?? failed.step, code: nil) }
            }
        }
    }

    /// authorized：这件事要不要用到 Cloudflare 授权。用不到的就不带
    private func run(authorized: Bool = true, _ work: @escaping @Sendable (MailboxClient) async throws -> Void) {
        Task {
            working = true
            defer { working = false }
            do { if authorized { try await app.manage(work) } else { try await app.call(work) } } catch { self.error = error }
            await mail.refreshDomains()
        }
    }

    private func remove(_ domain: MailDomain) {
        let usesResend = domain.send_provider == "resend" || domain.fallback_provider == "resend"
        Task {
            working = true
            defer { working = false }
            do {
                try await app.manage { try await $0.removeDomain(name, releaseResend: usesResend) }
                dismiss()
                await mail.refreshDomains()
            } catch { self.error = error }
        }
    }
}

extension MailDomain {
    /// 可以当备用的另一个发信服务
    fileprivate var otherProvider: SendProvider? {
        switch SendProvider(rawValue: send_provider) {
        case .cloudflare: .resend
        case .resend: .cloudflare
        case nil: nil
        }
    }
}

/// 在 Cloudflare 里单独设置过的地址：优先于「所有地址」，邮件不会进来
private struct InterceptSection: View {
    let list: [RouteIntercept]

    var body: some View {
        if !list.isEmpty {
            Section {
                ForEach(list, id: \.self) { rule in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(rule.to)
                        Text(describe(rule)).font(.footnote).foregroundStyle(.secondary)
                    }
                }
            } header: {
                Text("这些地址的邮件进不来")
            } footer: {
                Text("Cloudflare 里给它们单独设置过转发。不需要的话，在 Cloudflare 网站的「电子邮件路由 → 路由规则」里停用，再回来点「检查设置」。")
            }
        }
    }

    private func describe(_ rule: RouteIntercept) -> String {
        let target = (rule.target ?? []).joined(separator: ", ")
        switch rule.action {
        case "forward": return String(localized: "转发到 \(target)")
        case "worker": return String(localized: "交给程序 \(target)")
        case "drop": return String(localized: "直接丢弃")
        default: return rule.action
        }
    }
}

struct DomainHealth: View {
    let name: String
    @Environment(AppModel.self) private var app
    @State private var items = Loader<[HealthItem]>()
    @State private var fixing = false
    @State private var error: (any Error)?

    var body: some View {
        List {
            if let list = items.value {
                Section {
                    ForEach(list, id: \.self) { item in
                        Label {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(ServerText.shown(item.label))
                                if let detail = item.detail { Text(ServerText.shown(detail)).font(.footnote).foregroundStyle(.secondary).textSelection(.enabled) }
                            }
                        } icon: {
                            Image(systemName: item.ok ? "checkmark.circle.fill" : "exclamationmark.circle.fill").foregroundStyle(item.ok ? .green : .orange)
                        }
                    }
                } footer: {
                    if list.allSatisfy(\.ok) { Text("全部正常。") }
                }
                if list.contains(where: { !$0.ok && $0.fixable == true }) {
                    Section { Button("自动修复") { Task { await fix() } }.disabled(fixing) } footer: { Text("只补上缺少的设置，不会删除你自己加的。") }
                }
            }
        }
        .overlay { if fixing { ProgressView().controlSize(.large) } }
        .placeholder(for: items, retry: load)
        .navigationTitle("检查设置")
        .navigationBarTitleDisplayMode(.inline)
        .errorAlert($error)
        .refreshable { await load() }
        .task { if items.value == nil { await load() } }
    }

    private func load() async { await items.load { try await app.manage { try await $0.health(domain: name) } } }

    private func fix() async {
        fixing = true
        defer { fixing = false }
        do { items.value = try await app.manage { try await $0.fix(domain: name) } } catch { self.error = error }
    }
}

/// 从 Cloudflare 账户里再选一个域名接通
struct AddDomainView: View {
    let mail: MailModel
    @Environment(AppModel.self) private var app
    @Environment(\.dismiss) private var dismiss
    @State private var zones = Loader<[MailZone]>()
    @State private var selected: MailZone?
    @State private var working = false
    @State private var error: (any Error)?
    @State private var conflict: [String]?
    @State private var result: MailboxClient.DomainResult?

    var body: some View {
        NavigationStack {
            Group {
                if let result { DomainResultView(result: result) } else {
                    List {
                        if let list = zones.value {
                            Section {
                                ForEach(list.filter { !$0.configured } + list.filter(\.configured)) { zone in ZoneRow(zone: zone, selected: zone == selected) { selected = zone } }
                            } header: {
                                Text("Cloudflare 账户里的域名")
                            } footer: {
                                Text("没有看到你的域名？先在 Cloudflare 网站上添加，等它显示为「有效」。")
                            }
                        }
                    }
                    .placeholder(for: zones, retry: load)
                }
            }
            .disabled(working)
            .overlay { if working { ProgressView().controlSize(.large) } }
            .navigationTitle("添加域名")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if result == nil {
                    ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
                    ToolbarItem(placement: .confirmationAction) { Button("添加") { Task { await add(replacing: false) } }.disabled(selected == nil || working) }
                } else {
                    ToolbarItem(placement: .confirmationAction) { Button("完成") { dismiss() } }
                }
            }
        }
        .interactiveDismissDisabled(working)
        .errorAlert($error)
        .alert("\(selected?.name ?? "") 正在用别的邮箱服务", isPresented: Binding(get: { conflict != nil }, set: { if !$0 { conflict = nil } })) {
            Button("改用 Mailcabin 收信", role: .destructive) { Task { await add(replacing: true) } }
            Button("取消", role: .cancel) {}
        } message: {
            Text("现在的邮件去了 \(conflict?.joined(separator: ", ") ?? "")。继续之后，那边收不到新邮件；已经收到的旧邮件不受影响。原来的设置会先备份。")
        }
        .task { await load() }
    }

    private func load() async { await zones.load { try await app.manage { try await $0.zones() } } }

    private func add(replacing: Bool) async {
        guard let zone = selected else { return }
        working = true
        defer { working = false }
        do {
            let reply = try await app.manage { try await $0.addDomain(zone: zone.id, replaceMX: replacing) }
            if let places = reply.conflict?.destinations, !places.isEmpty { return conflict = places }
            guard reply.ok else { throw MailboxError(status: 400, message: reply.steps.last { !$0.ok }?.detail ?? "", code: nil) }
            withAnimation { result = reply }
            app.adopt(domain: zone.name)
            await mail.refreshDomains()
        } catch { self.error = error }
    }
}

private struct ZoneRow: View {
    let zone: MailZone
    let selected: Bool
    let select: () -> Void

    var body: some View {
        Button(action: select) {
            HStack {
                Text(zone.name).foregroundStyle(Color.primary)
                Spacer()
                if zone.configured { Text("已接通").font(.subheadline).foregroundStyle(.secondary) } else {
                    Image(systemName: selected ? "checkmark.circle.fill" : "circle").foregroundStyle(selected ? AnyShapeStyle(.tint) : AnyShapeStyle(.tertiary)).accessibilityHidden(true)
                }
            }
        }
        .disabled(zone.configured)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

struct DomainResultView: View {
    let result: MailboxClient.DomainResult

    var body: some View {
        List {
            Section {
                VStack(spacing: 10) {
                    Image(systemName: "checkmark.circle.fill").font(.system(size: 52)).foregroundStyle(.green)
                    Text("\(result.domain ?? "") 能收信了").font(.title3.bold())
                    Text("刚改完设置时，外面的邮件可能要等几分钟才到。").font(.subheadline).foregroundStyle(.secondary).multilineTextAlignment(.center)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 12)
            }
            let failed = result.steps.filter { !$0.ok }
            if !failed.isEmpty {
                Section("还有要注意的") {
                    ForEach(failed, id: \.step) { step in
                        VStack(alignment: .leading, spacing: 2) {
                            if step.step == "Cloudflare 发件范围" {
                                Text("暂时只能发给你验证过的地址")
                                Text("这是 Cloudflare 免费账户的限制。把这个域名的发信改成 Resend，就能发给任何人。").font(.footnote).foregroundStyle(.secondary)
                            } else {
                                Text(ServerText.shown(step.step))
                                if let detail = step.detail { Text(ServerText.shown(detail)).font(.footnote).foregroundStyle(.secondary) }
                            }
                        }
                    }
                }
            }
            InterceptSection(list: result.intercepts ?? [])
        }
    }
}
