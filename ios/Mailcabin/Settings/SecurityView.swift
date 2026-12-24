import MailcabinCore
import SwiftUI

/// 网页版的管理员密码、通行密钥、服务器保存的 Cloudflare 令牌
struct SecurityView: View {
    @Environment(AppModel.self) private var app
    @State private var security = Loader<AccountSecurity>()
    @State private var changing = false
    @State private var checking = false
    @State private var error: (any Error)?

    var body: some View {
        List {
            if let s = security.value {
                Section {
                    Button(s.hasPassword ? "修改密码" : "设置密码") { changing = true }
                } header: {
                    Text("管理员密码")
                } footer: {
                    Text(s.hasPassword ? "用来登录网页版。修改后，其他设备都要重新登录。" : "设置以后可以用密码登录网页版。")
                }
                if !s.passkeys.isEmpty {
                    Section {
                        ForEach(s.passkeys) { key in
                            VStack(alignment: .leading, spacing: 2) {
                                Text(key.name ?? String(localized: "通行密钥"))
                                Text(Date(timeIntervalSince1970: key.last_used_at ?? key.created_at), format: .relative(presentation: .named)).font(.footnote).foregroundStyle(.secondary)
                            }
                        }
                        .onDelete { offsets in
                            let ids = offsets.map { s.passkeys[$0].id }
                            Task {
                                for id in ids { do { try await app.call { try await $0.deletePasskey(id) } } catch { self.error = error } }
                                await load()
                            }
                        }
                    } header: {
                        Text("通行密钥")
                    } footer: {
                        Text("在网页版里添加，左滑删除。")
                    }
                }
                if app.account?.deployment.isManaged != true {
                    Section {
                        LabeledContent("状态", value: !s.cfToken ? String(localized: "没有设置") : s.cfTokenMissing.isEmpty ? String(localized: "正常") : String(localized: "缺少权限"))
                        ForEach(s.cfTokenMissing, id: \.self) { Text($0).font(.footnote).foregroundStyle(.orange) }
                        if s.cfToken { Button { Task { await check() } } label: { HStack { Text("重新检查"); Spacer(); if checking { ProgressView() } } }.disabled(checking) }
                    } header: {
                        Text("Cloudflare 令牌")
                    } footer: {
                        Text("用来管理域名，保存在你自己的邮箱里。要更换的话，在网页版「设置 → 账户与安全」里操作。")
                    }
                }
            }
        }
        .placeholder(for: security, retry: load)
        .navigationTitle("密码和安全")
        .navigationBarTitleDisplayMode(.inline)
        .errorAlert($error)
        .sheet(isPresented: $changing) { PasswordEditor(hasPassword: security.value?.hasPassword == true) { Task { await load() } } }
        .task { await load() }
    }

    private func load() async { await security.load { try await app.call { try await $0.security() } } }

    private func check() async {
        checking = true
        defer { checking = false }
        do { _ = try await app.call { try await $0.recheckToken() } } catch { self.error = error }
        await load()
    }
}

struct PasswordEditor: View {
    let hasPassword: Bool
    let saved: () -> Void
    @Environment(AppModel.self) private var app
    @Environment(\.dismiss) private var dismiss
    @State private var current = ""
    @State private var next = ""
    @State private var again = ""
    @State private var saving = false
    @State private var error: String?

    var body: some View {
        NavigationStack {
            Form {
                if hasPassword { Section { SecureField("现在的密码", text: $current).textContentType(.password) } }
                Section {
                    SecureField("新密码", text: $next).textContentType(.newPassword)
                    SecureField("再输入一次", text: $again).textContentType(.newPassword)
                } footer: {
                    if let error { ErrorText(message: error) } else { Text("至少 10 位。") }
                }
            }
            .navigationTitle(hasPassword ? "修改密码" : "设置密码")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    if saving { ProgressView() } else { Button("保存") { Task { await save() } }.disabled(next.count < 10 || again.isEmpty || hasPassword && current.isEmpty) }
                }
            }
        }
        .presentationDetents([.medium, .large])
    }

    private func save() async {
        guard next == again else { return error = String(localized: "两次输入的新密码不一样。") }
        saving = true
        defer { saving = false }
        do {
            let (current, next) = (current, next)
            try await app.call { try await $0.setPassword(current: current, next: next) }
            saved()
            dismiss()
        } catch { self.error = SetupModel.explain(error) }
    }
}
