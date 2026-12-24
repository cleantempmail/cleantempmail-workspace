import Foundation

/// 收到的和自己发出的分开看：收件箱等文件夹只看收到的，「已发送」只看自己发的。
/// 服务端把往来的邮件合成一个会话，这里按需要的一边拆开
public enum MailSide: String, Codable, Sendable {
    case received, sent
    public var other: MailSide { self == .received ? .sent : .received }
}

extension MailFolder { public var side: MailSide { self == .sent ? .sent : .received } }
extension MailMessage { public var side: MailSide { isSent ? .sent : .received } }

extension ThreadDetail {
    /// 这一边的邮件。只有另一边的（例如「全部邮件」里自己发出、还没人回的）就显示那一边
    public func messages(for side: MailSide) -> [MailMessage] {
        let mine = messages.filter { $0.side == side }
        return mine.isEmpty ? messages : mine
    }

    /// 另一边对这封邮件的回复：收到的邮件下面标「已回复」，发出的邮件下面标「对方已回复」。
    /// 先按邮件头里的「回复了哪一封」对应；没有这个信息时，算在它之前最近的一封上
    public func answers(to message: MailMessage) -> [MailMessage] {
        messages.filter { $0.side == message.side.other && answered(by: $0)?.id == message.id }
    }

    /// 我先写信、对方才回的：收到的邮件上面标出自己先发的那几封
    public var opening: [MailMessage] {
        guard let first = messages.first(where: { !$0.isSent }) else { return [] }
        return messages.filter { $0.isSent && $0.date < first.date && answered(by: $0) == nil }
    }

    /// 收件人常常只有地址：对方在这个会话里来过信的话，用来信上的名字
    public func named(_ person: MailAddress) -> MailAddress {
        guard person.name.isEmpty, let known = messages.last(where: { !$0.isSent && $0.sender.id == person.id && !$0.sender.name.isEmpty }) else { return person }
        return known.sender
    }

    private func answered(by reply: MailMessage) -> MailMessage? {
        let candidates = messages.filter { $0.side == reply.side.other }
        if let target = reply.inReplyTo, let exact = candidates.first(where: { $0.messageID == target }) { return exact }
        return candidates.last { $0.date <= reply.date }
    }
}

/// 列表里一行要显示的内容，两边各一份。服务端的列表只给整个会话的最新一封：
/// 自己回复以后，收件箱那一行会变成自己写的话，所以有来有往的会话要另外算
public struct ThreadSides: Codable, Sendable, Equatable {
    public struct Summary: Codable, Sendable, Equatable {
        public var id: String
        public var snippet: String
        public var date: Date
        public var count: Int
        public var sender: MailAddress
        public var recipients: [MailAddress]
        public var hasAttachment: Bool
        public var verified: Bool
        public var delivery: String?
    }

    /// 和列表里的会话对得上才能用：有新邮件或删了邮件就要重新算
    public var version: String
    public var received: Summary?
    public var sent: Summary?

    public init(_ detail: ThreadDetail, version: String) {
        self.version = version
        func summary(_ side: MailSide) -> Summary? {
            let list = detail.messages.filter { $0.side == side }
            return list.last.map {
                Summary(id: $0.id, snippet: $0.snippet, date: $0.date, count: list.count, sender: $0.sender, recipients: $0.to.map(detail.named), hasAttachment: list.contains { !$0.files.isEmpty },
                        verified: side == .received && $0.verification?.dmarc == "pass", delivery: $0.deliveryStatus)
            }
        }
        (received, sent) = (summary(.received), summary(.sent))
    }
}

extension MailThread {
    /// 有来有往：两边都有邮件
    public var isMixed: Bool { people.contains { $0.me == true } && people.contains { $0.me != true } }
    public var version: String { "\(lastMessageID)-\(count)" }

    /// 只显示一边时这一行的样子。还没算好时先不显示摘要，免得一闪而过显示成另一边的内容
    public func showing(_ side: MailSide, _ sides: ThreadSides?) -> MailThread {
        guard isMixed else { return self }
        var row = self
        if side == .sent { row.unread = 0 } // 未读说的是对方的来信，不标在自己发的邮件上
        guard let summary = side == .received ? sides?.received : sides?.sent else {
            if (lastFolder == "sent") != (side == .sent) { (row.snippet, row.delivery) = ("", nil) }
            row.count = 1
            return row
        }
        (row.snippet, row.date, row.count, row.hasAttachment, row.verified, row.delivery) = (summary.snippet, summary.date, summary.count, summary.hasAttachment, summary.verified, summary.delivery)
        (row.senderName, row.senderAddress, row.recipients) = (summary.sender.name, summary.sender.address, summary.recipients)
        row.lastFolder = side == .sent ? "sent" : "inbox"
        return row
    }
}

extension MailThread {
    /// 摘要里去掉后面带的引用原文（「On … wrote:」「在 … 写道：」「---- 原始邮件 ----」）
    public var plainSnippet: String {
        let quote = /(On\s.{6,120}?wrote:|在\s?\d{4}\s?年.{4,120}?写道[:：]|-{3,}\s?(Original Message|Forwarded message|原始邮件|转发的邮件|回复的原邮件)).*/.ignoresCase().dotMatchesNewlines()
        guard let match = snippet.firstMatch(of: quote) else { return snippet }
        let kept = snippet[..<match.range.lowerBound].trimmingCharacters(in: .whitespacesAndNewlines)
        return kept.isEmpty ? snippet : kept
    }
}

extension ThreadSides {
    /// 收到的最后一封已经回过了
    public var isAnswered: Bool { if let sent, let received { sent.date >= received.date } else { false } }
}

extension MailboxClient {
    /// 只删一边的邮件，返回删掉的编号（撤销时用）。整个会话一起删会把「已发送」里的回复也删掉
    public func trash(thread id: String, side: MailSide) async throws -> [String] {
        let ids = try await thread(id, peek: true).messages(for: side).map(\.id)
        for id in ids { try await act(.trash, onMessage: id) }
        return ids
    }

    public func restore(messages ids: [String]) async throws { for id in ids { try await act(.restore, onMessage: id) } }
}
