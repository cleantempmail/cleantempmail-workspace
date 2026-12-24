import MailcabinCore
import SwiftUI

struct SidebarView: View {
    let mail: MailModel
    @Binding var folder: MailFolder?
    let openSettings: () -> Void
    @State private var editing: MailboxAddress?

    var body: some View {
        List(selection: $folder) {
            Section {
                SidebarRow(folder: .inbox, count: mail.stats.unread, prominent: true)
                SidebarRow(folder: .starred)
                SidebarRow(folder: .snoozed, count: mail.stats.snoozed)
                SidebarRow(folder: .sent)
                SidebarRow(folder: .drafts, count: mail.stats.drafts)
                SidebarRow(folder: .scheduled)
                SidebarRow(folder: .archive)
                SidebarRow(folder: .all)
                SidebarRow(folder: .spam, count: mail.stats.spam)
                SidebarRow(folder: .trash)
            }
            if !mail.labels.isEmpty { LabelSection(labels: mail.labels, counts: mail.stats.labels) }
            ForEach(domains, id: \.name) { domain in
                DomainSection(name: domain.name, boxes: domain.boxes, info: mail.info) { editing = mail.info($0) }
            }
        }
        .listStyle(.sidebar)
        .navigationTitle("邮箱")
        .toolbar { ToolbarItem(placement: .topBarTrailing) { Button("设置", systemImage: "gearshape", action: openSettings) } }
        .refreshable {
            await mail.refreshStats()
            await mail.refreshDirectory()
        }
        .sheet(item: $editing) { address in
            NavigationStack { AddressEditor(mail: mail, original: address, standalone: true).toolbar { ToolbarItem(placement: .confirmationAction) { Button("完成") { editing = nil } } } }
        }
    }

    private var domains: [(name: String, boxes: [MailStats.Box])] {
        let grouped = Dictionary(grouping: mail.stats.mailboxes, by: \.domain)
        return grouped.keys.sorted().map { ($0, grouped[$0]!.sorted { ($0.unread, $0.total) > ($1.unread, $1.total) }) }
    }
}

private struct SidebarRow: View {
    let folder: MailFolder
    var count = 0
    var prominent = false

    var body: some View {
        Label { Text(folder.title(labels: [])) } icon: { Image(systemName: folder.icon).foregroundStyle(.tint) }
            .badge(count)
            .fontWeight(prominent && count > 0 ? .semibold : .regular)
            .tag(folder)
    }
}

private struct LabelSection: View {
    let labels: [MailLabel]
    let counts: [MailStats.LabelCount]

    var body: some View {
        Section("标签") {
            ForEach(labels) { label in
                Label { Text(label.name) } icon: { Image(systemName: "tag.fill").foregroundStyle(Color(hex: label.color)) }
                    .badge(counts.first { $0.label_id == label.id }?.unread ?? 0)
                    .tag(MailFolder.label(label.id))
            }
        }
    }
}

/// 一个域名和它下面收到过信的地址
private struct DomainSection: View {
    let name: String
    let boxes: [MailStats.Box]
    let info: (String) -> MailboxAddress
    let edit: (String) -> Void
    @State private var expanded = false
    @State private var showingAll = false
    private let limit = 8

    var body: some View {
        DisclosureGroup(isExpanded: $expanded) {
            ForEach(showingAll ? boxes : Array(boxes.prefix(limit))) { box in
                BoxRow(name: box.mailbox.split(separator: "@").first.map(String.init) ?? box.mailbox, info: info(box.mailbox))
                    .badge(box.unread)
                    .tag(MailFolder.address(box.mailbox))
                    .contextMenu { Button("备注、颜色和通知…", systemImage: "slider.horizontal.3") { edit(box.mailbox) } }
            }
            if boxes.count > limit, !showingAll {
                Button("显示全部 \(boxes.count) 个地址") { showingAll = true }.font(.subheadline)
            }
        } label: {
            Label { Text(name) } icon: { Image(systemName: "globe").foregroundStyle(.tint) }.badge(boxes.reduce(0) { $0 + $1.unread }).tag(MailFolder.domain(name))
        }
    }
}

/// 一个地址：颜色、名字，后面跟备注
private struct BoxRow: View {
    let name: String
    let info: MailboxAddress

    var body: some View {
        HStack(spacing: 7) {
            if let color = info.color { Circle().fill(Color(hex: color)).frame(width: 9, height: 9) }
            Text(name).lineLimit(1).strikethrough(info.blocked).layoutPriority(1)
            if let note = info.note, !note.isEmpty { Text(note).font(.footnote).foregroundStyle(.secondary).lineLimit(1) }
            if info.muted { Image(systemName: "bell.slash").font(.caption2).foregroundStyle(.tertiary).accessibilityLabel("不发通知") }
        }
    }
}

extension MailFolder {
    var icon: String {
        switch self {
        case .inbox: "tray"
        case .starred: "star"
        case .snoozed: "clock"
        case .sent: "paperplane"
        case .drafts: "doc"
        case .scheduled: "calendar.badge.clock"
        case .archive: "archivebox"
        case .all: "tray.2"
        case .spam: "xmark.bin"
        case .trash: "trash"
        case .label: "tag"
        case .domain: "globe"
        case .address: "at"
        }
    }

    func title(labels: [MailLabel]) -> String {
        switch self {
        case .inbox: String(localized: "收件箱")
        case .starred: String(localized: "星标")
        case .snoozed: String(localized: "folder.snoozed", defaultValue: "稍后提醒", bundle: .app, locale: .app)
        case .sent: String(localized: "已发送")
        case .drafts: String(localized: "草稿")
        case .scheduled: String(localized: "folder.scheduled", defaultValue: "定时发送", bundle: .app, locale: .app)
        case .archive: String(localized: "归档")
        case .all: String(localized: "全部邮件")
        case .spam: String(localized: "垃圾邮件")
        case .trash: String(localized: "废纸篓")
        case .label(let id): labels.first { $0.id == id }?.name ?? String(localized: "标签")
        case .domain(let name): name
        case .address(let address): address
        }
    }
}

extension Color {
    init(hex: String) {
        let value = UInt32(hex.trimmingCharacters(in: ["#"]), radix: 16) ?? 0x6B7280
        self.init(.sRGB, red: Double(value >> 16 & 255) / 255, green: Double(value >> 8 & 255) / 255, blue: Double(value & 255) / 255)
    }
}
