import MailcabinCore
import QuickLook
import SwiftUI

struct AttachmentGrid: View {
    let message: MailMessage
    @Environment(AppModel.self) private var app
    @State private var preview: URL?
    @State private var loading: Int?
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("\(message.files.count) 个附件").font(.footnote).foregroundStyle(.secondary)
            ForEach(message.files) { file in
                Button { Task { await open(file) } } label: { AttachmentRow(name: file.filename, type: file.mimeType, size: file.size, busy: loading == file.index) }
                    .buttonStyle(.plain)
                    .disabled(file.missing == true || loading != nil)
            }
            ErrorText(message: error)
        }
        .quickLookPreview($preview)
    }

    private func open(_ file: MailAttachment) async {
        loading = file.index
        error = nil
        defer { loading = nil }
        do {
            let data = try await app.call { try await $0.attachment(message: message.id, index: file.index) }
            preview = try TemporaryFiles.write(data, name: file.filename)
        } catch { self.error = SetupModel.explain(error) }
    }
}

struct AttachmentRow: View {
    let name: String
    let type: String
    let size: Int
    var busy = false

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: Self.icon(type, name)).font(.title3).foregroundStyle(.tint).frame(width: 28)
            VStack(alignment: .leading, spacing: 2) {
                Text(name).font(.subheadline.weight(.medium)).lineLimit(1).truncationMode(.middle)
                Text(Int64(size), format: .byteCount(style: .file)).font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            if busy { ProgressView() }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(.fill.quaternary, in: .rect(cornerRadius: 12))
        .contentShape(.rect)
    }

    static func icon(_ type: String, _ name: String) -> String {
        let ext = name.split(separator: ".").last?.lowercased() ?? ""
        if type.hasPrefix("image/") { return "photo" }
        if type.hasPrefix("video/") { return "film" }
        if type.hasPrefix("audio/") { return "waveform" }
        switch ext {
        case "pdf": return "doc.richtext"
        case "zip", "rar", "7z", "gz", "tar": return "doc.zipper"
        case "xls", "xlsx", "csv", "numbers": return "tablecells"
        case "doc", "docx", "pages", "txt", "md": return "doc.text"
        case "ppt", "pptx", "key": return "rectangle.on.rectangle"
        case "ics": return "calendar"
        default: return "doc"
        }
    }
}
