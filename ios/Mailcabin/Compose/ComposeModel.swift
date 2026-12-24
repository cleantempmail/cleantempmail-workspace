import Foundation
import MailcabinCore
import Observation
import UIKit

/// 正在写的一封邮件
@MainActor @Observable
final class ComposeModel {
    struct Upload: Identifiable {
        enum State: Equatable { case uploading, done, failed(String) }
        let id = UUID()
        var file: OutgoingAttachment
        var state: State
        var preview: UIImage?
    }

    var to: [MailAddress] = []
    var cc: [MailAddress] = []
    var bcc: [MailAddress] = []
    var subject = ""
    var localPart = "hello"
    var domain = ""
    var uploads: [Upload] = []
    private(set) var hasQuote = false
    /// 转发时原文就是要发的内容，直接显示；回复时先收起
    var showsQuote = false
    private(set) var replyingTo: MailMessage?
    private(set) var ready = false
    private(set) var sending = false
    private(set) var savedAt: Date?
    var error: String?

    let editor = EditorController()
    let draftID: String
    @ObservationIgnored let mail: MailModel
    @ObservationIgnored private let request: ComposeRequest
    @ObservationIgnored private var replyToID: String?
    @ObservationIgnored private var dirty = false
    @ObservationIgnored private var saveTask: Task<Void, Never>?
    @ObservationIgnored private var started = false
    /// 草稿曾经存到服务端（不管是这次存的还是打开的旧草稿）
    @ObservationIgnored private(set) var onServer = false

    init(request: ComposeRequest, mail: MailModel) {
        self.request = request
        self.mail = mail
        switch request.kind {
        case .draft(let draft): (draftID, onServer) = (draft.id, true)
        case .resume(_, let id): (draftID, onServer) = (id, true)
        default: draftID = UUID().uuidString.lowercased()
        }
    }

    private var app: AppModel { mail.app }
    var from: String { "\(localPart.trimmingCharacters(in: .whitespaces).lowercased())@\(domain)" }
    var title: String { subject.isEmpty ? String(localized: "写邮件") : subject }
    var recipients: [MailAddress] { to + cc + bcc }
    var uploading: Bool { uploads.contains { $0.state == .uploading } }
    var isEmpty: Bool { recipients.isEmpty && subject.trimmingCharacters(in: .whitespaces).isEmpty && editor.blank && uploads.isEmpty }
    var touched: Bool { dirty || savedAt != nil }

    // MARK: 打开

    func start() async {
        guard !started else { return }
        started = true
        editor.onChange = { [weak self] in self?.changed() }
        switch request.kind {
        case .new(let from, let to, let subject, let body):
            setSender(from ?? UserDefaults.standard.string(forKey: "lastFrom"))
            self.to = to.map { MailAddress(address: $0) }
            self.subject = subject
            await editor.setHTML((body.isEmpty ? "<p><br></p>" : HTML.paragraphs(body)) + signatureHTML())
        case .reply(let message, let mode):
            replyingTo = mode == .forward ? nil : message
            let first = ReplyBuilder.build(message, mode: mode, quoteBody: "")
            fill(first.mail)
            name([message.sender] + message.to + message.cc)
            replyToID = first.mail.replyToId
            hasQuote = true
            showsQuote = mode == .forward
            // 原文另外取：取不到也能回复，只是引用的是文字版
            let id = message.id
            let original = message.hasHTML ? try? await app.call { try await $0.body(message: id) } : nil
            let quoted = original?.html.flatMap { $0.count > 300_000 ? nil : $0 } ?? HTML.paragraphs(message.text.isEmpty ? message.snippet : message.text)
            await editor.setHTML("<p><br></p>" + signatureHTML() + ReplyBuilder.build(message, mode: mode, quoteBody: quoted).quote)
        case .draft(let draft): await restore(draft.mail)
        case .resume(let mail, _): await restore(mail)
        }
        if showsQuote { await editor.hideQuote(false) }
        ready = true
        dirty = false
    }

    private func restore(_ mail: OutgoingMail) async {
        fill(mail)
        replyToID = mail.replyToId
        hasQuote = mail.html.contains("cfm-quote")
        await editor.setHTML(mail.html.isEmpty ? HTML.paragraphs(mail.text) : mail.html)
    }

    private func fill(_ mail: OutgoingMail) {
        setSender(mail.from)
        to = mail.to.map { MailAddress(address: $0) }
        cc = mail.cc.map { MailAddress(address: $0) }
        bcc = mail.bcc.map { MailAddress(address: $0) }
        subject = mail.subject
        uploads = mail.attachments.map { Upload(file: $0, state: .done) }
    }

