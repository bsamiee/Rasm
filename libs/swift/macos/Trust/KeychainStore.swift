internal import CoreFoundation
package import Errors
package import Foundation
public import LocalAuthentication
package import Security

// --- [SERVICES] ------------------------------------------------------------------------

public struct KeychainStore: Equatable, Hashable, Sendable {
    // --- [TYPES]

    public enum Protection: Equatable, Hashable, Sendable {
        case dataProtection
        case legacyLogin
    }

    public enum Accessibility: Equatable, Hashable, CaseIterable, Sendable {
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

    public enum InternetProtocol: Equatable, Hashable, CaseIterable, Sendable {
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

    public enum Item: Equatable, Hashable, Sendable {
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
                    ([
                        kSecClass as String: kSecClassInternetPassword,
                        kSecAttrServer as String: server,
                        kSecAttrAccount as String: account,
                        kSecAttrProtocol as String: proto?.rawValue,
                        kSecAttrPort as String: port,
                    ] as [String: Any?]).compactMapValues(\.self)
            }
        }
    }

    // --- [STATE]

    public var protection: Protection
    public var accessGroup: String?
    public var synchronizable: Bool

    public init(
        protection: Protection = .dataProtection,
        accessGroup: String? = nil,
        synchronizable: Bool = false,
    ) {
        (self.protection, self.accessGroup, self.synchronizable) = (protection, accessGroup, synchronizable)
    }

    public consuming func with<E: Error>(_ edit: (inout Self) throws(E) -> Void) throws(E) -> Self {
        try edit(&self)
        return self
    }

    // --- [OPERATIONS]

    public static func nonInteractiveContext() -> LAContext {
        let context = LAContext()
        context.interactionNotAllowed = true
        return context
    }

    package static func accessControl(
        accessibility: Accessibility = .whenUnlockedThisDeviceOnly,
        flags: SecAccessControlCreateFlags = [.biometryCurrentSet],
        subject: String = "access control",
    ) throws(DomainError<TrustReason>) -> SecAccessControl {
        var error: Unmanaged<CFError>?
        guard let control = unsafe SecAccessControlCreateWithFlags(kCFAllocatorDefault, accessibility.rawValue, flags, &error) else {
            let failure: CFError? = unsafe error?.takeRetainedValue()
            throw failure.map { cfError in DomainError<TrustReason>(subject: subject, cfError: cfError) }
                ?? DomainError<TrustReason>(subject: subject, status: errSecParam)
        }
        return control
    }

    package func read(_ item: Item, context: LAContext? = nil) throws(DomainError<TrustReason>) -> Data? {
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
            case (errSecSuccess, _): throw DomainError<TrustReason>(subject: item.subject, reason: .invalidData)
            case (errSecItemNotFound, _): nil
            default: throw DomainError<TrustReason>(subject: item.subject, status: status)
        }
    }

    package func save(
        _ data: Data,
        for item: Item,
        accessibility: Accessibility = .afterFirstUnlock,
        accessControlFlags: SecAccessControlCreateFlags? = nil,
        context: LAContext? = nil,
    ) throws(DomainError<TrustReason>) {
        let query = baseQuery(for: item, context: context)
        let protectionAttributes = try protectionAttributes(
            accessibility: accessibility,
            accessControlFlags: accessControlFlags,
            subject: item.subject,
        )
        let updates = [kSecValueData as String: data].merging(protectionAttributes) { _, rhs in rhs }
        let add = query.merging(updates) { _, rhs in rhs }
        switch SecItemAdd(add as CFDictionary, nil) {
            case errSecSuccess:
                return
            case errSecDuplicateItem:
                switch SecItemUpdate(query as CFDictionary, updates as CFDictionary) {
                    case errSecSuccess:
                        return
                    case errSecItemNotFound:
                        let retried = SecItemAdd(add as CFDictionary, nil)
                        guard retried == errSecSuccess else { throw DomainError<TrustReason>(subject: item.subject, status: retried) }
                    case let failed:
                        throw DomainError<TrustReason>(subject: item.subject, status: failed)
                }
            case let failed:
                throw DomainError<TrustReason>(subject: item.subject, status: failed)
        }
    }

    package func delete(_ item: Item, context: LAContext? = nil) throws(DomainError<TrustReason>) {
        let status: OSStatus = SecItemDelete(baseQuery(for: item, context: context) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw DomainError<TrustReason>(subject: item.subject, status: status) }
    }

    package func accounts(forService service: String, context: LAContext? = nil) throws(DomainError<TrustReason>) -> [String] {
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
                throw DomainError<TrustReason>(subject: service, reason: .invalidData)
            case (errSecItemNotFound, _):
                []
            default:
                throw DomainError<TrustReason>(subject: service, status: status)
        }
    }

    func protectionAttributes(
        accessibility: Accessibility,
        accessControlFlags: SecAccessControlCreateFlags?,
        subject: String,
    ) throws(DomainError<TrustReason>) -> [String: Any] {
        switch (protection, accessControlFlags) {
            case (.legacyLogin, _):
                [:]
            case (.dataProtection, let flags?):
                [kSecAttrAccessControl as String: try Self.accessControl(accessibility: accessibility, flags: flags, subject: subject)]
            case (.dataProtection, nil):
                [kSecAttrAccessible as String: accessibility.rawValue]
        }
    }

    func baseQuery(for item: Item, context: LAContext?, extra: [String: Any] = [:]) -> [String: Any] {
        mergingOptions(into: item.attributes().merging(extra) { _, rhs in rhs }, context: context)
    }

    private func mergingOptions(into base: [String: Any], context: LAContext?) -> [String: Any] {
        let optional: [String: Any?] = [
            kSecUseDataProtectionKeychain as String: protection == .dataProtection ? true : nil,
            kSecAttrAccessGroup as String: accessGroup,
            kSecAttrSynchronizable as String: synchronizable ? true : nil,
            kSecUseAuthenticationContext as String: context,
        ]
        return base.merging(optional.compactMapValues(\.self)) { _, rhs in rhs }
    }
}
