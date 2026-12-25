import Foundation
import MailcabinCore
import Observation
import UserNotifications

/// 登录后的邮箱：侧栏计数、标签、域名、身份，以及对会话的各种操作
@MainActor @Observable
final class MailModel {
    private(set) var stats = MailStats.empty
    private(set) var labels: [MailLabel] = []
    private(set) var domains: [MailDomain] = []
    /// 从服务端取到过域名。没取到时不能说「还没有域名」
    private(set) var domainsLoaded = false
    /// 邮箱设成「先询问」时，仍然直接显示图片的发件人
    private(set) var trustedSenders: [String] = []
    private(set) var identities: [MailIdentity] = []
    private(set) var rules: [MailRule] = []
    private(set) var blocked: [BlockedSender] = []
    private(set) var addresses: [MailboxAddress] = []
    private(set) var me: Me?
    /// 从设置里点「查看邮件」：主界面看到后切过去
    var destination: MailFolder?
    private(set) var list: ThreadListModel
    /// 草稿、定时发送有变化时加一，相应的列表据此刷新
    private(set) var draftsVersion = 0

    let app: AppModel
    let toasts: ToastCenter
    @ObservationIgnored private var queue: Task<Void, Never>?
    @ObservationIgnored private var lastPoll: (unread: Int, latest: Double)?

    init(app: AppModel, toasts: ToastCenter) {
        self.app = app
        self.toasts = toasts
        list = ThreadListModel(folder: .inbox, app: app)
    }

    func open(_ folder: MailFolder) {
        guard list.folder != folder else { return }
        list = ThreadListModel(folder: folder, app: app)
    }

    // MARK: 加载

    private struct Sidebar: Codable, Sendable { var stats: MailStats; var labels: [MailLabel]; var identities: [MailIdentity]; var addresses: [MailboxAddress]?; var me: Me?; var trustedSenders: [String]? }

    var isAdmin: Bool { me?.isAdmin ?? true }
    /// 服务器没有配置 AI，或用户关掉了，就不显示相关按钮
    var hasAI: Bool { me?.ai != false && !UserDefaults.standard.bool(forKey: "aiOff") }

    func start() async {
        if let saved: Sidebar = await app.cache.load(.sidebar, "sidebar") {
            stats = saved.stats
            labels = saved.labels
            identities = saved.identities
            addresses = saved.addresses ?? []
            me = saved.me
            trustedSenders = saved.trustedSenders ?? []
        }
        async let counts: Void = refreshStats()
        async let rest: Void = refreshDirectory()
        _ = await (counts, rest)
        await app.cache.save(Sidebar(stats: stats, labels: labels, identities: identities, addresses: addresses, me: me, trustedSenders: trustedSenders), .sidebar, "sidebar")
    }

    func refreshStats() async {
        guard let fresh = try? await app.call({ try await $0.stats() }) else { return }
        if fresh.remoteImages == "ask", let trusted = try? await app.call({ try await $0.settings() }).trustedSenders, trusted != trustedSenders { trustedSenders = trusted }
        if fresh != stats { stats = fresh }
        guard app.pushEndpoint != nil else { return }
        // 都看过了（包括在网页上看的）：通知和角标一起清掉
        if fresh.unread == 0 { MailNotifications.clearAll() } else { try? await UNUserNotificationCenter.current().setBadgeCount(fresh.unread) }
    }

    /// 标签、域名、身份：很少变
    func refreshDirectory() async {
        async let labels = try? app.call { try await $0.labels() }
        async let domains = try? app.call { try await $0.domains() }
        async let identities = try? app.call { try await $0.identities() }
        async let rules = try? app.call { try await $0.rules() }
        async let blocked = try? app.call { try await $0.blocked() }
        async let addresses: Void = refreshAddresses()
        async let me = try? app.call { try await $0.me() }
        if let me = await me, me.role != nil, me != self.me { self.me = me }
        if let labels = await labels, labels != self.labels { self.labels = labels }
        if let domains = await domains { show(domains) }
        if let identities = await identities, identities != self.identities { self.identities = identities }
        if let rules = await rules, rules != self.rules { self.rules = rules }
        if let blocked = await blocked, blocked != self.blocked { self.blocked = blocked }
        await addresses
    }

