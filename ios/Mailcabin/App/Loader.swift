import AuthenticationServices
import MailcabinCore
import Observation
import SwiftUI

/// 打开页面时向邮箱取一份数据：加载中、失败可以重试、成功
@MainActor @Observable
final class Loader<Value: Sendable> {
    var value: Value?
    private(set) var failure: (any Error)?
    private(set) var loading = false

    func load(_ work: () async throws -> Value) async {
        loading = true
        defer { loading = false }
        do {
            value = try await work()
            failure = nil
        } catch is CancellationError {
        } catch { failure = error }
    }
}

extension View {
    /// 还没有内容时盖在页面上：转圈，或失败原因和「重试」
    func placeholder<Value>(for loader: Loader<Value>, retry: @escaping () async -> Void) -> some View {
        overlay {
            if loader.value == nil {
                if let failure = loader.failure { FailureView(error: failure, retry: retry) } else { ProgressView() }
            }
        }
    }
}

/// 失败原因。缺少 Cloudflare 授权时，应用自己开通的邮箱可以当场重新授权
struct FailureView: View {
    let error: any Error
    let retry: () async -> Void
    @Environment(AppModel.self) private var app
    @Environment(\.webAuthenticationSession) private var web
    @State private var working = false

    private var needsCloudflare: Bool { (error as? MailboxError)?.code == "reauth" }

    var body: some View {
        ContentUnavailableView {
            Label(needsCloudflare ? "需要 Cloudflare 授权" : "没能加载", systemImage: needsCloudflare ? "key" : "exclamationmark.triangle")
        } description: {
            if needsCloudflare, !app.config.canOpenMailbox {
                Text("这个邮箱保存的 Cloudflare 令牌不能用了。请在网页版「设置 → 账户与安全」里更换。收发邮件不受影响。")
            } else {
                Text(SetupModel.explain(error))
            }
        } actions: {
            if working { ProgressView() } else if needsCloudflare, app.config.canOpenMailbox {
                Button("授权 Cloudflare") { run { _ = try? await app.authorizeCloudflare(web.authenticate) } }.buttonStyle(.borderedProminent)
            } else {
                Button("重试") { run {} }.buttonStyle(.bordered)
            }
        }
    }

    private func run(_ first: @escaping () async -> Void) {
        Task {
            working = true
            await first()
            await retry()
            working = false
        }
    }
}

/// 设置里一行前面的小图标，和系统「设置」一样
struct SettingsLabel: View {
    let title: LocalizedStringKey
    let icon: String
    let color: Color
    var value = ""

    var body: some View {
        Label {
            // 空的数值会让旁白读不出这一行的名字
            if value.isEmpty { Text(title) } else { LabeledContent(title, value: value) }
        } icon: {
            Image(systemName: icon)
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(.white)
                .frame(width: 29, height: 29)
                .background(color.gradient, in: .rect(cornerRadius: 7, style: .continuous))
        }
    }
}
