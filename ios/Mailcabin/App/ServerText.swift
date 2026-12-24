import Foundation
import JavaScriptCore
import MailcabinCore
import SwiftUI

/// 邮箱服务返回的说明都是中文。英文界面下用网页版自带的词典翻译（应用里已经带着这个文件），查不到就原样显示
@MainActor
enum ServerText {
    static func shown(_ text: String) -> String {
        guard !AppModel.inChinese, text.unicodeScalars.contains(where: { (0x3400...0x9fff).contains($0.value) }) else { return text }
        return translator?.call(withArguments: [text])?.toString() ?? text
    }

    private static let translator: JSValue? = {
        guard let directory = Bundle.main.url(forResource: "Server", withExtension: nil), let bundle = try? ServerBundle(directory: directory), let source = bundle.file("/js/i18n-dict.js"),
              let context = JSContext()
        else { return nil }
        context.evaluateScript(source.replacingOccurrences(of: "export const ", with: "var "))
        // 和网页版 i18n.js 里的查找规则一样：先整句，再按模式
        return context.evaluateScript("""
        (function (text) {
          const t = text.trim();
          if (EXACT[t] !== undefined) return EXACT[t];
          for (const [re, rep] of PATTERNS) { re.lastIndex = 0; if (re.test(t)) { re.lastIndex = 0; return t.replace(re, rep); } }
          return text;
        })
        """)
    }()
}

extension View {
    /// 操作失败时弹出原因
    func errorAlert(_ error: Binding<(any Error)?>) -> some View {
        alert("没有成功", isPresented: Binding(get: { error.wrappedValue != nil }, set: { if !$0 { error.wrappedValue = nil } })) {
            Button("好") {}
        } message: {
            if let e = error.wrappedValue { Text(SetupModel.explain(e)) }
        }
    }
}
