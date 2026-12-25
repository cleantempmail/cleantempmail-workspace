import Foundation

// 邮件的数据模型。字段名和服务端接口一致，解码时尽量宽松：旧版本服务端少一个字段不应该让整个列表打不开

public struct MailAddress: Codable, Sendable, Hashable, Identifiable {
    public var name: String
    public var address: String
    public var id: String { address.lowercased() }
    public var display: String { name.isEmpty ? address : name }

    public init(name: String = "", address: String) {
        self.name = name
        self.address = address
    }

    /// 「小明 <a@b.c>」或「a@b.c」
    public init?(parsing raw: String) {
        let text = raw.trimmingCharacters(in: CharacterSet(charactersIn: ",;，；").union(.whitespacesAndNewlines))
        guard !text.isEmpty else { return nil }
        if let open = text.lastIndex(of: "<"), text.hasSuffix(">") {
            let address = text[text.index(after: open)...].dropLast().trimmingCharacters(in: .whitespaces)
            self.init(name: text[..<open].trimmingCharacters(in: CharacterSet(charactersIn: "\"' ")), address: address.lowercased())
        } else {
            self.init(address: text.lowercased())
        }
    }

    public var isValid: Bool { address.wholeMatch(of: /[^\s@<>",;]+@[^\s@<>",;]+\.[^\s@<>",;]+/) != nil }

    /// 数据库里存的是 JSON：对象数组，或（早期的）字符串数组
    static func list(json: String?) -> [MailAddress] {
        guard let json, let items = try? JSONDecoder().decode([Flexible].self, from: Data(json.utf8)) else { return [] }
        return items.compactMap(\.value)
    }

    private struct Flexible: Decodable {
        var value: MailAddress?
        init(from decoder: any Decoder) throws {
            if let text = try? decoder.singleValueContainer().decode(String.self) {
                value = MailAddress(parsing: text)
            } else {
                struct Object: Decodable { var name: String?; var address: String? }
                let o = try Object(from: decoder)
                value = o.address.map { MailAddress(name: o.name ?? "", address: $0) }
            }
        }
    }
}

public struct MailThread: Codable, Sendable, Identifiable, Hashable {
    public struct Person: Codable, Sendable, Hashable {
        public var name: String?
        public var address: String?
        public var me: Bool?
    }

    public var id: String
    public var lastMessageID: String
    public var lastFolder: String
    public var mailbox: String
    public var senderName: String
    public var senderAddress: String
    public var recipients: [MailAddress]
    public var subject: String
    public var snippet: String
    public var date: Date
    public var count: Int
    public var unread: Int
    public var hasAttachment: Bool
    public var starred: Bool
    public var spam: Bool
    public var people: [Person]
    public var labels: [String]
    public var snoozeUntil: Date?
    public var delivery: String?
    public var verified: Bool

    public var isUnread: Bool { unread > 0 }

    /// 列表第一行显示谁：会话里的其他人；都是自己发的就显示发给了谁
    public func title(sentView: Bool) -> String {
        if sentView || people.allSatisfy({ $0.me == true }) {
            let to = recipients.map(\.display)
            return to.isEmpty ? senderAddress : to.joined(separator: .nameSeparator)
        }
        let names = people.filter { $0.me != true }.map { $0.name?.nonEmpty ?? $0.address ?? "" }.filter { !$0.isEmpty }
        return names.isEmpty ? (senderName.nonEmpty ?? senderAddress) : names.prefix(3).joined(separator: .nameSeparator)
    }

    /// 头像用谁的：最新一封是别人发的就用这个人，否则用会话里的其他人；只有自己发的就用收件人
    public var face: MailAddress {
        if let latest = people.first(where: { $0.address?.lowercased() == senderAddress.lowercased() }), latest.me != true { return MailAddress(name: senderName, address: senderAddress) }
        if let other = people.last(where: { $0.me != true }), let address = other.address { return MailAddress(name: other.name ?? "", address: address) }
        return recipients.first ?? MailAddress(name: senderName, address: senderAddress)
    }

    private enum Keys: String, CodingKey {
        case thread_id, id, folder, mailbox, from_addr, from_name, to_addrs, subject, snippet, created_at, cnt, unread, any_att, any_star, spam, participants, labels, snooze_until, delivery, verified
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: Keys.self)
        func text(_ k: Keys) -> String { (try? c.decodeIfPresent(String.self, forKey: k)) ?? "" }
        func number(_ k: Keys) -> Double? { try? c.decodeIfPresent(Double.self, forKey: k) }
        func flag(_ k: Keys) -> Bool { (try? c.decode(Bool.self, forKey: k)) ?? ((number(k) ?? 0) != 0) }
        id = try c.decode(String.self, forKey: .thread_id)
        lastMessageID = text(.id)
        lastFolder = text(.folder)
        mailbox = text(.mailbox)
        senderName = text(.from_name)
        senderAddress = text(.from_addr)
        recipients = MailAddress.list(json: text(.to_addrs))
        subject = text(.subject)
        snippet = text(.snippet)
        date = Date(timeIntervalSince1970: number(.created_at) ?? 0)
        count = Int(number(.cnt) ?? 1)
        unread = Int(number(.unread) ?? 0)
        hasAttachment = flag(.any_att)
        starred = flag(.any_star)
        spam = flag(.spam)
        people = (try? c.decodeIfPresent([Person].self, forKey: .participants)) ?? []
        labels = (try? c.decodeIfPresent([String].self, forKey: .labels)) ?? []
        snoozeUntil = number(.snooze_until).map(Date.init(timeIntervalSince1970:))
        delivery = text(.delivery).nonEmpty
        verified = flag(.verified)
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: Keys.self)
        try c.encode(id, forKey: .thread_id)
        try c.encode(lastMessageID, forKey: .id)
        try c.encode(lastFolder, forKey: .folder)
        try c.encode(mailbox, forKey: .mailbox)
        try c.encode(senderAddress, forKey: .from_addr)
        try c.encode(senderName, forKey: .from_name)
        try c.encode(String(decoding: JSONEncoder().encode(recipients), as: UTF8.self), forKey: .to_addrs)
        try c.encode(subject, forKey: .subject)
        try c.encode(snippet, forKey: .snippet)
        try c.encode(date.timeIntervalSince1970, forKey: .created_at)
        try c.encode(count, forKey: .cnt)
        try c.encode(unread, forKey: .unread)
        try c.encode(hasAttachment, forKey: .any_att)
        try c.encode(starred, forKey: .any_star)
        try c.encode(spam, forKey: .spam)
        try c.encode(people, forKey: .participants)
        try c.encode(labels, forKey: .labels)
        try c.encodeIfPresent(snoozeUntil?.timeIntervalSince1970, forKey: .snooze_until)
        try c.encodeIfPresent(delivery, forKey: .delivery)
        try c.encode(verified, forKey: .verified)
    }
}

public struct MailAttachment: Codable, Sendable, Hashable, Identifiable {
    public var index: Int
    public var filename: String
    public var mimeType: String
    public var size: Int
    /// 显示在正文里的图片，不单独列出
    public var inline: Bool?
    /// 收信时没能保存
    public var missing: Bool?
    public var id: Int { index }
}

public struct MailMessage: Codable, Sendable, Identifiable, Hashable {
    public struct Verification: Codable, Sendable, Hashable {
        public var spf: String?
        public var dkim: String?
        public var dmarc: String?
        public var dkimDomain: String?
    }
    public struct Unsubscribe: Codable, Sendable, Hashable {
        public var url: String?
        public var mailto: String?
        public var oneClick: Bool?
    }

