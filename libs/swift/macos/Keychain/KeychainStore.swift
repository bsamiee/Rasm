package import Foundation
package import LocalAuthentication
import Security

// --- [SERVICES] ------------------------------------------------------------------------

package struct KeychainStore: Equatable, Hashable, Sendable {
    // --- [TYPES]

    package enum Protection: Equatable, Sendable {
        case dataProtection
        case legacyLogin
    }

    package enum Accessibility: Equatable, Sendable {
        case whenUnlocked
        case afterFirstUnlock
        case whenUnlockedThisDeviceOnly
        case afterFirstUnlockThisDeviceOnly
        case whenPasscodeSetThisDeviceOnly

        var rawValue: CFString {
            switch self {
                case .whenUnlocked: kSecAttrAccessibleWhenUnlocked
                case .afterFirstUnlock: kSecAttrAccessibleAfterFirstUnlock
                case .whenUnlockedThisDeviceOnly: kSecAttrAccessibleWhenUnlockedThisDeviceOnly
                case .afterFirstUnlockThisDeviceOnly: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
                case .whenPasscodeSetThisDeviceOnly: kSecAttrAccessibleWhenPasscodeSetThisDeviceOnly
            }
        }
    }

    package enum Item: Equatable, Hashable, Sendable {
        case genericPassword(service: String, account: String)
        case internetPassword(server: String, account: String, protocol: String? = nil, port: Int? = nil)

        var subject: String {
            switch self {
                case .genericPassword(let service, let account): "\(service)/\(account)"
                case .internetPassword(let server, let account, _, _): "\(server)/\(account)"
            }
        }

        func attributes() -> [String: Any] {
            switch self {
                case .genericPassword(let service, let account):
                    return [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service, kSecAttrAccount as String: account]
                case .internetPassword(let server, let account, let proto, let port):
                    var query: [String: Any] = [kSecClass as String: kSecClassInternetPassword, kSecAttrServer as String: server, kSecAttrAccount as String: account]
                    if let proto { query[kSecAttrProtocol as String] = proto }
                    if let port { query[kSecAttrPort as String] = port }
                    return query
            }
        }
    }

    package struct Options: Equatable, Hashable, Sendable {
        package var protection: Protection
        package var accessGroup: String?
        package var synchronizable: Bool

        package init(
            protection: Protection = .dataProtection,
            accessGroup: String? = nil,
            synchronizable: Bool = false,
        ) {
            (self.protection, self.accessGroup, self.synchronizable) = (protection, accessGroup, synchronizable)
        }
    }

    // --- [STATE]

    package let options: Options

    package init(options: Options = Options()) {
        self.options = options
    }

    // --- [OPERATIONS]

    package func read(_ item: Item, context: LAContext? = nil) throws(KeychainFailure) -> Data? {
        var query = baseQuery(for: item, context: context)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status: OSStatus = unsafe SecItemCopyMatching(query as CFDictionary, &result)
        switch status {
            case errSecSuccess:
                guard let data = result as? Data else { throw KeychainFailure(subject: item.subject, reason: .invalidData) }
                return data
            case errSecItemNotFound:
                return nil
            default:
                throw KeychainFailure(subject: item.subject, status: status)
        }
    }

    package func save(_ data: Data, for item: Item, accessibility: Accessibility = .afterFirstUnlock, context: LAContext? = nil) throws(KeychainFailure) {
        let query = baseQuery(for: item, context: context)
        var add = query
        add[kSecValueData as String] = data
        if options.protection == .dataProtection { add[kSecAttrAccessible as String] = accessibility.rawValue }
        let added: OSStatus = SecItemAdd(add as CFDictionary, nil)
        guard added != errSecSuccess else { return }
        guard added == errSecDuplicateItem else { throw KeychainFailure(subject: item.subject, status: added) }
        var updates: [String: Any] = [kSecValueData as String: data]
        if options.protection == .dataProtection { updates[kSecAttrAccessible as String] = accessibility.rawValue }
        let updated: OSStatus = SecItemUpdate(query as CFDictionary, updates as CFDictionary)
        guard updated != errSecSuccess else { return }
        if updated == errSecItemNotFound {
            let retried: OSStatus = SecItemAdd(add as CFDictionary, nil)
            guard retried == errSecSuccess else { throw KeychainFailure(subject: item.subject, status: retried) }
            return
        }
        throw KeychainFailure(subject: item.subject, status: updated)
    }

    package func delete(_ item: Item, context: LAContext? = nil) throws(KeychainFailure) {
        let status: OSStatus = SecItemDelete(baseQuery(for: item, context: context) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw KeychainFailure(subject: item.subject, status: status) }
    }

    package func accounts(forService service: String, context: LAContext? = nil) throws(KeychainFailure) -> [String] {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecReturnAttributes as String: true,
            kSecMatchLimit as String: kSecMatchLimitAll,
        ]
        applyOptions(to: &query, context: context)
        var result: CFTypeRef?
        let status: OSStatus = unsafe SecItemCopyMatching(query as CFDictionary, &result)
        switch status {
            case errSecSuccess:
                guard let items = result as? [[String: Any]] else { throw KeychainFailure(subject: service, reason: .invalidData) }
                return items.compactMap { item in item[kSecAttrAccount as String] as? String }.sorted()
            case errSecItemNotFound:
                return []
            default:
                throw KeychainFailure(subject: service, status: status)
        }
    }

    private func baseQuery(for item: Item, context: LAContext?) -> [String: Any] {
        var query = item.attributes()
        applyOptions(to: &query, context: context)
        return query
    }

    private func applyOptions(to query: inout [String: Any], context: LAContext?) {
        if options.protection == .dataProtection { query[kSecUseDataProtectionKeychain as String] = true }
        if let accessGroup = options.accessGroup { query[kSecAttrAccessGroup as String] = accessGroup }
        if options.synchronizable { query[kSecAttrSynchronizable as String] = true }
        if let context { query[kSecUseAuthenticationContext as String] = context }
    }
}
