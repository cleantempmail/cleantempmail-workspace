import MailcabinCore
import PhotosUI
import SwiftUI
import UniformTypeIdentifiers
import VisionKit

struct ComposeView: View {
    let request: ComposeRequest
    let mail: MailModel
    let reopen: (ComposeRequest) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var model: ComposeModel?

    var body: some View {
        NavigationStack {
            if let model { ComposeForm(model: model, mail: mail, reopen: reopen, dismiss: { dismiss() }) } else { ProgressView() }
        }
        .task {
            guard model == nil else { return }
            let model = ComposeModel(request: request, mail: mail)
            self.model = model
            await model.start()
        }
    }
}

private struct ComposeForm: View {
    @Bindable var model: ComposeModel
    let mail: MailModel
    let reopen: (ComposeRequest) -> Void
    let dismiss: () -> Void
    @Environment(AppModel.self) private var app
    @State private var confirmingClose = false
    @State private var confirmingNoSubject = false
    @State private var scheduling = false
    @State private var connecting = false
    @State private var showsMore = false

    var body: some View {
        VStack(spacing: 0) {
            ComposeHeader(model: model, mail: mail, showsMore: $showsMore)
            if !model.uploads.isEmpty { UploadStrip(uploads: model.uploads, remove: model.remove) }
            if let error = model.error { ErrorText(message: error).padding(12) }
            EditorView(controller: model.editor, app: app, placeholder: String(localized: "写点什么…"))
                .overlay { if !model.ready { ProgressView() } }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            ComposeBar(model: model, mail: mail) { if check() { scheduling = true } }
        }
        .navigationTitle(model.title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("取消") { close() }
                    .confirmationDialog("这封邮件还没发送", isPresented: $confirmingClose, titleVisibility: .visible) {
                        Button("存为草稿") { Task { await save() } }
                        Button("舍弃", role: .destructive) {
                            model.discard()
                            dismiss()
                        }
                    }
            }
            ToolbarItem(placement: .confirmationAction) {
                if model.sending {
                    ProgressView()
                } else {
                    Menu("发送", systemImage: "arrow.up") {
                        Button("发送", systemImage: "paperplane") { trySend() }
                        Button("定时发送…", systemImage: "calendar.badge.clock") { if check() { scheduling = true } }
                    } primaryAction: {
                        trySend()
                    }
                    .disabled(!model.ready)
                }
            }
        }
        .interactiveDismissDisabled(!model.isEmpty)
        .alert("没有主题，仍要发送吗？", isPresented: $confirmingNoSubject) {
            Button("取消", role: .cancel) {}
            Button("仍然发送") { Task { await send() } }
        }
        .sheet(isPresented: $scheduling) { TimePickerSheet(title: "定时发送", kind: .send, confirm: "安排发送") { date in Task { await send(at: date) } } }
        // 免费账户第一次发信：授权完写信页就关掉，配好后自动把这封信发出去
        .sheet(isPresented: $connecting) {
            ConnectResendView(domain: model.domain, sending: true) { Task { await send() } }.presentationDetents([.medium, .large])
        }
        .onChange(of: model.subject) { model.changed() }
        .onChange(of: model.localPart) { model.senderChanged() }
        .onChange(of: model.domain) { model.senderChanged() }
        .onChange(of: model.ready) { _, ready in
            guard ready else { return }
            showsMore = !model.cc.isEmpty || !model.bcc.isEmpty
            if model.replyingTo != nil { Task { await model.editor.focus() } }
        }
        .onChange(of: model.showsQuote) { _, shown in Task { await model.editor.hideQuote(!shown) } }
    }

    private func close() {
        if model.isEmpty || !model.touched && model.replyingTo != nil && model.editor.blank { model.touched ? model.discard() : (); dismiss() } else { confirmingClose = true }
    }

    private func save() async {
        if await model.saveAndClose() {
            mail.toasts.show(String(localized: "已存为草稿"), .success)
            dismiss()
        } else {
            model.error = String(localized: "草稿没有存上，请检查网络后再试。")
        }
    }

    private func check() -> Bool {
        model.error = model.problem()
        guard model.error == nil else { return false }
        if app.account?.canSendToAnyone != true, !app.resend.isConfiguring(model.domain) {
            connecting = true
            return false
        }
        return true
    }

    private func trySend() {
        guard check() else { return }
        if model.subject.trimmingCharacters(in: .whitespaces).isEmpty { confirmingNoSubject = true } else { Task { await send() } }
    }

    private func send(at date: Date? = nil) async { if await model.send(at: date, reopen: reopen) { dismiss() } }
}

private struct ComposeHeader: View {
    @Bindable var model: ComposeModel
    let mail: MailModel
    @Binding var showsMore: Bool

