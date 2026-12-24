import Foundation
import os

/// 界面语言。平时由系统决定；用户在应用里换语言时，正在运行的界面也要马上换过来，
/// 所以取文字和写日期都从这里走，不直接用 Bundle.main 和 Locale.current
public enum InterfaceLanguage {
    private static let current = OSAllocatedUnfairLock<(bundle: Bundle, locale: Locale)>(initialState: (host(), .autoupdatingCurrent))

    /// 换成 en 或 zh-Hans
    public static func use(_ code: String) {
        let bundle = main().path(forResource: code, ofType: "lproj").flatMap(Bundle.init(path:)) ?? main()
        // 只换语言，地区、12/24 小时制这些仍然跟手机走
        var parts = Locale.Components(locale: .current)
        parts.languageComponents = Locale.Language.Components(identifier: code)
        let locale = Locale(components: parts)
        current.withLockUnchecked { $0 = (bundle, locale) }
    }

    static var bundle: Bundle { current.withLockUnchecked { $0.bundle } }
    static var locale: Locale { current.withLockUnchecked { $0.locale } }

    /// 界面文字都放在主应用里；通知扩展是应用里的一个小包，要往上找两层
    private static func main() -> Bundle {
        guard Bundle.main.bundleURL.pathExtension == "appex" else { return .main }
        return Bundle(url: Bundle.main.bundleURL.deletingLastPathComponent().deletingLastPathComponent()) ?? .main
    }

    /// 扩展不知道用户给应用单独选了什么语言，用主应用记下来的
    private static func host() -> Bundle {
        let main = main()
        guard main != .main else { return main }
        return SharedStore().language.flatMap { main.path(forResource: $0, ofType: "lproj") }.flatMap(Bundle.init(path:)) ?? main
    }
}

extension Bundle {
    public static var app: Bundle { InterfaceLanguage.bundle }
}

extension Locale {
    public static var app: Locale { InterfaceLanguage.locale }
}

extension String {
    /// 几个名字连在一起：中文用顿号，英文用逗号
    public static var nameSeparator: String { String(localized: "、", bundle: .app) }
}
