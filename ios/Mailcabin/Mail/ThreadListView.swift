import MailcabinCore
import SwiftUI

struct ThreadListView: View {
    let mail: MailModel
    @Bindable var list: ThreadListModel
    @Binding var openThread: MailThread.ID?
    let compose: (ComposeRequest) -> Void
    @Environment(AppModel.self) private var app
    @Environment(\.horizontalSizeClass) private var width
    @State private var selecting = false
    @State private var picked: Set<MailThread.ID> = []
    @State private var choosing: ThreadChoice?
    @State private var confirmingEmpty = false
    @State private var addingDomain = false

    var body: some View {
        List(selection: $openThread) {
            ListNotices(list: list, waitingDomain: app.waitingForDomain ? app.account?.domain : nil)
            // 和邮件同时出现：先单独占一行的话，邮件插进来时大标题会被顶出屏幕
            if app.isDemo, !app.hidesDemoNotice, list.folder == .inbox, list.search.isEmpty, !selecting, list.loaded || !list.threads.isEmpty { DemoNotice() }
            if list.folder == .inbox, list.search.isEmpty, app.suggestsPush, !selecting, list.loaded || !list.threads.isEmpty { PushPrompt() }
            let rows = list.rows
            ForEach(rows) { thread in
                ThreadRow(thread: thread, folder: list.folder, labels: mail.labels, answered: list.isAnswered(thread.id), picked: selecting ? picked.contains(thread.id) : nil)
                    .tag(thread.id)
                    .listRowInsets(EdgeInsets(top: 10, leading: 0, bottom: 10, trailing: 16))
                    .alignmentGuide(.listRowSeparatorLeading) { [selecting] _ in ThreadRow.textInset + (selecting ? 26 : 0) }
                    .selectionDisabled(selecting)
                    .contentShape(.rect)
                    .modifier(PickOnTap(enabled: selecting) { picked.formSymmetricDifference([thread.id]) })
                    .modifier(ThreadSwipes(thread: thread, folder: list.folder, act: act, choose: { choosing = $0 }))
                    .contextMenu { if !selecting { ThreadMenu(threads: [thread], folder: list.folder, act: act, choose: { choosing = $0 }) { startSelecting(thread.id) } } }
                    .onAppear { if thread.id == rows.last?.id { Task { await list.loadMore() } } }
            }
            if list.loadingMore { ProgressView().frame(maxWidth: .infinity).listRowSeparator(.hidden).id(UUID()) }
        }
        .listStyle(.plain)
        .overlay { ListPlaceholder(list: list, domain: app.account?.domain, waiting: app.waitingForDomain, addDomain: mail.isAdmin && mail.domainsLoaded && mail.domains.isEmpty && app.account?.domain == nil ? { addingDomain = true } : nil) }
        .sheet(isPresented: $addingDomain) { AddDomainView(mail: mail) }
        .navigationTitle(selecting ? String(localized: "已选 \(picked.count) 个") : list.folder.title(labels: mail.labels))
        .subtitle(subtitle)
        .navigationBarTitleDisplayMode(selecting ? .inline : .automatic)
        .navigationBarBackButtonHidden(selecting)
        .searchable(text: $list.search, prompt: "搜索邮件")
        .refreshable {
            await list.reload()
            await mail.refreshStats()
        }
        .toolbar {
            if selecting {
                ToolbarItem(placement: .topBarLeading) {
                    Button(picked.count == list.threads.count ? "全不选" : "全选") { picked = picked.count == list.threads.count ? [] : Set(list.threads.map(\.id)) }
                }
                ToolbarItem(placement: .topBarTrailing) { Button("完成") { stopSelecting() }.fontWeight(.semibold) }
                ToolbarItemGroup(placement: .bottomBar) { SelectionBar(threads: pickedThreads, folder: list.folder, act: actOnPicked, choose: { choosing = $0 }) }
            } else {
                ToolbarItem(placement: .topBarTrailing) {
                    FilterMenu(filter: $list.filter, canEmpty: list.folder == .trash || list.folder == .spam, select: { startSelecting(nil) }, empty: { confirmingEmpty = true })
                }
                ComposeToolbar(compact: width == .compact) { compose(.new(from: defaultSender)) }
            }
        }
        .confirmationDialog("永久删除这里的全部邮件？删除后无法恢复。", isPresented: $confirmingEmpty, titleVisibility: .visible) {
            Button(list.folder == .spam ? "清空垃圾邮件" : "清空废纸篓", role: .destructive) { mail.emptyFolder() }
        }
        .threadChoice($choosing, mail: mail, folder: list.folder) { stopSelecting() }
        // 搜索和筛选变化后重新加载；打字时稍等一下再查
        .task(id: Query(search: list.search, filter: list.filter)) {
            if !list.search.isEmpty { try? await Task.sleep(for: .milliseconds(350)) }
            if !Task.isCancelled { await list.reload() }
        }
    }

