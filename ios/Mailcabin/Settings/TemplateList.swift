import MailcabinCore
import SwiftUI

/// 写信时可以一键插入的内容
struct TemplateList: View {
    @Environment(AppModel.self) private var app
    @State private var templates = Loader<[MailTemplate]>()
    @State private var editing: MailTemplate?
    @State private var error: (any Error)?

    var body: some View {
        List {
            ForEach(templates.value ?? []) { template in
                Button { editing = template } label: {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(template.name).foregroundStyle(Color.primary)
                        if let subject = template.subject, !subject.isEmpty { Text(subject).font(.footnote).foregroundStyle(Color.secondary).lineLimit(1) }
                    }
                }
            }
            .onDelete { offsets in
                let ids = offsets.map { templates.value![$0].id }
                templates.value?.remove(atOffsets: offsets)
                Task {
                    for id in ids { do { try await app.call { try await $0.deleteTemplate(id) } } catch { self.error = error } }
                    await load()
                }
            }
        }
        .overlay {
            if templates.value?.isEmpty == true {
                ContentUnavailableView {
                    Label("还没有模板", systemImage: "doc.on.doc")
                } description: {
                    Text("经常要写的话存成模板，写信时一键插入。")
                } actions: {
                    Button("新建模板") { editing = MailTemplate() }.buttonStyle(.bordered)
                }
            }
        }
        .placeholder(for: templates, retry: load)
        .navigationTitle("模板")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar { ToolbarItem(placement: .topBarTrailing) { Button("新建模板", systemImage: "plus") { editing = MailTemplate() } } }
        .sheet(item: $editing) { TemplateEditor(template: $0) { Task { await load() } } }
        .errorAlert($error)
        .refreshable { await load() }
        .task { await load() }
    }

    private func load() async { await templates.load { try await app.call { try await $0.templates() } } }
}

struct TemplateEditor: View {
    @State var template: MailTemplate
    let saved: () -> Void
    @Environment(AppModel.self) private var app
    @Environment(\.dismiss) private var dismiss
    @State private var editor = EditorController()
    @State private var saving = false
    @State private var error: (any Error)?

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                row("名称") { TextField("例如：收到，稍后答复", text: $template.name) }
                row("主题") { TextField("可以不填", text: Binding(get: { template.subject ?? "" }, set: { template.subject = $0 })) }
                EditorView(controller: editor, app: app, placeholder: String(localized: "模板内容"))
            }
            .safeAreaInset(edge: .bottom, spacing: 0) { if editor.focused { FormatBar(editor: editor) } }
            .navigationTitle(template.name.isEmpty ? String(localized: "新建模板") : template.name)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    if saving { ProgressView() } else { Button("保存") { Task { await save() } }.disabled(template.name.trimmingCharacters(in: .whitespaces).isEmpty) }
                }
            }
        }
        .errorAlert($error)
        .task { await editor.setHTML(template.html ?? "") }
    }

    private func row(_ title: LocalizedStringKey, @ViewBuilder field: () -> some View) -> some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Text(title).foregroundStyle(.secondary)
                field()
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 12)
            Divider().padding(.leading, 20)
        }
    }

    private func save() async {
        saving = true
        defer { saving = false }
        template.html = await editor.content().html
        let template = template
        do {
            try await app.call { try await $0.save(template) }
            saved()
            dismiss()
        } catch { self.error = error }
    }
}
