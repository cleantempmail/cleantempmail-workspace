import Observation
import SwiftUI

/// 屏幕底部的短提示，可以带一个按钮（通常是「撤销」）
@MainActor @Observable
final class ToastCenter {
    struct Toast: Identifiable {
        enum Style { case info, success, error, progress }
        let id = UUID()
        var text: String
        var style: Style
        var button: String?
        var action: (() -> Void)?
    }

    private(set) var current: Toast?
    @ObservationIgnored private var timer: Task<Void, Never>?

    @discardableResult
    func show(_ text: String, _ style: Toast.Style = .info, seconds: Double = 4, button: String? = nil, action: (() -> Void)? = nil) -> UUID {
        let toast = Toast(text: text, style: style, button: button, action: action)
        timer?.cancel()
        current = toast
        timer = Task {
            try? await Task.sleep(for: .seconds(seconds))
            if !Task.isCancelled, current?.id == toast.id { current = nil }
        }
        return toast.id
    }

    func error(_ error: any Error) {
        if error is CancellationError || (error as? URLError)?.code == .cancelled { return }
        show(SetupModel.explain(error), .error, seconds: 6)
    }

    func dismiss(_ id: UUID? = nil) { if id == nil || current?.id == id { current = nil } }
}

struct ToastOverlay: View {
    @Environment(ToastCenter.self) private var toasts

    var body: some View {
        VStack {
            Spacer()
            if let toast = toasts.current {
                ToastView(toast: toast) { toasts.dismiss(toast.id) }
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                    .id(toast.id)
            }
        }
        .padding(.horizontal, 16)
        .padding(.bottom, 64)
        .animation(.snappy, value: toasts.current?.id)
    }
}

private struct ToastView: View {
    let toast: ToastCenter.Toast
    let dismiss: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            switch toast.style {
            case .progress: ProgressView()
            case .success: Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
            case .error: Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
            case .info: EmptyView()
            }
            Text(toast.text).font(.subheadline).lineLimit(3).frame(maxWidth: .infinity, alignment: .leading)
            if let button = toast.button {
                Button(button) {
                    dismiss()
                    toast.action?()
                }
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.tint)
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 14)
        .floating(in: RoundedRectangle(cornerRadius: 26, style: .continuous))
        .frame(maxWidth: 480)
        .accessibilityElement(children: .contain)
        .onAppear { AccessibilityNotification.Announcement(toast.text).post() }
    }
}
