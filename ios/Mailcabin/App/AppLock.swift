import LocalAuthentication
import SwiftUI
import UIKit

/// 用面容 ID、触控 ID 或手机密码锁住应用
enum AppLock {
    static var available: Bool { LAContext().canEvaluatePolicy(.deviceOwnerAuthentication, error: nil) }

    static var title: LocalizedStringKey {
        let context = LAContext()
        _ = context.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: nil)
        return switch context.biometryType {
        case .faceID: "用面容 ID 打开"
        case .touchID: "用触控 ID 打开"
        default: "用手机密码打开"
        }
    }

    static var icon: String {
        let context = LAContext()
        _ = context.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: nil)
        return switch context.biometryType {
        case .faceID: "faceid"
        case .touchID: "touchid"
        default: "lock.fill"
        }
    }

    static func unlock() async -> Bool { await confirm(String(localized: "打开你的邮箱")) }
    static func confirm(_ reason: String) async -> Bool { (try? await LAContext().evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason)) ?? false }
}

/// 离开应用后盖住内容，回来时要验证。切换应用时的预览里也看不到邮件。
/// 用单独的窗口盖在最上面：写信、设置这些弹窗在普通视图之上，叠一层视图挡不住它们
struct LockGate<Content: View>: View {
    @ViewBuilder let content: Content
    @AppStorage("lockEnabled") private var enabled = false
    @AppStorage("appearance") private var appearance = Appearance.system
    @Environment(\.scenePhase) private var phase
    @State private var cover = LockCover()

    var body: some View {
        content
            .background(WindowSceneReader { cover.scene = $0 })
            .onChange(of: Status(enabled: enabled, phase: phase), initial: true) { old, new in
                cover.style = switch appearance { case .system: .unspecified; case .light: .light; case .dark: .dark }
                guard new.enabled else { return cover.open() }
                // 在设置里刚打开开关：这次不用验证
                if !old.enabled { return cover.locked = false }
                cover.update(phase: new.phase)
            }
            .onDisappear { cover.open() }
    }

    private struct Status: Equatable { var enabled: Bool; var phase: ScenePhase }
}

@MainActor @Observable
final class LockCover {
    var locked = true
    @ObservationIgnored weak var scene: UIWindowScene? { didSet { if wanted { show() } } }
    @ObservationIgnored var style = UIUserInterfaceStyle.unspecified
    @ObservationIgnored private var window: UIWindow?
    @ObservationIgnored private var wanted = false
    @ObservationIgnored private var asking = false
    @ObservationIgnored private var prompted = false

    func update(phase: ScenePhase) {
        if phase == .background {
            (locked, prompted) = (true, false)
            scene?.windows.forEach { $0.endEditing(true) } // 键盘在锁屏层之上，要收起来
        }
        if phase != .active || locked { show() } else { hide() }
        // 自动弹一次；用户取消后停在锁屏，点按钮再试，不反复弹
        if phase == .active, locked, !prompted {
            prompted = true
            Task { await unlock() }
        }
    }

    func open() {
        locked = false
        hide()
    }

    func unlock() async {
        guard !asking else { return }
        asking = true
        defer { asking = false }
        if await AppLock.unlock() { open() }
    }

    private func show() {
        wanted = true
        guard window == nil, let scene else { return }
        let window = UIWindow(windowScene: scene)
        window.windowLevel = .alert + 1
        window.overrideUserInterfaceStyle = style
        window.rootViewController = UIHostingController(rootView: LockScreen(cover: self))
        window.isHidden = false
        self.window = window
    }

    private func hide() {
        wanted = false
        window?.isHidden = true
        window = nil
    }
}

private struct WindowSceneReader: UIViewRepresentable {
    let found: (UIWindowScene?) -> Void

    final class Probe: UIView {
        var found: ((UIWindowScene?) -> Void)?
        override func didMoveToWindow() { if let scene = window?.windowScene { found?(scene) } }
    }

    func makeUIView(context _: Context) -> Probe {
        let view = Probe()
        view.isUserInteractionEnabled = false
        view.found = found
        return view
    }

    func updateUIView(_: Probe, context _: Context) {}
}

private struct LockScreen: View {
    let cover: LockCover

    var body: some View {
        VStack(spacing: 24) {
            Image("Logo").resizable().frame(width: 84, height: 84)
            Button("打开 Mailcabin") { Task { await cover.unlock() } }.prominentButton().controlSize(.large).opacity(cover.locked ? 1 : 0)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(.background)
        .ignoresSafeArea()
    }
}
