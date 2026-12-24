import MailcabinCore
import SwiftUI

/// 收到过信的地址：加备注和颜色、不发通知、停用
struct AddressList: View {
    let mail: MailModel
    @State private var search = ""

    var body: some View {
        List {
            ForEach(groups, id: \.domain) { group in
                Section(group.domain) {
                    ForEach(group.addresses) { address in NavigationLink { AddressEditor(mail: mail, original: address) } label: { AddressRow(address: address) } }
                }
            }
        }
        .overlay {
            if groups.isEmpty {
                if search.isEmpty { ContentUnavailableView("还没有地址", systemImage: "at", description: Text("收到第一封信后，用到的地址会出现在这里。")) } else { ContentUnavailableView.search(text: search) }
            }
        }
        .searchable(text: $search, prompt: "搜索地址或备注")
        .navigationTitle("地址")
        .navigationBarTitleDisplayMode(.inline)
        .refreshable { await mail.refreshAddresses() }
        .task { await mail.refreshAddresses() }
    }

    private var groups: [(domain: String, addresses: [MailboxAddress])] {
        let text = search.trimmingCharacters(in: .whitespaces).lowercased()
        let shown = mail.addresses.filter { text.isEmpty || $0.address.contains(text) || $0.note?.lowercased().contains(text) == true }
        let grouped = Dictionary(grouping: shown, by: \.domain)
        return grouped.keys.sorted().map { ($0, grouped[$0]!) }
    }
}

private struct AddressRow: View {
    let address: MailboxAddress

    var body: some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    if let color = address.color { Circle().fill(Color(hex: color)).frame(width: 9, height: 9) }
                    Text(address.address.split(separator: "@").first.map(String.init) ?? address.address).lineLimit(1).strikethrough(address.blocked)
                }
                if let note = address.note, !note.isEmpty { Text(note).font(.footnote).foregroundStyle(.secondary).lineLimit(1) }
            }
            Spacer(minLength: 8)
            if address.blocked { Text("已停用").font(.footnote).foregroundStyle(.red) } else if address.muted { Image(systemName: "bell.slash").font(.footnote).foregroundStyle(.secondary).accessibilityLabel("不发通知") }
            Text("\(address.total) 封").font(.subheadline).foregroundStyle(.secondary)
        }
    }
}

struct AddressEditor: View {
    let mail: MailModel
    let original: MailboxAddress
    /// 从侧栏打开时是单独的一页，要有「完成」
    var standalone = false
    @Environment(\.dismiss) private var dismiss
    @State private var address: MailboxAddress
    @State private var error: (any Error)?

    init(mail: MailModel, original: MailboxAddress, standalone: Bool = false) {
        (self.mail, self.original, self.standalone) = (mail, original, standalone)
        _address = State(initialValue: original)
    }

    var body: some View {
        Form {
            Section("备注") { TextField("例如：注册网站用", text: Binding(get: { address.note ?? "" }, set: { address.note = $0 })) }
            Section("颜色") { ColorPalette(color: $address.color) }
            Section {
                Toggle("新邮件通知", isOn: Binding(get: { !address.muted }, set: { address.muted = !$0 }))
                if mail.isAdmin { Toggle("停用这个地址", isOn: $address.blocked) }
            } footer: {
                Text(address.blocked ? "以后发到这个地址的邮件直接拒收，对方会收到退信。已经收到的邮件保留。" : "泄露给垃圾邮件的地址可以停用，不影响其他地址。")
            }
            if !standalone { Section { Button("查看这个地址的邮件") { mail.destination = .address(address.address) } } }
            Section {
                LabeledContent("邮件", value: String(localized: "\(address.total) 封"))
                if address.spam_count > 0 { LabeledContent("垃圾邮件", value: String(localized: "\(address.spam_count) 封")) }
                if address.last_at > 0 { LabeledContent("最近收到") { Text(Date(timeIntervalSince1970: address.last_at), format: .relative(presentation: .named)) } }
            }
        }
        .navigationTitle(address.address)
        .navigationBarTitleDisplayMode(.inline)
        .errorAlert($error)
        // 开关和颜色点了就存；备注等停止输入再存
        .onChange(of: address) { old, new in if old.note == new.note { save() } }
        .task(id: address.note) {
            guard address.note != original.note else { return }
            try? await Task.sleep(for: .milliseconds(700))
            if !Task.isCancelled { save() }
        }
        .onDisappear { if address != original { save() } }
    }

    private func save() {
        let address = address
        Task { do { try await mail.save(address) } catch { self.error = error } }
    }
}

/// 标签和地址共用的一排颜色
struct ColorPalette: View {
    @Binding var color: String?
    var body: some View {
        HStack(spacing: 0) {
            swatch(nil)
            ForEach(LabelEditor.colors, id: \.self) { swatch($0) }
        }
        .buttonStyle(.plain)
    }

    private func swatch(_ value: String?) -> some View {
        Button { color = value } label: {
            ZStack {
                if let value { Circle().fill(Color(hex: value)) } else { Circle().strokeBorder(.tertiary, lineWidth: 1.5); Image(systemName: "slash.circle").foregroundStyle(.tertiary) }
                if color?.lowercased() == value { Image(systemName: "checkmark").font(.caption.bold()).foregroundStyle(value == nil ? AnyShapeStyle(.tint) : AnyShapeStyle(.white)) }
            }
            .frame(width: 26, height: 26)
            .frame(maxWidth: .infinity, minHeight: 34)
            .contentShape(.rect)
        }
        .accessibilityLabel(value.map { Text(LabelEditor.names[LabelEditor.colors.firstIndex(of: $0) ?? 0]) } ?? Text("没有颜色"))
        .accessibilityAddTraits(color?.lowercased() == value ? .isSelected : [])
    }
}
