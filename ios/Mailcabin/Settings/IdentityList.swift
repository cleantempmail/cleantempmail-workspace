import MailcabinCore
import SwiftUI

/// 发件人名字和签名：可以给所有地址、某个域名或某个地址单独设置
struct IdentityList: View {
    let mail: MailModel
    @State private var editing: MailIdentity?

    var body: some View {
        List {
            Section {
                ForEach(mail.identities) { identity in
                    Button { editing = identity } label: {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(Self.title(identity.address)).foregroundStyle(Color.primary)
                            Text(summary(identity)).font(.footnote).foregroundStyle(Color.secondary).lineLimit(1)
                        }
                    }
                }
                .onDelete { offsets in
                    let addresses = offsets.map { mail.identities[$0].address }
                    Task { for address in addresses { await mail.deleteIdentity(address) } }
                }
            } footer: {
                Text("越具体的越优先：先看地址自己的设置，再看域名的，最后是所有地址的。")
            }
            Section {
                if !mail.identities.contains(where: { $0.address == "*" }) { Button("设置所有地址", systemImage: "plus") { editing = MailIdentity(address: "*") } }
                Menu("单独设置某个地址或域名", systemImage: "plus") {
                    Section("地址") { ForEach(mail.knownAddresses.filter { !has($0) }.prefix(20), id: \.self) { a in Button(a) { editing = MailIdentity(address: a) } } }
                    Section("域名") { ForEach(mail.sendingDomains.map { "@" + $0 }.filter { !has($0) }, id: \.self) { d in Button(d) { editing = MailIdentity(address: d) } } }
                }
            }
        }
        .navigationTitle("名字和签名")
        .navigationBarTitleDisplayMode(.inline)
        .sheet(item: $editing) { IdentityEditor(identity: $0, mail: mail) }
        .task { await mail.refreshDirectory() }
    }

    private func has(_ address: String) -> Bool { mail.identities.contains { $0.address == address } }
    private func summary(_ i: MailIdentity) -> String {
        let name = i.name?.isEmpty == false ? i.name! : String(localized: "没有名字")
        return i.signature?.isEmpty == false ? String(localized: "\(name) · 有签名") : name
    }

    static func title(_ address: String) -> String { address == "*" ? String(localized: "所有地址") : address }
}

private struct IdentityEditor: View {
    let identity: MailIdentity
    let mail: MailModel
    @Environment(AppModel.self) private var app
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var editor = EditorController()
    @State private var saving = false
    @State private var error: String?

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 0) {
                HStack {
                    Text("名字").foregroundStyle(.secondary)
                    TextField("收件人会看到这个名字", text: $name)
                }
                .padding(16)
                Divider()
                Text("签名").font(.footnote).foregroundStyle(.secondary).padding(.horizontal, 16).padding(.top, 12)
                EditorView(controller: editor, app: app, placeholder: String(localized: "例如：公司、电话、网址"))
                ErrorText(message: error).padding(.horizontal, 16)
            }
            .safeAreaInset(edge: .bottom, spacing: 0) { if editor.focused { FormatBar(editor: editor) } }
            .navigationTitle(IdentityList.title(identity.address))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) { if saving { ProgressView() } else { Button("保存") { Task { await save() } } } }
            }
        }
        .task {
            name = identity.name ?? ""
            await editor.setHTML(identity.signature ?? "")
        }
    }

    private func save() async {
        saving = true
        defer { saving = false }
        let content = await editor.content()
        do {
            try await mail.save(MailIdentity(address: identity.address, name: name, signature: content.text.isEmpty ? "" : content.html))
            dismiss()
        } catch { self.error = SetupModel.explain(error) }
    }
}

struct LabelList: View {
    let mail: MailModel
    @State private var editing: MailLabel?
    @State private var creating = false
    @State private var deleting: MailLabel?

    var body: some View {
        List {
            ForEach(mail.labels) { label in
                Button { editing = label } label: {
                    Label { Text(label.name).foregroundStyle(Color.primary) } icon: { Image(systemName: "tag.fill").foregroundStyle(Color(hex: label.color)) }
                }
                .swipeActions { Button("删除", systemImage: "trash") { deleting = label }.tint(.red) }
            }
            Button("新建标签", systemImage: "plus") { creating = true }
        }
        .navigationTitle("标签")
        .navigationBarTitleDisplayMode(.inline)
        .sheet(item: $editing) { LabelEditor(label: $0) { label in Task { await mail.save(label) } } }
        .sheet(isPresented: $creating) { LabelEditor(label: nil) { label in Task { await mail.save(label) } } }
        .confirmationDialog("删除标签「\(deleting?.name ?? "")」？邮件不会被删除。", isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }), titleVisibility: .visible, presenting: deleting) { label in
            Button("删除", role: .destructive) { Task { await mail.deleteLabel(label.id) } }
        }
    }
}