    public var id: String
    public var threadID: String
    public var folder: String
    public var mailbox: String
    public var sender: MailAddress
    public var replyTo: String?
    public var to: [MailAddress]
    public var cc: [MailAddress]
    public var bcc: [MailAddress]
    public var subject: String
    public var snippet: String
    public var text: String
    public var hasHTML: Bool
    public var date: Date
    public var isRead: Bool
    public var starred: Bool
    public var spam: Bool
    public var isBounce: Bool
    public var verification: Verification?
    public var unsubscribe: Unsubscribe?
    public var attachments: [MailAttachment]
    public var deliveryStatus: String?
    public var deliveryDetail: String?
    /// 邮件头里的编号，用来判断哪封回复了哪封
    public var messageID: String?
    public var inReplyTo: String?

    public var isSent: Bool { folder == "sent" }
    public var files: [MailAttachment] { attachments.filter { $0.inline != true } }

    private enum Keys: String, CodingKey {
        case id, thread_id, folder, mailbox, from_addr, from_name, reply_to, to_addrs, cc_addrs, bcc_addrs, subject, snippet, text, hasHtml, created_at, is_read, starred, spam, is_bounce, auth, list_unsub,
             attachments, delivery_status, delivery_detail, message_id, in_reply_to
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: Keys.self)
        func text(_ k: Keys) -> String { (try? c.decodeIfPresent(String.self, forKey: k)) ?? "" }
        func flag(_ k: Keys) -> Bool { (try? c.decode(Bool.self, forKey: k)) ?? (((try? c.decodeIfPresent(Double.self, forKey: k)) ?? 0) != 0) }
        id = try c.decode(String.self, forKey: .id)
        threadID = text(.thread_id)
        folder = text(.folder)
        mailbox = text(.mailbox)
        sender = MailAddress(name: text(.from_name), address: text(.from_addr))
        replyTo = text(.reply_to).nonEmpty
        to = MailAddress.list(json: text(.to_addrs))
        cc = MailAddress.list(json: text(.cc_addrs))
        bcc = MailAddress.list(json: text(.bcc_addrs))
        subject = text(.subject)
        snippet = text(.snippet)
        self.text = text(.text)
        hasHTML = flag(.hasHtml)
        date = Date(timeIntervalSince1970: (try? c.decodeIfPresent(Double.self, forKey: .created_at)) ?? 0)
        isRead = flag(.is_read)
        starred = flag(.starred)
        spam = flag(.spam)
        isBounce = flag(.is_bounce)
        verification = try? c.decodeIfPresent(Verification.self, forKey: .auth)
        unsubscribe = try? c.decodeIfPresent(Unsubscribe.self, forKey: .list_unsub)
        attachments = (try? c.decodeIfPresent([MailAttachment].self, forKey: .attachments)) ?? []
        deliveryStatus = text(.delivery_status).nonEmpty
        deliveryDetail = text(.delivery_detail).nonEmpty
        messageID = text(.message_id).nonEmpty
        inReplyTo = text(.in_reply_to).nonEmpty
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: Keys.self)
        func json(_ list: [MailAddress]) throws -> String { String(decoding: try JSONEncoder().encode(list), as: UTF8.self) }
        try c.encode(id, forKey: .id)
        try c.encode(threadID, forKey: .thread_id)
        try c.encode(folder, forKey: .folder)
        try c.encode(mailbox, forKey: .mailbox)
        try c.encode(sender.address, forKey: .from_addr)
        try c.encode(sender.name, forKey: .from_name)
        try c.encodeIfPresent(replyTo, forKey: .reply_to)
        try c.encode(json(to), forKey: .to_addrs)
        try c.encode(json(cc), forKey: .cc_addrs)
        try c.encode(json(bcc), forKey: .bcc_addrs)
        try c.encode(subject, forKey: .subject)
        try c.encode(snippet, forKey: .snippet)
        try c.encode(text, forKey: .text)
        try c.encode(hasHTML, forKey: .hasHtml)
        try c.encode(date.timeIntervalSince1970, forKey: .created_at)
        try c.encode(isRead, forKey: .is_read)
        try c.encode(starred, forKey: .starred)
        try c.encode(spam, forKey: .spam)
        try c.encode(isBounce, forKey: .is_bounce)
        try c.encodeIfPresent(verification, forKey: .auth)
        try c.encodeIfPresent(unsubscribe, forKey: .list_unsub)
        try c.encode(attachments, forKey: .attachments)
        try c.encodeIfPresent(deliveryStatus, forKey: .delivery_status)
        try c.encodeIfPresent(deliveryDetail, forKey: .delivery_detail)
        try c.encodeIfPresent(messageID, forKey: .message_id)
        try c.encodeIfPresent(inReplyTo, forKey: .in_reply_to)
    }
}