    /// 发送时只用地址；界面上能显示名字就显示名字
    private func name(_ known: [MailAddress]) {
        let names = Dictionary(known.map { ($0.id, $0) }, uniquingKeysWith: { a, b in a.name.isEmpty ? b : a })
        to = to.map { names[$0.id] ?? $0 }
        cc = cc.map { names[$0.id] ?? $0 }
    }

    /// 「a@b.c」用这个地址；「@b.c」只定域名
    func setSender(_ address: String?) {
        let usable = mail.sendingDomains.isEmpty ? [app.account?.domain].compactMap(\.self) : mail.sendingDomains
        let parts = (address ?? "").split(separator: "@", omittingEmptySubsequences: false).map(String.init)
        if parts.count == 2, usable.contains(parts[1]) || mail.domains.isEmpty {
            domain = parts[1]
            if !parts[0].isEmpty { localPart = parts[0] }
        } else {
            domain = app.account?.domain.flatMap { usable.contains($0) ? $0 : nil } ?? usable.first ?? ""
        }
    }

    var identity: (name: String, signature: String) { MailIdentity.resolve(from, in: mail.identities) }
    private func signatureHTML() -> String { identity.signature.isEmpty ? "" : "<p><br></p><div class=\"signature\">\(identity.signature)</div>" }

    /// 换了发件地址：签名跟着换
    func senderChanged() {
        guard ready else { return }
        changed()
        let signature = identity.signature
        Task { await editor.setSignature(signature) }
    }

    // MARK: 草稿

    func changed() {
        guard ready else { return }
        dirty = true
        saveTask?.cancel()
        saveTask = Task {
            try? await Task.sleep(for: .seconds(2))
            if !Task.isCancelled { await saveDraft() }
        }
    }

    private func compose() async -> OutgoingMail {
        let body = await editor.content()
        return OutgoingMail(
            from: from, fromName: identity.name, to: to.map(\.address), cc: cc.map(\.address), bcc: bcc.map(\.address), subject: subject, html: body.html, text: body.text, replyToId: replyToID,
            attachments: uploads.filter { $0.state == .done }.map(\.file)
        )
    }

    @discardableResult
    func saveDraft() async -> Bool {
        guard dirty, !isEmpty, !sending else { return true }
        dirty = false
        let (content, id) = (await compose(), draftID)
        do {
            try await app.call { try await $0.save(content, draft: id) }
            savedAt = .now
            onServer = true
            mail.draftsChanged()
            return true
        } catch {
            dirty = true
            return false
        }
    }

    /// 关闭时存草稿：附件还在上传的先等传完
    func saveAndClose() async -> Bool {
        saveTask?.cancel()
        while uploading { try? await Task.sleep(for: .milliseconds(200)) }
        dirty = true
        return await saveDraft()
    }

    func discard() {
        saveTask?.cancel()
        let id = draftID
        let files = uploads.compactMap(\.file.uploadId)
        let onServer = onServer
        Task {
            if onServer { try? await app.call { try await $0.deleteDraft(id) } }
            for file in files { try? await app.call { try await $0.deleteUpload(file) } }
            mail.draftsChanged()
        }
    }

    // MARK: 附件

    static let maxFile = 25 * 1024 * 1024

    func attach(_ data: Data, preview: UIImage? = nil, name: String, type: String) {
        guard data.count <= Self.maxFile else {
            error = String(localized: "「\(name)」超过 25 MB，不能作为附件发送。")
            return
        }
        let upload = Upload(file: OutgoingAttachment(filename: name, size: data.count, type: type), state: .uploading, preview: preview)
        uploads.append(upload)
        Task {
            do {
                let file = try await app.call { try await $0.upload(data, filename: name, type: type) }
                update(upload.id) { $0.file = file; $0.state = .done }
                changed()
            } catch {
                update(upload.id) { $0.state = .failed(SetupModel.explain(error)) }
            }
        }
    }

    private func update(_ id: UUID, _ change: (inout Upload) -> Void) {
        if let i = uploads.firstIndex(where: { $0.id == id }) { change(&uploads[i]) }
    }

    func remove(_ upload: Upload) {
        uploads.removeAll { $0.id == upload.id }
        changed()
        if let id = upload.file.uploadId { Task { try? await app.call { try await $0.deleteUpload(id) } } }
    }

    // MARK: AI 起草

    func draftWithAI(_ instruction: String) async {
        guard let message = replyingTo else { return }
        do {
            let id = message.id
            let draft = try await app.call { try await $0.draftReply(message: id, instruction: instruction) }
            await editor.prepend(HTML.paragraphs(draft))
        } catch { self.error = SetupModel.explain(error) }
    }

    // MARK: 发送

