import MailcabinCore
import SwiftUI

struct ThreadView: View {
    let mail: MailModel
    let threadID: String
    let folder: MailFolder
    let compose: (ComposeRequest) -> Void
    let close: () -> Void
    @Environment(AppModel.self) private var app
    @State private var model: ThreadModel?
    @State private var choosing: ThreadChoice?
    @State private var newRule: MailRule?

    @Environment(\.horizontalSizeClass) private var width

    @ViewBuilder private var actions: some View {
        Button(ThreadAction.remove(in: folder).title, systemImage: "trash") { act(.remove(in: folder), [threadID]) }
        if let primary = ThreadAction.primary(in: folder) { Button(primary.title, systemImage: primary.icon) { act(primary, [threadID]) } }
        Button("标签", systemImage: "tag") { choosing = .label([threadID]) }
    }

    private var row: MailThread? { mail.list.threads.first { $0.id == threadID } }

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                if let model {
                    ThreadContent(mail: mail, model: model, labels: labels, compose: reply, compose1: compose, block: block, makeRule: { newRule = MailRule(like: $0) })
                        .onChange(of: model.detail == nil ? nil : model.visible.count) { old, new in
                            // 长会话打开时直接看到最后一封
                            if old == nil, let new, new > 1, let last = model.last { proxy.scrollTo(last.id, anchor: .top) }
                        }
                }
            }
        }
        .background(Color(.systemGroupedBackground))
        .overlay { if let model { ThreadStatus(model: model) } }
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItemGroup(placement: .topBarTrailing) {
                if let row { Button(row.starred ? "取消星标" : "加星标", systemImage: row.starred ? "star.fill" : "star") { mail.perform(row.starred ? .unstar : .star, on: [threadID]) } }
                Menu("更多", systemImage: "ellipsis") {
                    if let model, mail.hasAI { AssistMenu(model: model) }
                    if let row { ThreadMenu(threads: [row], folder: folder, act: act, choose: { choosing = $0 }) }
                }
            }
            // 分栏时放在上面，和系统「邮件」一样。不能放底部：折叠屏展开、分屏变宽之后，系统会漏掉正文栏的底部按钮
            if width == .regular {
                ToolbarItemGroup(placement: .topBarTrailing) { actions }
                ToolbarItem(placement: .topBarTrailing) { ReplyMenu(message: model?.last, reply: reply) }
            } else {
                ToolbarItemGroup(placement: .bottomBar) {
                    actions
                    Spacer()
                    ReplyMenu(message: model?.last, reply: reply)
                }
            }
        }
        .threadChoice($choosing, mail: mail, folder: folder) { if row == nil { close() } }
        .refreshable { await load() }
        .sheet(item: $newRule) { RuleEditor(rule: $0, mail: mail) }
        .task {
            let model = model ?? ThreadModel(id: threadID, trash: folder == .trash, spam: folder == .spam, side: folder.side, app: app)
            self.model = model
            await load()
        }
        // 列表刷新后这个会话有了新邮件：接着显示出来
        .onChange(of: row?.date) { old, new in
            if let old, let new, new > old { Task { await load() } }
        }
    }

    private func load() async {
        guard let model, await model.load() else { return }
        if model.side == .received { mail.opened(threadID) }
        if folder != .trash, let detail = model.detail { mail.list.learn(detail) }
    }

    private var labels: [MailLabel] {
        let ids = row?.labels ?? model?.detail?.labels ?? []
        return mail.labels.filter { ids.contains($0.id) }
    }

    private func act(_ action: ThreadAction, _ ids: [String]) {
        if action.removes(from: folder) || action == .unread { close() }
        withAnimation { mail.perform(action, on: ids) }
    }

    private func block(_ pattern: String) {
        close()
        withAnimation { mail.block(pattern, thread: threadID) }
    }

    private func reply(_ message: MailMessage, _ mode: ReplyMode) { compose(.reply(message, mode)) }
}

