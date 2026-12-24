import CryptoKit
import Foundation

/// 手机上的离线缓存：最近看过的列表、会话和正文。
/// 用系统的文件加密（锁屏后读不出来），不进 iCloud 备份；退出登录时全部删掉
public actor MailCache {
    private let directory: URL
    private let limit: Int

    public init(directory: URL? = nil, limit: Int = 600) {
        self.directory = directory ?? URL.applicationSupportDirectory.appending(path: "MailCache")
        self.limit = limit
    }

    public enum Kind: String, Sendable { case list, thread, sides, html, sidebar, avatar }

    private func file(_ kind: Kind, _ key: String) -> URL {
        let name = SHA256.hash(data: Data(key.utf8)).prefix(16).map { String(format: "%02x", $0) }.joined()
        return directory.appending(path: "\(kind.rawValue)-\(name)")
    }

    public func load<T: Decodable & Sendable>(_ kind: Kind, _ key: String, as _: T.Type = T.self) -> T? {
        guard let data = try? Data(contentsOf: file(kind, key)) else { return nil }
        return try? JSONDecoder().decode(T.self, from: data)
    }

    public func save(_ value: some Encodable & Sendable, _ kind: Kind, _ key: String) {
        guard let data = try? JSONEncoder().encode(value) else { return }
        save(data: data, kind, key)
    }

    public func data(_ kind: Kind, _ key: String) -> Data? { try? Data(contentsOf: file(kind, key)) }

    public func save(data: Data, _ kind: Kind, _ key: String) {
        prepare()
        var options: Data.WritingOptions = .atomic
        #if os(iOS)
        options.insert(.completeFileProtection)
        #endif
        try? data.write(to: file(kind, key), options: options)
        writes += 1
        if writes % 50 == 0 { prune() }
    }

    private var writes = 0
    private var prepared = false
    private func prepare() {
        guard !prepared else { return }
        prepared = true
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var url = directory
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? url.setResourceValues(values)
    }

    private func files() -> [(url: URL, date: Date, size: Int)] {
        let keys: Set<URLResourceKey> = [.contentModificationDateKey, .fileSizeKey]
        let urls = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: Array(keys))) ?? []
        return urls.map { url in
            let v = try? url.resourceValues(forKeys: keys)
            return (url, v?.contentModificationDate ?? .distantPast, v?.fileSize ?? 0)
        }
    }

    /// 只留最近用过的
    public func prune() {
        for old in files().sorted(by: { $0.date > $1.date }).dropFirst(limit) { try? FileManager.default.removeItem(at: old.url) }
    }

    public func size() -> Int { files().reduce(0) { $0 + $1.size } }

    public func clear() {
        try? FileManager.default.removeItem(at: directory)
        prepared = false
    }
}
