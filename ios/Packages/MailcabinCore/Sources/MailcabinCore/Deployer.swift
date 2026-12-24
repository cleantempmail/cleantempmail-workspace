import Foundation

/// 部署好的邮箱服务
public struct Deployment: Codable, Sendable, Equatable {
    public enum Storage: String, Codable, Sendable { case r2, lite }
    public var accountID: String
    public var worker: String
    public var url: URL
    public var storage: Storage
    public var version: String

    /// 用网址和密码连接的邮箱：不是本应用部署的，只收发邮件，不更新它
    public static func existing(_ url: URL) -> Deployment { Deployment(accountID: "", worker: "", url: url, storage: .lite, version: "") }
    public var isManaged: Bool { !worker.isEmpty }
}

public enum DeployStage: Int, Sendable, CaseIterable, Comparable {
    case checking, database, program, address, starting
    public static func < (a: Self, b: Self) -> Bool { a.rawValue < b.rawValue }
}

public enum DeployError: LocalizedError, Equatable {
    case notReachable
    case assets(String)
    case storageUnknown

    public var errorDescription: String? {
        switch self {
        case .notReachable: String(localized: "邮箱已经建好，但暂时还连不上。通常过一两分钟就好，请点「重试」。", bundle: .app)
        case .assets(let why): String(localized: "上传文件时出错：\(why)", bundle: .app)
        case .storageUnknown: String(localized: "没能确认原来的邮件存在哪里。为了不影响旧邮件，已停止，请稍后重试。", bundle: .app)
        }
    }
}

/// 把自带的邮箱服务部署到用户的 Cloudflare 账户。
/// 每一步都是「先查，没有才建」，中途失败后从头再跑一遍即可，不会重复创建，也不会碰用户自己部署的东西
public struct Deployer: Sendable {
    static let marker = "mailcabin-app"
    let api: CloudflareAPI
    let services: Services
    let http: any HTTPTransport
    let server: ServerBundle
    /// 等待邮箱能访问的最长时间
    var reachableTimeout: Duration = .seconds(180)

    public init(api: CloudflareAPI, services: Services, http: any HTTPTransport, server: ServerBundle) {
        self.api = api
        self.services = services
        self.http = http
        self.server = server
    }

    // MARK: 已有的部署

    struct Binding: Codable, Sendable {
        var type: String
        var name: String
        var id: String?
        var database_id: String?
        var namespace_id: String?
        var bucket_name: String?
        var text: String?
    }
    struct Existing: Sendable {
        var worker: String
        var bindings: [Binding]
        func binding(_ name: String) -> Binding? { bindings.first { $0.name == name } }
    }

    /// 选定 Worker 名称：优先沿用本应用以前部署的；名字被用户自己的 Worker 占了就换一个，绝不覆盖
    func resolveWorker(account: String) async throws -> (name: String, existing: Existing?) {
        struct Script: Decodable { var id: String }
        struct Settings: Decodable { var bindings: [Binding]? }
        let scripts: [Script] = try await api.get("accounts/\(account)/workers/scripts")
        let taken = Set(scripts.map(\.id))
        let names = ["mailcabin", "mailcabin-mail"] + (2...9).map { "mailcabin-\($0)" }
        var free: String?
        for name in names {
            guard taken.contains(name) else {
                free = free ?? name
                continue
            }
            let settings: Settings = try await api.get("accounts/\(account)/workers/scripts/\(name)/settings")
            let bindings = settings.bindings ?? []
            if bindings.contains(where: { $0.name == "DEPLOYED_BY" && $0.text == Self.marker }) {
                return (name, Existing(worker: name, bindings: bindings))
            }
        }
        return (free ?? "mailcabin-\(UUID().uuidString.prefix(6).lowercased())", nil)
    }

    /// 账户里有没有本应用部署过的邮箱（换手机、重装应用时直接连上）
    public func existingDeployment(account: String) async throws -> Deployment? {
        guard let found = try await resolveWorker(account: account).existing else { return nil }
        guard let subdomain = try await accountSubdomain(account) else { return nil }
        return Deployment(
            accountID: account, worker: found.worker, url: services.mailboxURL(found.worker, subdomain),
            storage: found.binding("MAIL") == nil ? .lite : .r2, version: found.binding("DEPLOYED_VERSION")?.text ?? "0"
        )
    }

    // MARK: 部署