private struct ThreadContent: View {
    let mail: MailModel
    let model: ThreadModel
    let labels: [MailLabel]
    let compose: (MailMessage, ReplyMode) -> Void
    let compose1: (ComposeRequest) -> Void
    let block: (String) -> Void
    let makeRule: (MailMessage) -> Void
    @State private var peeking: MailMessage?

    var body: some View {
        LazyVStack(alignment: .leading, spacing: 10) {
            if let detail = model.detail {
                ThreadHeader(subject: model.subject, labels: labels, offline: model.offline)
                if let summary = model.summary { AssistCard(title: "AI 总结", state: summary, close: model.closeSummary) }
                if model.side == .received, let subscription = model.subscription { SubscriptionBanner(message: subscription, toasts: mail.toasts) }
                if model.side == .received { ForEach(detail.opening) { sent in OtherSideLine(message: sent, opening: true) { peeking = sent } } }
                ForEach(model.visible) { message in
                    MessageCard(model: model, message: message, mail: mail, reply: { compose(message, $0) }, write: compose1, block: block, makeRule: { makeRule(message) })
                        .id(message.id)
                    ForEach(detail.answers(to: message)) { answer in OtherSideLine(message: answer, opening: false) { peeking = answer } }
                }
            }
        }
        .sheet(item: $peeking) { message in
            MessagePeek(model: model, message: message, mail: mail)
        }
        .aiConsent(model.gate)
        .padding(.horizontal, 16)
        .padding(.bottom, 24)
        .frame(maxWidth: 820)
        .frame(maxWidth: .infinity)
    }
}

/// 另一边的邮件只留一行：收到的邮件下面是「已回复」，发出的邮件下面是「对方已回复」。内容不混在一起，点开单独看
private struct OtherSideLine: View {
    let message: MailMessage
    /// 自己先发出、对方才回的那封
    let opening: Bool
    let open: () -> Void

    var body: some View {
        Button(action: open) {
            HStack(spacing: 6) {
                Image(systemName: opening ? "paperplane.fill" : "arrowshape.turn.up.left.fill").font(.caption)
                Text(title).lineLimit(1)
                Text(message.date, format: .listDate)
                if !message.isSent, !message.isRead { Circle().fill(.tint).frame(width: 8, height: 8).accessibilityLabel("未读") }
                Image(systemName: "chevron.right").font(.caption2.weight(.semibold)).foregroundStyle(.tertiary)
            }
            .font(.subheadline)
            .foregroundStyle(.secondary)
            .padding(.horizontal, 18)
            .padding(.vertical, 4)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
    }

    private var title: String {
        if opening { return String(localized: "你先发出的邮件") }
        return message.isSent ? String(localized: "已回复") : String(localized: "\(message.sender.display) 已回复")
    }
}

/// 单独看另一边的一封
private struct MessagePeek: View {
    let model: ThreadModel
    let message: MailMessage
    let mail: MailModel
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ScrollView { MessageCard(model: model, message: message, mail: mail, alwaysOpen: true).padding(16) }
                .background(Color(.systemGroupedBackground))
                .navigationTitle(message.isSent ? "我发出的" : "收到的回复")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar { ToolbarItem(placement: .confirmationAction) { Button("完成") { dismiss() } } }
        }
        .presentationDetents([.medium, .large])
        .task { if await model.markRead(message.id) { await mail.refreshStats() } }
    }
}

private struct ThreadHeader: View {
    let subject: String
    let labels: [MailLabel]
    let offline: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(subject.isEmpty ? String(localized: "（没有主题）") : subject).font(.title2.bold()).textSelection(.enabled)
            if !labels.isEmpty { HStack(spacing: 6) { ForEach(labels) { LabelChip(label: $0) } } }
            if offline { Label("没有连上网络，显示的是手机里存的内容", systemImage: "wifi.slash").font(.footnote).foregroundStyle(.secondary) }
        }
        .padding(.horizontal, 6)
        .padding(.top, 4)
    }
}

