import MailcabinCore
import SwiftUI

struct SpamSettings: View {
    let mail: MailModel
    @Environment(AppModel.self) private var app
    @State private var settings = Loader<MailboxSettings>()
    @State private var score = ""
    @State private var trusting = false
    @State private var newTrusted = ""
    @State private var gate = AIGate()
    @State private var error: (any Error)?

    var body: some View {
        Form {
            if let current = settings.value {
                Section {
                    Text("冒充别人的（身份验证失败）、屏蔽名单里的，会自动进垃圾邮件。").font(.subheadline).foregroundStyle(.secondary)
                    NavigationLink("屏蔽名单") { BlockList(mail: mail) }
                }
                if mail.hasAI {
                    Section {
                        Toggle("用 AI 判断陌生来信", isOn: Binding(get: { current.aiSpam == true }, set: { on in if on { gate.run { await change(.aiSpam(true)) } } else { Task { await change(.aiSpam(false)) } } }))
                    } footer: {
                        Text("没有来往过的人来信时，由你 Cloudflare 账户里的 AI 判断是不是垃圾或诈骗邮件。")
                    }
                }
                Section {
                    LabeledContent("垃圾评分达到") {
                        TextField("不启用", text: $score).keyboardType(.numberPad).multilineTextAlignment(.trailing).frame(maxWidth: 90)
                    }
                    if score != (current.spamScore ?? "") { Button("保存") { Task { await change(.spamScore(score.isEmpty ? nil : score)) } } }
                } footer: {
                    Text("Cloudflare 收信时会给每封邮件打分，达到这个分数就进垃圾邮件。不确定就留空。")
                }
                Section {
                    ForEach(current.trustedSenders, id: \.self) { Text($0) }
                        .onDelete { offsets in
                            let list = offsets.map { current.trustedSenders[$0] }
                            Task { for sender in list { await change(.untrust(sender)) } }
                        }
                    Button("添加", systemImage: "plus") { trusting = true }
                } header: {
                    Text("信任的发件人")
                } footer: {
                    Text("他们邮件里的图片总是直接显示。可以填地址，也可以填整个域名。")
                }
            }
        }
        .placeholder(for: settings, retry: load)
        .navigationTitle("防垃圾")
        .navigationBarTitleDisplayMode(.inline)
        .errorAlert($error)
        .aiConsent(gate)
        .alert("信任的发件人", isPresented: $trusting) {
            TextField("地址或域名", text: $newTrusted).keyboardType(.emailAddress).textInputAutocapitalization(.never).autocorrectionDisabled()
            Button("取消", role: .cancel) { newTrusted = "" }
            Button("添加") {
                let sender = newTrusted.trimmingCharacters(in: .whitespaces)
                newTrusted = ""
                Task { await change(.trust(sender)) }
            }
        }
        .task { await load() }
    }

    private func load() async {
        await settings.load { try await app.call { try await $0.settings() } }
        score = settings.value?.spamScore ?? ""
    }

    private func change(_ setting: SettingChange) async {
        do { try await app.call { try await $0.change(setting) } } catch { self.error = error }
        await load()
    }
}

/// 发出的邮件送到没有，以及 Cloudflare 不再投递的收件人
struct DeliveryView: View {
    @Environment(AppModel.self) private var app
    @State private var suppressions = Loader<[Suppression]>()
    @State private var refreshing = false
    @State private var result: String?
    @State private var error: (any Error)?

    var body: some View {
        List {
            Section {
                Button { Task { await refresh() } } label: { HStack { Text("更新投递状态"); Spacer(); if refreshing { ProgressView() } } }.disabled(refreshing)
            } footer: {
                Text(result ?? String(localized: "已发送的邮件上会显示「已送达」或「没有送达」，每 15 分钟自动更新一次。"))
            }
            Section {
                if let list = suppressions.value {
                    if list.isEmpty { Text("没有").foregroundStyle(.secondary) }
                    ForEach(list) { item in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(item.address)
                            if !item.reason.isEmpty { Text(item.reason).font(.footnote).foregroundStyle(.secondary) }
                        }
                        .swipeActions { Button("恢复") { Task { await restore(item) } }.tint(.blue) }
                    }
                } else if let failure = suppressions.failure {
                    Text(SetupModel.explain(failure)).font(.subheadline).foregroundStyle(.secondary)
                } else {
                    ProgressView().frame(maxWidth: .infinity)
                }
            } header: {
                Text("不再投递的收件人")
            } footer: {
                Text("退信或投诉过的地址会被 Cloudflare 拦下。确认对方地址恢复正常后，左滑恢复。")
            }
        }
        .navigationTitle("投递")
        .navigationBarTitleDisplayMode(.inline)
        .errorAlert($error)
        .refreshable { await load() }
        .task { await load() }
    }

    private func load() async { await suppressions.load { try await app.manage { try await $0.suppressions() } } }

    private func refresh() async {
        refreshing = true
        defer { refreshing = false }
        do {
            let reply = try await app.manage { try await $0.refreshDelivery() }
            result = reply.needsScope == true ? String(localized: "这个邮箱的 Cloudflare 授权不能查看投递结果。") : String(localized: "更新了 \(reply.updated) 封。")
        } catch { self.error = error }
    }

    private func restore(_ item: Suppression) async {
        do { try await app.manage { try await $0.deleteSuppression(item.id) } } catch { self.error = error }
        await load()
    }
}