    public func deploy(account: String, progress: @Sendable (DeployStage) -> Void = { _ in }) async throws -> Deployment {
        progress(.checking)
        let (worker, existing) = try await resolveWorker(account: account)
        let mainDB = "mailcabin"
        var dbID = existing?.binding("DB").flatMap { $0.database_id ?? $0.id }
        if dbID == nil { dbID = try await findDatabase(account, mainDB) }
        let storage = try await chooseStorage(account, existing: existing, database: dbID)

        progress(.database)
        if dbID == nil { dbID = try await createDatabase(account, mainDB) }
        var bindings: [Binding] = [.init(type: "d1", name: "DB", id: dbID)]
        switch storage {
        case .r2:
            let bucket = existing?.binding("MAIL")?.bucket_name ?? "mailcabin"
            try await ensureBucket(account, bucket)
            bindings.append(.init(type: "r2_bucket", name: "MAIL", bucket_name: bucket))
        case .lite:
            var blobs = existing?.binding("BLOBS").flatMap { $0.database_id ?? $0.id }
            if blobs == nil { blobs = try await findDatabase(account, "mailcabin-blobs") }
            if blobs == nil { blobs = try await createDatabase(account, "mailcabin-blobs") }
            let kv = if let id = existing?.binding("KV")?.namespace_id { id } else { try await ensureNamespace(account, "mailcabin-kv") }
            bindings.append(.init(type: "d1", name: "BLOBS", id: blobs))
            bindings.append(.init(type: "kv_namespace", name: "KV", namespace_id: kv))
        }
        try await migrate(account, database: dbID!)
        try await query(account, dbID!, "INSERT INTO settings (key, value) VALUES ('storage_mode', ?) ON CONFLICT (key) DO UPDATE SET value = excluded.value", [storage.rawValue])

        progress(.program)
        let assets = try await uploadAssets(account, worker: worker)
        bindings += [
            .init(type: "send_email", name: "EMAIL"),
            .init(type: "ai", name: "AI"),
            .init(type: "assets", name: "ASSETS"),
            .init(type: "plain_text", name: "WORKER_NAME", text: worker),
            .init(type: "plain_text", name: "DEPLOYED_BY", text: Self.marker),
            .init(type: "plain_text", name: "DEPLOYED_VERSION", text: server.manifest.version),
        ]
        // 加密密钥只在第一次部署时生成，之后由 Cloudflare 沿用；换掉它会让已保存的内容解不开
        if existing?.binding("APP_SECRET") == nil {
            bindings.append(.init(type: "secret_text", name: "APP_SECRET", text: OAuthClient.random(32)))
        }
        try await uploadWorker(account, worker: worker, bindings: bindings, assets: assets)
        struct Cron: Encodable { var cron: String }
        try await api.send("PUT", "accounts/\(account)/workers/scripts/\(worker)/schedules", json: server.manifest.crons.map(Cron.init))

        progress(.address)
        let subdomain = try await ensureSubdomain(account)
        struct Dev: Encodable { var enabled = true, previews_enabled = false }
        try await api.send("POST", "accounts/\(account)/workers/scripts/\(worker)/subdomain", json: Dev())
        let url = services.mailboxURL(worker, subdomain)

        progress(.starting)
        try await waitUntilReachable(url)
        return Deployment(accountID: account, worker: worker, url: url, storage: storage, version: server.manifest.version)
    }

    // MARK: 存储

    private func chooseStorage(_ account: String, existing: Existing?, database: String?) async throws -> Deployment.Storage {
        if let existing { return existing.binding("MAIL") == nil ? .lite : .r2 }
        // Worker 被删掉、数据库还在：沿用数据库里记的方式，否则旧邮件的正文会读不到
        if let database {
            struct Row: Decodable { var value: String }
            do {
                let rows: [Row] = try await query(account, database, "SELECT value FROM settings WHERE key = 'storage_mode'")
                if let mode = rows.first.flatMap({ Deployment.Storage(rawValue: $0.value) }) { return mode }
            } catch let error as CloudflareError where error.items.contains(where: { $0.message.localizedCaseInsensitiveContains("no such table") }) {
                // 上次刚建好数据库就中断了
            } catch is CloudflareError {
                throw DeployError.storageUnknown
            }
        }
        // 没开通 R2 时 Cloudflare 返回 10042；开通要绑卡，所以改用不需要 R2 的方式
        struct Buckets: Decodable {}
        do {
            let _: Buckets = try await api.get("accounts/\(account)/r2/buckets")
            return .r2
        } catch let error as CloudflareError where error.has(10042) || error.status == 403 {
            return .lite
        }
    }

