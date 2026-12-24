import MailcabinCore
import SwiftUI

/// 需要再选一步的操作：提醒时间、标签、报告垃圾
enum ThreadChoice: Identifiable, Equatable {
    case snooze([String])
    case label([String])
    case spam([String])
    var id: String {
        switch self {
        case .snooze(let ids): "snooze-\(ids.joined())"
        case .label(let ids): "label-\(ids.joined())"
        case .spam(let ids): "spam-\(ids.joined())"
        }
    }
}

extension ThreadAction {
    var title: LocalizedStringKey {
        switch self {
        case .read: "标为已读"
        case .unread: "标为未读"
        case .star: "加星标"
        case .unstar: "取消星标"
        case .archive: "归档"
        case .unarchive, .unsnooze: "移回收件箱"
        case .trash: "删除"
        case .restore: "恢复"
        case .delete, .purge_spam: "永久删除"
        case .spam: "报告垃圾邮件"
        case .notspam: "不是垃圾邮件"
        case .snooze: "稍后提醒"
        case .label, .unlabel: "标签"
        }
    }

    var icon: String {
        switch self {
        case .read: "envelope.open"
        case .unread: "envelope.badge"
        case .star: "star"
        case .unstar: "star.slash"
        case .archive: "archivebox"
        case .unarchive, .unsnooze, .restore, .notspam: "tray.and.arrow.down"
        case .trash, .delete, .purge_spam: "trash"
        case .spam: "xmark.bin"
        case .snooze: "clock"
        case .label, .unlabel: "tag"
        }
    }

    /// 在这个文件夹里，「处理掉」和「删除」分别是什么
    static func primary(in folder: MailFolder) -> ThreadAction? {
        switch folder {
        case .trash: .restore
        case .spam: .notspam
        case .snoozed: .unsnooze
        case .archive: .unarchive
        case .sent: nil
        default: .archive
        }
    }

    static func remove(in folder: MailFolder) -> ThreadAction {
        switch folder {
        case .trash: .delete
        case .spam: .purge_spam
        default: .trash
        }
    }
}

struct ThreadSwipes: ViewModifier {
    let thread: MailThread
    let folder: MailFolder
    let act: (ThreadAction, [String]) -> Void
    let choose: (ThreadChoice) -> Void

    func body(content: Content) -> some View {
        content
            .swipeActions(edge: .leading) {
                button(thread.isUnread ? .read : .unread, .blue)
                button(thread.starred ? .unstar : .star, .yellow)
            }
            .swipeActions(edge: .trailing) {
                button(.remove(in: folder), .red)
                if let primary = ThreadAction.primary(in: folder) { button(primary, .green) }
                if folder != .trash, folder != .spam, folder != .sent {
                    Button("稍后提醒", systemImage: "clock") { choose(.snooze([thread.id])) }.tint(.orange)
                }
            }
    }

    private func button(_ action: ThreadAction, _ color: Color) -> some View {
        Button(action.title, systemImage: action.icon) { act(action, [thread.id]) }.tint(color)
    }
}

/// 长按列表里的一行，或会话页的「更多」
struct ThreadMenu: View {
    let threads: [MailThread]
    let folder: MailFolder
    let act: (ThreadAction, [String]) -> Void
    let choose: (ThreadChoice) -> Void
    var select: (() -> Void)?

    private var ids: [String] { threads.map(\.id) }

    var body: some View {
        let unread = threads.contains(where: \.isUnread)
        let starred = threads.allSatisfy(\.starred)
        Section {
            item(unread ? .read : .unread)
            item(starred ? .unstar : .star)
            Button("标签", systemImage: "tag") { choose(.label(ids)) }
            if folder != .trash, folder != .spam, folder != .sent { Button("稍后提醒", systemImage: "clock") { choose(.snooze(ids)) } }
        }
        Section {
            if let primary = ThreadAction.primary(in: folder) { item(primary) }
            if folder != .spam, folder != .trash, folder != .sent { Button("报告垃圾邮件", systemImage: "xmark.bin") { choose(.spam(ids)) } }
            Button(ThreadAction.remove(in: folder).title, systemImage: "trash", role: .destructive) { act(.remove(in: folder), ids) }
        }
        if let select { Section { Button("选择多个", systemImage: "checkmark.circle", action: select) } }
    }

