import MailcabinCore
import SwiftUI

/// 团队成员：用邮箱登录，只看得到分给他的域名或地址
struct MemberList: View {
    let mail: MailModel
    @Environment(AppModel.self) private var app
    @State private var members = Loader<[MailMember]>()
    @State private var settings: MailboxSettings?
    @State private var editing: MailMember?
    @State private var error: (any Error)?

    var body: some View {
        List {
            if let list = members.value, !list.isEmpty {
                Section {
                    ForEach(list) { member in
                        Button { editing = member } label: { MemberRow(member: member) }
                            .swipeActions(edge: .leading) { if !member.disabled { Button("发送邀请", systemImage: "paperplane") { invite(member) }.tint(.blue) } }
                    }
                    .onDelete { offsets in
                        let ids = offsets.map { list[$0].id }
                        Task { for id in ids { await change { try await $0.deleteMember(id) } } }
                    }
                } footer: {
                    Text("右滑再发一次邀请，左滑删除。删除后立即退出，不能再看邮件。")
                }
                if let settings {
                    Section {
                        Toggle("允许成员用邮件登录", isOn: Binding(get: { settings.memberLogin != false }, set: { on in Task { await change { try await $0.change(.memberLogin(on)) } } }))
                        Picker("邀请邮件从哪里发出", selection: Binding(get: { settings.systemFrom ?? "" }, set: { from in Task { await change { try await $0.change(.systemFrom(from)) } } })) {
                            Text("自动").tag("")
                            ForEach(senders, id: \.self) { Text($0).tag($0) }
                        }
                    } footer: {
                        Text("关掉后不能再获取新的登录链接，已经登录的不受影响。")
                    }
                }
            }
        }
        .overlay {
            if members.value?.isEmpty == true {
                ContentUnavailableView {
                    Label("还没有成员", systemImage: "person.2")
                } description: {
                    Text("成员用自己的邮箱登录，不需要 Cloudflare 账户，只看得到你分配的域名或地址。")
                } actions: {
                    Button("添加成员") { editing = MailMember() }.buttonStyle(.bordered)
                }
            }
        }
        .placeholder(for: members, retry: load)
        .navigationTitle("团队成员")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar { ToolbarItem(placement: .topBarTrailing) { Button("添加成员", systemImage: "plus") { editing = MailMember() } } }
        .sheet(item: $editing) { member in MemberEditor(member: member, mail: mail, isNew: members.value?.contains { $0.id == member.id } != true) { Task { await load() } } }
        .errorAlert($error)
        .refreshable { await load() }
        .task { await load() }
    }

    private var senders: [String] {
        let current = settings?.systemFrom ?? ""
        let known = Array(mail.knownAddresses.prefix(15))
        return current.isEmpty || known.contains(current) ? known : [current] + known
    }

    private func load() async {
        await members.load { try await app.call { try await $0.members() } }
        settings = try? await app.call { try await $0.settings() }
    }

    private func change(_ work: @escaping @Sendable (MailboxClient) async throws -> Void) async {
        do { try await app.call(work) } catch { self.error = error }
        await load()
    }

    private func invite(_ member: MailMember) {
        Task {
            do {
                try await app.call { try await $0.invite(member: member.id) }
                mail.toasts.show(String(localized: "邀请已发到 \(member.email)"), .success)
            } catch { self.error = error }
        }
    }
}

private struct MemberRow: View {
    let member: MailMember

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: "person.crop.circle.fill").font(.title).foregroundStyle(member.disabled ? Color(.tertiaryLabel) : Color.accentColor)
            VStack(alignment: .leading, spacing: 2) {
                Text(member.name?.isEmpty == false ? member.name! : member.email).foregroundStyle(Color.primary).lineLimit(1)
                Text(scope).font(.footnote).foregroundStyle(Color.secondary).lineLimit(2)
            }
            Spacer(minLength: 8)
            if member.disabled { Text("已停用").font(.footnote).foregroundStyle(.red) } else if member.last_login_at == nil { Text("还没登录").font(.footnote).foregroundStyle(Color.secondary) }
        }
    }

    private var scope: String { member.scope.all ? String(localized: "全部域名") : (member.scope.domains.map { "@" + $0 } + member.scope.addresses).joined(separator: ", ") }
}

struct MemberEditor: View {
    @State var member: MailMember
    let mail: MailModel
    let isNew: Bool
    let saved: () -> Void
    @Environment(AppModel.self) private var app
    @Environment(\.dismiss) private var dismiss
    @State private var invites = true
    @State private var extra = ""
    @State private var saving = false
    @State private var error: (any Error)?

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("邮箱地址", text: $member.email).keyboardType(.emailAddress).textInputAutocapitalization(.never).autocorrectionDisabled()
                    TextField("名字（可以不填）", text: Binding(get: { member.name ?? "" }, set: { member.name = $0 }))
                } footer: {
                    Text("登录链接会发到这个邮箱。")
                }
                Section {
                    Toggle("全部域名", isOn: $member.scope.all)
                    if !member.scope.all {
                        ForEach(mail.domains) { domain in
                            Toggle(isOn: contains(domain.name, \.domains)) { Text(verbatim: "@\(domain.name)") }
                        }
                    }
                } header: {
                    Text("可以看")
                }
                if !member.scope.all {
                    Section {
                        ForEach(member.scope.addresses, id: \.self) { Text($0) }.onDelete { member.scope.addresses.remove(atOffsets: $0) }
                        HStack {
                            TextField("单独加一个地址", text: $extra).keyboardType(.emailAddress).textInputAutocapitalization(.never).autocorrectionDisabled().onSubmit(addExtra)
                            Menu("选择用过的地址", systemImage: "chevron.up.chevron.down") {
                                ForEach(mail.addresses.map(\.address).filter { !member.scope.addresses.contains($0) }.prefix(30), id: \.self) { a in Button(a) { member.scope.addresses.append(a) } }
                            }
                            .labelStyle(.iconOnly)
                            if !extra.isEmpty { Button("添加", action: addExtra).buttonStyle(.borderless) }
                        }
                    }
                }
                Section {
                    if isNew { Toggle("保存后发送邀请邮件", isOn: $invites) } else { Toggle("停用", isOn: $member.disabled) }
                }
            }
            .navigationTitle(isNew ? "添加成员" : "编辑成员")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) { if saving { ProgressView() } else { Button("保存") { Task { await save() } }.disabled(member.email.isEmpty) } }
            }
        }
        .errorAlert($error)
    }

    private func contains(_ value: String, _ list: WritableKeyPath<MailMember.Scope, [String]>) -> Binding<Bool> {
        Binding(get: { member.scope[keyPath: list].contains(value) }, set: { on in
            if on { member.scope[keyPath: list].append(value) } else { member.scope[keyPath: list].removeAll { $0 == value } }
        })
    }

    private func addExtra() {
        guard let address = MailAddress(parsing: extra), address.isValid else { return }
        if !member.scope.addresses.contains(address.address) { member.scope.addresses.append(address.address) }
        extra = ""
    }

    private func save() async {
        addExtra()
        saving = true
        defer { saving = false }
        let (member, invites) = (member, isNew && invites)
        do {
            try await app.call { try await $0.save(member) }
            saved()
            dismiss()
            if invites {
                do {
                    try await app.call { try await $0.invite(member: member.id) }
                    mail.toasts.show(String(localized: "邀请已发到 \(member.email)"), .success)
                } catch { mail.toasts.error(error) }
            }
        } catch { self.error = error }
    }
}
