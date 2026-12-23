import Foundation
import MailcabinCore

struct AppConfig: Sendable {
    var services: Services
    var cloudflareClientID: String
    var pushRelay: URL?
    let cloudflareRedirect = "com.cleantempmail.mailcabin:/oauth/cloudflare"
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
    var canOpenMailbox: Bool { !cloudflareClientID.isEmpty }

    var cloudflare: OAuthProvider {
        OAuthProvider(
            name: "Cloudflare", authorize: services.cloudflareAuthorize, token: services.cloudflareToken, revoke: services.cloudflareRevoke,
            clientID: cloudflareClientID, redirectURI: cloudflareRedirect, scopes: CloudflareScopes.all
        )
    }
}
