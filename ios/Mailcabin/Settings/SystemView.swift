import MailcabinCore
import SwiftUI

struct SystemView: View {
    @Environment(AppModel.self) private var app
    @State private var status = Loader<SystemStatus>()
    @State private var alerts: [SystemAlert] = []
    @State private var error: (any Error)?

    var body: some View {
        List {
            if let s = status.value {
                if !alerts.isEmpty {
                    Section {
                        ForEach(alerts) { alert in
                            Label { Text(ServerText.shown(alert.text)) } icon: {
                                Image(systemName: alert.level == "info" ? "info.circle.fill" : "exclamationmark.triangle.fill").foregroundStyle(alert.level == "info" ? .blue : alert.level == "error" ? .red : .orange)
                            }
                        }
                    }
                }
                Section {
                    LabeledContent("邮箱服务版本", value: s.version.version)
                    if let latest = s.version.latest, s.version.updateAvailable { LabeledContent("最新版本", value: latest) }
                    if s.pending > 0 { LabeledContent("正在处理", value: String(localized: "\(s.pending) 封")) }
                } footer: {
                    if s.version.updateAvailable, app.account?.deployment.isManaged != true { Text("这个邮箱不是应用开通的，请按网页版「系统状态」里的说明更新。") }
                }
                // 应用开通的邮箱不保存 Cloudflare 授权，查不到用量，就不显示这一节
                if app.account?.deployment.isManaged != true || s.usage?.error == nil { UsageSection(status: s) }
                Section {
                    if s.events.isEmpty { Text("没有").foregroundStyle(.secondary) }
                    ForEach(s.events) { EventRow(event: $0) }
                    if !s.events.isEmpty { Button("清空记录", role: .destructive) { Task { await clear() } } }
                } header: {
                    Text("最近的问题")
                } footer: {
                    Text("邮件不会因此丢失：收信出错的邮件，原文也已经保存。")
                }
            }
        }
        .placeholder(for: status) { await load() }
        .navigationTitle("系统状态")
        .navigationBarTitleDisplayMode(.inline)
        .errorAlert($error)
        .refreshable { await load(fresh: true) }
        .task { await load() }
    }

    private func load(fresh: Bool = false) async {
        await status.load { try await app.call { try await $0.systemStatus(fresh: fresh) } }
        alerts = (try? await app.call { try await $0.systemAlerts() }) ?? alerts
    }

    private func clear() async {
        do { try await app.call { try await $0.clearEvents() } } catch { self.error = error }
        await load()
    }
}

private struct UsageSection: View {
    let status: SystemStatus

    var body: some View {
        Section {
            if let usage = status.usage, usage.error == nil {
                gauge("读取数据库", usage.d1RowsRead ?? 0, status.limits.d1RowsRead)
                gauge("写入数据库", usage.d1RowsWritten ?? 0, status.limits.d1RowsWritten)
                gauge("请求次数", usage.workersRequests ?? 0, status.limits.workersRequests)
            } else {
                Text(ServerText.shown(status.usage?.error ?? "")).font(.subheadline).foregroundStyle(.secondary)
            }
        } header: {
            Text("今天的用量")
        } footer: {
            Text("整个 Cloudflare 账户对照免费额度。付费账户不受这个限制。")
        }
    }

    private func gauge(_ title: LocalizedStringKey, _ used: Int, _ limit: Int) -> some View {
        let share = limit > 0 ? Double(used) / Double(limit) : 0
        return VStack(alignment: .leading, spacing: 6) {
            LabeledContent(title) { Text(share, format: .percent.precision(.fractionLength(share < 0.1 ? 1 : 0))) }
            ProgressView(value: min(1, share)).tint(share > 0.8 ? .orange : .accentColor)
            Text("\(used.formatted(.number.locale(.app))) / \(limit.formatted(.number.locale(.app)))").font(.footnote).foregroundStyle(.secondary)
        }
        .accessibilityElement(children: .combine)
    }
}

private struct EventRow: View {
    let event: SystemStatus.Event

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(alignment: .firstTextBaseline) {
                Text(title).font(.subheadline.weight(.medium))
                Spacer()
                Text(Date(timeIntervalSince1970: event.created_at), format: .listDate).font(.footnote).foregroundStyle(.secondary)
            }
            let d = event.detail
            let who = [d?.from, d?.to].compactMap(\.self).joined(separator: " → ")
            ForEach([d?.subject, who, d?.error].compactMap(\.self).filter { !$0.isEmpty }, id: \.self) { Text(ServerText.shown($0)).font(.footnote).foregroundStyle(.secondary).lineLimit(3).textSelection(.enabled) }
        }
    }

    private var title: LocalizedStringKey {
        switch event.kind {
        case "inbound_error": "收信出错"
        case "inbound_timeout": "邮件太大，没有解析完"
        case "scheduled_failed": "定时邮件没有发出"
        case "cron_error": "定时任务出错"
        case "api_error": "程序出错"
        default: LocalizedStringKey(event.kind)
        }
    }
}
