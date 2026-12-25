import Foundation
import MailcabinCore
import Observation

/// 打开的一个会话
@MainActor @Observable
final class ThreadModel {
    let id: String
    let trash: Bool
    /// 看收到的还是自己发出的
    let side: MailSide
    private(set) var detail: ThreadDetail?
    private(set) var error: String?
    private(set) var offline = false
    /// 从服务端取到过几次。0：显示的还是手机里存的，里面的「是不是垃圾邮件」可能过时了
    private(set) var refreshed = 0
    let inSpam: Bool
    var expanded: Set<String> = []
    let gate = AIGate()

    enum Assist: Equatable { case working, text(String), failed(String) }
    private(set) var summary: Assist?
    private(set) var translations: [String: Assist] = [:]
    /// 这次阅读里点过「不翻译」，恢复显示原文
    var showingOriginal: Set<String> = []

    @ObservationIgnored private let app: AppModel
    @ObservationIgnored private var settled = false

    init(id: String, trash: Bool, spam: Bool, side: MailSide, app: AppModel) {
        self.id = id
        self.trash = trash
        inSpam = spam
        self.side = side
        self.app = app
    }

    var subject: String { detail?.messages.first { !$0.isBounce && !$0.subject.isEmpty }?.subject ?? detail?.messages.first?.subject ?? "" }
    /// 这一页显示的邮件：只有一边
    var visible: [MailMessage] { detail?.messages(for: side) ?? [] }
    var last: MailMessage? { visible.last }
    /// 可以退订的最新一封
    var subscription: MailMessage? { detail?.messages.last { !$0.isSent && $0.unsubscribe != nil } }

    /// 返回是否成功从服务端取到（取到就已经标为已读）
    @discardableResult
    func load() async -> Bool {
        if detail == nil, let saved: ThreadDetail = await app.cache.load(.thread, id) { show(saved) }
        do {
            // 看自己发的邮件不算看过对方的回信
            let (id, trash, peek) = (id, trash, side == .sent)
            let fresh = try await app.call { try await $0.thread(id, trash: trash, peek: peek) }
            show(fresh)
            error = nil
            offline = false
            refreshed += 1
            await app.cache.save(fresh, .thread, id)
            return true
        } catch {
            if error is CancellationError || (error as? URLError)?.code == .cancelled { return false }
            app.noticeLogin(error)
            offline = isConnectivityError(error) && detail != nil
            if !offline { self.error = SetupModel.explain(error) }
            return false
        }
    }

    private func show(_ fresh: ThreadDetail) {
        // 第一次显示时展开最后一封和所有没看过的；之后来了新邮件只展开新的，不动用户自己收起的
        let known = Set(detail?.messages.map(\.id) ?? [])
        if !settled {
            expanded.formUnion(fresh.messages.filter { !$0.isRead && !$0.isSent }.map(\.id))
            if let last = fresh.messages(for: side).last { expanded.insert(last.id) }
            settled = true
        } else {
            expanded.formUnion(fresh.messages.filter { !known.contains($0.id) }.map(\.id))
        }
        if detail != fresh { detail = fresh }
    }

    func toggle(_ message: String) {
        if expanded.contains(message) { expanded.remove(message) } else { expanded.insert(message) }
    }

    // MARK: AI

    private var language: String { AppModel.inChinese ? "zh" : "en" }

    func summarize() async {
        summary = .working
        do {
            let (id, language) = (id, language)
            summary = .text(try await app.call { try await $0.summarize(thread: id, language: language) })
        } catch { summary = .failed(SetupModel.explain(error)) }
    }

    func closeSummary() { summary = nil }

    func translate(_ message: String) async {
        translations[message] = .working
        do {
            let language = language
            translations[message] = .text(try await app.call { try await $0.translate(message: message, language: language) })
        } catch { translations[message] = .failed(SetupModel.explain(error)) }
    }

    func closeTranslation(_ message: String) { translations[message] = nil }

    /// 单独点开了对方的回信：只把这一封标为已读
    func markRead(_ message: String) async -> Bool {
        guard let i = detail?.messages.firstIndex(where: { $0.id == message }), detail?.messages[i].isRead == false, detail?.messages[i].isSent == false else { return false }
        detail?.messages[i].isRead = true
        return (try? await app.call { try await $0.act(.read, onMessage: message) }) != nil
    }

    /// 标星一封邮件：先改界面
    func setStar(_ on: Bool, message: String) async {
        guard let i = detail?.messages.firstIndex(where: { $0.id == message }) else { return }
        detail?.messages[i].starred = on
        do { try await app.call { try await $0.act(on ? .star : .unstar, onMessage: message) } } catch { detail?.messages[i].starred = !on }
    }
}
