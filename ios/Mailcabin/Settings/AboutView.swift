import SwiftUI

/// 官网上的说明页，中文界面打开中文版
@MainActor
enum HelpPage: String {
    case privacy, support
    var url: URL { URL(string: "https://yuncedria.com/apps/mailcabin/\(rawValue)\(AppModel.inChinese ? "-zh" : "")")! }
}

/// 设置最下面：帮助、隐私政策、开源许可
struct AboutSection: View {
    var body: some View {
        Section {
            Link(destination: HelpPage.support.url) { row("帮助和支持", icon: "questionmark.circle.fill", color: .blue) }
            Link(destination: HelpPage.privacy.url) { row("隐私政策", icon: "hand.raised.square.fill", color: .indigo) }
            NavigationLink { LicensesView() } label: { SettingsLabel(title: "开源许可", icon: "doc.text.fill", color: .gray) }
        } header: {
            Text("关于")
        } footer: {
            Text("Mailcabin 是独立开发的应用，和 Cloudflare、Resend 没有隶属关系。")
        }
    }

    private func row(_ title: LocalizedStringKey, icon: String, color: Color) -> some View {
        HStack {
            SettingsLabel(title: title, icon: icon, color: color).foregroundStyle(Color.primary)
            Spacer()
            Image(systemName: "arrow.up.forward").font(.footnote.weight(.semibold)).foregroundStyle(.tertiary).accessibilityHidden(true)
        }
    }
}

private struct LicensesView: View {
    private let text = Bundle.main.url(forResource: "Server", withExtension: nil)
        .flatMap { try? String(contentsOf: $0.appending(path: "licenses.txt"), encoding: .utf8) } ?? ""

    var body: some View {
        ScrollView {
            Text(verbatim: text).font(.footnote.monospaced()).textSelection(.enabled).padding(20).frame(maxWidth: .infinity, alignment: .leading)
        }
        .navigationTitle("开源许可")
        .navigationBarTitleDisplayMode(.inline)
    }
}