    private struct Query: Hashable { var search: String; var filter: ThreadFilter? }

    /// 在某个地址或域名下写信时，默认用它发
    private var defaultSender: String? {
        switch list.folder {
        case .address(let address): address
        case .domain(let name): "@\(name)"
        default: nil
        }
    }

    private var subtitle: String {
        if selecting { return "" }
        // 收件箱的这一行一直都在：未读数稍后才取到，忽有忽无会让大标题跳动
        guard list.folder == .inbox else { return "" }
        return mail.stats.unread > 0 ? String(localized: "\(mail.stats.unread) 封未读") : String(localized: "没有未读邮件")
    }

    private var pickedThreads: [MailThread] { list.threads.filter { picked.contains($0.id) } }

    private func act(_ action: ThreadAction, _ ids: [String]) {
        if action.removes(from: list.folder), let openThread, ids.contains(openThread) { self.openThread = nil }
        withAnimation { mail.perform(action, on: ids) }
    }

    private func actOnPicked(_ action: ThreadAction) {
        act(action, Array(picked))
        stopSelecting()
    }

    private func startSelecting(_ id: MailThread.ID?) {
        picked = id.map { [$0] } ?? []
        withAnimation { selecting = true }
    }

    private func stopSelecting() {
        picked = []
        withAnimation { selecting = false }
    }
}

/// iPhone 上写邮件的按钮在右下角，和搜索框并排（iOS 26 系统「邮件」的布局）；iPad 上在列表顶部
private struct ComposeToolbar: ToolbarContent {
    let compact: Bool
    let compose: () -> Void

    var body: some ToolbarContent {
        if #available(iOS 26, *), compact {
            DefaultToolbarItem(kind: .search, placement: .bottomBar)
            ToolbarSpacer(.fixed, placement: .bottomBar)
            ToolbarItem(placement: .bottomBar) { button }
        } else {
            ToolbarItem(placement: .topBarTrailing) { button }
        }
    }

    private var button: some View { Button("写邮件", systemImage: "square.and.pencil", action: compose) }
}

private struct PickOnTap: ViewModifier {
    let enabled: Bool
    let action: () -> Void

    func body(content: Content) -> some View {
        content.simultaneousGesture(TapGesture().onEnded { action() }, including: enabled ? .all : .none)
    }
}

/// 列表顶部的提示：等域名生效、离线
private struct ListNotices: View {
    let list: ThreadListModel
    let waitingDomain: String?

    var body: some View {
        if let waitingDomain, list.folder == .inbox {
            HStack(spacing: 12) {
                ProgressView()
                Text("正在等 \(waitingDomain) 生效，生效后邮件会自动进来。").font(.subheadline)
            }
            .listRowBackground(Color.accentColor.opacity(0.1))
            .selectionDisabled()
        }
        if list.showingCache {
            Label("没有连上网络，显示的是手机里存的邮件", systemImage: "wifi.slash")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .listRowBackground(Color.secondary.opacity(0.1))
                .selectionDisabled()
        }
    }
}

/// 演示邮箱顶部的说明
private struct DemoNotice: View {
    @Environment(AppModel.self) private var app

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: "sparkles.rectangle.stack").font(.title2).foregroundStyle(.tint).frame(width: 42).padding(.leading, 22).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 1) {
                Text("这是演示邮箱").font(.subheadline.weight(.semibold))
                Text("随便试，邮件不会真的发出").font(.footnote).foregroundStyle(.secondary)
            }
            Spacer()
            Button("退出演示") { Task { await app.disconnect() } }.buttonStyle(.bordered).buttonBorderShape(.capsule).fontWeight(.semibold)
        }
        .listRowInsets(EdgeInsets(top: 12, leading: 0, bottom: 12, trailing: 16))
        .alignmentGuide(.listRowSeparatorLeading) { _ in ThreadRow.textInset }
        .selectionDisabled()
    }
}

