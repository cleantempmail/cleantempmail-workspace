import Foundation

/// 要发出的附件：新上传的，或转发时引用原邮件里的
public struct OutgoingAttachment: Codable, Sendable, Hashable, Identifiable {
    public var uploadId: String?
    public var messageId: String?
    public var index: Int?
    public var filename: String
    public var size: Int
    public var type: String
    public var id: String { uploadId ?? "\(messageId ?? "")-\(index ?? 0)" }

    public init(uploadId: String? = nil, messageId: String? = nil, index: Int? = nil, filename: String, size: Int, type: String) {
        self.uploadId = uploadId
        self.messageId = messageId
        self.index = index
        self.filename = filename
        self.size = size
        self.type = type
    }
}

/// 一封要发的邮件。草稿也存成这个样子，和网页版互通
public struct OutgoingMail: Codable, Sendable, Equatable {
    public var from: String
    public var fromName: String
    public var to: [String]
    public var cc: [String]
    public var bcc: [String]
    public var subject: String
    public var html: String
    public var text: String
    public var replyToId: String?
    public var attachments: [OutgoingAttachment]

    public init(
        from: String = "", fromName: String = "", to: [String] = [], cc: [String] = [], bcc: [String] = [], subject: String = "", html: String = "", text: String = "", replyToId: String? = nil,
        attachments: [OutgoingAttachment] = []
    ) {
        self.from = from
        self.fromName = fromName
        self.to = to
        self.cc = cc
        self.bcc = bcc
        self.subject = subject
        self.html = html
        self.text = text
        self.replyToId = replyToId
        self.attachments = attachments
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        func text(_ k: CodingKeys) -> String { (try? c.decodeIfPresent(String.self, forKey: k)) ?? "" }
        func list(_ k: CodingKeys) -> [String] { (try? c.decodeIfPresent([String].self, forKey: k)) ?? [] }
        self.init(
            from: text(.from), fromName: text(.fromName), to: list(.to), cc: list(.cc), bcc: list(.bcc), subject: text(.subject), html: text(.html), text: text(.text),
            replyToId: text(.replyToId).nonEmpty, attachments: (try? c.decodeIfPresent([OutgoingAttachment].self, forKey: .attachments)) ?? []
        )
    }

    /// 对方看到的统一样式，和网页版发出的一样
    func styled() -> OutgoingMail {
        var copy = self
        guard !html.isEmpty else { return copy }
        let quote = html.replacingOccurrences(of: "<blockquote>", with: #"<blockquote style="margin:0 0 0 .8ex;border-left:2px solid #d0d7e2;padding-left:1ex;color:#5b6474">"#)
        copy.html = #"<div style="font-family:-apple-system,BlinkMacSystemFont,'Segoe UI','PingFang SC','Microsoft YaHei',sans-serif;font-size:14px;line-height:1.6;color:#1f2329">"# + quote + "</div>"
        return copy
    }
}

public struct SavedDraft: Decodable, Sendable, Identifiable, Equatable {
    public var id: String
    public var mail: OutgoingMail
    public var updated: Date

    private enum Keys: String, CodingKey { case id, updated_at }
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: Keys.self)
        id = try c.decode(String.self, forKey: .id)
        updated = Date(timeIntervalSince1970: (try? c.decode(Double.self, forKey: .updated_at)) ?? 0)
        mail = try OutgoingMail(from: decoder)
    }
}

public struct ScheduledMail: Decodable, Sendable, Identifiable, Equatable {
    public var id: String
    public var mail: OutgoingMail
    public var date: Date
    public var status: String
    public var error: String?
    /// 不是用户定的时间，是在等 Resend 验证域名
    public var waiting = false

    private enum Keys: String, CodingKey { case id, payload, send_at, status, error, waiting }
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: Keys.self)
        id = try c.decode(String.self, forKey: .id)
        mail = try c.decode(OutgoingMail.self, forKey: .payload)
        date = Date(timeIntervalSince1970: (try? c.decode(Double.self, forKey: .send_at)) ?? 0)
        status = (try? c.decode(String.self, forKey: .status)) ?? ""
        error = try? c.decodeIfPresent(String.self, forKey: .error)
        waiting = (try? c.decodeIfPresent(Bool.self, forKey: .waiting)) ?? false
    }
}

/// 回复、全部回复、转发时预先填好的内容。规则和网页版一致
public enum ReplyMode: String, Sendable { case reply, replyAll, forward }

