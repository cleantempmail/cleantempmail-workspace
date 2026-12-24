import CryptoKit
import Foundation

/// 一个授权服务（Cloudflare 或 Resend）。手机应用是「公开客户端」：没有密钥，用 PKCE 保证授权码只有本机能用
public struct OAuthProvider: Sendable, Equatable {
    public var name: String
    public var authorize: URL
    public var token: URL
    public var revoke: URL
    public var clientID: String
    public var redirectURI: String
    public var scopes: [String]
    /// ASWebAuthenticationSession 用来识别回调的网址协议。
    /// Cloudflare 只接受 https 的回调地址：先到推送中转，再由它跳到应用自己的协议，所以和 redirectURI 不一定相同
    public var callbackScheme: String

    public init(name: String, authorize: URL, token: URL, revoke: URL, clientID: String, redirectURI: String, callbackScheme: String? = nil, scopes: [String]) {
        self.name = name
        self.authorize = authorize
        self.token = token
        self.revoke = revoke
        self.clientID = clientID
        self.redirectURI = redirectURI
        self.callbackScheme = callbackScheme ?? String(redirectURI.prefix { $0 != ":" })
        self.scopes = scopes
    }
}

public struct OAuthTokens: Codable, Sendable, Equatable {
    public var accessToken: String
    public var refreshToken: String?
    public var expiresAt: Date
    public var scope: String?
}

/// 一次授权：打开 url，回调时用 state 和 verifier 核对
public struct AuthorizationRequest: Sendable {
    public let url: URL
    let state: String
    let verifier: String
}

public enum OAuthError: LocalizedError, Equatable {
    case cancelled
    case denied(String)
    case invalidCallback
    case expired
    case server(String)

    public var errorDescription: String? {
        switch self {
        case .cancelled: String(localized: "你取消了授权。", bundle: .app)
        case .denied(let why): String(localized: "授权没有完成：\(why)", bundle: .app)
        case .invalidCallback: String(localized: "授权返回的内容不完整，请再试一次。", bundle: .app)
        case .expired: String(localized: "授权已过期，请重新授权。", bundle: .app)
        case .server(let why): String(localized: "授权失败：\(why)", bundle: .app)
        }
    }
}

public struct OAuthClient: Sendable {
    public let provider: OAuthProvider
    let http: any HTTPTransport

    public init(provider: OAuthProvider, http: any HTTPTransport) {
        self.provider = provider
        self.http = http
    }

    public func newRequest() -> AuthorizationRequest {
        let state = Self.random(24)
        let verifier = Self.random(48)
        var parts = URLComponents(url: provider.authorize, resolvingAgainstBaseURL: false)!
        parts.queryItems = [
            .init(name: "response_type", value: "code"),
            .init(name: "client_id", value: provider.clientID),
            .init(name: "redirect_uri", value: provider.redirectURI),
            .init(name: "scope", value: provider.scopes.joined(separator: " ")),
            .init(name: "state", value: state),
            .init(name: "code_challenge", value: Self.challenge(for: verifier)),
            .init(name: "code_challenge_method", value: "S256"),
        ]
        return AuthorizationRequest(url: parts.url!, state: state, verifier: verifier)
    }

    /// 核对回调并换取凭证
    public func finish(_ request: AuthorizationRequest, callback: URL) async throws -> OAuthTokens {
        let items = URLComponents(url: callback, resolvingAgainstBaseURL: false)?.queryItems ?? []
        func value(_ name: String) -> String? { items.first { $0.name == name }?.value }
        guard value("state") == request.state else { throw OAuthError.invalidCallback }
        if let error = value("error") {
            throw error == "access_denied" ? OAuthError.cancelled : OAuthError.denied(value("error_description") ?? error)
        }
        guard let code = value("code"), !code.isEmpty else { throw OAuthError.invalidCallback }
        return try await exchange([
            ("grant_type", "authorization_code"),
            ("client_id", provider.clientID),
            ("code", code),
            ("redirect_uri", provider.redirectURI),
            ("code_verifier", request.verifier),
        ], keeping: nil)
    }

    public func refresh(_ tokens: OAuthTokens) async throws -> OAuthTokens {
        guard let refresh = tokens.refreshToken else { throw OAuthError.expired }
        return try await exchange([("grant_type", "refresh_token"), ("client_id", provider.clientID), ("refresh_token", refresh)], keeping: tokens)
    }

    /// 撤销授权。失败不影响本机：凭证已经从钥匙串删掉了
    public func revoke(_ tokens: OAuthTokens) async {
        let body = Form.encode([("client_id", provider.clientID), ("token", tokens.refreshToken ?? tokens.accessToken)])
        _ = try? await http.send(URLRequest("POST", provider.revoke, headers: Self.formHeaders, body: body))
    }

    private static let formHeaders = ["Content-Type": "application/x-www-form-urlencoded", "Accept": "application/json"]

    private func exchange(_ fields: [(String, String)], keeping old: OAuthTokens?) async throws -> OAuthTokens {
        struct Reply: Decodable {
            var access_token: String?
            var refresh_token: String?
            var expires_in: Double?
            var scope: String?
            var error: String?
            var error_description: String?
        }
        let (data, response) = try await http.send(URLRequest("POST", provider.token, headers: Self.formHeaders, body: Form.encode(fields)))
        let reply = try? JSONDecoder().decode(Reply.self, from: data)
        guard response.statusCode < 300, let access = reply?.access_token else {
            if reply?.error == "invalid_grant" { throw OAuthError.expired }
            throw OAuthError.server(reply?.error_description ?? reply?.error ?? "HTTP \(response.statusCode)")
        }
        return OAuthTokens(
            accessToken: access,
            refreshToken: reply?.refresh_token ?? old?.refreshToken,
            // 提前一分钟当作过期，避免请求发到一半失效
            expiresAt: Date().addingTimeInterval((reply?.expires_in ?? 3600) - 60),
            scope: reply?.scope ?? old?.scope
        )
    }

    static func challenge(for verifier: String) -> String { Data(SHA256.hash(data: Data(verifier.utf8))).base64URL }

    static func random(_ bytes: Int) -> String {
        var generator = SystemRandomNumberGenerator()
        return Data((0..<bytes).map { _ in UInt8.random(in: .min ... .max, using: &generator) }).base64URL
    }
}

extension Data {
    var base64URL: String {
        base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }
}

/// 保管一份授权：过期时自动换新。换新会让旧的 refresh token 作废，所以同一时间只允许换一次，换完立刻保存
public actor OAuthSession {
    private let client: OAuthClient
    private var tokens: OAuthTokens
    private let save: @Sendable (OAuthTokens) -> Void
    private var refreshing: Task<OAuthTokens, any Error>?

    public init(client: OAuthClient, tokens: OAuthTokens, save: @escaping @Sendable (OAuthTokens) -> Void = { _ in }) {
        self.client = client
        self.tokens = tokens
        self.save = save
    }

    public func accessToken() async throws -> String {
        if tokens.expiresAt > Date() { return tokens.accessToken }
        if let refreshing { return try await refreshing.value.accessToken }
        let task = Task { [client, tokens] in try await client.refresh(tokens) }
        refreshing = task
        defer { refreshing = nil }
        tokens = try await task.value
        save(tokens)
        return tokens.accessToken
    }

    public func revoke() async { await client.revoke(tokens) }
}
