import MailcabinCore
import QuickLook
import SwiftUI

/// 会话里的一封邮件：收起时一行，展开时显示正文和附件
struct MessageCard: View {
    let model: ThreadModel
    let message: MailMessage
    let mail: MailModel
    /// 单独看一封时不收起，也不显示操作菜单
    var alwaysOpen = false
    var reply: (ReplyMode) -> Void = { _ in }
    var write: (ComposeRequest) -> Void = { _ in }
    var block: (String) -> Void = { _ in }
    var makeRule: () -> Void = {}

    var body: some View {
        let open = alwaysOpen || model.expanded.contains(message.id)
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .top, spacing: 8) {
                MessageHeader(message: message, recipients: (message.to + message.cc).map { (model.detail?.named($0) ?? $0).display }, open: open) { if !alwaysOpen, model.visible.count > 1 { withAnimation(.snappy) { model.toggle(message.id) } } }
                if open, !alwaysOpen {
                    MessageMenu(message: message, blocked: mail.isBlocked(message.sender.address), ownDomains: mail.domains.map(\.name), reply: reply,
                                star: { on in Task { await model.setStar(on, message: message.id) } }, translate: mail.hasAI ? { model.gate.run { await model.translate(message.id) } } : nil,
                                block: block, unblock: { Task { await mail.unblock(message.sender.address.lowercased()) } }, makeRule: makeRule)
                }
            }
            if open {
                MessageWarnings(message: message)
                if let translation = model.translations[message.id] { AssistCard(title: "译文", state: translation) { model.closeTranslation(message.id) } }
                MessageBody(message: message, allowImages: mail.app.remoteImages, write: write)
                if !message.files.isEmpty { AttachmentGrid(message: message) }
            }
        }
        .card()
    }
}

private struct MessageHeader: View {
    let message: MailMessage
    let recipients: [String]
    let open: Bool
    let toggle: () -> Void
    @State private var showingDetails = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 12) {
                if message.isSent { SentMark() } else { AvatarView(person: message.sender, verified: message.verification?.dmarc == "pass", size: 40) }
                VStack(alignment: .leading, spacing: 2) {
                    HStack(alignment: .firstTextBaseline) {
                        Text(title).font(.headline).lineLimit(1).truncationMode(.middle)
                        if message.starred { Image(systemName: "star.fill").font(.caption).foregroundStyle(.yellow) }
                        Spacer(minLength: 4)
                        Text(message.date, format: .listDate).font(.subheadline).foregroundStyle(.secondary).layoutPriority(1)
                    }
                    if open {
                        Button {
                            withAnimation(.snappy) { showingDetails.toggle() }
                        } label: {
                            HStack(spacing: 3) {
                                Text(addressLine).lineLimit(1).truncationMode(.middle)
                                Image(systemName: showingDetails ? "chevron.up" : "chevron.down").font(.caption2)
                            }
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                    } else {
                        Text(message.snippet).font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
                    }
                }
            }
            .contentShape(.rect)
            .onTapGesture(perform: toggle)
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(.isButton)
            if open, showingDetails { MessageDetails(message: message) }
        }
    }

    /// 收到的写谁发来的，发出的写发给了谁：一眼分得清方向
    private var title: String {
        message.isSent ? String(localized: "发给 \(recipients.joined(separator: "、"))") : message.sender.display
    }

    private var addressLine: String { message.isSent ? String(localized: "用 \(message.sender.address) 发出") : String(localized: "发给 \(message.mailbox)") }
}

/// 自己发出的邮件用蓝色纸飞机，不用头像
private struct SentMark: View {
    var body: some View {
        Image(systemName: "paperplane.fill").font(.system(size: 16)).foregroundStyle(.white).frame(width: 40, height: 40).background(.tint, in: .circle).accessibilityHidden(true)
    }
}

private struct MessageDetails: View {
    let message: MailMessage

    var body: some View {
        Grid(alignment: .topLeading, horizontalSpacing: 12, verticalSpacing: 6) {
            row("发件人", message.sender.name.isEmpty ? message.sender.address : "\(message.sender.name)\n\(message.sender.address)")
            row("收件人", message.to.map(\.address).joined(separator: "\n"))
            if !message.cc.isEmpty { row("抄送", message.cc.map(\.address).joined(separator: "\n")) }
            if !message.bcc.isEmpty { row("密送", message.bcc.map(\.address).joined(separator: "\n")) }
            if let replyTo = message.replyTo, replyTo != message.sender.address { row("回复到", replyTo) }
            row("时间", message.date.formatted(Date.FormatStyle(date: .long, time: .shortened, locale: .app)))
            if let v = message.verification, v.spf != nil || v.dkim != nil || v.dmarc != nil {
                row("验证", "SPF \(v.spf ?? "—") · DKIM \(v.dkim ?? "—") · DMARC \(v.dmarc ?? "—")")
            }
            if let status = message.deliveryStatus, message.isSent { row("投递", Self.delivery(status, message.deliveryDetail)) }
        }
        .font(.footnote)
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.fill.quaternary, in: .rect(cornerRadius: 12))
    }

    private func row(_ name: LocalizedStringKey, _ value: String) -> some View {
        GridRow {
            Text(name).foregroundStyle(.secondary)
            Text(value).textSelection(.enabled)
        }
    }

    static func delivery(_ status: String, _ detail: String?) -> String {
        let text = switch status {
        case "delivered": String(localized: "已送达")
        case "bounced": String(localized: "被退回")
        case "rejected", "failed": String(localized: "没有送达")
        default: String(localized: "已发出")
        }
        return detail.map { "\(text)\n\($0)" } ?? text
    }
}

