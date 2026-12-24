import MailcabinCore
import SwiftUI
import VisionKit

/// 连接已有的邮箱：网址（或这个邮箱里的任意地址）加管理员密码、扫码，或成员的登录邮件
struct ConnectView: View {
    @Environment(AppModel.self) private var app
    @Environment(\.dismiss) private var dismiss
    @State private var address = ""
    @State private var password = ""
    @State private var busy = false
    @State private var error: String?
    @State private var scanning = false

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("邮箱地址或网址", text: $address)
                        .keyboardType(.emailAddress)
                        .textContentType(.username)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    SecureField("管理员密码", text: $password).textContentType(.password)
                } footer: {
                    Text("填你的邮箱地址，或平时打开网页版的网址。还没有管理员密码的话，先在网页版「设置 → 账户与安全」里设置一个。")
                }
                if let error { Section { ErrorText(message: error) } }
                Section {
                    PrimaryButton(title: "连接", busy: busy) { Task { await connect() } }
                        .disabled(address.isEmpty || password.isEmpty)
                        .listRowInsets(EdgeInsets())
                        .listRowBackground(Color.clear)
                }
                Section {
                    Button("扫码登录", systemImage: "qrcode.viewfinder") { scanning = true }
                    NavigationLink { MemberLoginView() } label: { Label("我是团队成员", systemImage: "person.2") }
                } footer: {
                    Text("二维码在网页版的「设置 → 登录设备」，或另一台手机的「设置 → 登录设备」里。")
                }
            }
            .disabled(busy)
            .navigationTitle("连接已有的邮箱")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } } }
        }
        .interactiveDismissDisabled(busy)
        .sheet(isPresented: $scanning) {
            ScanView { pairing in
                scanning = false
                app.pairing = pairing
            }
        }
        .pairingPrompt()
    }

    private func connect() async {
        busy = true
        error = nil
        defer { busy = false }
        do { try await app.connectExisting(address: address, password: password) } catch { self.error = SetupModel.explain(error) }
    }
}

/// 成员没有密码：先把登录邮件发到他的邮箱，再把邮件里的链接粘贴回来
struct MemberLoginView: View {
    @Environment(AppModel.self) private var app
    @State private var email = ""
    @State private var address = ""
    @State private var sent = false
    @State private var busy = false
    @State private var error: String?

    var body: some View {
        Form {
            Section {
                TextField("你的邮箱", text: $email).keyboardType(.emailAddress).textContentType(.emailAddress)
                TextField("团队邮箱的网址", text: $address).keyboardType(.URL).textContentType(.URL)
                Button { Task { await send() } } label: { HStack { Text(sent ? "再发一次" : "发送登录邮件"); Spacer(); if busy { ProgressView() } } }.disabled(email.isEmpty || address.isEmpty)
            } header: {
                Text("第一步")
            } footer: {
                Text(sent ? "如果这个邮箱是团队成员，几秒后会收到登录邮件。" : "网址问你的管理员，例如 mail.example.com。")
            }
            Section {
                PasteButton(payloadType: String.self) { texts in
                    guard let text = texts.first else { return }
                    Task { @MainActor in await login(text) }
                }
            } header: {
                Text("第二步")
            } footer: {
                Text("在邮件里长按登录链接，选「拷贝链接」，再点这里粘贴。不要直接点开，链接只能用一次。")
            }
            if let error { Section { ErrorText(message: error) } }
        }
        .textInputAutocapitalization(.never)
        .autocorrectionDisabled()
        .disabled(busy)
        .navigationTitle("团队成员登录")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func send() async {
        await perform {
            try await app.sendLoginLink(address: address, email: email.trimmingCharacters(in: .whitespaces))
            sent = true
        }
    }

    private func login(_ text: String) async {
        guard let link = MailboxClient.loginLink(from: text) else { return error = String(localized: "这不是登录链接。请拷贝登录邮件里的整条链接。") }
        await perform { try await app.connect(link: link) }
    }

    private func perform(_ work: () async throws -> Void) async {
        busy = true
        error = nil
        defer { busy = false }
        do { try await work() } catch { self.error = SetupModel.explain(error) }
    }
}

/// 用相机扫登录二维码
/// 登录手机：扫另一台已登录的设备上显示的二维码
struct ScanView: View {
    let found: (PairingCode) -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ScannerPane(hint: "对准网页版或另一台手机上的登录二维码") { text in
                if let code = PairingCode(text) {
                    found(code)
                    return nil
                }
                return WebLoginCode(text) == nil ? "这不是 Mailcabin 的登录二维码" : "这是用来登录网页版的。请扫「设置 → 登录设备」里的二维码"
            }
            .navigationTitle("扫码登录")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } } }
        }
    }
}

