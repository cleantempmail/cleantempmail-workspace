import Foundation
import MailcabinCore
import Observation

/// 一个文件夹（或一次搜索）的会话列表
@MainActor @Observable
final class ThreadListModel {
    let folder: MailFolder
    private(set) var threads: [MailThread] = []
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

    init(folder: MailFolder, app: AppModel) {
        self.folder = folder
        self.app = app
    }

    var hasMore: Bool { next != nil }
    private var plain: Bool { search.isEmpty && filter == nil }

    func reload() async {
        generation += 1
        let mine = generation
        let (folder, search, filter) = (folder, search, filter)
        if !loaded, plain, threads.isEmpty, let cached: MailboxClient.ThreadPage = await app.cache.load(.list, folder.key), mine == generation {
            threads = cached.threads
        }
        loading = true
        defer { if mine == generation { loading = false } }
        do {
            let page = try await app.call { try await $0.threads(folder, search: search, filter: filter) }
            guard mine == generation else { return }
            merge(page)
            error = nil
            loaded = true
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
        let known = Set(threads.map(\.id))
        threads += page.threads.filter { !known.contains($0.id) }
        next = page.next
    }

    // MARK: 先在界面上生效，服务端失败时再还原

    struct Snapshot { fileprivate var threads: [MailThread] }

    func apply(_ action: ThreadAction, to ids: Set<String>, label: String? = nil) -> Snapshot {
        let before = Snapshot(threads: threads)
        if action.removes(from: folder) {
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

    func restore(_ snapshot: Snapshot) { threads = snapshot.threads }

    func removeAll() {
        threads = []
        next = nil
    }
}