private struct MessageWarnings: View {
    let message: MailMessage

    var body: some View {
        if !message.isSent, message.verification?.dmarc == "fail" {
            notice("这封邮件没有通过身份验证，发件人可能是冒充的。不要点里面的链接，也不要提供密码或验证码。", "exclamationmark.shield.fill", .red)
        }
        if message.isSent, ["bounced", "rejected", "failed"].contains(message.deliveryStatus) {
            notice(MessageDetails.delivery(message.deliveryStatus ?? "", message.deliveryDetail), "exclamationmark.circle.fill", .red)
        }
    }

    private func notice(_ text: String, _ icon: String, _ color: Color) -> some View {
        Label(text, systemImage: icon)
            .font(.subheadline)
            .foregroundStyle(color)
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(color.opacity(0.1), in: .rect(cornerRadius: 12))
    }
}

/// 有网页格式就按网页显示，否则显示文字
private struct MessageBody: View {
    let message: MailMessage
    let allowImages: Bool
    let write: (ComposeRequest) -> Void
    @Environment(AppModel.self) private var app
    @State private var html: String?
    @State private var showImages = false
    @State private var showQuotes = false
    @State private var info = MailWebView.PageInfo()
    @State private var failed = false

    private var images: Bool { allowImages || showImages }

    var body: some View {
        if message.hasHTML, !failed {
            VStack(alignment: .leading, spacing: 10) {
                if !images, info.blockedImages > 0 {
                    Button("显示图片", systemImage: "photo") { showImages = true }.font(.subheadline).buttonStyle(.bordered).controlSize(.small)
                }
                if let html {
                    MailWebView(html: html, showQuotes: showQuotes, client: app, info: $info, write: write)
                        .frame(height: max(info.height, 22))
                        .background(MailWebView.isPlain(html) ? .clear : .white)
                        .clipShape(.rect(cornerRadius: MailWebView.isPlain(html) ? 0 : 10))
                } else {
                    ProgressView().frame(maxWidth: .infinity, minHeight: 120)
                }
                if info.hasQuotes { QuoteToggle(on: $showQuotes) }
            }
            .task(id: images) { await load() }
        } else {
            PlainTextBody(text: message.text.isEmpty ? message.snippet : message.text)
        }
    }

    private func load() async {
        let (id, images) = (message.id, images)
        let key = "\(id)-\(images)"
        if html == nil, let saved = await app.cache.data(.html, key) { html = String(decoding: saved, as: UTF8.self) }
        do {
            // 同一封邮件的正文不会变：手机里有就不再下载
            if html != nil, await app.cache.data(.html, key) != nil { return }
            let fresh = try await app.call { try await $0.html(message: id, images: images) }
            html = fresh
            await app.cache.save(data: Data(fresh.utf8), .html, key)
        } catch {
            if html == nil { failed = true }
        }
    }
}

/// 纯文字邮件：把「某某写道」之后的引用折叠起来
private struct PlainTextBody: View {
    let text: String
    @State private var showQuotes = false