/// 第一次进收件箱时提示打开通知；点叉以后不再出现，设置里随时能开
private struct PushPrompt: View {
    @Environment(AppModel.self) private var app

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 12) {
                // 和下面的头像对齐
                Image(systemName: "bell.badge.fill").font(.title2).foregroundStyle(.tint).frame(width: 42).padding(.leading, 22).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 1) {
                    Text("新邮件通知").font(.subheadline.weight(.semibold))
                    Text("来信时马上提醒你").font(.footnote).foregroundStyle(.secondary)
                }
                Spacer()
                if app.pushWorking { ProgressView() } else {
                    Button("打开") { Task { await app.enablePush() } }.buttonStyle(.bordered).buttonBorderShape(.capsule).fontWeight(.semibold)
                    Button("不再提示", systemImage: "xmark") { withAnimation { app.dismissPushPrompt() } }.labelStyle(.iconOnly).buttonStyle(.plain).font(.footnote).foregroundStyle(.tertiary)
                }
            }
            ErrorText(message: app.pushError)
        }
        .listRowInsets(EdgeInsets(top: 12, leading: 0, bottom: 12, trailing: 16))
        .alignmentGuide(.listRowSeparatorLeading) { _ in ThreadRow.textInset }
        .selectionDisabled()
    }
}

private struct ListPlaceholder: View {
    let list: ThreadListModel
    let domain: String?
    let waiting: Bool
    /// 邮箱里一个域名都没有时，管理员从这里接通
    let addDomain: (() -> Void)?

    var body: some View {
        if !list.threads.isEmpty {
            EmptyView()
        } else if !list.loaded {
            ProgressView()
        } else if let error = list.error {
            ContentUnavailableView {
                Label("没能加载", systemImage: "exclamationmark.triangle")
            } description: {
                Text(error)
            } actions: {
                Button("重试") { Task { await list.reload() } }.buttonStyle(.bordered)
            }
        } else if !list.search.isEmpty {
            ContentUnavailableView.search(text: list.search)
        } else if list.filter != nil {
            ContentUnavailableView("没有符合筛选条件的邮件", systemImage: "line.3.horizontal.decrease.circle")
        } else if list.folder == .inbox, let domain {
            ContentUnavailableView {
                Label(waiting ? "邮箱建好了" : "收件箱是空的", systemImage: "tray")
            } description: {
                if waiting { Text("等域名生效后，任意名字@\(domain) 都能收信。") } else { Text("发到 任意名字@\(domain) 的邮件都会出现在这里。") }
            }
        } else if list.folder == .inbox, let addDomain {
            ContentUnavailableView {
                Label("还没有域名", systemImage: "globe")
            } description: {
                Text("接通一个域名后，发到它任意地址的邮件都会进来。")
            } actions: {
                Button("添加域名", action: addDomain).buttonStyle(.borderedProminent)
            }
        } else {
            ContentUnavailableView("这里还没有邮件", systemImage: list.folder.icon)
        }
    }
}

private struct FilterMenu: View {
    @Binding var filter: ThreadFilter?
    let canEmpty: Bool
    let select: () -> Void
    let empty: () -> Void

    var body: some View {
        Menu {
            Picker("筛选", selection: $filter) {
                Label("全部", systemImage: "tray").tag(ThreadFilter?.none)
                Label("未读", systemImage: "envelope.badge").tag(ThreadFilter?.some(.unread))
                Label("星标", systemImage: "star").tag(ThreadFilter?.some(.starred))
                Label("有附件", systemImage: "paperclip").tag(ThreadFilter?.some(.attachments))
            }
            Divider()
            Button("选择多个", systemImage: "checkmark.circle", action: select)
            if canEmpty { Button("全部清空", systemImage: "trash", role: .destructive, action: empty) }
        } label: {
            Label("筛选", systemImage: "line.3.horizontal.decrease").foregroundStyle(filter == nil ? AnyShapeStyle(.primary) : AnyShapeStyle(.tint))
        }
    }
}

struct ThreadRow: View {
    let thread: MailThread
    let folder: MailFolder
    let labels: [MailLabel]
    /// 收到的最后一封已经回过了
    let answered: Bool
    /// 多选时：选中没有；nil 表示不在多选
    let picked: Bool?

    /// 文字的起始位置，分隔线从这里开始
    nonisolated static let textInset: CGFloat = 76

