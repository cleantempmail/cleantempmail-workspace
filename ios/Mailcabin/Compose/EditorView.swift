import MailcabinCore
import SwiftUI
import WebKit

/// 正文编辑器的控制器：放内容、取内容、加格式
@MainActor @Observable
final class EditorController: NSObject, WKScriptMessageHandler, WKNavigationDelegate {
    struct Format: Equatable { var bold = false, italic = false, underline = false, list = false }
    private(set) var format = Format()
    private(set) var focused = false
    private(set) var blank = true
    @ObservationIgnored var onChange: () -> Void = {}
    @ObservationIgnored private(set) var webView: WKWebView?
    @ObservationIgnored private var ready = false
    @ObservationIgnored private var waiting: [CheckedContinuation<Void, Never>] = []
    /// 程序放内容进去时也会触发变化，不算用户修改
    @ObservationIgnored private var loading = true

    func makeView(app: AppModel, placeholder: String) -> WKWebView {
        if let webView { return webView }
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.defaultWebpagePreferences.allowsContentJavaScript = false
        config.setURLSchemeHandler(MailResourceHandler(app: app), forURLScheme: MailResourceHandler.scheme)
        let resource = { (ext: String) in Bundle.main.url(forResource: "editor", withExtension: ext).flatMap { try? String(contentsOf: $0, encoding: .utf8) } ?? "" }
        config.userContentController.addUserScript(WKUserScript(source: resource("js"), injectionTime: .atDocumentEnd, forMainFrameOnly: true, in: .defaultClient))
        config.userContentController.add(WeakHandler(self), contentWorld: .defaultClient, name: "editor")
        let view = EditorWebView(frame: .zero, configuration: config)
        view.isOpaque = false
        view.backgroundColor = .clear
        view.scrollView.backgroundColor = .clear
        view.scrollView.keyboardDismissMode = .interactive
        view.navigationDelegate = self
        let html = resource("html").replacingOccurrences(of: #"id="area""#, with: #"id="area" data-placeholder="\#(HTML.escape(placeholder))""#)
        view.loadHTMLString(html, baseURL: MailResourceHandler.base)
        webView = view
        return view
    }

    func userContentController(_: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let m = message.body as? [String: Any], let type = m["type"] as? String else { return }
        switch type {
        case "ready":
            ready = true
            waiting.forEach { $0.resume() }
            waiting = []
        case "change":
            blank = m["blank"] as? Bool ?? false
            if !loading { onChange() }
        case "state":
            let f = Format(bold: m["bold"] as? Bool ?? false, italic: m["italic"] as? Bool ?? false, underline: m["underline"] as? Bool ?? false, list: m["list"] as? Bool ?? false)
            if f != format { format = f }
        case "focus": focused = m["on"] as? Bool ?? false
        default: break
        }
    }

    func webView(_: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
        action.navigationType == .other && action.request.url?.scheme == MailResourceHandler.scheme ? .allow : .cancel
    }

    private func whenReady() async {
        if !ready { await withCheckedContinuation { waiting.append($0) } }
    }

    @discardableResult
    private func call(_ body: String, _ arguments: [String: Any] = [:]) async -> Any? {
        await whenReady()
        return try? await webView?.callAsyncJavaScript(body, arguments: arguments, in: nil, contentWorld: .defaultClient)
    }

    func setHTML(_ html: String) async {
        loading = true
        await call("cfmEditor.set(html)", ["html": html])
        // 变化通知是异步到的：等它过去再开始算用户修改
        try? await Task.sleep(for: .milliseconds(80))
        loading = false
    }

    func content() async -> (html: String, text: String) {
        let result = await call("return cfmEditor.get()") as? [String: Any]
        return (result?["html"] as? String ?? "", result?["text"] as? String ?? "")
    }

    func prepend(_ html: String) async { await call("cfmEditor.prepend(html)", ["html": html]) }
    func setSignature(_ html: String) async { await call("cfmEditor.setSignature(html)", ["html": html]) }
    func hideQuote(_ hidden: Bool) async { await call("cfmEditor.hideQuote(hidden)", ["hidden": hidden]) }
    func run(_ command: String, _ value: String? = nil) async { await call("cfmEditor.run(command, value)", ["command": command, "value": value ?? NSNull()]) }

    func focus() async {
        await whenReady()
        webView?.becomeFirstResponder()
        await call("cfmEditor.focusStart()")
    }
}

/// 去掉键盘上方系统自带的「上一项、下一项、完成」一条：正文能多露出两行
private final class EditorWebView: WKWebView {
    override var inputAccessoryView: UIView? { nil }
}

struct EditorView: UIViewRepresentable {
    let controller: EditorController
    let app: AppModel
    let placeholder: String

    func makeUIView(context _: Context) -> WKWebView { controller.makeView(app: app, placeholder: placeholder) }
    func updateUIView(_: WKWebView, context _: Context) {}
}

/// 键盘上方的格式按钮
struct FormatBar: View {
    let editor: EditorController
    @State private var linking = false
    @State private var link = ""

    var body: some View {
        ScrollView(.horizontal) {
            HStack(spacing: 4) {
                button("加粗", "bold", editor.format.bold) { await editor.run("bold") }
                button("斜体", "italic", editor.format.italic) { await editor.run("italic") }
                button("下划线", "underline", editor.format.underline) { await editor.run("underline") }
                button("项目符号", "list.bullet", editor.format.list) { await editor.run("insertUnorderedList") }
                button("编号", "list.number", false) { await editor.run("insertOrderedList") }
                button("引用", "text.quote", false) { await editor.run("formatBlock", "blockquote") }
                button("链接", "link", false) { linking = true }
                button("清除格式", "eraser", false) { await editor.run("removeFormat") }
            }
            .padding(.horizontal, 10)
        }
        .scrollIndicators(.hidden)
        .padding(.vertical, 5)
        .floating()
        .padding(.horizontal, 16)
        .padding(.bottom, 8)
        .buttonStyle(.plain)
        .alert("添加链接", isPresented: $linking) {
            TextField("https://", text: $link).keyboardType(.URL).textInputAutocapitalization(.never)
            Button("取消", role: .cancel) { link = "" }
            Button("添加") {
                let url = link.contains("://") ? link : "https://\(link)"
                link = ""
                Task { await editor.run("createLink", url) }
            }
        } message: {
            Text("先选中文字，再添加链接。")
        }
    }

    private func button(_ title: LocalizedStringKey, _ icon: String, _ on: Bool, _ action: @escaping () async -> Void) -> some View {
        Button { Task { await action() } } label: {
            Image(systemName: icon).frame(width: 40, height: 34).background(on ? AnyShapeStyle(.tint.opacity(0.18)) : AnyShapeStyle(.clear), in: .rect(cornerRadius: 8))
        }
        .accessibilityLabel(title)
        .accessibilityAddTraits(on ? .isSelected : [])
    }
}