public enum ReplyBuilder {
    /// quoteBody：已经是 HTML 的原文
    public static func build(_ message: MailMessage, mode: ReplyMode, quoteBody: String, timeZone: TimeZone = .current) -> (mail: OutgoingMail, quote: String) {
        let me = message.mailbox
        let who = (message.sender.name.isEmpty ? "" : HTML.escape(message.sender.name) + " ") + "&lt;\(HTML.escape(message.sender.address))&gt;"
        let chinese = quotesInChinese("\(message.subject) \(message.text.isEmpty ? message.snippet : message.text)")
        let when = HTML.escape(date(message.date, chinese: chinese, timeZone))
        if mode == .forward {
            func list(_ people: [MailAddress]) -> String { people.map { HTML.escape($0.name.isEmpty ? $0.address : "\($0.name) <\($0.address)>") }.joined(separator: ", ") }
            let l = chinese ? ("---------- 转发的邮件 ----------", "发件人：", "日期：", "主题：", "收件人：", "抄送：") : ("---------- Forwarded message ---------", "From: ", "Date: ", "Subject: ", "To: ", "Cc: ")
            let head = "\(l.0)<br>\(l.1)\(who)<br>\(l.2)\(when)<br>\(l.3)\(HTML.escape(message.subject))<br>\(l.4)\(list(message.to))" + (message.cc.isEmpty ? "" : "<br>\(l.5)\(list(message.cc))")
            let files = message.files.filter { $0.missing != true }.map { OutgoingAttachment(messageId: message.id, index: $0.index, filename: $0.filename, size: $0.size, type: $0.mimeType) }
            let mail = OutgoingMail(from: me, subject: prefixed(message.subject, "Fwd: ", /^(fwd?|转发)\s*[:：]/.ignoresCase()), attachments: files)
            return (mail, #"<div class="cfm-quote"><p><br></p><div class="cfm-quote-head">\#(head)</div><br>\#(quoteBody)</div>"#)
        }
        let original = message.to.map(\.address)
        let to = message.isSent ? original : [message.replyTo.flatMap { MailAddress(parsing: $0)?.address } ?? message.sender.address]
        var cc: [String] = []
        if mode == .replyAll {
            for address in original + message.cc.map(\.address) where address.lowercased() != me.lowercased() && !to.contains(address) && !cc.contains(address) { cc.append(address) }
        }
        let head = chinese ? "在 \(when)，\(who) 写道：" : "On \(when), \(who) wrote:"
        let mail = OutgoingMail(from: me, to: to, cc: cc, subject: prefixed(message.subject, "Re: ", /^(re|回复|答复)\s*[:：]/.ignoresCase()), replyToId: message.id)
        return (mail, #"<div class="cfm-quote"><p><br></p><div class="cfm-quote-head">\#(head)</div><blockquote>\#(quoteBody)</blockquote></div>"#)
    }

    private static func prefixed(_ subject: String, _ prefix: String, _ already: some RegexComponent) -> String {
        subject.trimmingCharacters(in: .whitespaces).prefixMatch(of: already) != nil ? subject : prefix + subject
    }

    /// 原邮件以汉字为主（且没有日文假名、韩文）时用中文写引用说明，否则用英文
    static func quotesInChinese(_ text: String) -> Bool {
        let sample = text.prefix(4000)
        if sample.contains(/[\u{3040}-\u{30ff}\u{ac00}-\u{d7af}]/) { return false }
        let han = sample.matches(of: /[\u{4e00}-\u{9fff}]/).count
        return han >= 4 && Double(han) >= Double(sample.matches(of: /[A-Za-z]{2,}/).count) * 0.5
    }

    private static func date(_ date: Date, chinese: Bool, _ timeZone: TimeZone) -> String {
        let f = DateFormatter()
        f.timeZone = timeZone
        f.locale = Locale(identifier: chinese ? "zh_CN" : "en_US_POSIX")
        f.dateFormat = chinese ? "yyyy年M月d日EEE HH:mm" : "EEE, MMM d, yyyy 'at' h:mm a"
        return f.string(from: date)
    }
}

public enum HTML {
    public static func escape(_ s: String) -> String {
        s.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;").replacingOccurrences(of: ">", with: "&gt;").replacingOccurrences(of: "\"", with: "&quot;")
    }

    /// 纯文字变成段落
    public static func paragraphs(_ text: String) -> String {
        escape(text).replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n\n").map { "<p>\($0.replacingOccurrences(of: "\n", with: "<br>"))</p>" }.joined()
    }
}

/// 稍后提醒和定时发送的常用时间，和网页版一致
public struct TimePreset: Sendable, Identifiable, Equatable {
    public enum Kind: Sendable { case snooze, send }
    public enum Name: Sendable { case inOneHour, laterToday, tomorrowMorning, tomorrowAfternoon, nextMonday }
    public var name: Name
    public var date: Date
    public var id: Name { name }

    public static func all(_ kind: Kind, now: Date = Date(), calendar: Calendar = .current) -> [TimePreset] {
        func at(_ days: Int, _ hour: Int) -> Date { calendar.date(bySettingHour: hour, minute: 0, second: 0, of: calendar.date(byAdding: .day, value: days, to: now)!)! }
        var out = [TimePreset(name: .inOneHour, date: now.addingTimeInterval(3600))]
        if kind == .snooze, calendar.component(.hour, from: now) < 17 { out.append(.init(name: .laterToday, date: at(0, 18))) }
        out.append(.init(name: .tomorrowMorning, date: at(1, 9)))
        out.append(.init(name: .tomorrowAfternoon, date: at(1, 14)))
        let weekday = calendar.component(.weekday, from: now) - 1 // 0 = 周日
        let toMonday = (8 - weekday) % 7
        out.append(.init(name: .nextMonday, date: at(toMonday == 0 ? 7 : toMonday, 9)))
        return out
    }
}