    /// 发送前的检查，返回需要用户改的地方
    func problem() -> String? {
        if recipients.isEmpty { return String(localized: "请填写收件人。") }
        if let bad = recipients.first(where: { !$0.isValid }) { return String(localized: "收件地址不对：\(bad.address)") }
        if !MailAddress(address: from).isValid { return String(localized: "发件地址不对。") }
        if uploads.contains(where: { if case .failed = $0.state { true } else { false } }) { return String(localized: "有附件没有上传成功，请移除或重新添加。") }
        return nil
    }

    /// 交给服务端。成功后由 reopen 负责「撤销」时重新打开
    func send(at date: Date? = nil, reopen: @escaping (ComposeRequest) -> Void) async -> Bool {
        sending = true
        error = nil
        defer { sending = false }
        saveTask?.cancel()
        while uploading { try? await Task.sleep(for: .milliseconds(200)) }
        let (content, id) = (await compose(), draftID)
        let undoSeconds = date == nil ? UserDefaults.standard.object(forKey: "undoSeconds") as? Int ?? 5 : 0
        do {
            // 先存草稿：撤销或发送失败时内容还在
            try await app.call { try await $0.save(content, draft: id) }
            UserDefaults.standard.set(from, forKey: "lastFrom")
            onServer = true
            let outbox = Outbox(mail: mail, content: content, draftID: id, reopen: reopen)
            // 刚授权 Resend，还在写域名记录（几秒）：不让用户等，写信页先关掉
            if app.resend.isConfiguring(domain) {
                mail.draftsChanged()
                outbox.whenConfigured(domain, at: date)
                return true
            }
            let result = try await app.call { try await $0.send(content, draft: id, at: date, hold: undoSeconds > 0 ? undoSeconds : nil) }
            mail.draftsChanged()
            if let date, let scheduled = result.scheduled { outbox.scheduled(scheduled, date) } else if let held = result.held { outbox.countdown(held, seconds: undoSeconds) } else { outbox.finished(result) }
            return true
        } catch {
            self.error = SetupModel.explain(error)
            return false
        }
    }
}

/// 写信页关掉之后的事：撤销倒计时、发送结果。应用被关掉时由服务端照样发出
@MainActor
struct Outbox {
    let mail: MailModel
    let content: OutgoingMail
    let draftID: String
    let reopen: (ComposeRequest) -> Void

    func countdown(_ held: String, seconds: Int) {
        let job = Task {
            try? await Task.sleep(for: .seconds(seconds))
            guard !Task.isCancelled else { return }
            do {
                let result = try await mail.app.call { try await $0.sendHeld(held) }
                finished(result)
            } catch { failed(error) }
        }
        mail.toasts.show(String(localized: "\(seconds) 秒后发送"), .progress, seconds: Double(seconds), button: String(localized: "撤销")) {
            job.cancel()
            cancel(held)
        }
    }

    func whenConfigured(_ domain: String, at date: Date?) {
        let app = mail.app
        let job = Task {
            do {
                try await app.resend.configured(domain)
                guard !Task.isCancelled else { return }
                let result = try await app.call { [content, draftID] in try await $0.send(content, draft: draftID, at: date) }
                if let date, let id = result.scheduled { scheduled(id, date) } else { finished(result) }
            } catch { if !Task.isCancelled { failed(error) } }
        }
        mail.toasts.show(String(localized: "正在连接 Resend，配好后自动发出这封邮件"), .progress, seconds: 60, button: String(localized: "撤销")) {
            job.cancel()
            reopen(.resume(content, draft: draftID))
        }
    }

    func scheduled(_ id: String, _ date: Date) {
        mail.toasts.show(String(localized: "已安排在 \(date.formatted(.relativeDay)) 发送"), .success, seconds: 6, button: String(localized: "撤销")) { cancel(id) }
    }

    private func cancel(_ id: String) {
        Task {
            do {
                try await mail.app.call { try await $0.cancelScheduled(id) }
                mail.draftsChanged()
                reopen(.resume(content, draft: draftID))
            } catch { mail.toasts.show(String(localized: "已经发出，来不及撤销了"), .error) }
        }
    }

    func finished(_ result: MailboxClient.SendResult) {
        if result.waiting == true {
            mail.toasts.show(String(localized: "Resend 正在验证你的域名，通过后自动发出。在「定时发送」里可以看到。"), .info, seconds: 8)
            return mail.draftsChanged()
        }
        mail.toasts.show(result.warning ?? result.via ?? String(localized: "已发送"), result.warning == nil ? .success : .info)
        mail.draftsChanged()
        Task { await mail.list.reload() }
    }

    private func failed(_ error: any Error) {
        mail.toasts.show(String(localized: "没有发出去：\(SetupModel.explain(error))"), .error, seconds: 12, button: String(localized: "重新编辑")) { reopen(.resume(content, draft: draftID)) }
        mail.draftsChanged()
    }
}