public struct ThreadDetail: Codable, Sendable, Hashable {
    public var threadId: String
    public var messages: [MailMessage]
    public var labels: [String]
    public var snooze_until: Double?
}

public struct MailLabel: Codable, Sendable, Identifiable, Hashable {
    public var id: String
    public var name: String
    public var color: String

    public init(id: String = UUID().uuidString.lowercased(), name: String, color: String) {
        self.id = id
        self.name = name
        self.color = color
    }
}

/// 侧栏需要的全部计数
public struct MailStats: Codable, Sendable, Equatable {
    public struct Box: Codable, Sendable, Hashable, Identifiable {
        public var mailbox: String
        public var domain: String
        public var total: Int
        public var unread: Int
        public var id: String { mailbox }
    }
    public struct LabelCount: Codable, Sendable, Hashable { public var label_id: String; public var unread: Int?; public var n: Int? }
    public var unread: Int
    public var mailboxes: [Box]
    public var drafts: Int
    public var snoozed: Int
    public var spam: Int
    public var labels: [LabelCount]
    /// 邮箱的设置：always 或 ask（先询问）。旧版本没有
    public var remoteImages: String?

    public static let empty = MailStats(unread: 0, mailboxes: [], drafts: 0, snoozed: 0, spam: 0, labels: [])
}