    var body: some View {
        VStack(spacing: 0) {
            RecipientField(title: "收件人：", people: $model.to, autofocus: model.replyingTo == nil, changed: model.changed)
            ComposeDivider()
            if showsMore {
                RecipientField(title: "抄送：", people: $model.cc, changed: model.changed)
                ComposeDivider()
                RecipientField(title: "密送：", people: $model.bcc, changed: model.changed)
                ComposeDivider()
                SenderRow(model: model, mail: mail)
            } else {
                // 和系统「邮件」一样收成一行，点开再分别填
                Button { withAnimation(.snappy) { showsMore = true } } label: {
                    HStack(spacing: 0) {
                        Text("抄送/密送，发件人：").foregroundStyle(.secondary)
                        Text(model.from).foregroundStyle(Color.primary).lineLimit(1).truncationMode(.middle)
                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, 20)
                    .padding(.vertical, 12)
                    .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .accessibilityHint("展开抄送、密送和发件地址")
            }
            ComposeDivider()
            HStack(spacing: 4) {
                Text("主题：").foregroundStyle(.secondary)
                TextField("", text: $model.subject).fontWeight(.medium).accessibilityLabel("主题")
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 12)
            ComposeDivider()
        }
    }
}

private struct ComposeDivider: View {
    var body: some View { Divider().padding(.leading, 20) }
}

/// 发件地址：@ 前面可以随便改，也可以直接选用过的
private struct SenderRow: View {
    @Bindable var model: ComposeModel
    let mail: MailModel

    var body: some View {
        let domains = mail.sendingDomains
        HStack(spacing: 4) {
            Text("发件人：").foregroundStyle(.secondary)
            HStack(spacing: 1) {
                TextField("名字", text: $model.localPart)
                    .fixedSize()
                    .keyboardType(.emailAddress)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                Text(verbatim: "@\(model.domain)").foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
            }
            Spacer(minLength: 0)
            Menu("选择发件地址", systemImage: "chevron.up.chevron.down") {
                Section("用过的地址") {
                    ForEach(mail.knownAddresses.prefix(12), id: \.self) { address in Button(address) { model.setSender(address) } }
                }
                if domains.count > 1 {
                    Menu("换一个域名") { ForEach(domains, id: \.self) { name in Button("@\(name)") { model.domain = name } } }
                }
            }
            .labelStyle(.iconOnly)
            .font(.subheadline)
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 12)
    }
}

private struct UploadStrip: View {
    let uploads: [ComposeModel.Upload]
    let remove: (ComposeModel.Upload) -> Void

    var body: some View {
        ScrollView(.horizontal) {
            HStack(spacing: 8) { ForEach(uploads) { upload in UploadChip(upload: upload) { remove(upload) } } }.padding(.horizontal, 20)
        }
        .scrollIndicators(.hidden)
        .padding(.vertical, 10)
        ComposeDivider()
    }
}

private struct UploadChip: View {
    let upload: ComposeModel.Upload
    let remove: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            switch upload.state {
            case .uploading: ProgressView().controlSize(.small)
            case .done where upload.preview != nil: Image(uiImage: upload.preview!).resizable().scaledToFill().frame(width: 32, height: 32).clipShape(.rect(cornerRadius: 6))
            case .done: Image(systemName: AttachmentRow.icon(upload.file.type, upload.file.filename)).foregroundStyle(.tint)
            case .failed: Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.red)
            }
            VStack(alignment: .leading, spacing: 0) {
                Text(upload.file.filename).font(.caption.weight(.medium)).lineLimit(1).truncationMode(.middle).frame(maxWidth: 150, alignment: .leading)
                if case .failed(let why) = upload.state { Text(why).font(.caption2).foregroundStyle(.red).lineLimit(1) } else {
                    Text(Int64(upload.file.size), format: .byteCount(style: .file)).font(.caption2).foregroundStyle(.secondary)
                }
            }
            Button("移除附件", systemImage: "xmark.circle.fill", action: remove).labelStyle(.iconOnly).foregroundStyle(.secondary)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(.fill.quaternary, in: .rect(cornerRadius: 10))
    }
}

/// 底部：附件、模板、AI、引用；编辑正文时上面多一行格式按钮
private struct ComposeBar: View {
    @Bindable var model: ComposeModel
    let mail: MailModel
    let schedule: () -> Void
    @State private var photos: [PhotosPickerItem] = []
    @State private var pickingPhotos = false
    @State private var pickingFiles = false
    @State private var askingAI = false
    @State private var instruction = ""
    @State private var drafting = false
    @State private var gate = AIGate()
    @State private var capturing: CameraCapture.Kind?
    @State private var templates: [MailTemplate] = []
    @AppStorage("showsFormatBar") private var formatting = false