private struct ThreadStatus: View {
    let model: ThreadModel

    var body: some View {
        if model.detail == nil {
            if let error = model.error {
                ContentUnavailableView {
                    Label("没能打开", systemImage: "exclamationmark.triangle")
                } description: {
                    Text(error)
                } actions: {
                    Button("重试") { Task { await model.load() } }.buttonStyle(.bordered)
                }
            } else {
                ProgressView()
            }
        }
    }
}

private struct AssistMenu: View {
    let model: ThreadModel

    var body: some View {
        Section {
            Button("AI 总结", systemImage: "sparkles") { model.gate.run { await model.summarize() } }
            if let last = model.last(where: { !$0.isSent }) {
                Button("翻译最新一封", systemImage: "character.bubble") {
                    model.gate.run {
                        model.expanded.insert(last.id)
                        await model.translate(last.id)
                    }
                }
            }
        }
    }
}

extension ThreadModel {
    func last(where condition: (MailMessage) -> Bool) -> MailMessage? { detail?.messages.last(where: condition) }
}

struct ReplyMenu: View {
    let message: MailMessage?
    let reply: (MailMessage, ReplyMode) -> Void

    var body: some View {
        Menu("回复", systemImage: "arrowshape.turn.up.left") {
            if let message {
                Button("回复", systemImage: "arrowshape.turn.up.left") { reply(message, .reply) }
                if message.to.count + message.cc.count > 1 { Button("全部回复", systemImage: "arrowshape.turn.up.left.2") { reply(message, .replyAll) } }
                Button("转发", systemImage: "arrowshape.turn.up.right") { reply(message, .forward) }
            }
        } primaryAction: {
            if let message { reply(message, .reply) }
        }
        .disabled(message == nil)
    }
}

/// AI 的结果：说明是谁处理的，可以收起
struct AssistCard: View {
    let title: LocalizedStringKey
    let state: ThreadModel.Assist
    let close: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label(title, systemImage: "sparkles").font(.subheadline.bold()).foregroundStyle(.tint)
                Spacer()
                Button("收起", systemImage: "xmark", action: close).labelStyle(.iconOnly).font(.footnote).foregroundStyle(.secondary)
            }
            switch state {
            case .working: HStack(spacing: 10) { ProgressView(); Text("正在处理，长邮件要十几秒…").foregroundStyle(.secondary) }.font(.subheadline)
            case .text(let text): Text(text).font(.callout).textSelection(.enabled)
            case .failed(let why): ErrorText(message: why)
            }
            if case .text = state { Text("由你 Cloudflare 账户里的 AI 处理，可能有错，请核对原文。").font(.caption).foregroundStyle(.tertiary) }
        }
        .card()
        
    }
}

private struct SubscriptionBanner: View {
    let message: MailMessage
    let toasts: ToastCenter
    @Environment(AppModel.self) private var app
    @Environment(\.openURL) private var openURL
    @State private var confirming = false
    @State private var working = false
    @State private var done = false

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "newspaper").foregroundStyle(.secondary)
            Text(done ? "已退订 \(message.sender.display)" : "这是订阅邮件").font(.subheadline).foregroundStyle(.secondary)
            Spacer()
            if working { ProgressView() } else if !done { Button("退订") { confirming = true }.font(.subheadline.bold()) }
        }
        .card(padding: 14)
        .confirmationDialog("退订 \(message.sender.display)？", isPresented: $confirming, titleVisibility: .visible) {
            Button("退订", role: .destructive) { Task { await unsubscribe() } }
        } message: {
            Text("会向发件方发出退订请求，以后不再收到这类邮件。")
        }
    }

    private func unsubscribe() async {
        working = true
        defer { working = false }
        do {
            switch try await app.call({ try await $0.unsubscribe(message: message.id) }) {
            case .done: done = true
            case .open(let url): openURL(url)
            }
        } catch { toasts.error(error) }
    }
}
