import MailcabinCore
import SwiftUI
import WebKit

/// 显示网页格式的正文。邮件内容不可信，所以：
/// - 不运行邮件里的脚本，内容安全策略只允许图片和内联样式
/// - 图片走自定义网址协议，由应用带着登录信息向用户自己的邮箱取；网页本身拿不到登录信息，也不会直接访问发件人的服务器
/// - 点链接交给系统浏览器打开，页面自己不能跳转
struct MailWebView: UIViewRepresentable {
    struct PageInfo: Equatable {
        var height: CGFloat = 0
        var hasQuotes = false
        var blockedImages = 0
    }

    let html: String
    let showQuotes: Bool
    let client: AppModel
    @Binding var info: PageInfo
    let write: (ComposeRequest) -> Void
    @Environment(\.openURL) private var openURL

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.defaultWebpagePreferences.allowsContentJavaScript = false
        config.dataDetectorTypes = [.link, .phoneNumber]
        config.setURLSchemeHandler(MailResourceHandler(app: client), forURLScheme: MailResourceHandler.scheme)
        config.userContentController.addUserScript(WKUserScript(source: Self.script, injectionTime: .atDocumentEnd, forMainFrameOnly: true, in: .defaultClient))
        config.userContentController.add(WeakHandler(context.coordinator), contentWorld: .defaultClient, name: "page")
        let view = ResizingWebView(frame: CGRect(x: 0, y: 0, width: 340, height: 40), configuration: config)
        view.navigationDelegate = context.coordinator
        view.scrollView.isScrollEnabled = false
        view.scrollView.contentInsetAdjustmentBehavior = .never
        view.isOpaque = false
        view.backgroundColor = Self.isPlain(html) ? .clear : .white
        view.allowsLinkPreview = false
        return view
    }

    func updateUIView(_ view: WKWebView, context: Context) {
        context.coordinator.parent = self
        if context.coordinator.loaded != html {
            context.coordinator.loaded = html
            context.coordinator.quotes = showQuotes
            view.loadHTMLString(Self.document(html, quotesOpen: showQuotes), baseURL: MailResourceHandler.base)
        } else if context.coordinator.quotes != showQuotes {
            context.coordinator.quotes = showQuotes
            view.evaluateJavaScript("cfmQuotes(\(showQuotes))", in: nil, in: .defaultClient)
        }
    }

    static func dismantleUIView(_ view: WKWebView, coordinator _: Coordinator) {
        view.configuration.userContentController.removeAllUserScripts()
        view.configuration.userContentController.removeAllScriptMessageHandlers()
    }

    /// 服务端的安全策略在响应头里，这里直接加载内容，所以写进页面本身
    static func document(_ html: String, quotesOpen: Bool = false) -> String {
        let style = isPlain(html) ? #"<style id="cfm-plain">\#(plainStyle)</style>"# : ""
        let security = #"<meta http-equiv="Content-Security-Policy" content="default-src 'none'; img-src data: \#(MailResourceHandler.scheme):; style-src 'unsafe-inline'; font-src data:; form-action 'none'; base-uri 'none'">"# + (quotesOpen ? #"<meta name="cfm-quotes" content="open">"# : "")
        // 没说明宽度的页面，系统会按电脑宽度排版再缩小，字小得看不清
        let policy = html.contains("name=\"viewport\"") || html.contains("name=viewport") ? security : security + #"<meta name="viewport" content="width=device-width, initial-scale=1">"#
        if let head = html.range(of: "<head>") { return html.replacingCharacters(in: head, with: "<head>" + policy).replacingOccurrences(of: "</head>", with: style + "</head>") }
        return policy + style + html
    }

    /// 没有自己排版的邮件（多数是个人写的信）：用系统字体、跟随深浅色，看起来和纯文字邮件一样。
    /// 有表格、图片、背景或整套样式的保持白底原样，否则深色模式下会有看不清的字
    static func isPlain(_ html: String) -> Bool {
        guard let body = html.range(of: "<body") else { return false }
        return !html[body.lowerBound...].contains(/<(table|img|style)|bgcolor|background/.ignoresCase())
    }

    private static let plainStyle = """
    :root { color-scheme: light dark; }
    html, body { margin: 0; padding: 0; background: transparent; color: CanvasText; }
    body, [style*="font-size:14px"], [style*="font-size: 14px"] { font: -apple-system-body !important; line-height: 1.45 !important; }
    p { margin: 0 0 .5em; } a { color: -apple-system-blue; }
    blockquote { margin: 8px 0; padding-left: 12px; border-left: 3px solid rgba(128,128,128,.4) !important; color: GrayText !important; }
    """

    /// 量出内容高度；内容比屏幕宽（很多营销邮件固定 600 像素）时整体缩小到放得下
    private static let script = """
    (() => {
      const post = (m) => webkit.messageHandlers.page.postMessage(m);
      const quoteSelector = '.gmail_quote, blockquote[type=cite], .cfm-quote, #divRplyFwdMsg, .yahoo_quoted';
      const viewport = document.querySelector('meta[name=viewport]') || document.head.appendChild(Object.assign(document.createElement('meta'), { name: 'viewport' }));
      const original = viewport.content || 'width=device-width, initial-scale=1';
      let width = 0, resizing;
      // 写死的黑、灰文字颜色去掉，跟随深浅色；彩色的强调保留
      if (document.getElementById('cfm-plain')) document.querySelectorAll('[style*=color], font[color]').forEach((n) => {
        const c = (getComputedStyle(n).color.match(/\\d+/g) || []).slice(0, 3).map(Number);
        if (c.length === 3 && Math.max(...c) - Math.min(...c) < 40) { n.style.color = 'inherit'; n.removeAttribute('color'); }
      });
      const hasQuotes = !!document.querySelector(quoteSelector) && document.body.innerText.trim().length > 0;
      const blocked = document.querySelectorAll('img[data-cfm-blocked], img[data-cfm-src], .cfm-blocked').length || Number(document.body.dataset.cfmRemote || 0);
      const measure = () => {
        const need = Math.max(document.documentElement.scrollWidth, document.body.scrollWidth);
        if (!width && need > innerWidth + 4) { width = Math.min(need, 1400); viewport.content = 'width=' + width; setTimeout(measure, 60); return; }
        const r = document.documentElement.getBoundingClientRect();
        post({ height: Math.ceil(Math.max(document.body.scrollHeight, r.height)), width: width || innerWidth, quotes: hasQuotes, blocked });
      };
      // 折叠屏展开、转屏、分屏：按新的宽度从头量，否则还是按原来的宽度缩放，下半截会被切掉
      window.cfmResize = () => { clearTimeout(resizing); resizing = setTimeout(() => { width = 0; viewport.content = original; setTimeout(measure, 60); }, 80); };
      window.cfmQuotes = (on) => { document.body.classList.toggle('cfm-hide-quotes', !on); measure(); };
      if (hasQuotes && !document.querySelector('meta[name=cfm-quotes]')) document.body.classList.add('cfm-hide-quotes');
      // 个人邮件末尾（以及折叠的引用前面）常有一串空行，去掉它们留下的空白
      if (document.getElementById('cfm-plain')) {
        const empty = (n) => n.nodeType === 8 || (n.nodeType === 3 ? !n.data.replace(/[\\s\\u00a0\\u200b]/g, '') : n.nodeName === 'BR' || (!n.matches('hr, input') && !n.querySelector('hr') && [...n.childNodes].every(empty)));
        const trim = (box) => {
          for (let n = box.lastChild, prev; n; n = prev) {
            prev = n.previousSibling;
            if (n.nodeType === 1 && (n.matches(quoteSelector) || n.matches('style, script'))) continue;
            if (empty(n)) { n.remove(); continue; }
            if (n.nodeType === 1) trim(n);
            break;
          }
        };
        trim(document.body);
      }
      new ResizeObserver(measure).observe(document.body);
      document.querySelectorAll('img').forEach((i) => { i.addEventListener('load', measure); i.addEventListener('error', measure); });
      measure();
    })();
    """

    @MainActor
    final class Coordinator: NSObject, WKNavigationDelegate, WKScriptMessageHandler {
        var parent: MailWebView
        var loaded: String?
        var quotes = false

        init(_ parent: MailWebView) { self.parent = parent }

        func userContentController(_: WKUserContentController, didReceive message: WKScriptMessage) {
            guard let m = message.body as? [String: Any], let height = m["height"] as? Double, let width = m["width"] as? Double, let view = message.webView, view.bounds.width > 0 else { return }
            let scale = width > view.bounds.width + 4 ? view.bounds.width / width : 1
            let info = PageInfo(height: min(ceil(height * scale), 60000), hasQuotes: m["quotes"] as? Bool ?? false, blockedImages: (m["blocked"] as? Double).map(Int.init) ?? 0)
            if abs(info.height - parent.info.height) > 1 || info.hasQuotes != parent.info.hasQuotes || info.blockedImages != parent.info.blockedImages { parent.info = info }
        }

        func webView(_: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
            if action.navigationType == .other, action.request.url?.scheme == MailResourceHandler.scheme || action.request.url?.absoluteString == "about:blank" { return .allow }
            if action.navigationType == .linkActivated, let url = action.request.url {
                if url.scheme == "mailto" { parent.write(.mailto(url)) } else if ["http", "https", "tel"].contains(url.scheme) { parent.openURL(url) }
            }
            return .cancel
        }

        /// 系统回收了网页进程（内存紧张）：重新加载，不留一片空白
        func webViewWebContentProcessDidTerminate(_ view: WKWebView) {
            loaded = nil
            quotes = parent.showQuotes
            view.loadHTMLString(MailWebView.document(parent.html, quotesOpen: parent.showQuotes), baseURL: MailResourceHandler.base)
        }
    }
}