    func refreshAddresses() async { if let fresh = try? await app.call({ try await $0.addresses() }), fresh != addresses { addresses = fresh } }
    func refreshDomains() async { if let fresh = try? await app.call({ try await $0.domains() }) { show(fresh) } }
    private func show(_ fresh: [MailDomain]) {
        if fresh != domains { domains = fresh }
        if !domainsLoaded { domainsLoaded = true }
    }

    /// 要不要自动显示这个发件人的图片：和网页版、收信时取图用同一个条件
    func showsImages(from sender: String) -> Bool { stats.remoteImages != "ask" || trustedSenders.contains(sender.lowercased()) }

    func info(_ address: String) -> MailboxAddress { addresses.first { $0.address == address } ?? MailboxAddress(address: address, domain: address.split(separator: "@").last.map(String.init) ?? "") }

    func save(_ address: MailboxAddress) async throws {
        let admin = isAdmin
        try await app.call { try await $0.save(address, admin: admin) }
        if let i = addresses.firstIndex(where: { $0.id == address.id }) { addresses[i] = address }
        await refreshAddresses()
    }

    /// 应用开着时定时看一眼：有变化才刷新列表
    func poll(force: Bool = false) async {
        await app.checkDomainIsLive()
        guard let now = try? await app.call({ try await $0.poll(since: Date()) }) else { return }
        let changed = lastPoll.map { $0.unread != now.unread || $0.latest != now.latestInboxAt } ?? false
        lastPoll = (now.unread, now.latestInboxAt)
        if now.latestInboxAt > 0, app.waitingForDomain { app.waitingForDomain = false }
        if list.folder == .inbox { app.store.lastSeen = Date() }
        if changed || force || list.showingCache {
            if list.folder != .drafts, list.folder != .scheduled { await list.reload() }
            await refreshStats()
        }
    }

    // MARK: 地址

    /// 能发信的域名
    var sendingDomains: [String] { domains.filter { $0.send_provider != "none" }.map(\.name) }

    /// 用过的地址，写信时可以直接选
    var knownAddresses: [String] {
        let usable = Set(sendingDomains)
        let used = stats.mailboxes.sorted { $0.total > $1.total }.map(\.mailbox) + identities.map(\.address).filter { !$0.hasPrefix("@") && $0.contains("@") }
        var seen = Set<String>()
        return used.filter { usable.contains($0.split(separator: "@").last.map(String.init) ?? "") && seen.insert($0).inserted }
    }

    // MARK: 整理

    /// 对会话执行一个操作：界面立刻变化，后台依次提交；失败时还原并说明
    func perform(_ action: ThreadAction, on ids: [String], until: Date? = nil, label: String? = nil, blockSender: Bool = false, quiet: Bool = false) {
        guard !ids.isEmpty else { return }
        let list = list
        let set = Set(ids)
        let wasUnread = list.threads.filter { set.contains($0.id) && $0.isUnread }.map(\.id)
        let snapshot = list.apply(action, to: set, label: label)
        adjustUnread(action, wasUnread: wasUnread.count, ids: ids.count)
        if [.read, .archive, .trash, .spam, .snooze, .delete].contains(action) { MailNotifications.clear(threads: set) }
        // 有来有往的会话只删这一边的邮件；列表里找不到的（从通知打开）也按有来有往处理，免得多删
        let split = action == .trash ? ids.filter { id in list.threads.first { $0.id == id }?.isMixed ?? true } : []
        let whole = ids.filter { !split.contains($0) }
        let side = list.folder.side
        let removed = Removed()
        enqueue {
            do {
                if !whole.isEmpty { try await self.app.call { try await $0.act(action, on: whole, until: until, label: label, blockSender: blockSender) } }
                for id in split { removed.ids += try await self.app.call { try await $0.trash(thread: id, side: side) } }
                list.settle(snapshot)
            } catch {
                list.restore(snapshot)
                self.toasts.error(error)
                self.app.noticeLogin(error)
            }
            await self.refreshStats()
        }
        guard !quiet, let text = Self.message(action, count: ids.count, until: until) else { return }
        if let undo = action.undo, action != .read, action != .unread, action != .star, action != .unstar {
            toasts.show(text, button: String(localized: "撤销")) {
                self.undo(wasUnread: wasUnread, list: list, snapshot: snapshot) {
                    if !whole.isEmpty { try await self.app.call { try await $0.act(undo, on: whole) } }
                    let messages = removed.ids
                    if !messages.isEmpty { try await self.app.call { try await $0.restore(messages: messages) } }
                }
            }
        } else {
            toasts.show(text)
        }
    }

