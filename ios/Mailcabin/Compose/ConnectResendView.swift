import AuthenticationServices
import MailcabinCore
import SwiftUI

/// 授权后马上关掉，剩下的在后台做（见 ResendSetup）
struct ConnectResendView: View {
    let domain: String
    /// 写着信打开的：说明这封会自动发出
    var sending = false
    var onAuthorized: () -> Void = {}
    @Environment(AppModel.self) private var app
    @Environment(\.dismiss) private var dismiss
    @Environment(\.webAuthenticationSession) private var web
    @State private var working = false
    @State private var error: String?

    var body: some View {
        // 大字号时内容放不下，上面的说明可以滚动，按钮一直在
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                Image(systemName: "paperplane.circle.fill").font(.system(size: 44)).foregroundStyle(.tint).accessibilityHidden(true)
                Text("连接 Resend，就能发给任何人").font(.title2.bold())
                Text("Cloudflare 免费账户只能发给你验证过的地址。Resend 是另一个发信服务，免费版每天可以发 100 封给任何人。")
                    .foregroundStyle(.secondary)
                Text(sending ? "点同意后就不用管了，剩下的在后台自动配好，这封邮件也会自动发出。" : "点同意后就不用管了，剩下的在后台自动配好。")
                    .foregroundStyle(.secondary)
                ErrorText(message: error)
            }
            .frame(maxWidth: 560, alignment: .leading)
            .padding([.horizontal, .top], 26)
            .frame(maxWidth: .infinity)
        }
        .scrollBounceBehavior(.basedOnSize)
        .safeAreaInset(edge: .bottom) {
            VStack(spacing: 14) {
                PrimaryButton(title: "连接 Resend", busy: working) { Task { await connect() } }
                Button("以后再说") { dismiss() }.disabled(working)
            }
            .frame(maxWidth: 560)
            .padding(.horizontal, 26)
            .padding(.vertical, 12)
        }
        .interactiveDismissDisabled(working)
    }

    private func connect() async {
        working = true
        error = nil
        defer { working = false }
        do {
            try await app.resend.start(domain: domain, web.authenticate)
            dismiss()
            onAuthorized()
        } catch OAuthError.cancelled {
        } catch {
            self.error = SetupModel.explain(error)
        }
    }
}
