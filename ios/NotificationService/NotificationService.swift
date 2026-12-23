import MailcabinCore
import UserNotifications

/// 推送里只有「有新邮件」。显示之前，手机直接向用户自己的邮箱取发件人、主题和正文开头，不经过我们的服务器。
/// 取不到（没网、超时、已退出登录）就显示原来的文字
final class NotificationService: UNNotificationServiceExtension {
    private let delivery = Delivery()
    private var work: Task<Void, Never>?

    override func didReceive(_ request: UNNotificationRequest, withContentHandler contentHandler: @escaping (UNNotificationContent) -> Void) {
        delivery.hold(request.content, contentHandler)
        let store = SharedStore()
        guard let account = store.mailbox.load() else { return delivery.finish(nil) }
        work = Task { [delivery] in
            // 系统最多给 30 秒；两次请求，每次最多等 10 秒
            delivery.finish(try? await account.newMailNotice(store: store, http: URLSessionTransport(timeout: 10)))
        }
    }

    /// 时间快用完了：先把原来的文字显示出来
    override func serviceExtensionTimeWillExpire() {
        work?.cancel()
        delivery.finish(nil)
    }
}

/// 保管等待显示的通知，保证只交付一次（取到内容和超时可能同时发生）
private final class Delivery: @unchecked Sendable {
    private let lock = NSLock()
    private var content: UNNotificationContent?
    private var handler: ((UNNotificationContent) -> Void)?

    func hold(_ content: UNNotificationContent, _ handler: @escaping (UNNotificationContent) -> Void) {
        lock.withLock { (self.content, self.handler) = (content, handler) }
    }

    func finish(_ result: (notice: NewMailNotice?, unread: Int)?) {
        lock.lock()
        defer { lock.unlock() }
        guard let content, let handler else { return }
        self.handler = nil
        guard let result, let changed = content.mutableCopy() as? UNMutableNotificationContent else { return handler(content) }
        changed.badge = NSNumber(value: result.unread)
        if let notice = result.notice {
            if !notice.title.isEmpty { (changed.title, changed.subtitle, changed.body) = (notice.title, notice.subtitle, notice.body) }
            changed.threadIdentifier = notice.thread // 同一个会话的通知叠在一起
            changed.categoryIdentifier = "mail" // 长按出现「标为已读、归档、删除」，见 AppDelegate
            changed.userInfo["thread"] = notice.thread
            changed.userInfo["message"] = notice.message
        }
        handler(changed)
    }
}
