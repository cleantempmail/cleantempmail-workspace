import MailcabinCore
import SwiftUI

struct SettingsView: View {
    @Environment(AppModel.self) private var app
    @Environment(\.dismiss) private var dismiss
    @State private var connecting = false
    @State private var confirmingLogout = false

    var body: some View {
        NavigationStack {
            Form {
                if let account = app.account {
                    Section("邮箱") {
                        if account.deployment.isManaged { LabeledContent("域名", value: account.domain ?? "") }
                        if let email = account.email { LabeledContent("Cloudflare", value: email) }
                        if let url = account.urls.first { LabeledContent("网页版") { Link(url.host() ?? "", destination: url) } }
                    }
                    if account.deployment.isManaged {
                        Section {
                            if account.canSendToAnyone {
                                LabeledContent("发信", value: "可以发给任何人")
                            } else {
                                Button("连接 Resend") { connecting = true }
                            }
                        } footer: {
                            if !account.canSendToAnyone { Text("连接后可以发给任何人。也可以等第一次写信时再连接。") }
                        }
                    }
                }
                if app.config.pushRelay == nil {
                    Section { LabeledContent("新邮件通知", value: "这个测试版还没有") }
                } else {
                    NotificationSection()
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
                    Text("邮件都在你自己的 Cloudflare 账户里，不会删除，重新登录就能看到。")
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

private struct NotificationSection: View {
    @Environment(AppModel.self) private var app

    var body: some View {
        Section {
            Toggle("新邮件通知", isOn: Binding(get: { app.pushEndpoint != nil }, set: { on in Task { if on { await app.enablePush() } else { await app.disablePush() } } }))
            ErrorText(message: app.pushError)
        } footer: {
            Text("通知经过的服务器只知道「有新邮件」。发件人和主题由手机直接从你的邮箱取。")
        }
    }
}
