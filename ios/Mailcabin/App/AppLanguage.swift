import MailcabinCore
import SwiftUI
import UserNotifications

/// 应用的界面语言：跟随手机，或者自己选。
/// 选择记在 AppleLanguages 里，和系统「设置 → Mailcabin → 语言」是同一处，两边改都算数；
/// 系统要重新打开应用才会用新语言，所以这里再让正在运行的界面马上换过来
enum AppLanguage: String, CaseIterable, Identifiable {
    case system = "", chinese = "zh-Hans", english = "en"
    var id: Self { self }

    var title: Text {
        switch self {
        case .system: Text("跟随系统")
        case .chinese: Text(verbatim: "简体中文")
        case .english: Text(verbatim: "English")
        }
    }
}

@MainActor @Observable
final class LanguageSwitch {
    static let shared = LanguageSwitch()
    private static let key = "AppleLanguages"

    /// 正在用的语言：en 或 zh-Hans
    private(set) var code = Bundle.main.preferredLocalizations.first ?? "en"

    var choice: AppLanguage {
        get {
            _ = code
            let mine = Bundle.main.bundleIdentifier.flatMap { UserDefaults.standard.persistentDomain(forName: $0)?[Self.key] as? [String] }
            guard let first = mine?.first else { return .system }
            return first.hasPrefix("zh") ? .chinese : .english
        }
        set {
            if newValue == .system { UserDefaults.standard.removeObject(forKey: Self.key) } else { UserDefaults.standard.set([newValue.rawValue], forKey: Self.key) }
            // 去掉自己的选择后，读到的就是手机的语言顺序
            let wanted = UserDefaults.standard.stringArray(forKey: Self.key) ?? []
            use(Bundle.preferredLocalizations(from: AppLanguage.allCases.dropFirst().map(\.rawValue), forPreferences: wanted).first ?? "en")
        }
    }

    private func use(_ code: String) {
        InterfaceLanguage.use(code)
        self.code = code
        SharedStore().language = code
        UNUserNotificationCenter.current().setNotificationCategories([MailNotifications.category])
    }
}

extension String {
    /// 应用里取文字都走这里，换语言后马上生效（Foundation 自带的那个要重新打开应用才会换）
    init(localized value: String.LocalizationValue) { self.init(localized: value, bundle: .app, locale: .app) }
}
