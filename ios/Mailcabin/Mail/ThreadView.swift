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

    private var row: MailThread? { mail.list.threads.first { $0.id == threadID } }

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                if let model {
                    ThreadContent(mail: mail, model: model, labels: labels, compose: reply, compose1: compose)
                        .onChange(of: model.detail?.messages.count) { old, new in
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
                    if let model { AssistMenu(model: model) }
                    if let row { ThreadMenu(threads: [row], folder: folder, act: act, choose: { choosing = $0 }) }
                }
            }
            ToolbarItemGroup(placement: .bottomBar) {
                Button(ThreadAction.remove(in: folder).title, systemImage: "trash") { act(.remove(in: folder), [threadID]) }
                if let primary = ThreadAction.primary(in: folder) { Button(primary.title, systemImage: primary.icon) { act(primary, [threadID]) } }
                Button("标签", systemImage: "tag") { choosing = .label([threadID]) }
                Spacer()
                ReplyMenu(message: model?.last, reply: reply)
            }
        }
        .threadChoice($choosing, mail: mail, folder: folder) { if row == nil { close() } }
        .refreshable { await model?.load() }
        .task {
            let model = model ?? ThreadModel(id: threadID, trash: folder == .trash, app: app)
            self.model = model
            if await model.load() { mail.opened(threadID) }
        }
        // 列表刷新后这个会话有了新邮件：接着显示出来
        .onChange(of: row?.date) { old, new in
            if let old, let new, new > old { Task { if await model?.load() == true { mail.opened(threadID) } } }
        }
    }

    private var labels: [MailLabel] {
        let ids = row?.labels ?? model?.detail?.labels ?? []
        return mail.labels.filter { ids.contains($0.id) }
    }

    private func act(_ action: ThreadAction, _ ids: [String]) {
        if action.removes(from: folder) || action == .unread { close() }
        withAnimation { mail.perform(action, on: ids) }
    }

    private func reply(_ message: MailMessage, _ mode: ReplyMode) { compose(.reply(message, mode)) }
}

private struct ThreadContent: View {
    let mail: MailModel
    let model: ThreadModel
    let labels: [MailLabel]
    let compose: (MailMessage, ReplyMode) -> Void
    let compose1: (ComposeRequest) -> Void

    var body: some View {
        LazyVStack(alignment: .leading, spacing: 10) {
            if let detail = model.detail {
                ThreadHeader(subject: model.subject, labels: labels, offline: model.offline)
                if let summary = model.summary { AssistCard(title: "AI 总结", state: summary, close: model.closeSummary) }
                if let subscription = model.subscription { SubscriptionBanner(message: subscription, toasts: mail.toasts) }
                ForEach(detail.messages) { message in
                    MessageCard(model: model, message: message, remoteImages: mail.app.remoteImages, reply: { compose(message, $0) }, write: compose1)
                        .id(message.id)
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.bottom, 24)
        .frame(maxWidth: 820)
        .frame(maxWidth: .infinity)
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
            Button("AI 总结", systemImage: "sparkles") { Task { await model.summarize() } }
            if let last = model.last(where: { !$0.isSent }) {
                Button("翻译最新一封", systemImage: "character.bubble") {
                    model.expanded.insert(last.id)
                    Task { await model.translate(last.id) }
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