public struct MailIdentity: Codable, Sendable, Identifiable, Hashable {
    /// 完整地址、@域名，或 *（所有地址）
    public var address: String
    public var name: String?
    public var signature: String?
    public var id: String { address }

    public init(address: String, name: String? = nil, signature: String? = nil) {
        self.address = address
        self.name = name
        self.signature = signature
    }

    /// 一个地址实际用的名字和签名：先看地址自己的，再看域名的，最后是全局的。和网页版规则一致
    public static func resolve(_ address: String, in all: [MailIdentity]) -> (name: String, signature: String) {
        let address = address.lowercased()
        let domain = "@" + (address.split(separator: "@").last ?? "")
        let chain = [address, domain, "*"].compactMap { key in all.first { $0.address == key } }
        return (chain.lazy.compactMap { $0.name?.nonEmpty }.first ?? "", chain.lazy.compactMap(\.signature).first ?? "")
    }
}

public struct MailTemplate: Codable, Sendable, Identifiable, Hashable {
    public var id: String
    public var name: String
    public var subject: String?
    public var html: String?

    public init(id: String = UUID().uuidString.lowercased(), name: String = "", subject: String? = nil, html: String? = nil) { (self.id, self.name, self.subject, self.html) = (id, name, subject, html) }
}

/// 在看哪一类邮件
public enum MailFolder: Hashable, Codable, Sendable {
    case inbox, starred, snoozed, sent, drafts, scheduled, archive, all, spam, trash
    case label(String)
    case domain(String)
    case address(String)

    var query: [String: String] {
        switch self {
        case .inbox: ["view": "inbox"]
        case .starred: ["view": "starred"]
        case .snoozed: ["view": "snoozed"]
        case .sent: ["view": "sent"]
        case .archive: ["view": "archive"]
        case .spam: ["view": "spam"]
        case .trash: ["view": "trash"]
        case .label(let id): ["view": "label", "arg": id]
        case .domain(let name): ["view": "domain", "arg": name]
        case .address(let address): ["view": "box", "arg": address]
        case .all, .drafts, .scheduled: ["view": "all"]
        }
    }

    /// 缓存文件名
    public var key: String {
        switch self {
        case .label(let id): "label-\(id)"
        case .domain(let name): "domain-\(name)"
        case .address(let address): "address-\(address)"
        default: query["view"]!
        }
    }
}

public enum ThreadFilter: String, Sendable, CaseIterable { case unread, starred, attachments }

public enum ThreadAction: String, Sendable {
    case read, unread, star, unstar, archive, unarchive, trash, restore, delete, purge_spam, spam, notspam, snooze, unsnooze, label, unlabel

    /// 撤销时用的相反操作
    public var undo: ThreadAction? {
        switch self {
        case .archive: .unarchive
        case .unarchive: .archive
        case .trash: .restore
        case .restore: .trash
        case .spam: .notspam
        case .notspam: .spam
        case .snooze: .unsnooze
        case .star: .unstar
        case .unstar: .star
        case .read: .unread
        case .unread: .read
        default: nil
        }
    }

    /// 做完以后，会话还应不应该留在当前列表里
    public func removes(from folder: MailFolder) -> Bool {
        switch self {
        case .archive, .snooze: folder == .inbox || folder == .snoozed
        case .unarchive: folder == .archive
        case .unsnooze: folder == .snoozed
        case .trash: folder != .trash
        case .restore, .delete: folder == .trash
        case .spam: folder != .spam
        case .notspam, .purge_spam: folder == .spam
        case .unstar: folder == .starred
        default: false
        }
    }
}
