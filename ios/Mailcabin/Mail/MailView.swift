import MailcabinCore
import SwiftUI

/// 登录后的主界面。iPad 三栏；iPhone 上依次进入：侧栏 ← 列表 → 会话
struct MailView: View {
    let mail: MailModel
    @Environment(\.scenePhase) private var phase
    @State private var folder: MailFolder? = .inbox
    @State private var openThread: MailThread.ID?
    @State private var column = NavigationSplitViewColumn.content
    /// 一打开就看得到邮件列表。用系统默认值的话，折叠屏竖着展开、小 iPad 竖屏时只剩一块「没有选中邮件」
    @State private var columns = NavigationSplitViewVisibility.doubleColumn
    /// 放不下两栏，系统把列表盖在正文上面（折叠屏竖着展开、iPad mini 竖屏）：选中邮件后要自己把列表收起来
    @State private var overlaps = false
    @State private var settled = false
    @State private var composing: ComposeRequest?
    @State private var showingSettings = false

    private struct Reading: Equatable { var thread: MailThread.ID?; var overlaps: Bool }

    var body: some View {
        NavigationSplitView(columnVisibility: $columns, preferredCompactColumn: $column) {
            SidebarView(mail: mail, folder: $folder) { showingSettings = true }
                .navigationSplitViewColumnWidth(min: 260, ideal: 300)
        } content: {
            FolderContentView(mail: mail, openThread: $openThread) { composing = $0 }
                .navigationSplitViewColumnWidth(min: 340, ideal: 400)
        } detail: {
            if let openThread {
                ThreadView(mail: mail, threadID: openThread, folder: mail.list.folder, compose: { composing = $0 }, close: { self.openThread = nil })
                    .id(openThread)
            } else {
                ContentUnavailableView("没有选中邮件", systemImage: "envelope.open")
            }
        }
        .navigationSplitViewStyle(.balanced)
        .onGeometryChange(for: Bool.self) { $0.size.width < 800 } action: { overlaps = $0 }
        .task(id: Reading(thread: openThread, overlaps: overlaps)) {
            // 刚启动时分栏还没摆好，这时改会被系统忽略（点通知冷启动就是这样）
            if !settled {
                try? await Task.sleep(for: .milliseconds(500))
                if Task.isCancelled { return }
                settled = true
            }
            withAnimation { columns = overlaps && openThread != nil ? .detailOnly : .doubleColumn }
        }
        .overlay { ToastOverlay() }
        .sheet(item: $composing) { ComposeView(request: $0, mail: mail) { composing = $0 } }
        .sheet(isPresented: $showingSettings) { SettingsView(mail: mail) }
        .onChange(of: folder) { _, folder in
            guard let folder else { return }
            openThread = nil
            mail.open(folder)
        }
        .onChange(of: mail.destination) { _, target in
            guard let target else { return }
            mail.destination = nil
            showingSettings = false
            folder = target
            openThread = nil
            mail.open(target)
            column = .content
        }
        .task { await mail.start() }
        .onChange(of: mail.app.resend.stages) { Task { await mail.refreshDomains() } }
        .onChange(of: mail.app.resend.finished) { _, domain in
            guard domain != nil else { return }
            mail.app.resend.finished = nil
            mail.toasts.show(String(localized: "Resend 已经配好，可以发给任何人了"), .success, seconds: 6)
        }
        .onChange(of: mail.app.pushCount) { Task { await mail.poll(force: true) } }
        // 点了通知：回到收件箱并打开那个会话
        .onChange(of: mail.app.pendingThread, initial: true) { _, thread in
            guard let thread else { return }
            mail.app.pendingThread = nil
            composing = nil
            showingSettings = false
            folder = .inbox
            mail.open(.inbox)
            // 等收件箱换上来再选中，否则切换文件夹会把选中清掉
            Task {
                openThread = thread
                column = .detail
                await mail.poll(force: true)
            }
        }
        // 应用开着时每 15 秒看一眼有没有新邮件；切到后台就停
        .task(id: phase) {
            guard phase == .active else { return }
            await mail.app.refreshPush()
            while !Task.isCancelled {
                await mail.poll()
                try? await Task.sleep(for: .seconds(15))
            }
        }
        .onOpenURL { url in
            if url.scheme == "mailto" { composing = .mailto(url) }
        }
    }
}

/// 中间一栏：普通文件夹是会话列表，草稿和定时发送各有自己的列表。
/// 显示什么只看 mail.list，不看侧栏的选中项：两者先后变化时，加载任务会绑到旧列表上
private struct FolderContentView: View {
    let mail: MailModel
    @Binding var openThread: MailThread.ID?
    let compose: (ComposeRequest) -> Void

    var body: some View {
        switch mail.list.folder {
        case .drafts: DraftsView(mail: mail, compose: compose)
        case .scheduled: ScheduledView(mail: mail, compose: compose)
        default: ThreadListView(mail: mail, list: mail.list, openThread: $openThread, compose: compose).id(ObjectIdentifier(mail.list))
        }
    }
}
