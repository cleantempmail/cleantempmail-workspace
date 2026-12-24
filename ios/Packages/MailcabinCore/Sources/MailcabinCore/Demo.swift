import Foundation

/// 演示邮箱：不需要账户和网络，在手机里模拟邮箱服务的接口。改动只留在内存里，关掉应用就恢复原样。
/// 给还没有域名的人先看看样子，也给应用商店审核用
public struct DemoTransport: HTTPTransport {
    public static let url = URL(string: "https://demo.mailcabin.invalid")!
    public static let account = MailboxAccount(deployment: .existing(url), domain: DemoMailbox.domain, canSendToAnyone: true, session: "demo")
    private let mailbox: DemoMailbox

    public init(chinese: Bool) { mailbox = DemoMailbox(chinese: chinese) }

    public func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        // 稍微等一下，和真的一样能看到加载状态
        try await Task.sleep(for: .milliseconds(120))
        let url = request.url ?? Self.url
        let query = Dictionary((URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []).map { ($0.name, $0.value ?? "") }) { a, _ in a }
        let reply = await mailbox.handle(request.httpMethod ?? "GET", url.path(percentEncoded: false), query, body: request.httpBody ?? Data(), headers: request.allHTTPHeaderFields ?? [:])
        return (reply.body, HTTPURLResponse(url: url, statusCode: reply.status, httpVersion: nil, headerFields: ["Content-Type": reply.type])!)
    }
}

extension MailboxAccount { public var isDemo: Bool { deployment.url == DemoTransport.url } }

