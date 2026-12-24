import Observation
import SwiftUI

/// 第一次用 AI 之前说明邮件会交给谁处理，同意后才继续；以后不再问。设置里可以整个关掉
@MainActor @Observable
final class AIGate {
    var asking = false
    @ObservationIgnored private var work: (() async -> Void)?

    static var agreed: Bool {
        get { UserDefaults.standard.bool(forKey: "aiAgreed") }
        set { UserDefaults.standard.set(newValue, forKey: "aiAgreed") }
    }

    func run(_ work: @escaping () async -> Void) {
        if Self.agreed { Task { await work() } } else { (self.work, asking) = (work, true) }
    }

    fileprivate func agree() {
        Self.agreed = true
        if let work { Task { await work() } }
        work = nil
    }
}

extension View {
    func aiConsent(_ gate: AIGate) -> some View {
        @Bindable var gate = gate
        return alert("使用 AI 之前", isPresented: $gate.asking) {
            Button("取消", role: .cancel) {}
            Button("同意并继续") { gate.agree() }
        } message: {
            Text("这封邮件的内容会交给 Cloudflare Workers AI 处理。它在你自己的 Cloudflare 账户里运行，邮件不会发给 Mailcabin，也不会用来训练模型。\n\nAI 可能出错，重要内容请核对原文。不想用可以在设置里关掉。")
        }
    }
}