    var body: some View {
        let parts = Self.split(text)
        VStack(alignment: .leading, spacing: 10) {
            Text(Self.linked(parts.body)).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
            if !parts.quote.isEmpty {
                QuoteToggle(on: $showQuotes)
                if showQuotes { Text(Self.linked(parts.quote)).foregroundStyle(.secondary).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading) }
            }
        }
    }

    static func split(_ text: String) -> (body: String, quote: String) {
        let lines = text.components(separatedBy: "\n")
        guard let start = lines.firstIndex(where: { $0.hasPrefix(">") }), start > 0 else { return (text, "") }
        // 引用前面那行「在 … 写道：」也算引用
        var from = start
        while from > 0, lines[from - 1].trimmingCharacters(in: .whitespaces).isEmpty { from -= 1 }
        if from > 0, lines[from - 1].hasSuffix(":") || lines[from - 1].hasSuffix("：") { from -= 1 }
        let body = lines[..<from].joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        // 引用后面还有内容的是逐段回复，不折叠
        guard !body.isEmpty, !lines[start...].contains(where: { !$0.hasPrefix(">") && !$0.trimmingCharacters(in: .whitespaces).isEmpty }) else { return (text, "") }
        return (body, lines[from...].joined(separator: "\n"))
    }

    /// 网址、邮箱地址和电话号码可以点
    static func linked(_ text: String) -> AttributedString {
        var out = AttributedString(text)
        guard let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue | NSTextCheckingResult.CheckingType.phoneNumber.rawValue) else { return out }
        for match in detector.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
            let phone = match.phoneNumber.flatMap { URL(string: "tel:" + $0.filter { $0.isNumber || $0 == "+" }) }
            guard let url = match.url ?? phone, let range = Range(match.range, in: text), let target = Range(range, in: out) else { continue }
            out[target].link = url
        }
        return out
    }
}

private struct QuoteToggle: View {
    @Binding var on: Bool

    var body: some View {
        Button(on ? "收起引用的内容" : "显示引用的内容") { on.toggle() }.font(.subheadline).buttonStyle(.plain).foregroundStyle(.tint)
    }
}

/// 单封邮件的操作。整个会话的常用操作在屏幕底部，这里不再重复放按钮
private struct MessageMenu: View {
    let message: MailMessage
    let blocked: Bool
    let ownDomains: [String]
    let reply: (ReplyMode) -> Void
    let star: (Bool) -> Void
    let translate: (() -> Void)?
    let block: (String) -> Void
    let unblock: () -> Void
    let makeRule: () -> Void
    @Environment(AppModel.self) private var app
    @State private var original: URL?
    @State private var confirmingBlock = false

    var body: some View {
        let address = message.sender.address.lowercased()
        let domain = address.split(separator: "@").last.map(String.init) ?? ""
        Menu {
            Button("回复", systemImage: "arrowshape.turn.up.left") { reply(.reply) }
            if message.to.count + message.cc.count > 1 { Button("全部回复", systemImage: "arrowshape.turn.up.left.2") { reply(.replyAll) } }
            Button("转发", systemImage: "arrowshape.turn.up.right") { reply(.forward) }
            Divider()
            Button(message.starred ? "取消星标" : "加星标", systemImage: message.starred ? "star.slash" : "star") { star(!message.starred) }
            if !message.isSent {
                if let translate { Button("翻译", systemImage: "character.bubble", action: translate) }
                Button("原始邮件", systemImage: "doc.plaintext") { Task { await openOriginal() } }
                Divider()
                Button("为这类邮件建规则…", systemImage: "wand.and.stars", action: makeRule)
                if blocked { Button("取消屏蔽", systemImage: "hand.raised.slash", action: unblock) } else { Button("屏蔽发件人…", systemImage: "hand.raised", role: .destructive) { confirmingBlock = true } }
            }
        } label: {
            Image(systemName: "ellipsis").font(.body.weight(.medium)).foregroundStyle(Color(.secondaryLabel)).frame(width: 32, height: 28).contentShape(.rect)
        }
        .accessibilityLabel("更多")
        .confirmationDialog("屏蔽 \(message.sender.display)？", isPresented: $confirmingBlock, titleVisibility: .visible) {
            Button("屏蔽 \(address)", role: .destructive) { block(address) }
            // 公共邮箱和自己的域名不提供整个屏蔽
            if !domain.isEmpty, !BlockedSender.isShared(domain: domain), !ownDomains.contains(domain) {
                Button("屏蔽 @\(domain) 的所有人", role: .destructive) { block("@" + domain) }
            }
        } message: {
            Text("以后的来信直接进垃圾邮件，这封也会移过去。可以在「设置 → 屏蔽名单」里取消。")
        }
        .quickLookPreview($original)
    }

    private func openOriginal() async {
        guard let data = try? await app.call({ try await $0.raw(message: message.id) }) else { return }
        original = try? TemporaryFiles.write(data, name: "\(message.subject.isEmpty ? "mail" : message.subject).eml")
    }
}

/// 附件要先存成文件才能预览和分享。放在临时目录，启动时清掉
enum TemporaryFiles {
    private static let root = URL.temporaryDirectory.appending(path: "Attachments")

    static func write(_ data: Data, name: String) throws -> URL {
        let folder = root.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let safe = name.replacingOccurrences(of: "/", with: "-").trimmingCharacters(in: CharacterSet(charactersIn: ".").union(.whitespacesAndNewlines))
        let url = folder.appending(path: safe.isEmpty ? "file" : String(safe.prefix(120)))
        try data.write(to: url, options: .completeFileProtection)
        return url
    }

    static func clear() { try? FileManager.default.removeItem(at: root) }
}