    var body: some View {
        VStack(spacing: 0) {
            if formatting, model.editor.focused { FormatBar(editor: model.editor) }
            HStack(spacing: 22) {
                Menu("添加附件", systemImage: "paperclip") {
                    if UIImagePickerController.isSourceTypeAvailable(.camera) { Button("拍照", systemImage: "camera") { capturing = .photo } }
                    if VNDocumentCameraViewController.isSupported { Button("扫描文件", systemImage: "doc.viewfinder") { capturing = .document } }
                    Button("照片和视频", systemImage: "photo") { pickingPhotos = true }
                    Button("文件", systemImage: "folder") { pickingFiles = true }
                }
                Menu("模板", systemImage: "doc.on.doc") {
                    if templates.isEmpty { Text("还没有模板，可以在设置里新建") }
                    ForEach(templates) { template in Button(template.name) { Task { await insert(template) } } }
                }
                Button("定时发送", systemImage: "calendar.badge.clock", action: schedule).disabled(!model.ready)
                if model.editor.focused {
                    Button("文字格式", systemImage: "textformat") { withAnimation(.snappy) { formatting.toggle() } }
                        .foregroundStyle(formatting ? AnyShapeStyle(.tint) : AnyShapeStyle(.primary))
                }
                if model.replyingTo != nil, mail.hasAI {
                    if drafting { ProgressView() } else { Button("AI 起草回复", systemImage: "sparkles") { gate.run { askingAI = true } } }
                }
                Spacer()
                if let savedAt = model.savedAt { Text("草稿已存 \(savedAt, format: .dateTime.hour().minute())").font(.caption).foregroundStyle(.secondary) }
                if model.hasQuote {
                    Button(model.showsQuote ? "收起引用的内容" : "显示引用的内容", systemImage: model.showsQuote ? "text.bubble.fill" : "text.bubble") { model.showsQuote.toggle() }
                }
            }
            .labelStyle(.iconOnly)
            .font(.system(size: 19, weight: .regular))
            .foregroundStyle(Color.primary)
            .buttonStyle(.plain)
            .padding(.horizontal, 20)
            .frame(height: 48)
            .floating()
            .padding(.horizontal, 16)
            .padding(.bottom, 8)
        }
        .photosPicker(isPresented: $pickingPhotos, selection: $photos, maxSelectionCount: 20, matching: .any(of: [.images, .videos]), preferredItemEncoding: .compatible)
        .onChange(of: photos) { _, items in
            guard !items.isEmpty else { return }
            photos = []
            Task { for (i, item) in items.enumerated() { await add(item, number: i + 1) } }
        }
        .fileImporter(isPresented: $pickingFiles, allowedContentTypes: [.item], allowsMultipleSelection: true) { result in
            guard case .success(let urls) = result else { return }
            for url in urls { add(url) }
        }
        .fullScreenCover(item: $capturing) { kind in
            CameraCapture(kind: kind) { data, preview, name, type in model.attach(data, preview: preview, name: name, type: type) }.ignoresSafeArea()
        }
        .aiConsent(gate)
        .alert("AI 起草回复", isPresented: $askingAI) {
            TextField("想表达什么？可以不填", text: $instruction)
            Button("取消", role: .cancel) {}
            Button("起草") {
                Task {
                    drafting = true
                    await model.draftWithAI(instruction)
                    drafting = false
                    instruction = ""
                }
            }
        } message: {
            Text("由你 Cloudflare 账户里的 AI 根据来信写一份草稿，发送前请检查。")
        }
        .task { templates = (try? await mail.app.call { try await $0.templates() }) ?? [] }
    }

    private func insert(_ template: MailTemplate) async {
        if model.subject.isEmpty, let subject = template.subject { model.subject = subject }
        await model.editor.prepend(template.html ?? "")
    }

    private func add(_ item: PhotosPickerItem, number: Int) async {
        let type = item.supportedContentTypes.first { $0.conforms(to: .jpeg) || $0.conforms(to: .png) || $0.conforms(to: .movie) } ?? item.supportedContentTypes.first ?? .jpeg
        guard let data = try? await item.loadTransferable(type: Data.self) else {
            model.error = String(localized: "有照片没能读取。如果它在 iCloud 里，请等下载完再试。")
            return
        }
        let stamp = CameraCapture.stamp
        let preview = type.conforms(to: .image) ? await UIImage(data: data)?.byPreparingThumbnail(ofSize: CGSize(width: 120, height: 120)) : nil
        model.attach(data, preview: preview, name: "\(type.conforms(to: .movie) ? "VID" : "IMG")-\(stamp)-\(number).\(type.preferredFilenameExtension ?? "jpg")", type: type.preferredMIMEType ?? "application/octet-stream")
    }

    private func add(_ url: URL) {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        guard let data = try? Data(contentsOf: url) else {
            model.error = String(localized: "没能读取「\(url.lastPathComponent)」。")
            return
        }
        model.attach(data, name: url.lastPathComponent, type: UTType(filenameExtension: url.pathExtension)?.preferredMIMEType ?? "application/octet-stream")
    }
}
