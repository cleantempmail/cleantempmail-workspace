#if DEBUG
import MailcabinCore
import SwiftUI

/// 商店截图（见 ios/store/shots.sh）：MAILCABIN_STORE=1 时每次启动都用当前语言重新进入演示邮箱；
/// MAILCABIN_THREAD=会话编号 时直接打开那个会话
enum StoreShot {
    static let on = ProcessInfo.processInfo.environment["MAILCABIN_STORE"] != nil
    @MainActor static func prepare(_ app: AppModel) {
        guard on else { return }
        app.enterDemo()
        app.pendingThread = ProcessInfo.processInfo.environment["MAILCABIN_THREAD"].flatMap { $0.isEmpty ? nil : $0 }
    }
}

/// 只在开发版里有：设置环境变量 MAILCABIN_SCREEN=页面名，启动后直接打开那一页，用来批量截图（见 ios/dev/screens.sh）
struct DebugScreen: View {
    static let name = ProcessInfo.processInfo.environment["MAILCABIN_SCREEN"].flatMap { $0.isEmpty ? nil : $0 }
    let name: String
    let mail: MailModel
    @Environment(AppModel.self) private var app

    var body: some View {
        page
            .overlay { ToastOverlay() }
            .task { await mail.start() }
    }

    private var domain: String { mail.domains.last?.name ?? "" }

    @ViewBuilder private var page: some View {
        switch name {
        case "settings": SettingsView(mail: mail)
        case "wide-mail": WideMail(app: app)
        case "setup":
            if let zone = try? JSONDecoder().decode(CloudflareZone.self, from: Data(#"{"id":"z","name":"example.com","status":"active"}"#.utf8)) {
                NavigationStack { SetupPageView(setup: SetupModel(app: app, finished: zone)) }
            }
        case "setup-mailboxes":
            NavigationStack { SetupPageView(setup: SetupModel(app: app, page: .mailboxes([SelfHosted(worker: "cf-mailbox", urls: [URL(string: "https://web.example.com")!], owner: .me), SelfHosted(worker: "b", urls: [URL(string: "https://team.example.com")!], owner: .other), SelfHosted(worker: "c", urls: [URL(string: "https://new.example.com")!], owner: .nobody)]), error: String(localized: "网络连不上，请检查网络后再试。"))) }
        case "setup-unreachable":
            NavigationStack { SetupPageView(setup: SetupModel(app: app, page: .unreachable(.init(deployment: .existing(URL(string: "https://mail.example.com")!), url: URL(string: "https://mail.example.com")!, reason: String(localized: "网络连不上，请检查网络后再试。"), own: [SelfHosted(worker: "b", urls: [URL(string: "https://web.example.com")!], owner: .me)])))) }
        case "setup-domains":
            if let zones = try? JSONDecoder().decode([CloudflareZone].self, from: Data(#"[{"id":"a","name":"example.com","status":"active"},{"id":"b","name":"example.org","status":"active"}]"#.utf8)) {
                NavigationStack { SetupPageView(setup: SetupModel(app: app, page: .chooseDomain(zones))) }
            }
        case "blocked-images": ScrollView { MissingImagesNotice(count: 3) {}.padding() }
        case "add-domain": AddDomainView(mail: mail)
        case "member": MemberEditor(member: MailMember(), mail: mail, isNew: true) {}
        case "template": TemplateEditor(template: MailTemplate()) {}
        case "password": PasswordEditor(hasPassword: true) {}
        case "pairing": PairingView()
        case "connect": ConnectView()
        case "resend": ConnectResendView(domain: domain)
        case "scan": ScanView { _ in }
        case "web-login": WebLoginView(code: app.account?.urls.first.flatMap { WebLoginCode("mailcabin://web?u=\($0.absoluteString)&c=\(String(repeating: "0f", count: 32))&d=Chrome;macOS") })
        case "web-login-other": WebLoginView(code: WebLoginCode("mailcabin://web?u=https://mail.other.test&c=\(String(repeating: "0f", count: 32))"))
        default: NavigationStack { pushed }
        }
    }

    @ViewBuilder private var pushed: some View {
        switch name {
        case "web": if let url = app.account?.urls.first { WebVersionView(url: url, mail: mail) }
        case "domains": DomainList(mail: mail)
        case "domain": if !mail.domains.isEmpty { DomainDetail(mail: mail, name: domain) }
        case "health": if !mail.domains.isEmpty { DomainHealth(name: domain) }
        case "addresses": AddressList(mail: mail)
        case "address": if let address = mail.addresses.first { AddressEditor(mail: mail, original: address) }
        case "members": MemberList(mail: mail)
        case "templates": TemplateList()
        case "spam": SpamSettings(mail: mail)
        case "delivery": DeliveryView()
        case "storage": StorageView()
        case "system": SystemView()
        case "security": SecurityView()
        case "devices": DeviceList()
        case "service": ServiceView()
        case "removal": RemovalView()
        case "member-login": MemberLoginView()
        case "scheduled": ScheduledView(mail: mail) { _ in }
        case "about": Form { AboutSection() }
        case "rules": RuleList(mail: mail)
        case "blocked": BlockList(mail: mail)
        case "identities": IdentityList(mail: mail)
        case "labels": LabelList(mail: mail)
        default: Text(verbatim: "没有这一页：\(name)")
        }
    }
}
/// 固定 600 像素宽的营销邮件：检查缩放和高度。最下面的绿条完整可见才对
private struct WideMail: View {
    let app: AppModel
    @State private var info = MailWebView.PageInfo()
    private let html = "<html><head><meta name=viewport content=\"width=device-width, initial-scale=1\"></head><body style=\"margin:0\"><table width=600 cellspacing=0 style=\"width:600px\">"
        + (1...8).map { "<tr><td style=\"height:70px;background:\($0 % 2 == 0 ? "#dbe8ff" : "#fff");font:24px sans-serif\">第 \($0) 段，共 600 像素宽</td></tr>" }.joined()
        + "<tr><td style=\"height:60px;background:#1a9e4b;color:#fff;font:24px sans-serif\">到底了</td></tr></table></body></html>"

    var body: some View {
        ScrollView {
            MailWebView(html: html, showQuotes: true, client: app, info: $info) { _ in }.frame(height: max(info.height, 40)).border(.red)
            Text(verbatim: "高度 \(Int(info.height))").padding()
        }
    }
}
#endif
