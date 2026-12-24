import AuthenticationServices
import MailcabinCore
import SwiftUI

struct ConnectResendView: View {
    let domain: String
    let onReady: () -> Void
    @Environment(AppModel.self) private var app
    @Environment(\.dismiss) private var dismiss
    @Environment(\.webAuthenticationSession) private var web
    @State private var working = false
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            Image(systemName: "paperplane.circle.fill").font(.system(size: 48)).foregroundStyle(.tint).accessibilityHidden(true)
            Text("连接 Resend，就能发给任何人").font(.title2.bold())
            Text("Cloudflare 免费账户只能发给你验证过的地址。Resend 是另一个发信服务，免费版每天可以发 100 封给任何人。点同意后自动配好，写好的邮件不会丢。")
                .foregroundStyle(.secondary)
            Spacer(minLength: 0)
            if working { Text("正在配置并等待 Resend 验证，通常要几分钟。").font(.footnote).foregroundStyle(.secondary) }
            ErrorText(message: error)
            PrimaryButton(title: "连接 Resend", busy: working) { Task { await connect() } }
            Button("以后再说") { dismiss() }.frame(maxWidth: .infinity).disabled(working)
        }
        .padding(26)
        .interactiveDismissDisabled(working)
    }

    private func connect() async {
        working = true
        error = nil
        defer { working = false }
        do {
            switch try await app.connectResend(domain: domain, web.authenticate) {
            case .ready:
                dismiss()
                onReady()
            case .stillVerifying:
                error = String(localized: "已经配好，Resend 还在验证你的域名。过几分钟再点发送就可以了。")
            }
        } catch OAuthError.cancelled {
        } catch {
            self.error = SetupModel.explain(error)
        }
    }
}
