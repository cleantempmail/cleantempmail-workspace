import MailcabinCore
import SwiftUI

struct DraftsView: View {
    let mail: MailModel
    let compose: (ComposeRequest) -> Void
    @State private var drafts: [SavedDraft]?
    @State private var error: String?

    var body: some View {
        List {
            ErrorText(message: error)
            ForEach(drafts ?? []) { draft in
                Button { compose(.draft(draft)) } label: {
                    OutgoingRow(mail: draft.mail, detail: Text(draft.updated, format: .listDate))
                }
                .buttonStyle(.plain)
            }
            .onDelete { delete($0) }
        }
        .listStyle(.plain)
        .overlay { if let drafts, drafts.isEmpty, error == nil { ContentUnavailableView("没有草稿", systemImage: "doc") } else if drafts == nil, error == nil { ProgressView() } }
        .navigationTitle("草稿")
        .toolbar {
            // 和收件箱一样放在右下角
            ToolbarItemGroup(placement: .bottomBar) {
                Spacer()
                Button("写邮件", systemImage: "square.and.pencil") { compose(.new()) }
            }
        }
        .refreshable { await load() }
        .task(id: mail.draftsVersion) { await load() }
    }

    private func load() async {
        do {
            drafts = try await mail.app.call { try await $0.drafts() }
            error = nil
        } catch { if !(error is CancellationError), (error as? URLError)?.code != .cancelled { self.error = SetupModel.explain(error) } }
    }

    private func delete(_ offsets: IndexSet) {
        let ids = offsets.compactMap { drafts?[$0].id }
        drafts?.remove(atOffsets: offsets)
        Task {
            for id in ids { do { try await mail.app.call { try await $0.deleteDraft(id) } } catch { mail.toasts.error(error) } }
            mail.draftsChanged()
        }
    }
}

struct ScheduledView: View {
    let mail: MailModel
    let compose: (ComposeRequest) -> Void
    @State private var items: [ScheduledMail]?
    @State private var error: String?
    @State private var chosen: ScheduledMail?

    var body: some View {
        List {
            ErrorText(message: error)
            ForEach(items ?? []) { item in
                VStack(alignment: .leading, spacing: 8) {
                    Button { chosen = item } label: { OutgoingRow(mail: item.mail, detail: item.waiting ? Text("等待验证") : Text(item.date, format: .relativeDay)) }
                        .buttonStyle(.plain)
                        .confirmationDialog(item.waiting ? "Resend 验证好你的域名后，这封邮件会自动发出" : "这封邮件将在 \(item.date.formatted(.relativeDay)) 发送", isPresented: Binding(get: { chosen?.id == item.id }, set: { if !$0 { chosen = nil } }), titleVisibility: .visible) {
                            if item.status == "pending", !item.waiting { Button("立即发送") { Task { await sendNow(item) } } }
                            Button("取消并编辑") { Task { await cancel(item, editing: true) } }
                            Button("取消发送", role: .destructive) { Task { await cancel(item, editing: false) } }
                        }
                    if item.status == "failed" {
                        ErrorText(message: item.error ?? String(localized: "没有发出去"))
                        Button("重试") { Task { await run { try await $0.retryScheduled(item.id) } } }.buttonStyle(.bordered).controlSize(.small)
                    }
                }
                .swipeActions {
                    Button("取消发送", systemImage: "xmark", role: .destructive) { Task { await cancel(item, editing: false) } }
                }
            }
        }
        .listStyle(.plain)
        .overlay {
            if let items, items.isEmpty, error == nil {
                ContentUnavailableView("没有定时发送的邮件", systemImage: "calendar.badge.clock", description: Text("写信时点键盘上方的日历按钮，可以选择发送时间。"))
            } else if items == nil, error == nil { ProgressView() }
        }
        .navigationTitle(Text("folder.scheduled"))
        .refreshable { await load() }
        .task(id: mail.draftsVersion) { await load() }
    }

    private func load() async {
        do {
            items = try await mail.app.call { try await $0.scheduled() }
            error = nil
        } catch { if !(error is CancellationError), (error as? URLError)?.code != .cancelled { self.error = SetupModel.explain(error) } }
    }

    private func run(_ body: @Sendable @escaping (MailboxClient) async throws -> Void) async {
        do { try await mail.app.call(body) } catch { mail.toasts.error(error) }
        mail.draftsChanged()
    }

    /// 取消后内容留在草稿里
    private func cancel(_ item: ScheduledMail, editing: Bool) async {
        do {
            let draft = UUID().uuidString.lowercased()
            try await mail.app.call {
                try await $0.save(item.mail, draft: draft) // 先存草稿再取消：中途断网也不会丢
                try await $0.cancelScheduled(item.id)
            }
            if editing { compose(.resume(item.mail, draft: draft)) } else { mail.toasts.show(String(localized: "已取消，邮件在草稿里")) }
        } catch { mail.toasts.error(error) }
        mail.draftsChanged()
    }

    /// 发送失败时服务端会删掉这条定时发送，所以先存一份草稿
    private func sendNow(_ item: ScheduledMail) async {
        let draft = UUID().uuidString.lowercased()
        do {
            let result = try await mail.app.call {
                try await $0.save(item.mail, draft: draft)
                let result = try await $0.sendHeld(item.id)
                try? await $0.deleteDraft(draft)
                return result
            }
            if result.waiting == true { mail.toasts.show(String(localized: "Resend 正在验证你的域名，通过后自动发出。在「定时发送」里可以看到。"), .info, seconds: 8) } else {
                mail.toasts.show(result.warning ?? String(localized: "已发送"), result.warning == nil ? .success : .info)
            }
        } catch { mail.toasts.show(String(localized: "没有发出去，邮件在草稿里：\(SetupModel.explain(error))"), .error, seconds: 8) }
        mail.draftsChanged()
    }
}

private struct OutgoingRow: View {
    let mail: OutgoingMail
    let detail: Text

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(alignment: .firstTextBaseline) {
                Text(mail.to.isEmpty ? String(localized: "（没有收件人）") : mail.to.joined(separator: .nameSeparator)).font(.headline).lineLimit(1)
                Spacer()
                detail.font(.footnote).foregroundStyle(.secondary)
            }
            HStack {
                Text(mail.subject.isEmpty ? String(localized: "（没有主题）") : mail.subject).font(.subheadline).lineLimit(1)
                Spacer(minLength: 0)
                if !mail.attachments.isEmpty { Image(systemName: "paperclip").font(.caption).foregroundStyle(.secondary).accessibilityLabel("有附件") }
            }
            Text(mail.text.split(separator: "\n").first.map(String.init) ?? "").font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
        }
        .padding(.vertical, 3)
        .contentShape(.rect)
    }
}