    /// 单独删掉的邮件编号，删完才知道，撤销时要用
    private final class Removed { var ids: [String] = [] }

    private func undo(wasUnread: [String], list: ThreadListModel, snapshot: ThreadListModel.Snapshot, _ reverse: @escaping @MainActor () async throws -> Void) {
        list.restore(snapshot)
        enqueue {
            do {
                try await reverse()
                // 归档、报告垃圾、稍后提醒会顺便标为已读：撤销时恢复原来没看过的状态
                if !wasUnread.isEmpty { try await self.app.call { try await $0.act(.unread, on: wasUnread) } }
            } catch {
                self.toasts.error(error)
            }
            await list.reload()
            await self.refreshStats()
        }
    }

    /// 操作按顺序提交，避免「归档」还没到服务端「撤销」就先到了
    private func enqueue(_ work: @escaping @MainActor () async -> Void) {
        let previous = queue
        queue = Task {
            await previous?.value
            await work()
        }
    }

    private func adjustUnread(_ action: ThreadAction, wasUnread: Int, ids: Int) {
        switch action {
        case .read, .archive, .spam, .snooze, .trash: stats.unread = max(0, stats.unread - wasUnread)
        case .unread: stats.unread += ids - wasUnread
        default: break
        }
    }

    /// 打开会话后服务端已经标为已读，界面跟着变
    /// 打开过的会话，未读数和通知都要跟着变
    func opened(_ id: String) {
        MailNotifications.clear(threads: [id])
        guard let thread = list.threads.first(where: { $0.id == id }), thread.isUnread else { return }
        _ = list.apply(.read, to: [id])
        stats.unread = max(0, stats.unread - thread.unread)
        Task { await refreshStats() }
    }

    func emptyFolder() {
        let list = list
        let spam = list.folder == .spam
        list.removeAll()
        enqueue {
            do { try await self.app.call { try await $0.empty(spam: spam) } } catch { self.toasts.error(error) }
            await list.reload()
            await self.refreshStats()
        }
    }

    static func message(_ action: ThreadAction, count n: Int, until: Date?) -> String? {
        switch action {
        case .archive: n > 1 ? String(localized: "已归档 \(n) 个会话") : String(localized: "已归档")
        case .unarchive: String(localized: "已移回收件箱")
        case .trash: n > 1 ? String(localized: "已把 \(n) 个会话移到废纸篓") : String(localized: "已移到废纸篓")
        case .restore: String(localized: "已恢复")
        case .delete, .purge_spam: String(localized: "已永久删除")
        case .spam: String(localized: "已移到垃圾邮件")
        case .notspam: String(localized: "已移回收件箱，以后不再拦截这个发件人")
        case .snooze: until.map { String(localized: "\($0.formatted(.relativeDay)) 再提醒你") }
        case .unsnooze: String(localized: "已移回收件箱")
        default: nil
        }
    }

    // MARK: 屏蔽和规则

    func isBlocked(_ address: String) -> Bool { blocked.contains { $0.covers(address) } }

