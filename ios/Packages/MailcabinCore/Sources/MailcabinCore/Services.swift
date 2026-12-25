import Foundation

/// 应用要连接的外部地址。开发时整套换成本地的假 Cloudflare（见 ios/dev/fake-cloudflare.mjs）
public struct Services: Sendable {
    public var cloudflareAPI: URL
    public var cloudflareAuthorize: URL
    public var cloudflareToken: URL
    public var cloudflareRevoke: URL
    public var resend: URL
    /// 查公共 DNS（DoH，JSON 格式）。依次尝试，有一个查到就算生效
    public var resolvers: [URL]
    /// 部署后的邮箱地址：<Worker 名>.<账户子域>.workers.dev
    public var mailboxURL: @Sendable (_ worker: String, _ subdomain: String) -> URL
    /// 邮箱用自己的域名时的网址
    public var customURL: @Sendable (_ host: String) -> URL

    public static let production = Services(
        cloudflareAPI: URL(string: "https://api.cloudflare.com/client/v4")!,
        cloudflareAuthorize: URL(string: "https://dash.cloudflare.com/oauth2/auth")!,
        cloudflareToken: URL(string: "https://dash.cloudflare.com/oauth2/token")!,
        cloudflareRevoke: URL(string: "https://dash.cloudflare.com/oauth2/revoke")!,
        resend: URL(string: "https://api.resend.com")!,
        resolvers: [URL(string: "https://cloudflare-dns.com/dns-query")!, URL(string: "https://dns.google/resolve")!],
        mailboxURL: { URL(string: "https://\($0).\($1).workers.dev")! },
        customURL: { URL(string: "https://\($0)")! }
    )

    /// 本地模拟环境：mailbox 端口固定是 origin 端口 + 1
    public static func fake(origin: URL) -> Services {
        var mailbox = URLComponents(url: origin, resolvingAgainstBaseURL: false)!
        mailbox.port = (origin.port ?? 8787) + 1
        let mailboxURL = mailbox.url!
        return Services(
            cloudflareAPI: origin.appending(path: "client/v4"),
            cloudflareAuthorize: origin.appending(path: "oauth2/auth"),
            cloudflareToken: origin.appending(path: "oauth2/token"),
            cloudflareRevoke: origin.appending(path: "oauth2/revoke"),
            resend: origin.appending(path: "resend"),
            resolvers: [origin.appending(path: "dns-query")],
            mailboxURL: { _, _ in mailboxURL }, customURL: { _ in mailboxURL }
        )
    }
}
