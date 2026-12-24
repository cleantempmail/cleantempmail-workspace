import Foundation
import MailcabinCore
import Observation

/// 一个文件夹（或一次搜索）的会话列表
@MainActor @Observable
final class ThreadListModel {
    let folder: MailFolder
    /// 服务端给的会话，顺序和内容按整个会话算
    private(set) var threads: [MailThread] = []
    /// 有来有往的会话，收到和发出两边各自的摘要
    private(set) var sides: [MailThread.ID: ThreadSides] = [:]
    private(set) var loading = false
    private(set) var loaded = false
    private(set) var loadingMore = false
    private(set) var error: String?
    /// 没连上网，显示的是手机里存的
    private(set) var showingCache = false
    var search = ""
    var filter: ThreadFilter?

    @ObservationIgnored private let app: AppModel
    @ObservationIgnored private var next: String?
    @ObservationIgnored private var generation = 0
    /// 已经从界面上去掉、服务端还没处理完的会话：这期间刷新拿到的旧数据不能让它们又冒出来
    @ObservationIgnored private var leaving: Set<String> = []
    @ObservationIgnored private var loads = 0

    init(folder: MailFolder, app: AppModel) {
        self.folder = folder
        self.app = app
    }

    var hasMore: Bool { next != nil }

    /// 界面上显示的行：收件箱等只按收到的邮件显示和排序，「已发送」只按自己发的
    var rows: [MailThread] {
        guard threads.contains(where: \.isMixed) else { return threads }
        let shown = threads.map { $0.showing(folder.side, sides[$0.id]) }
        // 稍后提醒按提醒时间排，废纸篓按删除时间排，保持服务端的顺序
        return folder == .snoozed || folder == .trash ? shown : shown.sorted { $0.date > $1.date }
    }

    func isAnswered(_ id: MailThread.ID) -> Bool { folder.side == .received && sides[id]?.isAnswered == true }

    /// 会话打开后内容已经在手里，顺便更新这一行
    func learn(_ detail: ThreadDetail) {
        guard let thread = threads.first(where: { $0.id == detail.threadId }), thread.isMixed else { return }
        keep(ThreadSides(detail, version: thread.version), for: thread.id)
    }

    private func keep(_ value: ThreadSides, for id: String) {
        if sides[id] != value { sides[id] = value }
        Task { await app.cache.save(value, .sides, id) }
    }

    /// 先用手机里存的，列表一出来就是对的，不会先显示自己写的话再跳变
    private func loadSavedSides() async {
        for thread in threads where thread.isMixed && sides[thread.id]?.version != thread.version {
            if let saved: ThreadSides = await app.cache.load(.sides, thread.id), saved.version == thread.version { sides[thread.id] = saved }
        }
    }

    /// 只有自己回复过的会话才需要，一般没几个；算过的存在手机里，下次直接用
    private func loadSides() async {
        guard folder != .trash else { return }
        await loadSavedSides()
        var waiting = threads.filter { $0.isMixed && sides[$0.id]?.version != $0.version }
        while !waiting.isEmpty {
            let batch = Array(waiting.prefix(4))
            waiting.removeFirst(batch.count)
            await withTaskGroup(of: (MailThread, ThreadDetail?).self) { group in
                for thread in batch { group.addTask { [app] in (thread, try? await app.call { try await $0.thread(thread.id, peek: true) }) } }
                for await (thread, detail) in group { if let detail { keep(ThreadSides(detail, version: thread.version), for: thread.id) } }
            }
        }
    }
    private var plain: Bool { search.isEmpty && filter == nil }

    func reload() async {
        generation += 1
        let mine = generation
        loads += 1
        let (folder, search, filter) = (folder, search, filter)
        if !loaded, plain, threads.isEmpty, let cached: MailboxClient.ThreadPage = await app.cache.load(.list, folder.key), mine == generation {
            threads = cached.threads
            await loadSavedSides()
        }
        loading = true
        defer { if mine == generation { loading = false } }
        do {
            let page = try await app.call { try await $0.threads(folder, search: search, filter: filter) }
            guard mine == generation else { return }
            merge(without(leaving, page))
            await loadSavedSides()
            error = nil
            loaded = true
            Task { await loadSides() }
            showingCache = false
            if plain { await app.cache.save(page, .list, folder.key) }
        } catch {
            guard mine == generation, !(error is CancellationError), (error as? URLError)?.code != .cancelled else { return }
            loaded = true
            showingCache = isConnectivityError(error) && !threads.isEmpty
            self.error = showingCache ? nil : SetupModel.explain(error)
            app.noticeLogin(error)
        }
    }

    private func without(_ ids: Set<String>, _ page: MailboxClient.ThreadPage) -> MailboxClient.ThreadPage {
        guard !ids.isEmpty else { return page }
        var page = page
        page.threads.removeAll { ids.contains($0.id) }
        return page
    }

    /// 第一页换成最新的；已经往下翻过的部分接在后面，不跳回顶部
    private func merge(_ page: MailboxClient.ThreadPage) {
        guard plain, threads.count > page.threads.count, let last = page.threads.last, page.next != nil else {
            if threads != page.threads { threads = page.threads }
            next = page.next
            return
        }
        let fresh = Set(page.threads.map(\.id))
        let older = threads.filter { !fresh.contains($0.id) && $0.date <= last.date }
        let merged = page.threads + older
        if merged != threads { threads = merged }
        if older.isEmpty { next = page.next }
    }

    func loadMore() async {
        guard let before = next, !loadingMore else { return }
        loadingMore = true
        defer { loadingMore = false }
        let mine = generation
        let (folder, search, filter) = (folder, search, filter)
        guard let page = try? await app.call({ try await $0.threads(folder, search: search, filter: filter, before: before) }), mine == generation else { return }
        let known = Set(threads.map(\.id)).union(leaving)
        threads += page.threads.filter { !known.contains($0.id) }
        next = page.next
        await loadSides()
    }

    // MARK: 先在界面上生效，服务端失败时再还原

    struct Snapshot {
        fileprivate var threads: [MailThread]
        fileprivate var ids: Set<String>
        fileprivate var loads: Int
    }

    func apply(_ action: ThreadAction, to ids: Set<String>, label: String? = nil) -> Snapshot {
        let before = Snapshot(threads: threads, ids: ids, loads: loads)
        if action.removes(from: folder) {
            leaving.formUnion(ids)
            threads.removeAll { ids.contains($0.id) }
            return before
        }
        for i in threads.indices where ids.contains(threads[i].id) {
            switch action {
            case .read, .archive, .spam, .snooze: threads[i].unread = 0
            case .unread: threads[i].unread = max(1, threads[i].unread)
            case .star: threads[i].starred = true
            case .unstar: threads[i].starred = false
            case .label: if let label, !threads[i].labels.contains(label) { threads[i].labels.append(label) }
            case .unlabel: threads[i].labels.removeAll { $0 == label }
            default: break
            }
        }
        if action == .unlabel, case .label(let id) = folder, id == label { threads.removeAll { ids.contains($0.id) } }
        return before
    }

    func restore(_ snapshot: Snapshot) {
        leaving.subtract(snapshot.ids)
        threads = snapshot.threads
    }

    /// 服务端处理完了。这期间刷新过列表的话，拿到的可能是处理前的样子，再取一次
    func settle(_ snapshot: Snapshot) {
        leaving.subtract(snapshot.ids)
        if loads != snapshot.loads { Task { await reload() } }
    }

    func removeAll() {
        threads = []
        next = nil
    }
}