    /// 屏蔽发件人（或整个域名），这个会话移到垃圾邮件；撤销时两样都还原
    func block(_ pattern: String, thread: String) {
        let list = list
        let wasUnread = list.threads.filter { $0.id == thread && $0.isUnread }.map(\.id)
        let snapshot = list.apply(.spam, to: [thread])
        blocked.insert(BlockedSender(pattern: pattern), at: 0)
        MailNotifications.clear(threads: [thread])
        enqueue {
            do {
                try await self.app.call {
                    try await $0.block(pattern)
                    try await $0.act(.spam, on: [thread])
                }
                list.settle(snapshot)
            } catch {
                list.restore(snapshot)
                self.toasts.error(error)
            }
            await self.refreshBlocked()
            await self.refreshStats()
        }
        toasts.show(String(localized: "已屏蔽 \(pattern)"), button: String(localized: "撤销")) {
            self.undo(wasUnread: wasUnread, list: list, snapshot: snapshot) {
                try await self.app.call {
                    try await $0.unblock(pattern)
                    try await $0.act(.notspam, on: [thread])
                }
                await self.refreshBlocked()
            }
        }
    }

    func unblock(_ address: String) async {
        let patterns = blocked.filter { $0.pattern == address || $0.covers(address) }.map(\.pattern)
        do {
            for pattern in patterns { try await app.call { try await $0.unblock(pattern) } }
            toasts.show(String(localized: "已取消屏蔽"), .success)
        } catch { toasts.error(error) }
        await refreshBlocked()
    }

    /// 在名单页添加或修改；失败由调用的页面显示原因
    func addBlock(_ pattern: String, action: BlockedSender.Action) async throws {
        try await app.call { try await $0.block(pattern, action: action) }
        await refreshBlocked()
    }

    func refreshBlocked() async { if let fresh = try? await app.call({ try await $0.blocked() }), fresh != blocked { blocked = fresh } }

    func save(_ rule: MailRule) async throws {
        try await app.call { try await $0.save(rule) }
        await refreshRules()
    }

    func deleteRule(_ id: String) async {
        rules.removeAll { $0.id == id }
        do { try await app.call { try await $0.deleteRule(id) } } catch { toasts.error(error) }
        await refreshRules()
    }

    /// 开关先在界面上生效，失败时还原
    func setRule(_ id: String, enabled: Bool) async {
        guard let i = rules.firstIndex(where: { $0.id == id }) else { return }
        rules[i].enabled = enabled
        let rule = rules[i]
        do { try await app.call { try await $0.save(rule) } } catch { toasts.error(error) }
        await refreshRules()
    }

    func refreshRules() async { if let fresh = try? await app.call({ try await $0.rules() }), fresh != rules { rules = fresh } }

    // MARK: 标签和身份

    func save(_ label: MailLabel) async {
        do {
            try await app.call { try await $0.save(label) }
            await refreshDirectory()
        } catch { toasts.error(error) }
    }

    func deleteLabel(_ id: String) async {
        do {
            try await app.call { try await $0.deleteLabel(id) }
            await refreshDirectory()
        } catch { toasts.error(error) }
    }

    func save(_ identity: MailIdentity) async throws {
        try await app.call { try await $0.save(identity) }
        await refreshDirectory()
    }

    func deleteIdentity(_ address: String) async {
        do {
            try await app.call { try await $0.deleteIdentity(address) }
            await refreshDirectory()
        } catch { toasts.error(error) }
    }

    func draftsChanged() {
        draftsVersion += 1
        Task { await refreshStats() }
    }
}

extension FormatStyle where Self == RelativeDayStyle {
    static var relativeDay: RelativeDayStyle { RelativeDayStyle() }
}

/// 「今天 18:00」「明天 09:00」「周一 09:00」「1月5日 09:00」
struct RelativeDayStyle: FormatStyle {
    func format(_ date: Date) -> String {
        let calendar = Calendar.current
        let time = date.formatted(.dateTime.hour().minute().locale(.app))
        if calendar.isDateInToday(date) { return String(localized: "今天 \(time)") }
        if calendar.isDateInTomorrow(date) { return String(localized: "明天 \(time)") }
        let days = calendar.dateComponents([.day], from: calendar.startOfDay(for: .now), to: calendar.startOfDay(for: date)).day ?? 99
        if (0..<7).contains(days) { return "\(date.formatted(.dateTime.weekday(.wide).locale(.app))) \(time)" }
        return date.formatted(.dateTime.month().day().hour().minute().locale(.app))
    }
}