/// 相机画面加一句提示。read 认得这个二维码就返回 nil，不认得就返回要告诉用户的话
struct ScannerPane: View {
    let hint: LocalizedStringKey
    let read: (String) -> LocalizedStringKey?
    @State private var problem: LocalizedStringKey?

    var body: some View {
        if DataScannerViewController.isSupported, DataScannerViewController.isAvailable {
            Scanner { problem = read($0) }
                .ignoresSafeArea()
                .overlay(alignment: .bottom) {
                    Text(problem ?? hint)
                        .font(.subheadline.weight(.medium))
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 18)
                        .padding(.vertical, 12)
                        .floating(in: RoundedRectangle(cornerRadius: 22, style: .continuous))
                        .padding(.horizontal, 24)
                        .padding(.bottom, 40)
                }
        } else {
            ContentUnavailableView("现在不能使用相机", systemImage: "camera", description: Text("请在系统「设置 → 隐私与安全性 → 相机」里允许 Mailcabin 使用相机。也可以用系统的「相机」直接扫二维码。"))
        }
    }

    private struct Scanner: UIViewControllerRepresentable {
        let read: (String) -> Void

        func makeUIViewController(context: Context) -> DataScannerViewController {
            let scanner = DataScannerViewController(recognizedDataTypes: [.barcode(symbologies: [.qr])], isHighlightingEnabled: true)
            scanner.delegate = context.coordinator
            try? scanner.startScanning()
            return scanner
        }
        func updateUIViewController(_: DataScannerViewController, context _: Context) {}
        static func dismantleUIViewController(_ scanner: DataScannerViewController, coordinator _: Coordinator) { scanner.stopScanning() }
        func makeCoordinator() -> Coordinator { Coordinator(read) }

        final class Coordinator: NSObject, DataScannerViewControllerDelegate {
            let read: (String) -> Void
            init(_ read: @escaping (String) -> Void) { self.read = read }
            func dataScanner(_: DataScannerViewController, didAdd items: [RecognizedItem], allItems _: [RecognizedItem]) {
                for case .barcode(let code) in items { if let text = code.payloadStringValue { return read(text) } }
            }
        }
    }
}

extension View {
    /// 扫到登录二维码后先问一句：别的应用或网页也能打开这种链接，不能不声不响就连上陌生的邮箱
    func pairingPrompt() -> some View { modifier(PairingPrompt()) }
}

private struct PairingPrompt: ViewModifier {
    @Environment(AppModel.self) private var app
    @State private var connecting = false
    @State private var error: (any Error)?

    func body(content: Content) -> some View {
        content
            .overlay { if connecting { ProgressView().controlSize(.large).padding(28).floating(in: RoundedRectangle(cornerRadius: 22, style: .continuous)) } }
            .alert(app.account == nil ? "连接这个邮箱？" : "已经登录了一个邮箱", isPresented: Binding(get: { app.pairing != nil }, set: { if !$0 { app.pairing = nil } }), presenting: app.pairing) { pairing in
                if app.account == nil {
                    Button("取消", role: .cancel) {}
                    Button("连接") { connect(pairing) }
                } else {
                    Button("好") {}
                }
            } message: { pairing in
                if app.account == nil { Text("\(pairing.server.host() ?? "")\n\n只连接你自己或你的团队的邮箱。") } else { Text("要换成 \(pairing.server.host() ?? "")，请先在设置里退出登录，再扫一次。") }
            }
            .errorAlert($error)
    }

    private func connect(_ pairing: PairingCode) {
        Task {
            connecting = true
            defer { connecting = false }
            do { try await app.connect(pairing) } catch { self.error = error }
        }
    }
}
