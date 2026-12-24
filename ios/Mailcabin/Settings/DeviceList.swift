import CoreImage.CIFilterBuiltins
import MailcabinCore
import SwiftUI

/// 登录着这个邮箱的手机和浏览器
struct DeviceList: View {
    @Environment(AppModel.self) private var app
    @State private var devices = Loader<[SignedInDevice]>()
    @State private var pairing = false
    @State private var confirming = false
    @State private var error: (any Error)?

    var body: some View {
        List {
            if let list = devices.value {
                Section {
                    Button("登录另一台手机", systemImage: "qrcode") { pairing = true }
                } footer: {
                    Text("在那台手机的 Mailcabin 里点「扫码登录」，扫这里显示的二维码。")
                }
                Section {
                    ForEach(list) { device in
                        DeviceRow(device: device).deleteDisabled(device.current)
                    }
                    .onDelete { offsets in
                        let ids = offsets.map { list[$0].id }
                        Task { for id in ids { await change { try await $0.removeDevice(id) } } }
                    }
                } header: {
                    Text("已登录")
                } footer: {
                    if list.count > 1 { Text("有不认识的就左滑移除，它会立即退出，也不再收到通知。") }
                }
                if list.count > 1 {
                    Section {
                        Button("退出其他所有设备", role: .destructive) { confirming = true }
                            .confirmationDialog("除了这台手机，其他地方都要重新登录。", isPresented: $confirming, titleVisibility: .visible) {
                                Button("退出其他所有设备", role: .destructive) { Task { await change { try await $0.removeOtherDevices() } } }
                            }
                    }
                }
            }
        }
        .placeholder(for: devices, retry: load)
        .navigationTitle("登录设备")
        .navigationBarTitleDisplayMode(.inline)
        .errorAlert($error)
        .sheet(isPresented: $pairing, onDismiss: { Task { await load() } }) { PairingView() }
        .refreshable { await load() }
        .task { await load() }
    }

    private func load() async { await devices.load { try await app.call { try await $0.devices() } } }

    private func change(_ work: @escaping @Sendable (MailboxClient) async throws -> Void) async {
        do { try await app.call(work) } catch { self.error = error }
        await load()
    }
}

private struct DeviceRow: View {
    let device: SignedInDevice

    var body: some View {
        HStack(spacing: 14) {
            Image(systemName: icon).font(.title2).foregroundStyle(.secondary).frame(width: 30)
            VStack(alignment: .leading, spacing: 2) {
                Text(device.device ?? String(localized: "未知设备"))
                if device.current { Text("这台手机").font(.footnote).foregroundStyle(.tint) } else {
                    Text("最近使用：\(Date(timeIntervalSince1970: device.last_seen_at ?? device.created_at), format: .relative(presentation: .named))").font(.footnote).foregroundStyle(.secondary)
                }
            }
        }
    }

    private var icon: String {
        let name = device.device ?? ""
        if name.contains("iPhone") || name.contains("Android") { return "iphone" }
        return name.contains("iPad") ? "ipad" : "desktopcomputer"
    }
}

/// 显示一次性的登录二维码
struct PairingView: View {
    @Environment(AppModel.self) private var app
    @Environment(\.dismiss) private var dismiss
    @State private var pairing = Loader<MailboxClient.Pairing>()
    @State private var expired = false

    var body: some View {
        NavigationStack {
            VStack(spacing: 22) {
                if let url = pairing.value?.url, let image = Self.qr(url) {
                    Image(uiImage: image).interpolation(.none).resizable().scaledToFit()
                        .padding(18)
                        .background(.white, in: .rect(cornerRadius: 22, style: .continuous))
                        .frame(maxWidth: 280)
                        .opacity(expired ? 0.08 : 1)
                        .overlay { if expired { Button("重新生成") { Task { await load() } }.prominentButton() } }
                        .privacySensitive()
                        .accessibilityLabel("登录二维码")
                    Text(expired ? "二维码已过期" : "用另一台手机的 Mailcabin 扫描").font(.headline)
                    Text("扫到的人可以直接看你的邮件，不要发给别人。二维码只能用一次，两分钟内有效。").font(.subheadline).foregroundStyle(.secondary).multilineTextAlignment(.center)
                }
                Spacer()
            }
            .padding(28)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .placeholder(for: pairing, retry: load)
            .navigationTitle("登录另一台手机")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("完成") { dismiss() } } }
        }
        .task { await load() }
        .task(id: pairing.value) {
            guard let seconds = pairing.value?.expiresIn else { return }
            expired = false
            try? await Task.sleep(for: .seconds(seconds))
            if !Task.isCancelled { withAnimation { expired = true } }
        }
    }

    private func load() async { await pairing.load { try await app.call { try await $0.newPairing() } } }

    private static func qr(_ text: String) -> UIImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(text.utf8)
        filter.correctionLevel = "M"
        guard let output = filter.outputImage, let image = CIContext().createCGImage(output, from: output.extent) else { return nil }
        return UIImage(cgImage: image)
    }
}
