import MailcabinCore
import SwiftUI

/// 占了多少空间；把全部邮件导出成一个文件
struct StorageView: View {
    @Environment(AppModel.self) private var app
    @State private var usage = Loader<StorageUsage>()
    @State private var exporting: Task<Void, Never>?
    @State private var progress: Double?
    @State private var file: URL?
    @State private var error: (any Error)?

    var body: some View {
        List {
            if let usage = usage.value {
                Section {
                    LabeledContent("邮件", value: String(localized: "\(usage.domains.reduce(0) { $0 + $1.n }) 封"))
                    LabeledContent("大小") { Text(usage.domains.reduce(0) { $0 + $1.bytes }, format: .byteCount(style: .file)) }
                    if let lite = usage.lite {
                        LabeledContent("数据库里") { Text(lite.d1Bytes, format: .byteCount(style: .file)) }
                        LabeledContent("大附件") { Text(lite.kvBytes, format: .byteCount(style: .file)) }
                    }
                } footer: {
                    Text(usage.mode == "lite" ? "存在你的 Cloudflare 账户里，用的是不需要绑卡的存储。" : "存在你的 Cloudflare 账户里。")
                }
                if usage.domains.count > 1 {
                    Section("按域名") {
                        ForEach(usage.domains) { d in
                            LabeledContent {
                                Text(d.bytes, format: .byteCount(style: .file))
                            } label: {
                                Text(d.domain)
                                Text("\(d.n) 封")
                            }
                        }
                    }
                }
                Section {
                    if let file {
                        ShareLink(item: file) { Label("保存或分享文件", systemImage: "square.and.arrow.up") }
                    } else if let progress {
                        HStack {
                            ProgressView(value: progress)
                            Button("取消") { exporting?.cancel() }.buttonStyle(.borderless)
                        }
                    } else {
                        Button("导出全部邮件") { export() }
                    }
                } footer: {
                    Text(file == nil ? "生成一个 mbox 文件，苹果「邮件」、Thunderbird、Gmail 都能导入。" : "文件只在手机里，退出这一页就删除。")
                }
            }
        }
        .placeholder(for: usage, retry: load)
        .navigationTitle("存储和导出")
        .navigationBarTitleDisplayMode(.inline)
        .errorAlert($error)
        .refreshable { await load() }
        .task { if usage.value == nil { await load() } }
        .onDisappear {
            exporting?.cancel()
            if let file { try? FileManager.default.removeItem(at: file) }
        }
    }

    private func load() async { await usage.load { try await app.call { try await $0.storage() } } }

    private func export() {
        exporting = Task {
            progress = 0
            defer { progress = nil }
            let target = URL.temporaryDirectory.appending(path: "Mailcabin \(Date().formatted(.iso8601.year().month().day())).mbox")
            do {
                let summary = try await app.call { try await $0.exportSummary() }
                try Data().write(to: target, options: .completeFileProtection)
                let handle = try FileHandle(forWritingTo: target)
                defer { try? handle.close() }
                // 每份 300 封，边下载边写进文件，邮件多也不会占满内存
                for page in 0..<max(1, summary.pages) {
                    try Task.checkCancellation()
                    try handle.write(contentsOf: await app.call { try await $0.exportPage(page) })
                    progress = Double(page + 1) / Double(max(1, summary.pages))
                }
                file = target
            } catch {
                try? FileManager.default.removeItem(at: target)
                if !(error is CancellationError) { self.error = error }
            }
        }
    }
}
