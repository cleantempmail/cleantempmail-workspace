import Foundation

extension Bundle {
    /// 界面文字都放在主应用里；通知扩展是应用里的一个小包，要往上找两层
    static let app: Bundle = {
        guard Bundle.main.bundleURL.pathExtension == "appex" else { return .main }
        return Bundle(url: Bundle.main.bundleURL.deletingLastPathComponent().deletingLastPathComponent()) ?? .main
    }()
}

extension String {
    /// 几个名字连在一起：中文用顿号，英文用逗号
    public static var nameSeparator: String { String(localized: "、", bundle: .app) }
}
