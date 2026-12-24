import MailcabinCore
import SwiftUI
import UserNotifications

@main
struct MailcabinApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @State private var toasts = ToastCenter()
    @AppStorage("appearance") private var appearance = Appearance.system

    var body: some Scene {
        WindowGroup {
            RootView()
                // 换语言时整个界面重新画一遍
                .id(LanguageSwitch.shared.code)
                .environment(\.locale, .app)
                .environment(delegate.model)
                .environment(toasts)
                .preferredColorScheme(appearance.scheme)
                .onAppear { TemporaryFiles.clear() }
                .webLoginOnTop(delegate.model)
                .onOpenURL { url in
                    if let pairing = PairingCode(url.absoluteString) { delegate.model.pairing = pairing }
                    if let code = WebLoginCode(url.absoluteString) { delegate.model.webLogin = code }
                }
        }
    }
}

struct RootView: View {
    @Environment(AppModel.self) private var model
    @Environment(ToastCenter.self) private var toasts
    @State private var mail: MailModel?

    @ViewBuilder private var main: some View {
        if let mail { MailView(mail: mail).pairingPrompt() } else { ProgressView().onAppear { mail = MailModel(app: model, toasts: toasts) } }
    }

    var body: some View {
        #if DEBUG
        content.task { StoreShot.prepare(model) }
        #else
        content
        #endif
    }

    @ViewBuilder private var content: some View {
        if model.account == nil {
            SetupView().onAppear { mail = nil }
        } else {
            LockGate {
                #if DEBUG
                if let name = DebugScreen.name, let mail { DebugScreen(name: name, mail: mail) } else { main }
                #else
                main
                #endif
            }
            // 上次没做完的 Resend 连接，接着做
            .task { model.resend.resume() }
            .alert("登录已失效", isPresented: Binding(get: { model.loginExpired }, set: { _ in })) {
                Button("重新登录") { Task { await model.disconnect() } }
            } message: {
                Text("可能是改了密码，或在别处退出了登录。")
            }
        }
    }
}

/// 应用的状态放在这里：点通知上的「归档」时系统只在后台启动应用，那时还没有界面
final class AppDelegate: NSObject, UIApplicationDelegate, UNUserNotificationCenterDelegate {
    private(set) lazy var model = AppModel()

    func application(_: UIApplication, didFinishLaunchingWithOptions _: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        let center = UNUserNotificationCenter.current()
        center.delegate = self
        center.setNotificationCategories([MailNotifications.category])
        return true
    }

    func application(_: UIApplication, didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data) {
        Task { await model.registerPush(deviceToken: deviceToken) }
    }

    func application(_: UIApplication, didFailToRegisterForRemoteNotificationsWithError error: any Error) {
        model.pushRegistrationFailed(error)
    }

    /// 应用正开着：马上刷新列表，通知照常显示。没取到内容的那种（列表已经先刷新出来了）就不再弹
    nonisolated func userNotificationCenter(
        _: UNUserNotificationCenter, willPresent notification: UNNotification, withCompletionHandler done: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        done(notification.request.content.userInfo["thread"] == nil ? [.badge] : [.banner, .list, .sound, .badge])
        Task { @MainActor in self.model.pushArrived() }
    }

    /// 点了通知，或通知上的按钮
    nonisolated func userNotificationCenter(_: UNUserNotificationCenter, didReceive response: UNNotificationResponse, withCompletionHandler done: @escaping () -> Void) {
        let thread = response.notification.request.content.userInfo["thread"] as? String
        let action = response.actionIdentifier
        let finish = Finish(done)
        Task { @MainActor in
            if let thread, let quick = MailNotifications.actions[action] {
                try? await self.model.call {
                    // 通知都是收到的邮件：删除时不动「已发送」里自己的回复
                    if quick == .trash { _ = try await $0.trash(thread: thread, side: .received) } else { try await $0.act(quick, on: [thread]) }
                }
                self.model.pushArrived()
            } else if action == UNNotificationDefaultActionIdentifier {
                self.model.pendingThread = thread
            }
            finish.done()
        }
    }

    private struct Finish: @unchecked Sendable {
        let done: () -> Void
        init(_ done: @escaping () -> Void) { self.done = done }
    }
}

enum MailNotifications {
    static let actions: [String: ThreadAction] = ["read": .read, "archive": .archive, "trash": .trash]

    static var category: UNNotificationCategory {
        UNNotificationCategory(
            identifier: "mail",
            actions: [
                UNNotificationAction(identifier: "read", title: String(localized: "标为已读"), icon: UNNotificationActionIcon(systemImageName: "envelope.open")),
                UNNotificationAction(identifier: "archive", title: String(localized: "归档"), icon: UNNotificationActionIcon(systemImageName: "archivebox")),
                UNNotificationAction(identifier: "trash", title: String(localized: "删除"), options: [.destructive, .authenticationRequired], icon: UNNotificationActionIcon(systemImageName: "trash")),
            ],
            intentIdentifiers: []
        )
    }

    /// 在应用里看过、整理过的会话：去掉它们的通知
    static func clear(threads: Set<String>) {
        Task {
            let center = UNUserNotificationCenter.current()
            let ids = await center.deliveredNotifications().filter { threads.contains($0.request.content.userInfo["thread"] as? String ?? "") }.map(\.request.identifier)
            center.removeDeliveredNotifications(withIdentifiers: ids)
        }
    }

    static func clearAll() {
        let center = UNUserNotificationCenter.current()
        center.removeAllDeliveredNotifications()
        center.setBadgeCount(0)
    }
}
