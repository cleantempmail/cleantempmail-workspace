import Foundation
import Security

/// 钥匙串里的一项。group：主应用和通知扩展共用的分组
public struct KeychainItem<Value: Codable & Sendable>: Sendable {
    let service: String
    let account: String
    let group: String?

    public init(service: String, account: String, group: String? = nil) {
        self.service = service
        self.account = account
        self.group = group
    }

    private var query: [String: Any] {
        var q: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service, kSecAttrAccount as String: account]
        if let group { q[kSecAttrAccessGroup as String] = group }
        #if os(macOS)
        q[kSecUseDataProtectionKeychain as String] = false
        #endif
        return q
    }

    public func load() -> Value? {
        var q = query
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var out: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let data = out as? Data else { return nil }
        return try? JSONDecoder().decode(Value.self, from: data)
    }

    /// 只留在本机（不进 iCloud 和备份）；锁屏时通知扩展也要能读，所以是「首次解锁后可用」
    @discardableResult
    public func save(_ value: Value) -> Bool {
        guard let data = try? JSONEncoder().encode(value) else { return false }
        let attributes: [String: Any] = [kSecValueData as String: data, kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly]
        let updated = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if updated == errSecSuccess { return true }
        return SecItemAdd(query.merging(attributes) { $1 } as CFDictionary, nil) == errSecSuccess
    }

    public func delete() { SecItemDelete(query as CFDictionary) }
}
