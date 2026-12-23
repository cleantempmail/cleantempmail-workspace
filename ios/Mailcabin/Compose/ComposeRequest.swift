import Foundation
import MailcabinCore

/// 为什么打开写信页
struct ComposeRequest: Identifiable {
    enum Kind {
        case new(from: String?, to: [String], subject: String, body: String)
        case reply(MailMessage, ReplyMode)
        case draft(SavedDraft)
        /// 撤销发送后接着写
        case resume(OutgoingMail, draft: String)
    }

    let id = UUID()
    let kind: Kind

    static func new(from: String? = nil) -> ComposeRequest { .init(kind: .new(from: from, to: [], subject: "", body: "")) }
    static func reply(_ message: MailMessage, _ mode: ReplyMode) -> ComposeRequest { .init(kind: .reply(message, mode)) }
    static func draft(_ draft: SavedDraft) -> ComposeRequest { .init(kind: .draft(draft)) }
    static func resume(_ mail: OutgoingMail, draft: String) -> ComposeRequest { .init(kind: .resume(mail, draft: draft)) }

    /// mailto:a@b.c?subject=…&body=…
    static func mailto(_ url: URL) -> ComposeRequest {
        let parts = URLComponents(url: url, resolvingAgainstBaseURL: false)
        func value(_ name: String) -> String { parts?.queryItems?.first { $0.name.lowercased() == name }?.value ?? "" }
        let to = ((parts?.path ?? "") + "," + value("to")).split(separator: ",").compactMap { MailAddress(parsing: String($0)) }.filter(\.isValid).map(\.address)
        return .init(kind: .new(from: nil, to: to, subject: value("subject"), body: value("body")))
    }
}
