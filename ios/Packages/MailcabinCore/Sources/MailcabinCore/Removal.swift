import Foundation

/// 把应用建的东西从用户的 Cloudflare 账户里全部删掉。邮件也会一起删除，不能恢复
extension Deployer {
    public enum RemovalStage: Int, Sendable, CaseIterable { case routing, files, program }

    /// 每一步都可以重复执行：中途失败后再点一次会接着删。邮箱程序最后删，因为要靠它找到其他东西
    public func remove(_ deployment: Deployment, mailbox: MailboxClient, progress: @Sendable (RemovalStage) -> Void = { _ in }) async throws {
        let account = deployment.accountID
        // 再确认一次是应用自己部署的，绝不删用户的其他程序
        guard deployment.isManaged, let existing = try await ownDeployment(account, deployment.worker) else { return }

        // 1. 域名恢复原来的收信设置，删掉邮箱自己的网址
        progress(.routing)
        // 数据库还在才需要处理域名（上次删到一半的，域名那时已经恢复过）。
        // 有一个没恢复好就停下：原来的收信设置备份在数据库里，不能先删
        if let id = existing.binding("DB").flatMap({ $0.database_id ?? $0.id }), try await databaseExists(account, id) {
            for domain in try await mailbox.domains() { try await mailbox.removeDomain(domain.name, releaseResend: false) }
        }
        struct Attached: Decodable { var id: String }
        let hosts: [Attached] = try await api.get("accounts/\(account)/workers/domains", ["service": deployment.worker])
        for host in hosts { try await delete("accounts/\(account)/workers/domains/\(host.id)") }

        // 2. 邮件原文、附件、数据库
        progress(.files)
        if let bucket = existing.binding("MAIL")?.bucket_name {
            while try await !mailbox.erase() {}
            try await delete("accounts/\(account)/r2/buckets/\(bucket)")
        }
        if let kv = existing.binding("KV")?.namespace_id { try await delete("accounts/\(account)/storage/kv/namespaces/\(kv)") }
        for name in ["BLOBS", "DB"] {
            if let id = existing.binding(name).flatMap({ $0.database_id ?? $0.id }) { try await delete("accounts/\(account)/d1/database/\(id)") }
        }

        // 3. 邮箱程序
        progress(.program)
        try await delete("accounts/\(account)/workers/scripts/\(deployment.worker)", ["force": "true"])
    }

    private func ownDeployment(_ account: String, _ worker: String) async throws -> Existing? {
        struct Settings: Decodable { var bindings: [Binding]? }
        do {
            let settings: Settings = try await api.get("accounts/\(account)/workers/scripts/\(worker)/settings")
            let bindings = settings.bindings ?? []
            return bindings.contains { $0.name == "DEPLOYED_BY" && $0.text == Self.marker } ? Existing(worker: worker, bindings: bindings) : nil
        } catch let error as CloudflareError where error.status == 404 {
            return nil // 已经删完了
        }
    }

    private func databaseExists(_ account: String, _ id: String) async throws -> Bool {
        do {
            let _: CloudflareAPI.Ignored = try await api.get("accounts/\(account)/d1/database/\(id)")
            return true
        } catch let error as CloudflareError where error.status == 404 { return false }
    }

    /// 已经不在的算删好了
    private func delete(_ path: String, _ query: [String: String] = [:]) async throws {
        do {
            let _: (result: CloudflareAPI.Ignored, pages: Int) = try await api.call("DELETE", path, query: query)
        } catch let error as CloudflareError where error.status == 404 {}
    }
}

extension MailboxClient {
    /// 清空存储桶，返回是否已经清空
    func erase() async throws -> Bool {
        struct Body: Encodable { var confirm = "erase" }
        struct Reply: Decodable { var done: Bool }
        let reply: Reply = try await call("POST", "api/system/erase", json: Body())
        return reply.done
    }
}