    private func item(_ action: ThreadAction) -> some View { Button(action.title, systemImage: action.icon) { act(action, ids) } }
}

struct SelectionBar: View {
    let threads: [MailThread]
    let folder: MailFolder
    let act: (ThreadAction) -> Void
    let choose: (ThreadChoice) -> Void

    var body: some View {
        let unread = threads.contains(where: \.isUnread)
        Group {
            // 顺序和邮件页的底部一致
            button(.remove(in: folder))
            if let primary = ThreadAction.primary(in: folder) { button(primary) }
            button(unread ? .read : .unread)
            Spacer()
            Menu("更多", systemImage: "ellipsis") {
                ThreadMenu(threads: threads, folder: folder, act: { action, _ in act(action) }, choose: choose)
            }
        }
        .disabled(threads.isEmpty)
    }

    private func button(_ action: ThreadAction) -> some View { Button(action.title, systemImage: action.icon) { act(action) } }
}

extension View {
    /// 弹出提醒时间、标签或报告垃圾的选择
    func threadChoice(_ choice: Binding<ThreadChoice?>, mail: MailModel, folder: MailFolder, done: @escaping () -> Void) -> some View {
        modifier(ThreadChoiceModifier(choice: choice, mail: mail, folder: folder, done: done))
    }
}

private struct ThreadChoiceModifier: ViewModifier {
    @Binding var choice: ThreadChoice?
    let mail: MailModel
    let folder: MailFolder
    let done: () -> Void

    func body(content: Content) -> some View {
        content.sheet(item: $choice) { choice in
            switch choice {
            case .snooze(let ids):
                TimePickerSheet(title: "稍后提醒", kind: .snooze, confirm: "设置提醒") { date in
                    mail.perform(.snooze, on: ids, until: date)
                    done()
                }
            case .label(let ids):
                LabelPickerSheet(mail: mail, ids: ids, done: done)
            case .spam(let ids):
                SpamSheet { block in
                    mail.perform(.spam, on: ids, blockSender: block)
                    done()
                }
            }
        }
    }
}

/// 常用时间 + 自选日期时间：稍后提醒、定时发送共用
struct TimePickerSheet: View {
    let title: LocalizedStringKey
    let kind: TimePreset.Kind
    let confirm: LocalizedStringKey
    let pick: (Date) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var custom = Date().addingTimeInterval(7200)
    @State private var choosingCustom = false

    var body: some View {
        NavigationStack {
            List {
                Section {
                    ForEach(TimePreset.all(kind)) { preset in
                        Button {
                            finish(preset.date)
                        } label: {
                            LabeledContent { Text(preset.date, format: .relativeDay) } label: { Text(Self.name(preset.name)) }
                        }
                    }
                }
                Section {
                    DisclosureGroup("选择日期和时间", isExpanded: $choosingCustom) {
                        DatePicker("时间", selection: $custom, in: Date().addingTimeInterval(120)..., displayedComponents: [.date, .hourAndMinute])
                            .datePickerStyle(.graphical)
                        Button(confirm) { finish(custom) }.frame(maxWidth: .infinity).fontWeight(.semibold)
                    }
                }
            }
            .foregroundStyle(Color.primary)
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } } }
        }
        .presentationDetents(choosingCustom ? [.large] : [.medium, .large])
    }

    private func finish(_ date: Date) {
        dismiss()
        pick(date)
    }

    private static func name(_ name: TimePreset.Name) -> LocalizedStringKey {
        switch name {
        case .inOneHour: "1 小时后"
        case .laterToday: "今天晚些时候"
        case .tomorrowMorning: "明天上午"
        case .tomorrowAfternoon: "明天下午"
        case .nextMonday: "下周一上午"
        }
    }
}