/// 宽度变化时让页面重新量一遍
private final class ResizingWebView: WKWebView {
    private var lastWidth: CGFloat = 0

    override func layoutSubviews() {
        super.layoutSubviews()
        guard bounds.width > 0, abs(bounds.width - lastWidth) > 1 else { return }
        // 第一次是刚摆好位置，页面加载完自己会量
        if lastWidth > 0 { evaluateJavaScript("window.cfmResize && cfmResize()", in: nil, in: .defaultClient) }
        lastWidth = bounds.width
    }
}

/// WKUserContentController 会一直持有消息处理者：中间隔一层，避免网页关不掉
@MainActor
final class WeakHandler: NSObject, WKScriptMessageHandler {
    private weak var target: (any WKScriptMessageHandler)?
    init(_ target: any WKScriptMessageHandler) { self.target = target }
    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) { target?.userContentController(controller, didReceive: message) }
}

/// 正文里的图片：mcmail://mail/api/… → 带着登录信息向用户自己的邮箱取
@MainActor
final class MailResourceHandler: NSObject, WKURLSchemeHandler {
    nonisolated static let scheme = "mcmail"
    nonisolated static let base = URL(string: "mcmail://mail/")!
    private let app: AppModel
    private var running: [ObjectIdentifier: Task<Void, Never>] = [:]

    init(app: AppModel) { self.app = app }

    func webView(_: WKWebView, start task: any WKURLSchemeTask) {
        guard let url = task.request.url, let parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return task.didFailWithError(URLError(.badURL)) }
        let key = ObjectIdentifier(task)
        let (path, query) = (parts.path, parts.percentEncodedQuery)
        running[key] = Task { [app] in
            do {
                let image = try await app.call { try await $0.embedded(path: path, query: query) }
                // 停止以后再回复会让应用崩溃
                guard !Task.isCancelled, running[key] != nil else { return }
                task.didReceive(URLResponse(url: url, mimeType: image.type.split(separator: ";").first.map(String.init), expectedContentLength: image.data.count, textEncodingName: nil))
                task.didReceive(image.data)
                task.didFinish()
            } catch {
                guard !Task.isCancelled, running[key] != nil else { return }
                task.didFailWithError(error)
            }
            running[key] = nil
        }
    }

    func webView(_: WKWebView, stop task: any WKURLSchemeTask) { running.removeValue(forKey: ObjectIdentifier(task))?.cancel() }
}
