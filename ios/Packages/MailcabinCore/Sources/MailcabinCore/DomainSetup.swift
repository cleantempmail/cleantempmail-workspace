import Foundation

/// 接通收信之前的检查：这个域名现在的邮件去了哪里
public struct DomainCheck: Sendable, Equatable {
    /// 正在用的其他邮箱服务（MX 记录指向的地方），替换后那边就收不到信了
    public var otherMail: [String] = []
    /// 现在接收「所有地址」邮件的地方：转发地址，或另一个程序的名字
    public var currentCatchAll: String?
    public var needsConfirmation: Bool { !otherMail.isEmpty || currentCatchAll != nil }
}

public struct DomainInspector: Sendable {
    let api: CloudflareAPI
    let services: Services
    let http: any HTTPTransport

    public init(api: CloudflareAPI, services: Services, http: any HTTPTransport) {
        self.api = api
        self.services = services
        self.http = http
    }

    public func check(zone: CloudflareZone, worker: String?) async throws -> DomainCheck {
        struct Rule: Decodable {
            struct Action: Decodable { var type: String; var value: [String]? }
            var enabled: Bool?
            var actions: [Action]?
        }
        var out = DomainCheck()
        let mx: [DNSRecord] = try await api.get("zones/\(zone.id)/dns_records", ["type": "MX", "name": zone.name, "per_page": "100"])
        out.otherMail = mx.map(\.content).filter { !Self.isCloudflareMX($0) }
        let rule: Rule? = try? await api.get("zones/\(zone.id)/email/routing/rules/catch_all")
        if let rule, rule.enabled == true, let action = rule.actions?.first(where: { $0.type != "drop" }), action.value?.contains(where: { $0 == worker }) != true {
            out.currentCatchAll = action.value?.joined(separator: .nameSeparator) ?? action.type
        }
        return out
    }

    static func isCloudflareMX(_ host: String) -> Bool {
        let host = host.lowercased().trimmingCharacters(in: ["."])
        return host == "mx.cloudflare.net" || host.hasSuffix(".mx.cloudflare.net")
    }

    /// 外面的邮件服务器现在能不能查到这个域名的收信记录。
    /// Cloudflare 里配置好了不等于已经生效：刚注册的域名，注册局可能还没公布
    public func isLive(domain: String) async -> Bool {
        struct Reply: Decodable { struct Answer: Decodable { var type: Int; var data: String }; var Answer: [Answer]? }
        for resolver in services.resolvers {
            let url = resolver.appending(queryItems: [.init(name: "name", value: domain), .init(name: "type", value: "MX")])
            guard let (data, response) = try? await http.send(URLRequest("GET", url, headers: ["Accept": "application/dns-json"])), response.statusCode == 200,
                  let reply = try? JSONDecoder().decode(Reply.self, from: data)
            else { continue }
            if reply.Answer?.contains(where: { $0.type == 15 && Self.isCloudflareMX(String($0.data.split(separator: " ").last ?? "")) }) == true { return true }
        }
        return false
    }

    /// 给邮箱配一个自己域名下的网址（workers.dev 在有些地区打不开）。名字被占用就换一个，都不行就算了，不影响使用
    public func attachAddress(zone: CloudflareZone, deployment: Deployment) async -> URL? {
        struct Body: Encodable { var hostname, service, zone_id: String; var environment = "production" }
        struct Attached: Decodable { var hostname: String?; var service: String? }
        for prefix in ["mail", "mailcabin", "inbox"] {
            let host = "\(prefix).\(zone.name)"
            let path = "accounts/\(deployment.accountID)/workers/domains"
            guard let current: [Attached] = try? await api.get(path, ["hostname": host]) else { return nil }
            if let owner = current.first(where: { $0.hostname == host }) {
                if owner.service == deployment.worker { return URL(string: "https://\(host)") }
                continue
            }
            guard let records: [DNSRecord] = try? await api.get("zones/\(zone.id)/dns_records", ["name": host]), records.isEmpty else { continue }
            do {
                try await api.send("PUT", path, json: Body(hostname: host, service: deployment.worker, zone_id: zone.id))
                return URL(string: "https://\(host)")
            } catch let error as CloudflareError where error.isPermission {
                return nil
            } catch {
                continue
            }
        }
        return nil
    }
}
