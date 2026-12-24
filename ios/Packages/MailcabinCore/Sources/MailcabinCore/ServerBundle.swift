import Foundation

/// 应用自带的邮箱服务（由 ios/scripts/bundle-server.mjs 生成）
public struct ServerBundle: Sendable {
    public struct Asset: Decodable, Sendable {
        public var path: String
        public var hash: String
        public var size: Int
        public var type: String
    }
    public struct Manifest: Decodable, Sendable {
        public var version: String
        public var compatibilityDate: String
        public var compatibilityFlags: [String]
        public var crons: [String]
        public var notFoundHandling: String?
        public var runWorkerFirst: [String]
        public var headers: String?
        public var assets: [Asset]
        public var migrations: [String]
    }

    public let manifest: Manifest
    let directory: URL

    public init(directory: URL) throws {
        self.directory = directory
        manifest = try JSONDecoder().decode(Manifest.self, from: Data(contentsOf: directory.appending(path: "manifest.json")))
    }

    /// 网页版的一个文本文件
    public func file(_ path: String) -> String? {
        manifest.assets.first { $0.path == path }.flatMap { try? asset($0.hash) }.map { String(decoding: $0, as: UTF8.self) }
    }

    func worker() throws -> Data { try Data(contentsOf: directory.appending(path: "worker.js")) }
    func asset(_ hash: String) throws -> Data { try Data(contentsOf: directory.appending(path: "assets/\(hash)")) }
    func migration(_ name: String) throws -> String { try String(contentsOf: directory.appending(path: "migrations/\(name)"), encoding: .utf8) }
}