    private struct Database: Decodable { var uuid: String; var name: String }
    private struct Named: Encodable { var name: String }

    private func findDatabase(_ account: String, _ name: String) async throws -> String? {
        let list: [Database] = try await api.get("accounts/\(account)/d1/database", ["name": name])
        return list.first { $0.name == name }?.uuid
    }

    private func createDatabase(_ account: String, _ name: String) async throws -> String {
        try await api.send("POST", "accounts/\(account)/d1/database", json: Named(name: name), as: Database.self).uuid
    }

    private func ensureBucket(_ account: String, _ name: String) async throws {
        struct Buckets: Decodable { struct Bucket: Decodable { var name: String }; var buckets: [Bucket] }
        let list: Buckets = try await api.get("accounts/\(account)/r2/buckets", ["name_contains": name])
        if list.buckets.contains(where: { $0.name == name }) { return }
        try await api.send("POST", "accounts/\(account)/r2/buckets", json: Named(name: name))
    }

    private func ensureNamespace(_ account: String, _ title: String) async throws -> String {
        struct Namespace: Decodable { var id: String; var title: String }
        struct Body: Encodable { var title: String }
        let list: [Namespace] = try await api.all("accounts/\(account)/storage/kv/namespaces")
        if let found = list.first(where: { $0.title == title }) { return found.id }
        return try await api.send("POST", "accounts/\(account)/storage/kv/namespaces", json: Body(title: title), as: Namespace.self).id
    }

    // MARK: 数据库结构

    private struct QueryResult<Row: Decodable>: Decodable { var results: [Row]? }
    private struct QueryBody: Encodable { var sql: String; var params: [String]? }

    @discardableResult
    func query<Row: Decodable>(_ account: String, _ database: String, _ sql: String, _ params: [String] = []) async throws -> [Row] {
        let out = try await api.send(
            "POST", "accounts/\(account)/d1/database/\(database)/query", json: QueryBody(sql: sql, params: params.isEmpty ? nil : params), as: [QueryResult<Row>].self
        )
        return out.last?.results ?? []
    }

    private func query(_ account: String, _ database: String, _ sql: String, _ params: [String] = []) async throws {
        let _: [CloudflareAPI.Ignored] = try await query(account, database, sql, params)
    }

    /// 和官方命令行用同一张记录表（d1_migrations），以后改用命令行更新也接得上。
    /// 建表语句和登记放在同一次请求里，要么都成功、要么都不生效
    private func migrate(_ account: String, database: String) async throws {
        struct Row: Decodable { var name: String }
        try await query(account, database, """
        CREATE TABLE IF NOT EXISTS d1_migrations (
          id INTEGER PRIMARY KEY AUTOINCREMENT,
          name TEXT UNIQUE,
          applied_at TIMESTAMP DEFAULT CURRENT_TIMESTAMP NOT NULL
        )
        """)
        let rows: [Row] = try await query(account, database, "SELECT name FROM d1_migrations")
        let done = Set(rows.map(\.name))
        for name in server.manifest.migrations where !done.contains(name) {
            try await query(account, database, server.migration(name) + "\nINSERT INTO d1_migrations (name) VALUES ('\(name)');")
        }
    }

    // MARK: 程序和网页文件

    /// 返回「网页文件已全部上传」的凭据。Cloudflare 已有的文件不会重复上传
    private func uploadAssets(_ account: String, worker: String) async throws -> String {
        struct Entry: Encodable { var hash: String; var size: Int }
        struct Body: Encodable { var manifest: [String: Entry] }
        struct Session: Decodable { var jwt: String?; var buckets: [[String]]? }
        let files = server.manifest.assets
        let session = try await api.send(
            "POST", "accounts/\(account)/workers/scripts/\(worker)/assets-upload-session",
            json: Body(manifest: Dictionary(uniqueKeysWithValues: files.map { ($0.path, Entry(hash: $0.hash, size: $0.size)) })), as: Session.self
        )
        guard let upload = session.jwt else { throw DeployError.assets(String(localized: "没有拿到上传许可", bundle: .app)) }
        let buckets = session.buckets ?? []
        if buckets.isEmpty { return upload } // 文件都已经在 Cloudflare 上，这个就是完成凭据
        let types = Dictionary(files.map { ($0.hash, $0.type) }) { first, _ in first }
        var completion: String?
        for bucket in buckets {
            var form = Multipart()
            for hash in bucket {
                form.add(name: hash, filename: hash, type: types[hash] ?? "application/octet-stream", body: try server.asset(hash).base64EncodedData())
            }
            let reply: (result: Session, pages: Int) = try await api.call(
                "POST", "accounts/\(account)/workers/assets/upload", query: ["base64": "true"],
                headers: ["Content-Type": form.contentType], body: form.finished(), bearer: upload
            )
            if let jwt = reply.result.jwt { completion = jwt }
        }
        guard let completion else { throw DeployError.assets(String(localized: "Cloudflare 没有确认上传完成", bundle: .app)) }
        return completion
    }

