import MailcabinCore
import SwiftUI

struct RuleList: View {
    let mail: MailModel
    @State private var editing: MailRule?

    var body: some View {
        List {
            if !mail.rules.isEmpty {
                Section {
                    ForEach(mail.rules) { rule in
                        RuleRow(rule: rule, labels: mail.labels, edit: { editing = rule }, toggle: { on in Task { await mail.setRule(rule.id, enabled: on) } })
                    }
                    .onDelete { offsets in
                        let ids = offsets.map { mail.rules[$0].id }
                        Task { for id in ids { await mail.deleteRule(id) } }
                    }
                } footer: {
                    Text("新邮件到达时自动处理，已经收到的不受影响。")
                }
            }
        }
        .overlay {
            if mail.rules.isEmpty {
                ContentUnavailableView {
                    Label("还没有规则", systemImage: "wand.and.stars")
                } description: {
                    Text("让某类邮件自动归档、打标签或不发通知。也可以在邮件的「…」里为这类邮件建规则。")
                } actions: {
                    Button("新建规则") { editing = MailRule() }.buttonStyle(.bordered)
                }
            }
        }
        .navigationTitle("收信规则")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar { ToolbarItem(placement: .topBarTrailing) { Button("新建规则", systemImage: "plus") { editing = MailRule() } } }
        .sheet(item: $editing) { RuleEditor(rule: $0, mail: mail) }
        .task { await mail.refreshRules() }
    }
}

private struct RuleRow: View {
    let rule: MailRule
    let labels: [MailLabel]
    let edit: () -> Void
    let toggle: (Bool) -> Void

    /// 名字已经说明了唯一的条件，下面就只写怎么处理
    private var brief: Bool { rule.conditions.count == 1 && (rule.name.isEmpty || rule.name == RuleText.name(rule)) }

    var body: some View {
        HStack(spacing: 12) {
            Button(action: edit) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(rule.name.isEmpty ? RuleText.name(rule) : rule.name).foregroundStyle(Color.primary)
                    Text(RuleText.describe(rule, labels: labels, brief: brief)).font(.subheadline).foregroundStyle(.secondary)
                    if rule.hits > 0 { Text("已处理 \(rule.hits) 封").font(.footnote).foregroundStyle(.tertiary) }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            Toggle("启用", isOn: Binding(get: { rule.enabled }, set: { toggle($0) })).labelsHidden()
        }
        .opacity(rule.enabled ? 1 : 0.6)
    }
}

extension MailRule.Field {
    var title: String {
        switch self {
        case .from: String(localized: "发件人")
        case .to: String(localized: "收件地址")
        case .subject: String(localized: "主题")
        case .body: String(localized: "正文")
        case .attachment: String(localized: "有附件")
        }
    }

    var prompt: LocalizedStringKey {
        switch self {
        case .from: "例如 github.com 或某人的地址"
        case .to: "例如 news@你的域名"
        default: "关键词"
        }
    }
}

extension MailRule.Op {
    var title: String {
        switch self {
        case .contains: String(localized: "包含")
        case .excludes: String(localized: "不包含")
        case .equals: String(localized: "等于")
        case .starts: String(localized: "开头是")
        case .ends: String(localized: "结尾是")
        }
    }
}

extension MailRule.Flag {
    var title: LocalizedStringKey {
        switch self {
        case .archive: "归档，不进收件箱"
        case .read: "标为已读"
        case .star: "加星标"
        case .mute: "不发通知"
        case .spam: "移到垃圾邮件"
        }
    }

    var icon: String {
        switch self {
        case .archive: "archivebox"
        case .read: "envelope.open"
        case .star: "star"
        case .mute: "bell.slash"
        case .spam: "xmark.bin"
        }
    }

    var short: String {
        switch self {
        case .archive: String(localized: "归档")
        case .read: String(localized: "标为已读")
        case .star: String(localized: "加星标")
        case .mute: String(localized: "不发通知")
        case .spam: String(localized: "移到垃圾邮件")
        }
    }
}

/// 把规则说成一句话
enum RuleText {
    static func condition(_ c: MailRule.Condition) -> String {
        guard c.kind != .attachment else { return String(localized: "有附件") }
        return "\(c.kind?.title ?? c.field)\(c.test?.title ?? c.op)「\(c.value)」"
    }

    /// 没起名字时用第一个条件当名字
    static func name(_ rule: MailRule) -> String {
        guard let c = rule.conditions.first(where: \.isComplete) else { return String(localized: "新规则") }
        let value = c.value.trimmingCharacters(in: .whitespaces)
        return switch (c.kind, c.test) {
        case (.attachment, _): String(localized: "有附件的邮件")
        case (.from, .excludes), (.to, .excludes), (.subject, .excludes), (.body, .excludes): condition(c)
        case (.from, _): String(localized: "来自 \(value)")
        case (.to, _): String(localized: "发到 \(value)")
        case (.subject, _): String(localized: "主题含「\(value)」")
        default: condition(c)
        }
    }

    static func describe(_ rule: MailRule, labels: [MailLabel], brief: Bool = false) -> String {
        let conditions = rule.conditions.map(condition).joined(separator: rule.matchAll ? String(localized: "，并且") : String(localized: "，或者"))
        var actions = rule.labels.compactMap { id in labels.first { $0.id == id }.map { String(localized: "打标签「\($0.name)」") } }
        actions += MailRule.Flag.allCases.filter(rule.flags.contains).map(\.short)
        if !rule.forward.isEmpty { actions.append(String(localized: "转发到 \(rule.forward)")) }
        let result = actions.isEmpty ? String(localized: "不处理") : actions.joined(separator: .nameSeparator)
        return brief ? result : "\(conditions) → \(result)"
    }
}
