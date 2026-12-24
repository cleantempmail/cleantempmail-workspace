import MailcabinCore
import SwiftUI

/// 屏蔽名单：地址或整个域名
struct BlockList: View {
    let mail: MailModel
    @State private var adding = false

    var body: some View {
        List {
            if !mail.blocked.isEmpty {
                Section {
                    ForEach(mail.blocked) { item in BlockedRow(item: item) { action in Task { await change(item, action) } } }
                        .onDelete { offsets in
                            let patterns = offsets.map { mail.blocked[$0].pattern }
                            Task { for pattern in patterns { await mail.unblock(pattern) } }
                        }
                } footer: {
                    Text("左滑可以取消屏蔽。已经进了垃圾邮件的不会自动移回来。")
                }
            }
        }
        .overlay {
            if mail.blocked.isEmpty {
                ContentUnavailableView {
                    Label("没有屏蔽任何人", systemImage: "hand.raised")
                } description: {
                    Text("在邮件的「…」里选「屏蔽发件人」，或在这里添加地址和域名。")
                } actions: {
                    Button("添加") { adding = true }.buttonStyle(.bordered)
                }
            }
        }
        .navigationTitle("屏蔽名单")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar { ToolbarItem(placement: .topBarTrailing) { Button("添加", systemImage: "plus") { adding = true } } }
        .sheet(isPresented: $adding) { BlockEditor(mail: mail) }
        .task { await mail.refreshBlocked() }
    }

    private func change(_ item: BlockedSender, _ action: BlockedSender.Action) async {
        do { try await mail.addBlock(item.pattern, action: action) } catch { mail.toasts.error(error) }
    }
}

extension BlockedSender.Action {
    var title: LocalizedStringKey {
        switch self {
        case .spam: "进垃圾邮件"
        case .reject: "直接拒收"
        }
    }
}

private struct BlockedRow: View {
    let item: BlockedSender
    let change: (BlockedSender.Action) -> Void

    var body: some View {
        HStack {
            Image(systemName: item.pattern.hasPrefix("@") ? "globe" : "person.fill").foregroundStyle(.secondary).frame(width: 24)
            Text(item.pattern).lineLimit(1).truncationMode(.middle)
            Spacer(minLength: 12)
            Picker("处理方式", selection: Binding(get: { item.action }, set: { change($0) })) {
                ForEach(BlockedSender.Action.allCases, id: \.self) { Text($0.title).tag($0) }
            }
            .labelsHidden()
            .tint(.secondary)
            .fixedSize()
        }
    }
}

private struct BlockEditor: View {
    let mail: MailModel
    @Environment(\.dismiss) private var dismiss
    @State private var text = ""
    @State private var action = BlockedSender.Action.spam
    @State private var saving = false
    @State private var error: String?
    @FocusState private var focused: Bool

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("地址或域名", text: $text)
                        .keyboardType(.emailAddress).textInputAutocapitalization(.never).autocorrectionDisabled()
                        .focused($focused)
                } footer: {
                    if let error { ErrorText(message: error) } else { Text(String(localized: "例如 ads@example.com；填 example.com 会屏蔽这个域名下的所有人。")) }
                }
                Section {
                    Picker("来信时", selection: $action) { ForEach(BlockedSender.Action.allCases, id: \.self) { Text($0.title).tag($0) } }
                } footer: {
                    Text(action == .spam ? "对方不会知道自己被屏蔽了。" : "邮件不会收下，对方会收到退信。")
                }
            }
            .navigationTitle("添加屏蔽")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    if saving { ProgressView() } else { Button("添加") { Task { await save() } }.disabled(text.trimmingCharacters(in: .whitespaces).isEmpty) }
                }
            }
        }
        .presentationDetents([.medium, .large])
        .onAppear { focused = true }
        .onChange(of: text) { error = nil }
    }

    private func save() async {
        guard let pattern = BlockedSender.pattern(from: text) else { return error = String(localized: "请填完整的邮箱地址，或者一个域名。") }
        if mail.domains.contains(where: { pattern == "@" + $0.name }) { return error = String(localized: "这是你自己的域名，屏蔽后会收不到自己的邮件。") }
        saving = true
        defer { saving = false }
        do {
            try await mail.addBlock(pattern, action: action)
            dismiss()
        } catch { self.error = SetupModel.explain(error) }
    }
}