actor DemoMailbox {
    static let domain = "example.com"

    struct Reply: Sendable {
        var status = 200
        var body: Data
        var type = "application/json"
    }

    private struct Mail {
        var id = UUID().uuidString.lowercased()
        var thread: String
        var folder = "inbox"
        var mailbox: String
        var from: MailAddress
        var to: [MailAddress]
        var cc: [MailAddress] = []
        var subject: String
        var text: String
        var html: String?
        var date: Date
        var read = false
        var starred = false
        var archived = false
        var spam = false
        var deleted = false
        var verified = true
        var unsubscribe = false
        var files: [(name: String, type: String, data: Data)] = []
        var isInbox: Bool { folder == "inbox" }
        var snippet: String { String(text.replacingOccurrences(of: "\n", with: " ").prefix(160)) }
    }

    private typealias Object = [String: Any]
    private var mails: [Mail] = []
    private var labels: [String: Set<String>] = [:] // 会话 → 标签
    private var snoozed: [String: Date] = [:]
    /// 列表类的数据：路径 → 主键 → 内容
    private var tables: [String: [Object]] = [:]
    private var settings: Object = ["remoteImages": "always", "trustedSenders": [String](), "spamScore": "", "aiSpam": false, "systemFrom": "", "memberLogin": true, "resendConfigured": false]
    private var scheduled: [(id: String, mail: OutgoingMail, date: Date?, draft: String)] = []
    private var uploads: [String: Data] = [:]
    private let chinese: Bool
    private static let keys = ["labels": "id", "rules": "id", "templates": "id", "members": "id", "identities": "address", "blocklist": "pattern", "drafts": "id", "addresses": "address"]

    init(chinese: Bool) {
        self.chinese = chinese
        let sample = Self.sample(chinese: chinese)
        (mails, labels, tables) = (sample.mails, sample.labels, sample.tables)
    }

    // MARK: 接口

    func handle(_ method: String, _ path: String, _ query: [String: String], body: Data, headers: [String: String]) -> Reply {
        let parts = path.split(separator: "/").map(String.init)
        let json = (try? JSONSerialization.jsonObject(with: body)) as? Object ?? [:]
        guard parts.first == "api", parts.count > 1 else { return ok() }
        let (name, key) = (parts[1], parts.count > 2 ? parts[2] : nil)
        if let primary = Self.keys[name] { return table(name, primary, method, key, json) }
        switch (method, name) {
        case ("GET", "me"): return reply(["loggedIn": true, "role": "admin", "canManage": true, "ai": true, "email": "you@\(Self.domain)", "version": "1.3.0", "unclaimed": false, "passwordLogin": true, "memberLogin": false])
        case ("GET", "stats"): return reply(stats)
        case ("GET", "poll"): return reply(["unread": unread, "latestInboxAt": mails.filter(visible).map(\.date.timeIntervalSince1970).max() ?? 0, "recent": [Any]()])
        case ("GET", "threads"):
            if let key { return thread(key, query) }
            return reply(["threads": threads(query), "next": NSNull()])
        case ("POST", "threads"): return act(json)
        case (_, "messages"): return message(method, parts, json)
        case ("GET", "domains"):
            if parts.count > 3 { return reply(health) }
            return reply([["name": Self.domain, "receive_status": "active", "send_provider": "cloudflare", "send_status": "active", "message_count": mails.count]])
        case ("GET", "zones"): return reply([["id": "z1", "name": Self.domain, "configured": true]])
        case ("GET", "contacts"):
            let text = (query["q"] ?? "").lowercased()
            var seen = Set<String>()
            let people = mails.filter(\.isInbox).map(\.from).filter { "\($0.name) \($0.address)".lowercased().contains(text) && seen.insert($0.id).inserted }
            return reply(people.map { ["address": $0.address, "name": $0.name] })
        case ("GET", "settings"): return reply(settings)
        case ("PUT", "settings"):
            var trusted = settings["trustedSenders"] as? [String] ?? []
            if let add = json["trustSender"] as? String { trusted.append(add) }
            if let remove = json["untrustSender"] as? String { trusted.removeAll { $0 == remove } }
            for (k, v) in json where settings[k] != nil { settings[k] = v is NSNull ? "" : v }
            settings["trustedSenders"] = trusted
            return ok()
        case ("GET", "storage"): return reply(["mode": "r2", "domains": [["domain": Self.domain, "n": mails.count, "bytes": mails.reduce(0) { $0 + size($1) }, "trash": mails.count(where: \.deleted), "spam": mails.count(where: \.spam)]]])
        case ("GET", "export"): return reply(["total": mails.count, "bytes": mails.reduce(0) { $0 + size($1) }, "pages": 1])
        case ("GET", "export.mbox"): return Reply(body: Data(mails.map { "From \($0.from.address)\nSubject: \($0.subject)\n\n\($0.text)\n\n" }.joined().utf8), type: "application/mbox")
        case ("GET", "system"):
            if key == "alerts" { return reply(["alerts": [Any]()]) }
            return reply([
                "version": ["version": "1.3.0", "latest": "1.3.0", "updateAvailable": false], "pending": 0, "events": [Any](), "usage": ["d1RowsRead": 182_400, "d1RowsWritten": 2_310, "workersRequests": 1_840],
                "limits": ["d1RowsRead": 5_000_000, "d1RowsWritten": 100_000, "workersRequests": 100_000],
            ])
        case ("GET", "devices"): return reply([["id": "this", "device": "iPhone", "created_at": now, "last_seen_at": now, "push": false, "current": true]])
        case ("GET", "account"): return reply(["hasPassword": true, "passkeys": [Any](), "cfToken": true, "cfTokenMissing": [Any]()])
        case ("GET", "suppressions"): return reply([Any]())
        case ("POST", "delivery"): return reply(["updated": 0])
        case ("POST", "uploads"):
            let id = UUID().uuidString.lowercased()
            uploads[id] = body
            return reply(["id": id, "size": body.count])
        case ("DELETE", "uploads"): return ok()
        case ("POST", "send"): return send(body)
        case (_, "scheduled"): return scheduled(method, parts)
        case ("POST", "trash"):
            let spam = json["which"] as? String == "spam"
            let before = mails.count
            mails.removeAll { spam ? $0.spam && !$0.deleted : $0.deleted }
            return reply(["remaining": 0, "deleted": before - mails.count])
        case ("POST", "ai"): return ai(key ?? "", json)
        default: return failure(400, chinese ? "这是演示邮箱，这一项要连接自己的邮箱才能用。" : "This is a demo mailbox. Connect your own to use this.")
        }
    }

    private var now: Double { Date().timeIntervalSince1970 }
    private func reply(_ object: Any) -> Reply { Reply(body: (try? JSONSerialization.data(withJSONObject: object)) ?? Data("{}".utf8)) }
    private func ok() -> Reply { reply(["ok": true]) }
    private func failure(_ status: Int, _ message: String) -> Reply {
        var r = reply(["error": message])
        r.status = status
        return r
    }
    private func size(_ m: Mail) -> Int { m.text.utf8.count + (m.html?.utf8.count ?? 0) + m.files.reduce(0) { $0 + $1.data.count } }

    private func table(_ name: String, _ primary: String, _ method: String, _ key: String?, _ json: Object) -> Reply {
        var rows = tables[name] ?? []
        if method == "GET" {
            if name == "addresses" { rows = rows.map(counted) }
            guard let key else { return reply(rows) }
            return rows.first { $0[primary] as? String == key }.map(reply) ?? failure(404, "")
        }
        if method == "POST", name == "members" { return ok() }
        guard let id = key ?? json[primary] as? String else { return failure(400, "") }
        let index = rows.firstIndex { $0[primary] as? String == id }
        if method == "DELETE" { rows.removeAll { $0[primary] as? String == id } } else {
            var row = index.map { rows[$0] } ?? ["created_at": now]
            row.merge(json) { $1 }
            row[primary] = id
            row["updated_at"] = now
            if let index { rows[index] = row } else { rows.append(row) }
        }
        tables[name] = rows
        return ok()
    }

    private func counted(_ row: Object) -> Object {
        let own = mails.filter { $0.mailbox == row["address"] as? String && !$0.deleted }
        return row.merging(["total": own.count, "unread": own.count { visible($0) && !$0.read }, "spam_count": own.count(where: \.spam), "last_at": own.map(\.date.timeIntervalSince1970).max() ?? 0]) { $1 }
    }

    // MARK: 邮件

    private func visible(_ m: Mail) -> Bool { m.isInbox && !m.archived && !m.spam && !m.deleted && snoozed[m.thread] == nil }
    private var unread: Int { mails.count { visible($0) && !$0.read } }

    private var stats: Object {
        let boxes = Dictionary(grouping: mails.filter { !$0.deleted }, by: \.mailbox)
        let ids = (tables["labels"] ?? []).compactMap { $0["id"] as? String }
        return [
            "unread": unread, "drafts": tables["drafts"]?.count ?? 0, "snoozed": snoozed.count, "spam": Set(mails.filter { $0.spam && !$0.deleted }.map(\.thread)).count,
            "mailboxes": boxes.map { ["mailbox": $0, "domain": Self.domain, "total": $1.count, "unread": $1.count { visible($0) && !$0.read }] as Object },
            "labels": ids.map { id in ["label_id": id, "unread": mails.count { visible($0) && !$0.read && labels[$0.thread]?.contains(id) == true }] as Object },
        ]
    }

    private func threads(_ query: [String: String]) -> [Object] {
        let (view, arg) = (query["view"] ?? "inbox", query["arg"] ?? "")
        let search = (query["q"] ?? "").lowercased().split(separator: " ")
        func shows(_ m: Mail) -> Bool {
            switch view {
            case "inbox": visible(m)
            case "starred": m.starred && !m.deleted
            case "snoozed": snoozed[m.thread] != nil
            case "sent": m.folder == "sent" && !m.deleted
            case "archive": m.archived && !m.deleted
            case "spam": m.spam && !m.deleted
            case "trash": m.deleted
            case "label": labels[m.thread]?.contains(arg) == true && !m.deleted
            case "domain": !m.deleted && !m.spam
            case "box": m.mailbox == arg && !m.deleted && !m.spam
            default: !m.deleted && !m.spam
            }
        }
        let matching = mails.filter { m in
            let content = "\(m.subject) \(m.text) \(m.from.name) \(m.from.address) \(m.files.map(\.name).joined(separator: " "))".lowercased()
            return shows(m) && search.allSatisfy { content.contains($0) }
        }
        let filter = query["filter"]
        return Set(matching.map(\.thread)).compactMap { id -> (Date, Object)? in
            let all = mails.filter { $0.thread == id && $0.deleted == (view == "trash") }.sorted { $0.date < $1.date }
            guard let last = all.last else { return nil }
            let unread = all.count { $0.isInbox && !$0.read }
            if filter == "unread" && unread == 0 || filter == "starred" && !all.contains(where: \.starred) || filter == "attachments" && !all.contains(where: { !$0.files.isEmpty }) { return nil }
            var seen = Set<String>()
            let people: [Object] = all.filter { seen.insert($0.from.id).inserted }.map { ["name": $0.from.name, "address": $0.from.address, "me": !$0.isInbox] }
            var row: Object = [
                "thread_id": id, "id": last.id, "folder": last.folder, "mailbox": last.mailbox, "from_addr": last.from.address, "from_name": last.from.name, "to_addrs": list(last.to), "subject": all[0].subject,
                "snippet": last.snippet, "created_at": last.date.timeIntervalSince1970, "cnt": all.count, "unread": unread, "any_att": all.contains { !$0.files.isEmpty }, "any_star": all.contains(where: \.starred),
                "spam": last.spam, "participants": people, "labels": Array(labels[id] ?? []), "verified": last.verified,
            ]
            if let until = snoozed[id] { row["snooze_until"] = until.timeIntervalSince1970 }
            if !last.isInbox { row["delivery"] = "delivered" }
            return (last.date, row)
        }
        .sorted { $0.0 > $1.0 }.map(\.1)
    }

    private func list(_ people: [MailAddress]) -> String { (try? JSONEncoder().encode(people)).map { String(decoding: $0, as: UTF8.self) } ?? "[]" }

    private func thread(_ id: String, _ query: [String: String]) -> Reply {
        let trash = query["trash"] == "1"
        let list = mails.filter { $0.thread == id && $0.deleted == trash }.sorted { $0.date < $1.date }
        guard !list.isEmpty else { return failure(404, chinese ? "会话不存在" : "Conversation not found") }
        let out = reply(["threadId": id, "messages": list.map(object), "labels": Array(labels[id] ?? [])])
        if query["peek"] != "1" { update({ $0.thread == id }) { $0.read = true } }
        return out
    }

    private func object(_ m: Mail) -> Object {
        var o: Object = [
            "id": m.id, "thread_id": m.thread, "folder": m.folder, "mailbox": m.mailbox, "from_addr": m.from.address, "from_name": m.from.name, "to_addrs": list(m.to), "cc_addrs": list(m.cc), "subject": m.subject,
            "snippet": m.snippet, "text": m.text, "hasHtml": m.html != nil, "created_at": m.date.timeIntervalSince1970, "is_read": m.read || !m.isInbox, "starred": m.starred, "spam": m.spam,
            "attachments": m.files.enumerated().map { ["index": $0, "filename": $1.name, "mimeType": $1.type, "size": $1.data.count] as Object },
        ]
        if m.isInbox { o["auth"] = ["spf": m.verified ? "pass" : "fail", "dkim": m.verified ? "pass" : "fail", "dmarc": m.verified ? "pass" : "fail"] } else { o["delivery_status"] = "delivered" }
        if m.unsubscribe { o["list_unsub"] = ["url": "https://example.com/unsubscribe", "oneClick": true] }
        return o
    }

    private func update(_ which: (Mail) -> Bool, _ change: (inout Mail) -> Void) { for i in mails.indices where which(mails[i]) { change(&mails[i]) } }

    private func act(_ json: Object) -> Reply {
        let ids = Set(json["threadIds"] as? [String] ?? [])
        let label = json["labelId"] as? String
        let action = json["action"] as? String ?? ""
        for id in ids {
            switch action {
            case "snooze": snoozed[id] = (json["until"] as? Double).map(Date.init(timeIntervalSince1970:)) ?? .now
            case "unsnooze": snoozed[id] = nil
            case "label": if let label { labels[id, default: []].insert(label) }
            case "unlabel": if let label { labels[id]?.remove(label) }
            default: break
            }
        }
        apply(action) { ids.contains($0.thread) }
        return ok()
    }

    private func apply(_ action: String, to which: (Mail) -> Bool) {
        switch action {
        case "read": update(which) { $0.read = true }
        case "unread": update(which) { $0.read = false }
        case "star": update(which) { $0.starred = true }
        case "unstar": update(which) { $0.starred = false }
        case "archive": update(which) { $0.archived = true; $0.read = true }
        case "unarchive": update(which) { $0.archived = false }
        case "trash": update(which) { $0.deleted = true }
        case "restore": update(which) { $0.deleted = false }
        case "spam": update(which) { $0.spam = true; $0.read = true }
        case "notspam": update(which) { $0.spam = false }
        case "delete", "purge_spam": mails.removeAll(where: which)
        default: break
        }
    }

    private func message(_ method: String, _ parts: [String], _ json: Object) -> Reply {
        guard parts.count > 3, let m = mails.first(where: { $0.id == parts[2] }) else { return failure(404, "") }
        switch (method, parts[3]) {
        case ("GET", "html"): return Reply(body: Data((m.html ?? HTML.paragraphs(m.text)).utf8), type: "text/html")
        case ("GET", "body"): return reply(["html": m.html ?? "", "text": m.text])
        case ("GET", "raw"): return Reply(body: Data("From: \(m.from.address)\nSubject: \(m.subject)\n\n\(m.text)".utf8), type: "message/rfc822")
        case ("GET", "attachments"):
            guard let i = parts.last.flatMap(Int.init), m.files.indices.contains(i) else { return failure(404, "") }
            return Reply(body: m.files[i].data, type: m.files[i].type)
        case ("POST", "action"): apply(json["action"] as? String ?? "") { $0.id == m.id }
        case ("POST", "unsubscribe"): return reply(["method": "post"])
        default: break
        }
        return ok()
    }

    // MARK: 写信

    private func send(_ body: Data) -> Reply {
        struct Extra: Decodable { var draftId: String?; var sendAt: Double?; var hold: Int? }
        guard let mail = try? JSONDecoder().decode(OutgoingMail.self, from: body), let extra = try? JSONDecoder().decode(Extra.self, from: body) else { return failure(400, "") }
        let draft = extra.draftId ?? ""
        if extra.sendAt != nil || (extra.hold ?? 0) > 0 {
            let id = UUID().uuidString.lowercased()
            scheduled.append((id, mail, extra.sendAt.map(Date.init(timeIntervalSince1970:)), draft))
            return reply([extra.sendAt == nil ? "held" : "scheduled": id])
        }
        return deliver(mail, draft: draft)
    }

    private func deliver(_ mail: OutgoingMail, draft: String) -> Reply {
        let original = mail.replyToId.flatMap { id in mails.first { $0.id == id } }
        let files = mail.attachments.compactMap { a in a.uploadId.flatMap { uploads[$0] }.map { (a.filename, a.type, $0) } }
        let sent = Mail(
            thread: original?.thread ?? UUID().uuidString.lowercased(), folder: "sent", mailbox: mail.from, from: MailAddress(name: mail.fromName, address: mail.from), to: mail.to.map { MailAddress(address: $0) },
            cc: mail.cc.map { MailAddress(address: $0) }, subject: mail.subject, text: mail.text, html: mail.html, date: .now, read: true, files: files
        )
        mails.append(sent)
        tables["drafts"]?.removeAll { $0["id"] as? String == draft }
        return reply(["id": sent.id, "threadId": sent.thread, "warning": chinese ? "这是演示邮箱，邮件没有真的发出" : "This is a demo mailbox, so nothing was actually sent"])
    }

    private func scheduled(_ method: String, _ parts: [String]) -> Reply {
        guard parts.count > 2 else {
            return reply(scheduled.filter { $0.date != nil }.map { item -> Object in
                let payload = (try? JSONEncoder().encode(item.mail)).flatMap { try? JSONSerialization.jsonObject(with: $0) } ?? [:]
                return ["id": item.id, "payload": payload, "send_at": item.date!.timeIntervalSince1970, "status": "pending"]
            })
        }
        guard let i = scheduled.firstIndex(where: { $0.id == parts[2] }) else { return failure(404, "") }
        let item = scheduled.remove(at: i)
        return method == "POST" ? deliver(item.mail, draft: item.draft) : ok()
    }

    // MARK: AI（演示用的固定内容）

    private func ai(_ kind: String, _ json: Object) -> Reply {
        switch kind {
        case "summarize":
            let id = json["threadId"] as? String
            let subject = mails.first { $0.thread == id }?.subject ?? ""
            return reply(["summary": chinese ? "这个会话在讨论「\(subject)」。\n\n• 对方在等你的答复\n• 没有附带截止时间\n\n（演示内容，连接自己的邮箱后会真正总结）" : "This conversation is about “\(subject)”.\n\n• They are waiting for your reply\n• No deadline is mentioned\n\n(Demo text. Your own mailbox gives real summaries.)"])
        case "translate": return reply(["translation": chinese ? "（演示内容）连接自己的邮箱后，这里会显示译文。" : "(Demo text) The translation appears here once you connect your own mailbox."])
        default: return reply(["draft": chinese ? "你好：\n\n收到，我看过之后尽快答复你。\n\n谢谢" : "Hi,\n\nThanks for your message. I'll take a look and get back to you soon.\n\nBest regards"])
        }
    }

    private var health: [Object] {
        [["key": "routing", "label": "Email Routing", "ok": true, "detail": chinese ? "已开启" : "On"], ["key": "mx", "label": "MX", "ok": true, "detail": chinese ? "指向 Cloudflare" : "Points to Cloudflare"], ["key": "dmarc", "label": "DMARC", "ok": true, "detail": "v=DMARC1; p=none"]]
    }

    // MARK: 样例内容

    private static func sample(chinese zh: Bool) -> (mails: [Mail], labels: [String: Set<String>], tables: [String: [Object]]) {
        func ago(_ hours: Double) -> Date { Date(timeIntervalSinceNow: -hours * 3600) }
        func box(_ name: String) -> String { "\(name)@\(domain)" }
        let me = MailAddress(name: zh ? "陈安" : "Alex Chen", address: box("hello"))
        let li = zh ? MailAddress(name: "李雯", address: "wen@studio.example") : MailAddress(name: "Maya Lopez", address: "maya@studio.example")
        let shop = MailAddress(name: zh ? "木作家具" : "Oak & Pine", address: "orders@oakpine.example")
        var mails: [Mail] = []
        mails.append(Mail(thread: "code", mailbox: box("signup"), from: MailAddress(name: "Tidepool", address: "no-reply@tidepool.example"), to: [MailAddress(address: box("signup"))], subject: zh ? "你的验证码是 482913" : "Your verification code is 482913",
                          text: zh ? "你好：\n\n你的验证码是 482913，10 分钟内有效。\n\n如果不是你本人操作，请忽略这封邮件。" : "Hello,\n\nYour verification code is 482913. It expires in 10 minutes.\n\nIf you didn't request it, you can ignore this email.", date: ago(0.1)))
        mails.append(Mail(thread: "quote", mailbox: box("hello"), from: li, to: [me], subject: zh ? "网站改版的报价" : "Quote for the website redesign",
                          text: zh ? "陈安你好：\n\n附件是这次改版的报价，分两期付款。首页和产品页大约两周能完成。\n\n你看看有没有要调整的地方？\n\n李雯" : "Hi Alex,\n\nI've attached the quote for the redesign, split into two payments. The home and product pages should take about two weeks.\n\nLet me know if you'd like any changes.\n\nMaya",
                          date: ago(26), read: true, files: [(zh ? "改版报价.pdf" : "Redesign quote.pdf", "application/pdf", pdf)]))
        mails.append(Mail(thread: "quote", folder: "sent", mailbox: box("hello"), from: me, to: [li], subject: zh ? "回复：网站改版的报价" : "Re: Quote for the website redesign",
                          text: zh ? "收到，报价没问题。能不能把移动端也算进第一期？" : "Thanks, the quote looks good. Could we include mobile in the first phase?", date: ago(20), read: true))
        mails.append(Mail(thread: "quote", mailbox: box("hello"), from: li, to: [me], subject: zh ? "回复：网站改版的报价" : "Re: Quote for the website redesign",
                          text: zh ? "可以，移动端放进第一期，总价不变。\n\n周四下午三点开个会定一下细节，方便吗？" : "Sure, we can do mobile in the first phase for the same price.\n\nCould we meet on Thursday at 3 pm to go over the details?", date: ago(1.2), starred: true))
        mails.append(Mail(thread: "order", mailbox: box("shop"), from: shop, to: [MailAddress(address: box("shop"))], subject: zh ? "订单已发货" : "Your order has shipped",
                          text: zh ? "订单 2048 已发货，预计后天送达。" : "Order 2048 is on its way and should arrive in two days.",
                          html: #"<div style="font-family:-apple-system,sans-serif;font-size:16px;line-height:1.6"><h2 style="margin:0 0 8px">\#(zh ? "订单已发货" : "On its way")</h2><p>\#(zh ? "订单 2048 已交给快递，预计后天送达。" : "Order 2048 is with the carrier and should arrive in two days.")</p><table cellpadding="12" style="width:100%;border:1px solid #d9dce3;border-radius:10px"><tr><td>\#(zh ? "橡木书桌" : "Oak desk")</td><td align="right">× 1</td></tr><tr><td>\#(zh ? "台灯" : "Desk lamp")</td><td align="right">× 2</td></tr></table></div>"#,
                          date: ago(5)))
        mails.append(Mail(thread: "team", mailbox: box("hello"), from: MailAddress(name: zh ? "周宁" : "Sam Reed", address: "sam@partner.example"), to: [me], cc: [li], subject: zh ? "下周二的场地已经订好" : "The venue for Tuesday is booked",
                          text: zh ? "大家好：\n\n下周二上午十点，三楼会议室。投影和白板都有，请提前十分钟到。\n\n周宁" : "Hi all,\n\nTuesday at 10 am in the third-floor meeting room. There's a projector and a whiteboard. Please arrive ten minutes early.\n\nSam", date: ago(29), read: true))
        mails.append(Mail(thread: "news", mailbox: box("news"), from: MailAddress(name: zh ? "每周设计" : "Design Weekly", address: "hi@designweekly.example"), to: [MailAddress(address: box("news"))], subject: zh ? "第 118 期：好用的表单长什么样" : "Issue 118: What makes a form pleasant",
                          text: zh ? "这一期聊聊表单：少问一个问题，就多一个人填完。" : "This week is about forms: every question you drop means more people finish.", date: ago(52), unsubscribe: true))
        mails.append(Mail(thread: "invoice", mailbox: box("billing"), from: MailAddress(name: "Northwind Hosting", address: "billing@northwind.example"), to: [MailAddress(address: box("billing"))], subject: zh ? "12 月账单" : "Your December invoice",
                          text: zh ? "12 月账单已生成，金额 $12.00，会自动扣款，不用操作。" : "Your December invoice for $12.00 is ready. It will be charged automatically.", date: ago(96), read: true, archived: true, files: [("invoice-1207.pdf", "application/pdf", pdf)]))
        mails.append(Mail(thread: "spam", mailbox: box("info"), from: MailAddress(name: zh ? "中奖通知" : "Prize Center", address: "win@lucky-prize.example"), to: [MailAddress(address: box("info"))], subject: zh ? "恭喜你获得大奖" : "You have won a prize",
                          text: zh ? "请在 24 小时内点击链接领取。" : "Click the link within 24 hours to claim it.", date: ago(12), read: true, spam: true, verified: false))
        let work = "label-work"
        let color = { (h: String) -> Object in ["color": h] }
        let addresses: [Object] = [("hello", zh ? "对外联系" : "Main contact"), ("signup", zh ? "注册网站用" : "For sign-ups"), ("shop", ""), ("news", zh ? "订阅" : "Newsletters"), ("billing", zh ? "账单" : "Bills"), ("info", "")].map { name, note in
            ["address": box(name), "domain": domain, "note": note.isEmpty ? NSNull() : note, "muted": name == "news" ? 1 : 0, "blocked": 0]
        }
        return (mails, ["quote": [work]], [
            "labels": [["id": work, "name": zh ? "工作" : "Work"].merging(color("#2f6bff")) { a, _ in a }, ["id": "label-bills", "name": zh ? "账单" : "Bills"].merging(color("#12a150")) { a, _ in a }],
            "rules": [["id": "rule-1", "name": zh ? "账单自动归档" : "Archive bills", "enabled": 1, "match_all": 1, "conditions": [["field": "to", "op": "contains", "value": "billing@"]], "actions": ["labels": ["label-bills"], "archive": true], "hits": 4, "sort": 0]],
            "templates": [["id": "tpl-1", "name": zh ? "收到，稍后答复" : "Got it", "subject": NSNull(), "html": zh ? "<p>你好：</p><p>邮件已收到，我会在一个工作日内答复。</p>" : "<p>Hi,</p><p>Thanks for your email. I'll reply within one business day.</p>"]],
            "identities": [["address": "*", "name": me.name, "signature": zh ? "<p>陈安<br>example.com</p>" : "<p>Alex Chen<br>example.com</p>"]],
            "members": [["id": "member-1", "email": li.address, "name": li.name, "scope": ["all": false, "domains": [String](), "addresses": [box("shop")]], "disabled": 0]],
            "addresses": addresses, "blocklist": [], "drafts": [],
        ])
    }

    private static let pdf = Data("""
    %PDF-1.4
    1 0 obj<</Type/Catalog/Pages 2 0 R>>endobj
    2 0 obj<</Type/Pages/Kids[3 0 R]/Count 1>>endobj
    3 0 obj<</Type/Page/Parent 2 0 R/MediaBox[0 0 420 300]/Contents 4 0 R/Resources<</Font<</F1 5 0 R>>>>>>endobj
    4 0 obj<</Length 52>>stream
    BT /F1 26 Tf 60 180 Td (Sample document) Tj ET
    endstream endobj
    5 0 obj<</Type/Font/Subtype/Type1/BaseFont/Helvetica>>endobj
    trailer<</Root 1 0 R>>
    %%EOF
    """.utf8)
}
