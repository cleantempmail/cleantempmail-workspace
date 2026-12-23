import MailcabinCore
import SwiftUI

struct InboxView: View {
    let domain: String?
    @Environment(AppModel.self) private var app
    @Environment(\.scenePhase) private var phase
    @State private var threads: [MailThread] = []
    @State private var loaded = false
    @State private var error: String?
    @State private var composing = false
    @State private var showingSettings = false

    var body: some View {
        NavigationStack {
            List {
                if app.waitingForDomain, let domain { WaitingBanner(domain: domain) }
                if let error { ErrorText(message: error) }
                ForEach(threads) { thread in
                    NavigationLink(value: thread) { ThreadRow(thread: thread) }
                }
            }
            .listStyle(.plain)
            .overlay {
                if loaded, threads.isEmpty, error == nil { EmptyInbox(domain: domain ?? "", waiting: app.waitingForDomain) } else if !loaded { ProgressView() }
            }
            .navigationTitle("收件箱")
            .navigationDestination(for: MailThread.self) { ThreadView(threadID: $0.id, subject: $0.subject) }
            .toolbar {
                ToolbarItem(placement: .topBarLeading) { Button("设置", systemImage: "gearshape") { showingSettings = true } }
                ToolbarItem(placement: .topBarTrailing) { Button("写邮件", systemImage: "square.and.pencil") { composing = true } }
            }
            .refreshable { await load() }
        }
        .sheet(isPresented: $composing) { ComposeView(defaultDomain: domain ?? "") }
        .sheet(isPresented: $showingSettings) { SettingsView() }
        // 应用开着时每 15 秒看一次有没有新邮件；切到后台就停
        .task(id: phase) {
            guard phase == .active else { return }
            while !Task.isCancelled {
                await load()
                await app.checkDomainIsLive()
                try? await Task.sleep(for: .seconds(15))
            }
        }
    }

    private func load() async {
        do {
            let fresh = try await app.call { try await $0.threads() }
            if fresh != threads { threads = fresh }
            error = nil
            loaded = true
            app.store.lastSeen = Date()
            if app.waitingForDomain, !fresh.isEmpty { app.waitingForDomain = false }
        } catch is CancellationError {
        } catch let failure as URLError where failure.code == .cancelled {
        } catch {
            self.error = SetupModel.explain(error)
            loaded = true
        }
    }
}

private struct ThreadRow: View {
    let thread: MailThread

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline) {
                if thread.unread { Circle().fill(.tint).frame(width: 9, height: 9).accessibilityLabel("未读") }
                Text(thread.sender).font(.headline).fontWeight(thread.unread ? .semibold : .regular).lineLimit(1)
                Spacer()
                Text(thread.date, format: Calendar.current.isDateInToday(thread.date) ? .dateTime.hour().minute() : .dateTime.month().day())
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            Text(thread.subject ?? "").font(.subheadline).lineLimit(1)
            Text(thread.snippet ?? "").font(.subheadline).foregroundStyle(.secondary).lineLimit(2)
            if let mailbox = thread.mailbox { Text(mailbox).font(.caption).foregroundStyle(.tint) }
        }
        .padding(.vertical, 4)
    }
}

private struct WaitingBanner: View {
    let domain: String

    var body: some View {
        HStack(spacing: 12) {
            ProgressView()
            Text("正在等 \(domain) 生效，生效后邮件会自动进来。").font(.subheadline)
        }
        .listRowBackground(Color.orange.opacity(0.14))
    }
}

private struct EmptyInbox: View {
    let domain: String
    let waiting: Bool

    var body: some View {
        ContentUnavailableView {
            Label(waiting ? "邮箱建好了" : "邮箱开通了", systemImage: "tray")
        } description: {
            if waiting {
                Text("等域名生效后，任意名字@\(domain) 都能收信。")
            } else {
                Text("现在 任意名字@\(domain) 都能收信。\n试着给自己发一封。")
            }
        }
    }
}

struct ThreadView: View {
    let threadID: String
    let subject: String?
    @Environment(AppModel.self) private var app
    @State private var messages: [MailMessage] = []
    @State private var error: String?

    var body: some View {
        List {
            Text(subject ?? "").font(.title3.bold()).listRowSeparator(.hidden)
            ErrorText(message: error)
            ForEach(messages) { message in MessageView(message: message) }
        }
        .listStyle(.plain)
        .overlay { if messages.isEmpty, error == nil { ProgressView() } }
        .navigationBarTitleDisplayMode(.inline)
        .task {
            do {
                messages = try await app.call { try await $0.messages(thread: threadID) }
            } catch {
                self.error = SetupModel.explain(error)
            }
        }
    }
}

private struct MessageView: View {
    let message: MailMessage

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                HStack {
                    Text(message.from_name.flatMap { $0.isEmpty ? nil : $0 } ?? message.from_addr).font(.headline)
                    Spacer()
                    Text(message.date, format: .dateTime.month().day().hour().minute()).font(.caption).foregroundStyle(.secondary)
                }
                Text(message.folder == "sent" ? "从 \(message.mailbox) 发出" : "发给 \(message.mailbox)").font(.caption).foregroundStyle(.secondary)
            }
            Text(message.text ?? "").textSelection(.enabled)
        }
        .padding(.vertical, 8)
    }
}