    var body: some View {
        HStack(alignment: .top, spacing: 0) {
            ThreadRowMark(unread: thread.isUnread, answered: answered, picked: picked).frame(width: picked == nil ? 22 : 48, height: 42)
            AvatarView(person: thread.face, verified: thread.verified)
                .overlay(alignment: .topLeading) {
                    // 多选时左边是勾选圈，未读的蓝点移到头像上
                    if picked != nil, thread.isUnread { Circle().fill(.tint).stroke(.background, lineWidth: 2).frame(width: 12, height: 12).offset(x: -2, y: -2) }
                }
                .padding(.trailing, 12)
            VStack(alignment: .leading, spacing: 2) {
                ThreadRowHeader(title: thread.title(sentView: folder == .sent), count: thread.count, date: rowDate)
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(thread.subject.isEmpty ? String(localized: "（没有主题）") : thread.subject).font(.subheadline).lineLimit(1)
                    Spacer(minLength: 0)
                    if thread.hasAttachment { Image(systemName: "paperclip").font(.footnote).foregroundStyle(.secondary).accessibilityLabel("有附件") }
                    if thread.starred { Image(systemName: "star.fill").font(.footnote).foregroundStyle(.yellow).accessibilityLabel("星标") }
                }
                Text(thread.plainSnippet).font(.subheadline).foregroundStyle(.secondary).lineLimit(showsMailbox ? 1 : 2)
                ThreadRowFooter(mailbox: showsMailbox ? thread.mailbox : nil, labels: labels.filter { thread.labels.contains($0.id) }, failed: ["bounced", "rejected", "failed"].contains(thread.delivery))
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityHint(thread.isUnread ? Text("未读") : answered ? Text("已回复") : Text(""))
    }

    private var rowDate: Date { folder == .snoozed ? thread.snoozeUntil ?? thread.date : thread.date }
    private var showsMailbox: Bool { if case .address = folder { false } else { true } }
}

/// 最左边：未读是蓝点，已经回复过的是灰色箭头；多选时是勾选圈
private struct ThreadRowMark: View {
    let unread: Bool
    let answered: Bool
    let picked: Bool?

    var body: some View {
        if let picked {
            Image(systemName: picked ? "checkmark.circle.fill" : "circle").font(.title2).foregroundStyle(picked ? AnyShapeStyle(.tint) : AnyShapeStyle(.tertiary))
        } else if unread {
            Circle().fill(.tint).frame(width: 10, height: 10)
        } else if answered {
            Image(systemName: "arrowshape.turn.up.left.fill").font(.system(size: 10)).foregroundStyle(.secondary)
        } else {
            Color.clear
        }
    }
}

private struct ThreadRowHeader: View {
    let title: String
    let count: Int
    let date: Date

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text(title).font(.headline).lineLimit(1)
            if count > 1 { Text(count, format: .number).font(.subheadline).foregroundStyle(.secondary) }
            Spacer(minLength: 4)
            Text(date, format: .listDate).font(.subheadline).foregroundStyle(.secondary).layoutPriority(1)
        }
    }
}

private struct ThreadRowFooter: View {
    let mailbox: String?
    let labels: [MailLabel]
    let failed: Bool

    var body: some View {
        HStack(spacing: 6) {
            if failed { Label("没有送达", systemImage: "exclamationmark.circle.fill").font(.caption).foregroundStyle(.red) }
            ForEach(labels.prefix(3)) { LabelChip(label: $0) }
            if let mailbox { Text(mailbox).font(.footnote).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle) }
        }
    }
}

struct LabelChip: View {
    let label: MailLabel

    var body: some View {
        Text(label.name)
            .font(.caption2.weight(.medium))
            .lineLimit(1)
            .padding(.horizontal, 7)
            .padding(.vertical, 2)
            .foregroundStyle(Color(hex: label.color))
            .background(Color(hex: label.color).opacity(0.15), in: .capsule)
    }
}

extension FormatStyle where Self == ListDateStyle {
    static var listDate: ListDateStyle { ListDateStyle() }
}

/// 列表里的时间：今天显示几点，昨天显示「昨天」，一周内显示周几，更早显示日期
struct ListDateStyle: FormatStyle {
    func format(_ date: Date) -> String {
        let calendar = Calendar.current
        if calendar.isDateInToday(date) { return date.formatted(.dateTime.hour().minute().locale(.app)) }
        if calendar.isDateInYesterday(date) { return String(localized: "昨天") }
        let days = calendar.dateComponents([.day], from: date, to: .now).day ?? 99
        if (0..<6).contains(days) { return date.formatted(.dateTime.weekday(.abbreviated).locale(.app)) }
        if calendar.isDate(date, equalTo: .now, toGranularity: .year) { return date.formatted(.dateTime.month().day().locale(.app)) }
        return date.formatted(.dateTime.year(.twoDigits).month(.defaultDigits).day().locale(.app))
    }
}
