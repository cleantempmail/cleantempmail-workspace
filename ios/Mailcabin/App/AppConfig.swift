import Foundation
import MailcabinCore

struct AppConfig: Sendable {
    var services: Services
    var cloudflareClientID: String
    var pushRelay: URL?
    /// 应用自己的网址协议，授权完成后跳回来用
    let callbackScheme = "com.cleantempmail.mailcabin"
    let resendRedirect = "com.cleantempmail.mailcabin:/oauth/resend"

    static let current: AppConfig = {
        func value(_ key: String) -> String? {
            let v = Bundle.main.object(forInfoDictionaryKey: key) as? String
            return v?.isEmpty == false ? v : nil
        }
        #if DEBUG
        if let fake = ProcessInfo.processInfo.environment["MAILCABIN_FAKE"].flatMap(URL.init(string:)) {
            return AppConfig(services: .fake(origin: fake), cloudflareClientID: "dev-client", pushRelay: fake.appending(path: "relay"))
        }
        #endif
        return AppConfig(services: .production, cloudflareClientID: value("CloudflareClientID") ?? "", pushRelay: value("PushRelayURL").flatMap(URL.init(string:)))
    }()

    /// 能不能授权开通新邮箱：还没有配置授权应用的测试版只能连接已有的邮箱
    var canOpenMailbox: Bool { !cloudflareClientID.isEmpty && pushRelay != nil }

    var cloudflare: OAuthProvider {
        OAuthProvider(
            name: "Cloudflare", authorize: services.cloudflareAuthorize, token: services.cloudflareToken, revoke: services.cloudflareRevoke,
            clientID: cloudflareClientID, redirectURI: pushRelay?.appending(path: "oauth/cloudflare").absoluteString ?? "", callbackScheme: callbackScheme, scopes: CloudflareScopes.all
        )
    }
}