private struct LabelPickerSheet: View {
    let mail: MailModel
    let ids: [String]
    let done: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var creating = false

    var body: some View {
        NavigationStack {
            List {
                ForEach(mail.labels) { label in
                    let on = isOn(label)
                    Button {
                        mail.perform(on ? .unlabel : .label, on: ids, label: label.id, quiet: true)
                    } label: {
                        HStack {
                            Image(systemName: "tag.fill").foregroundStyle(Color(hex: label.color))
                            Text(label.name).foregroundStyle(Color.primary)
                            Spacer()
                            if on { Image(systemName: "checkmark").foregroundStyle(.tint) }
                        }
                    }
                    .accessibilityAddTraits(on ? .isSelected : [])
                }
                Button("新建标签", systemImage: "plus") { creating = true }
            }
            .overlay { if mail.labels.isEmpty { ContentUnavailableView("还没有标签", systemImage: "tag", description: Text("建一个标签，把相关的邮件归在一起。")).allowsHitTesting(false) } }
            .navigationTitle("标签")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") {
                        dismiss()
                        done()
                    }
                }
            }
            .sheet(isPresented: $creating) { LabelEditor(label: nil) { label in Task { await mail.save(label) } } }
        }
        .presentationDetents([.medium, .large])
    }

    private func isOn(_ label: MailLabel) -> Bool {
        let threads = mail.list.threads.filter { ids.contains($0.id) }
        return !threads.isEmpty && threads.allSatisfy { $0.labels.contains(label.id) }
    }
}

struct LabelEditor: View {
    let label: MailLabel?
    let save: (MailLabel) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var color = LabelEditor.colors[0]
    static let colors = ["#2f7bff", "#7c5cff", "#e5484d", "#f5a623", "#12a150", "#0ea5b7", "#d6409f", "#6b7280"]
    static let names: [LocalizedStringKey] = ["蓝色", "紫色", "红色", "橙色", "绿色", "青色", "粉色", "灰色"]

    var body: some View {
        NavigationStack {
            Form {
                TextField("名称，例如：客户、发票", text: $name)
                HStack {
                    ForEach(Self.colors, id: \.self) { value in
                        Button { color = value } label: {
                            Circle().fill(Color(hex: value)).frame(width: 28, height: 28)
                                .overlay { if color == value { Image(systemName: "checkmark").font(.caption.bold()).foregroundStyle(.white) } }
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(Self.names[Self.colors.firstIndex(of: value) ?? 0])
                        .accessibilityAddTraits(color == value ? .isSelected : [])
                        .frame(maxWidth: .infinity)
                    }
                }
            }
            .navigationTitle(label == nil ? "新建标签" : "修改标签")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") {
                        save(MailLabel(id: label?.id ?? UUID().uuidString.lowercased(), name: name.trimmingCharacters(in: .whitespaces), color: color))
                        dismiss()
                    }
                    .disabled(name.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
        }
        .presentationDetents([.height(260)])
        .onAppear {
            guard let label else { return }
            name = label.name
            color = label.color
        }
    }
}

private struct SpamSheet: View {
    let report: (_ block: Bool) -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("报告垃圾邮件").font(.title3.bold())
            Text("邮件会移到垃圾邮件，30 天后自动删除。").foregroundStyle(.secondary)
            Spacer(minLength: 0)
            PrimaryButton(title: "移到垃圾邮件") { finish(false) }
            Button("同时拦截这个发件人") { finish(true) }.buttonStyle(.bordered).controlSize(.large).frame(maxWidth: .infinity)
        }
        .padding(24)
        .presentationDetents([.height(270)])
    }

    private func finish(_ block: Bool) {
        dismiss()
        report(block)
    }
}
