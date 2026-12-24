import MailcabinCore
import SwiftUI

struct RuleEditor: View {
    let mail: MailModel
    private let existing: Bool
    @State private var rule: MailRule
    @State private var conditions: [Item]
    @State private var saving = false
    @State private var error: String?
    @State private var creatingLabel = false
    @State private var confirmingDelete = false
    @Environment(\.dismiss) private var dismiss

    private struct Item: Identifiable {
        let id = UUID()
        var condition: MailRule.Condition
    }

    init(rule: MailRule, mail: MailModel) {
        self.mail = mail
        existing = mail.rules.contains { $0.id == rule.id }
        _rule = State(initialValue: rule)
        _conditions = State(initialValue: rule.conditions.map { Item(condition: $0) })
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("来信符合") {
                    if conditions.count > 1 {
                        Picker("符合", selection: $rule.matchAll) {
                            Text("全部条件").tag(true)
                            Text("任意一个条件").tag(false)
                        }
                        .pickerStyle(.segmented)
                    }
                    ForEach($conditions) { $item in ConditionRow(condition: $item.condition) }
                        .onDelete { conditions.remove(atOffsets: $0) }
                        .deleteDisabled(conditions.count < 2)
                    Button("添加条件", systemImage: "plus") { withAnimation { conditions.append(Item(condition: .init(.subject))) } }
                }
                Section("就自动") {
                    ForEach(MailRule.Flag.allCases, id: \.self) { flag in
                        Toggle(isOn: Binding(get: { rule.flags.contains(flag) }, set: { on in if on { rule.flags.insert(flag) } else { rule.flags.remove(flag) } })) {
                            Label(flag.title, systemImage: flag.icon)
                        }
                    }
                }
                Section("打标签") {
                    ForEach(mail.labels) { label in
                        let on = rule.labels.contains(label.id)
                        Button {
                            if on { rule.labels.removeAll { $0 == label.id } } else { rule.labels.append(label.id) }
                        } label: {
                            HStack {
                                Label { Text(label.name).foregroundStyle(Color.primary) } icon: { Image(systemName: "tag.fill").foregroundStyle(Color(hex: label.color)) }
                                Spacer()
                                if on { Image(systemName: "checkmark").fontWeight(.semibold).foregroundStyle(.tint) }
                            }
                        }
                        .accessibilityAddTraits(on ? .isSelected : [])
                    }
                    Button("新建标签", systemImage: "plus") { creatingLabel = true }
                }
                Section {
                    TextField("邮箱地址，可以不填", text: $rule.forward).keyboardType(.emailAddress).textInputAutocapitalization(.never).autocorrectionDisabled()
                } header: {
                    Text("转发到")
                } footer: {
                    Text("必须是你在 Cloudflare 里验证过的地址，否则转发会失败。")
                }
                Section("规则名称") { TextField(RuleText.name(current), text: $rule.name) }
                if existing {
                    Section {
                        Button("删除规则", role: .destructive) { confirmingDelete = true }
                            .confirmationDialog("删除这条规则？已经处理过的邮件不受影响。", isPresented: $confirmingDelete, titleVisibility: .visible) {
                                Button("删除", role: .destructive) {
                                    dismiss()
                                    Task { await mail.deleteRule(rule.id) }
                                }
                            }
                    }
                }
            }
            .navigationTitle(existing ? "修改规则" : "新建规则")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    if saving { ProgressView() } else { Button("保存") { Task { await save() } }.disabled(current.cleaned.conditions.isEmpty || !current.hasAction) }
                }
            }
            .alert("没有保存", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) { Button("好") {} } message: { Text(error ?? "") }
            .sheet(isPresented: $creatingLabel) {
                LabelEditor(label: nil) { label in
                    rule.labels.append(label.id)
                    Task { await mail.save(label) }
                }
            }
        }
        .interactiveDismissDisabled(saving)
    }

    private var current: MailRule {
        var r = rule
        r.conditions = conditions.map(\.condition)
        return r
    }

    private func save() async {
        saving = true
        defer { saving = false }
        var r = current.cleaned
        if r.name.isEmpty { r.name = RuleText.name(r) }
        if !r.forward.isEmpty, !MailAddress(address: r.forward).isValid { return error = String(localized: "转发地址不对。") }
        do {
            try await mail.save(r)
            mail.toasts.show(String(localized: "规则已保存，之后的来信会照此处理"), .success)
            dismiss()
        } catch { self.error = SetupModel.explain(error) }
    }
}

/// 一个条件：上面选「看哪里、怎么比」，下面填内容
private struct ConditionRow: View {
    @Binding var condition: MailRule.Condition

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 0) {
                Picker("看哪里", selection: $condition.kind) {
                    ForEach(MailRule.Field.allCases, id: \.self) { Text($0.title).tag(MailRule.Field?.some($0)) }
                    if condition.kind == nil { Text(condition.field).tag(MailRule.Field?.none) }
                }
                if condition.kind != .attachment {
                    Picker("怎么比", selection: $condition.test) {
                        ForEach(MailRule.Op.allCases, id: \.self) { Text($0.title).tag(MailRule.Op?.some($0)) }
                        if condition.test == nil { Text(condition.op).tag(MailRule.Op?.none) }
                    }
                }
                Spacer(minLength: 0)
            }
            .labelsHidden()
            .fixedSize(horizontal: false, vertical: true)
            .padding(.leading, -12) // 选择器自带左边距，和下面的输入框对齐
            if condition.kind != .attachment {
                TextField(condition.kind?.prompt ?? "内容", text: $condition.value).textInputAutocapitalization(.never).autocorrectionDisabled().padding(.bottom, 4)
            }
        }
    }
}
