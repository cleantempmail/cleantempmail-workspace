import AuthenticationServices
import MailcabinCore
import SwiftUI

struct ComposeView: View {
    let defaultDomain: String
    @AppStorage("lastDomain") private var lastDomain = ""
    @State private var domains: [String] = []
    @Environment(AppModel.self) private var app
    @Environment(\.dismiss) private var dismiss
    @AppStorage("lastSender") private var name = "hello"
    @State private var to = ""
    @State private var subject = ""
    @State private var text = ""
    @State private var draftID = UUID().uuidString.lowercased()
    @State private var sending = false
    @State private var error: String?
    @State private var connecting = false

    private var domain: String { domains.contains(lastDomain) ? lastDomain : defaultDomain }

    private var recipients: [String] {
        to.split(whereSeparator: { ",;，； \n".contains($0) }).map(String.init)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    HStack(spacing: 2) {
                        Text("发件人").foregroundStyle(.secondary).padding(.trailing, 8)
                        TextField("名字", text: $name).multilineTextAlignment(.trailing).fixedSize()
                        if domains.count > 1 {
                            Menu {
                                Picker("域名", selection: Binding(get: { domain }, set: { lastDomain = $0 })) {
                                    ForEach(domains, id: \.self) { Text(verbatim: "@\($0)").tag($0) }
                                }
                            } label: {
                                HStack(spacing: 4) {
                                    Text(verbatim: "@\(domain)").lineLimit(1)
                                    Image(systemName: "chevron.up.chevron.down").font(.caption2)
                                }
                            }
                        } else {
                            Text(verbatim: "@\(domain)").foregroundStyle(.secondary)
                        }
                    }
                    TextField("收件人", text: $to).keyboardType(.emailAddress).textContentType(.emailAddress)
                    TextField("主题", text: $subject)
                }
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                Section { TextField("正文", text: $text, axis: .vertical).lineLimit(8...) }
                if let error { Section { ErrorText(message: error) } }
            }
            .navigationTitle("写邮件")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    if sending { ProgressView() } else { Button("发送") { Task { await send() } }.disabled(recipients.isEmpty || name.isEmpty) }
                }
            }
        }
        .interactiveDismissDisabled(!text.isEmpty || sending)
        // 有多个域名时可以选用哪个发；只列能发信的
        .task {
            let all = (try? await app.call { try await $0.domains() }) ?? []
            domains = all.filter { $0.send_provider != "none" }.map(\.name)
        }
        // 免费账户第一次发信：连接 Resend 后自动把这封信发出去
        .sheet(isPresented: $connecting) {
            ConnectResendView(domain: domain) { Task { await send() } }
                .presentationDetents([.medium, .large])
        }
    }

    private func send() async {
        guard app.account?.canSendToAnyone == true else {
            connecting = true
            return
        }
        sending = true
        error = nil
        defer { sending = false }
        let draft = MailboxClient.Draft(from: "\(name)@\(domain)", to: recipients, subject: subject, text: text, draftId: draftID)
        do {
            _ = try await app.call { try await $0.send(draft) }
            dismiss()
        } catch {
            self.error = SetupModel.explain(error)
        }
    }
}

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
                error = "已经配好，Resend 还在验证你的域名。过几分钟再点发送就可以了。"
            }
        } catch OAuthError.cancelled {
        } catch {
            self.error = SetupModel.explain(error)
        }
    }
}