    private struct Metadata: Encodable {
        struct Assets: Encodable {
            struct Config: Encodable {
                var not_found_handling: String?
                var run_worker_first: [String]
                var _headers: String?
            }
            var jwt: String
            var config: Config
        }
        struct Observability: Encodable { var enabled = true }
        var main_module = "worker.js"
        var compatibility_date: String
        var compatibility_flags: [String]
        var bindings: [Binding]
        var keep_bindings = ["secret_text", "secret_key"]
        var assets: Assets
        var observability = Observability()
        var annotations: [String: String]
    }

    private func uploadWorker(_ account: String, worker: String, bindings: [Binding], assets: String) async throws {
        let m = server.manifest
        let metadata = Metadata(
            compatibility_date: m.compatibilityDate, compatibility_flags: m.compatibilityFlags, bindings: bindings,
            assets: .init(jwt: assets, config: .init(not_found_handling: m.notFoundHandling, run_worker_first: m.runWorkerFirst, _headers: m.headers)),
            annotations: ["workers/message": "Mailcabin v\(m.version)", "workers/tag": "v\(m.version)"]
        )
        var form = Multipart()
        form.add(name: "metadata", type: "application/json", body: try JSONEncoder().encode(metadata))
        form.add(name: "worker.js", filename: "worker.js", type: "application/javascript+module", body: try server.worker())
        let _: (result: CloudflareAPI.Ignored, pages: Int) = try await api.call(
            "PUT", "accounts/\(account)/workers/scripts/\(worker)", headers: ["Content-Type": form.contentType], body: form.finished()
        )
    }

    // MARK: 网址

    private struct Subdomain: Codable { var subdomain: String }

    private func accountSubdomain(_ account: String) async throws -> String? {
        do {
            return try await api.get("accounts/\(account)/workers/subdomain", as: Subdomain.self).subdomain.nonEmpty
        } catch let error as CloudflareError where error.has(10007) || error.status == 404 {
            return nil
        }
    }

    private func ensureSubdomain(_ account: String) async throws -> String {
        if let current = try await accountSubdomain(account) { return current }
        var last: (any Error)?
        for _ in 0..<5 {
            let letters = "abcdefghijkmnpqrstuvwxyz23456789"
            let name = "mail-" + String((0..<7).map { _ in letters.randomElement()! })
            do {
                return try await api.send("PUT", "accounts/\(account)/workers/subdomain", json: Subdomain(subdomain: name), as: Subdomain.self).subdomain
            } catch let error as CloudflareError where !error.isPermission {
                last = error // 名字被别人用了
            }
        }
        throw last!
    }

    /// 新网址的证书和路由要过一会儿才生效
    private func waitUntilReachable(_ url: URL) async throws {
        struct Me: Decodable { var loggedIn: Bool }
        let clock = ContinuousClock()
        let deadline = clock.now + reachableTimeout
        var ready = 0
        while clock.now < deadline {
            if let (data, response) = try? await http.send(URLRequest("GET", url.appending(path: "api/me"))), response.statusCode == 200, (try? JSONDecoder().decode(Me.self, from: data)) != nil {
                ready += 1
                if ready == 2 { return } // 连续两次都通才算：刚生效时各个节点有先后
                continue
            }
            ready = 0
            try await Task.sleep(for: .seconds(2))
        }
        throw DeployError.notReachable
    }
}

extension CloudflareAPI {
    func get<T: Decodable>(_ path: String, as _: T.Type) async throws -> T { try await get(path) }
}
