import AuthenticationServices
import MailcabinCore
import SwiftUI

/// 应用自己开通的邮箱：更新邮箱服务，或从 Cloudflare 整个移除
struct ServiceView: View {
    @Environment(AppModel.self) private var app
    @Environment(\.webAuthenticationSession) private var web
    @State private var updating = false
    @State private var updated = false
    @State private var error: (any Error)?

    var body: some View {
        List {
            if let deployment = app.account?.deployment {
                Section {
                    LabeledContent("现在的版本", value: deployment.version)
                    if app.serviceNeedsUpdate {
                        Button { Task { await update() } } label: { HStack { Text("更新到 \(app.bundledVersion ?? "")"); Spacer(); if updating { ProgressView() } } }.disabled(updating)
                    }
                } footer: {
                    Text(updating ? "大约一分钟，期间不要关掉应用。来信不会丢。" : updated || !app.serviceNeedsUpdate ? "已经是最新的。" : "邮件和设置都会保留。")
                }
                Section {
                    LabeledContent("位置", value: String(localized: "你的 Cloudflare 账户"))
                    LabeledContent("程序", value: deployment.worker)
                    LabeledContent("存储", value: deployment.storage == .r2 ? "R2" : "D1 + KV")
                }
                Section {
                    NavigationLink { RemovalView() } label: { Text("从 Cloudflare 移除").foregroundStyle(.red) }.disabled(updating)
                }
            }
        }
        .navigationTitle("邮箱服务")
        .navigationBarTitleDisplayMode(.inline)
        .navigationBarBackButtonHidden(updating)
        .interactiveDismissDisabled(updating)
        .errorAlert($error)
    }

    private func update() async {
        updating = true
        defer { updating = false }
        do {
            try await app.updateService(web.authenticate)
            updated = true
        } catch OAuthError.cancelled {
        } catch { self.error = error }
    }
}

struct RemovalView: View {
    @Environment(AppModel.self) private var app
    @Environment(\.webAuthenticationSession) private var web
    @State private var typed = ""
    @State private var stage: Deployer.RemovalStage?
    @State private var error: (any Error)?

    private var name: String { app.account?.domain ?? "" }

    var body: some View {
        List {
            Section {
                Label("全部邮件会永久删除，不能恢复。", systemImage: "exclamationmark.triangle.fill").foregroundStyle(.red)
                NavigationLink("先导出邮件") { StorageView() }
            }
            Section("会删除") {
                Text("所有收到和发出的邮件、附件")
                Text("邮箱程序和它的网址")
                Text("地址备注、规则、标签等设置")
            }
            Section("不会动") {
                Text("你的域名和 Cloudflare 账户")
                Text("你账户里的其他程序和数据")
            }
            Section {
                TextField(name, text: $typed).textInputAutocapitalization(.never).autocorrectionDisabled().keyboardType(.URL)
                Button(role: .destructive) { Task { await remove() } } label: { HStack { Text("永久移除"); Spacer(); if stage != nil { ProgressView() } } }
                    .disabled(typed.trimmingCharacters(in: .whitespaces).lowercased() != name || stage != nil)
            } header: {
                Text("输入 \(name) 确认").textCase(nil)
            } footer: {
                switch stage {
                case .routing: Text("正在恢复域名原来的收信设置…")
                case .files: Text("正在删除邮件…")
                case .program: Text("正在删除邮箱程序…")
                case nil: Text("移除以后，域名恢复成开通之前的收信设置。以前没有用过邮箱服务的话，就收不到邮件了。")
                }
            }
        }
        .navigationTitle("从 Cloudflare 移除")
        .navigationBarTitleDisplayMode(.inline)
        .navigationBarBackButtonHidden(stage != nil)
        .interactiveDismissDisabled(stage != nil)
        .errorAlert($error)
    }

    private func remove() async {
        stage = .routing
        defer { stage = nil }
        do { try await app.removeService(web.authenticate) { s in Task { @MainActor in if stage != nil { stage = s } } } } catch OAuthError.cancelled {} catch { self.error = error }
    }
}
