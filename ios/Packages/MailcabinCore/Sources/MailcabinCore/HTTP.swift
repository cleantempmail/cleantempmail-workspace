import Foundation

/// 发请求的唯一出口，测试时可以替换
public protocol HTTPTransport: Sendable {
    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse)
}

/// 不保存 Cookie 和缓存：授权凭证、邮件内容都不会落到系统的网络缓存里
public struct URLSessionTransport: HTTPTransport {
    private let session: URLSession

    public init(timeout: TimeInterval = 60) {
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieStorage = nil
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.timeoutIntervalForRequest = timeout
        config.waitsForConnectivity = false
        session = URLSession(configuration: config)
    }

    public func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        // 提交之后的跳转不跟：登录链接的会话就在跳转那一步的返回里
        let (data, response) = try await session.data(for: request, delegate: request.httpMethod == "POST" ? StayPut.shared : nil)
        guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        return (data, http)
    }
}

private final class StayPut: NSObject, URLSessionTaskDelegate, Sendable {
    static let shared = StayPut()
    func urlSession(_: URLSession, task _: URLSessionTask, willPerformHTTPRedirection _: HTTPURLResponse, newRequest _: URLRequest) async -> URLRequest? { nil }
}

extension URLRequest {
    init(_ method: String, _ url: URL, headers: [String: String] = [:], body: Data? = nil) {
        self.init(url: url)
        httpMethod = method
        for (name, value) in headers { setValue(value, forHTTPHeaderField: name) }
        httpBody = body
    }
}

enum Form {
    /// application/x-www-form-urlencoded
    static func encode(_ fields: [(String, String)]) -> Data {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        func escape(_ s: String) -> String { s.addingPercentEncoding(withAllowedCharacters: allowed) ?? "" }
        return Data(fields.map { "\(escape($0.0))=\(escape($0.1))" }.joined(separator: "&").utf8)
    }
}

/// multipart/form-data
struct Multipart {
    let boundary = "mailcabin-\(UUID().uuidString)"
    private(set) var data = Data()
    var contentType: String { "multipart/form-data; boundary=\(boundary)" }

    mutating func add(name: String, filename: String? = nil, type: String, body: Data) {
        var head = "--\(boundary)\r\nContent-Disposition: form-data; name=\"\(name)\""
        if let filename { head += "; filename=\"\(filename)\"" }
        head += "\r\nContent-Type: \(type)\r\n\r\n"
        data.append(Data(head.utf8))
        data.append(body)
        data.append(Data("\r\n".utf8))
    }

    func finished() -> Data { data + Data("--\(boundary)--\r\n".utf8) }
}

/// 网络不通、超时：换个时间重试就可能成功
public func isConnectivityError(_ error: any Error) -> Bool { error is URLError }
