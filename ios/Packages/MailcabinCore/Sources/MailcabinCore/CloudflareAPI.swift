import Foundation

public struct CloudflareError: LocalizedError, Equatable {
    public struct Item: Decodable, Sendable, Equatable {
        public var code: Int
        public var message: String
    }
    public var status: Int
    public var items: [Item]

    public func has(_ code: Int) -> Bool { items.contains { $0.code == code } }
    public var isPermission: Bool { status == 401 || status == 403 && !has(10042) }
    public var errorDescription: String? {
        if isPermission { return String(localized: "Cloudflare 授权的权限不够，请重新授权并保持所有选项勾选。", bundle: .app) }
        if status == 429 || status >= 500 { return String(localized: "Cloudflare 暂时出了问题，请过一会儿重试。", bundle: .app) }
        return "Cloudflare: " + (items.map { "\($0.message) (\($0.code))" }.joined(separator: "; ").nonEmpty ?? "HTTP \(status)")
    }
}

public struct CloudflareAccount: Decodable, Sendable, Identifiable, Hashable {
    public var id: String
    public var name: String
}

public struct CloudflareZone: Decodable, Sendable, Identifiable, Hashable {
    public var id: String
    public var name: String
    public var status: String
}

struct DNSRecord: Decodable, Sendable {
    var type: String
    var name: String
    var content: String
}

/// 只用到部署需要的那部分接口
public struct CloudflareAPI: Sendable {
    let base: URL
    let http: any HTTPTransport
    let token: @Sendable () async throws -> String

    public init(base: URL, http: any HTTPTransport, token: @escaping @Sendable () async throws -> String) {
        self.base = base
        self.http = http
        self.token = token
    }

    private struct Envelope<T: Decodable>: Decodable {
        struct Info: Decodable { var total_pages: Int? }
        var success: Bool?
        var result: T?
        var errors: [CloudflareError.Item]?
        var result_info: Info?
    }
    /// 不关心返回内容的请求
    struct Ignored: Decodable { init(from _: any Decoder) {} }

    func get<T: Decodable>(_ path: String, _ query: [String: String] = [:]) async throws -> T {
        try await call("GET", path, query: query).result
    }

    @discardableResult
    func send<T: Decodable>(_ method: String, _ path: String, json: some Encodable, as _: T.Type = Ignored.self) async throws -> T {
        try await call(method, path, headers: ["Content-Type": "application/json"], body: JSONEncoder().encode(json)).result
    }

    /// 自动翻页取全部
    func all<T: Decodable>(_ path: String, _ query: [String: String] = [:]) async throws -> [T] {
        var out: [T] = []
        var page = 1
        while true {
            let (items, pages): ([T], Int) = try await call("GET", path, query: query.merging(["per_page": "50", "page": "\(page)"]) { $1 })
            out += items
            page += 1
            if page > pages || items.isEmpty { return out }
        }
    }

    func call<T: Decodable>(
        _ method: String, _ path: String, query: [String: String] = [:], headers: [String: String] = [:], body: Data? = nil, bearer: String? = nil
    ) async throws -> (result: T, pages: Int) {
        var url = base.appending(path: path)
        if !query.isEmpty { url.append(queryItems: query.sorted { $0.key < $1.key }.map { URLQueryItem(name: $0.key, value: $0.value) }) }
        var attempt = 0
        while true {
            attempt += 1
            var request = URLRequest(method, url, headers: headers, body: body)
            let bearerValue = if let bearer { bearer } else { try await token() }
            request.setValue("Bearer \(bearerValue)", forHTTPHeaderField: "Authorization")
            let (data, response): (Data, HTTPURLResponse)
            do {
                (data, response) = try await http.send(request)
            } catch let error as URLError where method == "GET" && attempt < 3 && error.code != .cancelled {
                try await Task.sleep(for: .seconds(attempt))
                continue
            }
            // 限流和服务端临时故障：等一下再试。部署用到的写操作都可以重复执行（PUT，或者先查后建）
            if response.statusCode == 429 || response.statusCode >= 500, attempt < 3 {
                try await Task.sleep(for: .seconds(Double(response.value(forHTTPHeaderField: "Retry-After") ?? "") ?? Double(attempt) * 1.5))
                continue
            }
            let reply = try? JSONDecoder().decode(Envelope<T>.self, from: data)
            guard response.statusCode < 300, reply?.success != false else {
                let errors = reply?.errors ?? (try? JSONDecoder().decode(Envelope<Ignored>.self, from: data))?.errors
                throw CloudflareError(status: response.statusCode, items: errors ?? [])
            }
            if let result = reply?.result { return (result, reply?.result_info?.total_pages ?? 1) }
            if let none = Ignored.none as? T { return (none, 1) }
            throw CloudflareError(status: response.statusCode, items: [.init(code: 0, message: String(localized: "返回的内容无法识别", bundle: .app))])
        }
    }

    // MARK: 账户和域名

    public func accounts() async throws -> [CloudflareAccount] { try await all("accounts") }

    /// 已经生效的域名
    public func zones(account: String) async throws -> [CloudflareZone] {
        try await all("zones", ["account.id": account, "status": "active"])
    }
}

extension CloudflareAPI.Ignored {
    static let none = try! JSONDecoder().decode(CloudflareAPI.Ignored.self, from: Data("{}".utf8))
}

extension String {
    var nonEmpty: String? { isEmpty ? nil : self }
}
