import MailcabinCore
import SwiftUI

/// 在电脑上用：网页版的网址，和扫码登录
struct WebVersionView: View {
    let url: URL
    let mail: MailModel
    @State private var scanning = false

    var body: some View {
        List {
            Section {
                LabeledContent("网址") { Text(verbatim: url.host() ?? "").textSelection(.enabled) }
                ShareLink(item: url) { Label("发送到电脑", systemImage: "square.and.arrow.up") }
                Link(destination: url) { Label("在这台手机上打开", systemImage: "safari") }
            } footer: {
                Text("在电脑的浏览器里打开这个网址，就能收发邮件，内容和手机上一样。")
            }
            Section {
                Button("扫码登录", systemImage: "qrcode.viewfinder") { scanning = true }.disabled(!supported)
            } footer: {
                if supported {
                    Text("电脑上的登录页会显示二维码。扫一下，在手机上确认，电脑就登录了，不用输密码。")
                } else {
                    Text("你的邮箱服务版本较旧，更新后才能扫码登录。现在可以在「设置 → 密码和安全」里设一个密码，用密码登录网页版。")
                }
            }
        }
        .navigationTitle("网页版")
        .navigationBarTitleDisplayMode(.inline)
        .sheet(isPresented: $scanning) { WebLoginView() }
    }

    private var supported: Bool { mail.me?.hasWebLogin != false }
}

/// 扫网页版登录页的二维码，确认后让那个页面登录。从系统相机点进来时已经有二维码，直接到确认这一步
struct WebLoginView: View {
    @State var code: WebLoginCode?
    @Environment(AppModel.self) private var app
    @Environment(\.dismiss) private var dismiss
    @State private var busy = false
    @State private var done = false
    @State private var error: (any Error)?

    var body: some View {
        NavigationStack {
            Group {
                if app.account == nil || app.isDemo {
                    ContentUnavailableView("还没有登录邮箱", systemImage: "person.crop.circle.badge.questionmark", description: Text("先在这台手机上登录你的邮箱，再扫网页版的二维码。"))
                } else if done {
                    message(icon: "checkmark.circle.fill", color: .green, title: "网页版已登录", text: "电脑上的页面会自动打开你的邮箱。以后要退出那台电脑，可以在「设置 → 登录设备」里移除。") {
                        PrimaryButton(title: "完成") { dismiss() }
                    }
                } else if let code, let account = app.account {
                    if code.belongs(to: account) { confirmation(code) } else {
                        ContentUnavailableView("不是你的邮箱", systemImage: "exclamationmark.triangle", description: Text("二维码来自 \(code.server.host() ?? "")，这台手机登录的是 \(account.urls.first?.host() ?? "")。"))
                    }
                } else {
                    ScannerPane(hint: "对准电脑登录页上的二维码") { text in
                        if let found = WebLoginCode(text) {
                            code = found
                            return nil
                        }
                        return PairingCode(text) == nil ? "这不是网页版登录页的二维码" : "这是用来登录另一台手机的。请扫网页版登录页上的二维码"
                    }
                }
            }
            .navigationTitle("登录网页版")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { if !done { ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() }.disabled(busy) } } }
        }
        .interactiveDismissDisabled(busy)
        .errorAlert($error)
    }

    private func confirmation(_ code: WebLoginCode) -> some View {
        message(icon: "desktopcomputer", color: .accentColor, title: "在电脑上登录你的邮箱？", text: "只有电脑上的登录页是你自己打开的，才点登录。登录后，那台电脑可以看你的全部邮件。") {
            VStack(spacing: 0) {
                LabeledContent("邮箱网址", value: code.server.host() ?? "").padding(14)
                if let browser = code.browser {
                    Divider().padding(.leading, 14)
                    LabeledContent("浏览器", value: browser).padding(14)
                }
            }
            .background(.quaternary.opacity(0.5), in: .rect(cornerRadius: 16, style: .continuous))
            PrimaryButton(title: "登录", busy: busy) { Task { await confirm(code) } }
        }
    }

    private func message(icon: String, color: Color, title: LocalizedStringKey, text: LocalizedStringKey, @ViewBuilder actions: () -> some View) -> some View {
        ScrollView {
            VStack(spacing: 22) {
                Image(systemName: icon).font(.system(size: 56)).foregroundStyle(color).accessibilityHidden(true).padding(.top, 28)
                VStack(spacing: 10) {
                    Text(title).font(.title2.bold())
                    Text(text).font(.subheadline).foregroundStyle(.secondary)
                }
                .multilineTextAlignment(.center)
                actions()
            }
            .padding(24)
            .frame(maxWidth: 480)
            .frame(maxWidth: .infinity)
        }
    }

    private func confirm(_ code: WebLoginCode) async {
        busy = true
        defer { busy = false }
        // 手机拿在别人手里时，不能就这样登录他的电脑
        if AppLock.available, !(await AppLock.confirm(String(localized: "在电脑上登录你的邮箱"))) { return }
        do {
            try await app.call { try await $0.confirmWebLogin(code.code) }
            withAnimation { done = true }
        } catch { self.error = error }
    }
}

extension View {
    /// 用系统相机扫码进来时，应用里可能正开着写信、设置这些弹窗，所以从最上面一层弹出确认页
    func webLoginOnTop(_ model: AppModel) -> some View {
        onChange(of: model.webLogin, initial: true) { _, code in
            guard let code else { return }
            model.webLogin = nil
            let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            guard let window = (scenes.first { $0.activationState != .background } ?? scenes.first)?.windows.first(where: { $0.windowLevel == .normal && $0.rootViewController != nil }) else { return }
            var top = window.rootViewController
            while let next = top?.presentedViewController, !next.isBeingDismissed { top = next }
            top?.present(UIHostingController(rootView: WebLoginView(code: code).environment(model)), animated: true)
        }
    }
}
