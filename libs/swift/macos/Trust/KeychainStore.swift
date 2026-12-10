package import Foundation
package import LocalAuthentication
import Security

// --- [SERVICES] ------------------------------------------------------------------------

package struct KeychainStore: Equatable, Hashable, Sendable {
    // --- [TYPES]

    package enum Protection: Equatable, Hashable, Sendable {
        case dataProtection
        case legacyLogin
    }

    package enum Accessibility: Equatable, Hashable, CaseIterable, Sendable {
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

    package enum InternetProtocol: Equatable, Hashable, CaseIterable, Sendable {
        case ftp
        case ftpAccount
        case http
        case irc
        case nntp
        case pop3
        case smtp
        case socks
        case imap
        case ldap
        case appleTalk
        case afp
        case telnet
        case ssh
        case ftps
        case https
        case httpProxy
        case httpsProxy
        case ftpProxy
        case smb
        case rtsp
        case rtspProxy
        case daap
        case eppc
        case ipp
        case nntps
        case ldaps
        case telnets
        case imaps
        case ircs
        case pop3s

        var rawValue: CFString {
            switch self {
                case .ftp: kSecAttrProtocolFTP
                case .ftpAccount: kSecAttrProtocolFTPAccount
                case .http: kSecAttrProtocolHTTP
                case .irc: kSecAttrProtocolIRC
                case .nntp: kSecAttrProtocolNNTP
                case .pop3: kSecAttrProtocolPOP3
                case .smtp: kSecAttrProtocolSMTP
                case .socks: kSecAttrProtocolSOCKS
                case .imap: kSecAttrProtocolIMAP
                case .ldap: kSecAttrProtocolLDAP
                case .appleTalk: kSecAttrProtocolAppleTalk
                case .afp: kSecAttrProtocolAFP
                case .telnet: kSecAttrProtocolTelnet
                case .ssh: kSecAttrProtocolSSH
                case .ftps: kSecAttrProtocolFTPS
                case .https: kSecAttrProtocolHTTPS
                case .httpProxy: kSecAttrProtocolHTTPProxy
                case .httpsProxy: kSecAttrProtocolHTTPSProxy
                case .ftpProxy: kSecAttrProtocolFTPProxy
                case .smb: kSecAttrProtocolSMB
                case .rtsp: kSecAttrProtocolRTSP
                case .rtspProxy: kSecAttrProtocolRTSPProxy
                case .daap: kSecAttrProtocolDAAP
                case .eppc: kSecAttrProtocolEPPC
                case .ipp: kSecAttrProtocolIPP
                case .nntps: kSecAttrProtocolNNTPS
                case .ldaps: kSecAttrProtocolLDAPS
                case .telnets: kSecAttrProtocolTelnetS
                case .imaps: kSecAttrProtocolIMAPS
                case .ircs: kSecAttrProtocolIRCS
                case .pop3s: kSecAttrProtocolPOP3S
            }
        }
    }

    package enum Item: Equatable, Hashable, Sendable {
        case genericPassword(service: String, account: String)
        case internetPassword(server: String, account: String, `protocol`: InternetProtocol? = nil, port: Int? = nil)

        var subject: String {
            switch self {
                case .genericPassword(let service, let account): "\(service)/\(account)"
                case .internetPassword(let server, let account, _, _): "\(server)/\(account)"
            }
        }

        func attributes() -> [String: Any] {
            switch self {
                case .genericPassword(let service, let account):
                    [
                        kSecClass as String: kSecClassGenericPassword,
                        kSecAttrService as String: service,
                        kSecAttrAccount as String: account,
                    ]
                case .internetPassword(let server, let account, let proto, let port):
                    [
                        kSecClass as String: kSecClassInternetPassword as Any,
                        kSecAttrServer as String: server,
                        kSecAttrAccount as String: account,
                        kSecAttrProtocol as String: proto?.rawValue as Any?,
                        kSecAttrPort as String: port as Any?,
                    ].compactMapValues(\.self)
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

    package func read(_ item: Item, context: LAContext? = nil) throws(TrustError) -> Data? {
        let query = baseQuery(
            for: item,
            context: context,
            extra: [
                kSecReturnData as String: true,
                kSecMatchLimit as String: kSecMatchLimitOne,
            ],
        )
        var result: CFTypeRef?
        let status: OSStatus = unsafe SecItemCopyMatching(query as CFDictionary, &result)
        return switch (status, result) {
            case (errSecSuccess, let data as Data): data
            case (errSecSuccess, _): throw TrustError(subject: item.subject, reason: .invalidData)
            case (errSecItemNotFound, _): nil
            default: throw TrustError(subject: item.subject, status: status)
        }
    }

    package func save(_ data: Data, for item: Item, accessibility: Accessibility = .afterFirstUnlock, context: LAContext? = nil) throws(TrustError) {
        let query = baseQuery(for: item, context: context)
        let accessibilityAttributes: [String: Any] = options.protection == .dataProtection ? [kSecAttrAccessible as String: accessibility.rawValue] : [:]
        let updates = [kSecValueData as String: data].merging(accessibilityAttributes) { _, rhs in rhs }
        let add = query.merging(updates) { _, rhs in rhs }
        let added: OSStatus = SecItemAdd(add as CFDictionary, nil)
        guard added != errSecSuccess else { return }
        guard added == errSecDuplicateItem else { throw TrustError(subject: item.subject, status: added) }
        let updated: OSStatus = SecItemUpdate(query as CFDictionary, updates as CFDictionary)
        guard updated != errSecSuccess else { return }
        guard updated == errSecItemNotFound else { throw TrustError(subject: item.subject, status: updated) }
        let retried: OSStatus = SecItemAdd(add as CFDictionary, nil)
        guard retried == errSecSuccess else { throw TrustError(subject: item.subject, status: retried) }
    }

    package func delete(_ item: Item, context: LAContext? = nil) throws(TrustError) {
        let status: OSStatus = SecItemDelete(baseQuery(for: item, context: context) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw TrustError(subject: item.subject, status: status) }
    }

    package func accounts(forService service: String, context: LAContext? = nil) throws(TrustError) -> [String] {
        let query = mergingOptions(
            into: [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: service,
                kSecReturnAttributes as String: true,
                kSecMatchLimit as String: kSecMatchLimitAll,
            ],
            context: context,
        )
        var result: CFTypeRef?
        let status: OSStatus = unsafe SecItemCopyMatching(query as CFDictionary, &result)
        return switch (status, result) {
            case (errSecSuccess, let items as [[String: Any]]):
                items.compactMap { item in item[kSecAttrAccount as String] as? String }.sorted()
            case (errSecSuccess, _):
                throw TrustError(subject: service, reason: .invalidData)
            case (errSecItemNotFound, _):
                []
            default:
                throw TrustError(subject: service, status: status)
        }
    }

    func baseQuery(for item: Item, context: LAContext?, extra: [String: Any] = [:]) -> [String: Any] {
        mergingOptions(into: item.attributes().merging(extra) { _, rhs in rhs }, context: context)
    }

    private func mergingOptions(into base: [String: Any], context: LAContext?) -> [String: Any] {
        let optional: [String: Any?] = [
            kSecUseDataProtectionKeychain as String: options.protection == .dataProtection ? true : nil,
            kSecAttrAccessGroup as String: options.accessGroup,
            kSecAttrSynchronizable as String: options.synchronizable ? true : nil,
            kSecUseAuthenticationContext as String: context,
        ]
        return base.merging(optional.compactMapValues(\.self)) { _, rhs in rhs }
    }
}
