#if DEBUG
import MailcabinCore
import SwiftUI

/// 只在开发版里有：设置环境变量 MAILCABIN_SCREEN=页面名，启动后直接打开那一页，用来批量截图（见 ios/dev/screens.sh）
struct DebugScreen: View {
    static let name = ProcessInfo.processInfo.environment["MAILCABIN_SCREEN"]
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
        case "rules": RuleList(mail: mail)
        case "blocked": BlockList(mail: mail)
        case "identities": IdentityList(mail: mail)
        case "labels": LabelList(mail: mail)
        default: Text(verbatim: "没有这一页：\(name)")
        }
    }
}
#endif
