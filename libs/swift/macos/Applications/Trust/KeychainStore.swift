package import Foundation
package import LocalAuthentication
package import Security

// --- [SERVICES] ------------------------------------------------------------------------

package enum KeychainStore: Hashable, Sendable {
    // --- [TYPES]

    package enum Accessibility: CaseIterable, Hashable, Sendable {
        case whenUnlocked
        case afterFirstUnlock
        case whenUnlockedThisDeviceOnly
        case afterFirstUnlockThisDeviceOnly
        case whenPasscodeSetThisDeviceOnly

        var constant: CFString {
            switch self {
            case .whenUnlocked: kSecAttrAccessibleWhenUnlocked
            case .afterFirstUnlock: kSecAttrAccessibleAfterFirstUnlock
            case .whenUnlockedThisDeviceOnly: kSecAttrAccessibleWhenUnlockedThisDeviceOnly
            case .afterFirstUnlockThisDeviceOnly: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            case .whenPasscodeSetThisDeviceOnly: kSecAttrAccessibleWhenPasscodeSetThisDeviceOnly
            }
        }

        package func accessControl(_ flags: SecAccessControlCreateFlags = [.biometryCurrentSet]) throws(ApplicationError) -> SecAccessControl {
            switch try obtain({ unsafe SecAccessControlCreateWithFlags(nil, constant, flags, $0) }) {
            case let control?: control
            case nil: throw .init(security: errSecParam)
            }
        }
    }

    package enum InternetProtocol: CaseIterable, Hashable, Sendable {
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

        var constant: CFString {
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

    package enum Item: Hashable, Sendable {
        case genericPassword(service: String, account: String)
        case internetPassword(server: String, account: String, `protocol`: InternetProtocol? = nil, port: Int? = nil)

        var attributes: [CFString: Any?] {
            switch self {
            case .genericPassword(let service, let account): [kSecClass: kSecClassGenericPassword, kSecAttrService: service, kSecAttrAccount: account]
            case .internetPassword(let server, let account, let proto, let port):
                [kSecClass: kSecClassInternetPassword, kSecAttrServer: server, kSecAttrAccount: account, kSecAttrProtocol: proto?.constant, kSecAttrPort: port]
            }
        }
    }

    // --- [STATE]

    case dataProtection(accessGroup: String? = nil, synchronizable: Bool = false)
    case fileBased

    // --- [OPERATIONS]

    package func read(_ item: Item, context: LAContext? = nil) throws(ApplicationError) -> Data? {
        try matching(item.attributes, [kSecReturnData: true, kSecMatchLimit: kSecMatchLimitOne], context: context)
    }

    package func accounts(forService service: String, context: LAContext? = nil) throws(ApplicationError) -> [String] {
        let items: [[String: Any]]? = try matching([kSecClass: kSecClassGenericPassword, kSecAttrService: service], [kSecReturnAttributes: true, kSecMatchLimit: kSecMatchLimitAll], context: context)
        return (items ?? []).compactMap { item in item[kSecAttrAccount as String] as? String }.sorted()
    }

    @discardableResult package func save(
        _ data: Data, for item: Item, accessibility: Accessibility = .afterFirstUnlock, accessControl flags: SecAccessControlCreateFlags? = nil, context: LAContext? = nil
    ) throws(ApplicationError) -> Bool {
        let match = query(item.attributes, context: context)
        let changes = try protection(accessibility, accessControl: flags).merging([kSecValueData: data]) { _, value in value }
        let entry = match.merging(changes) { _, value in value } as CFDictionary
        let (status, replaced): (OSStatus, Bool) =
            switch SecItemAdd(entry, nil) {
            case errSecDuplicateItem:
                switch SecItemUpdate(match as CFDictionary, changes as CFDictionary) {
                case errSecItemNotFound: (SecItemAdd(entry, nil), false)
                case let updated: (updated, true)
                }
            case let added: (added, false)
            }
        return switch status {
        case errSecSuccess: replaced
        case let failure: throw .init(security: failure)
        }
    }

    @discardableResult package func delete(_ item: Item, context: LAContext? = nil) throws(ApplicationError) -> Bool {
        switch SecItemDelete(query(item.attributes, context: context) as CFDictionary) {
        case errSecSuccess: true
        case errSecItemNotFound: false
        case let status: throw .init(security: status)
        }
    }

    func query(_ parts: [CFString: Any?]..., context: LAContext?) -> [CFString: Any] {
        let scope: [CFString: Any?] =
            switch self {
            case .dataProtection(let group, let synchronizable): [kSecUseDataProtectionKeychain: true, kSecAttrAccessGroup: group, kSecAttrSynchronizable: synchronizable]
            case .fileBased: [:]
            }
        return Dictionary((parts + [scope, [kSecUseAuthenticationContext: context]]).joined().compactMap { key, value in value.map { present in (key, present) } }) { _, value in value }
    }

    func protection(_ accessibility: Accessibility, accessControl flags: SecAccessControlCreateFlags?) throws(ApplicationError) -> [CFString: Any] {
        switch (self, flags) {
        case (.fileBased, _): [:]
        case (.dataProtection, nil): [kSecAttrAccessible: accessibility.constant]
        case (.dataProtection, let flags?): [kSecAttrAccessControl: try accessibility.accessControl(flags)]
        }
    }

    private func matching<Value>(_ attributes: [CFString: Any?], _ request: [CFString: Any?], context: LAContext?) throws(ApplicationError) -> Value? {
        switch copied({ (result: UnsafeMutablePointer<CFTypeRef?>) in unsafe SecItemCopyMatching(query(attributes, request, context: context) as CFDictionary, result) }) {
        case (errSecSuccess, let value as Value): value
        case (errSecSuccess, _): throw .init(.invalidData)
        case (errSecItemNotFound, _): nil
        case (let status, _): throw .init(security: status)
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension LAContext {
    package static var nonInteractive: LAContext {
        let context = LAContext()
        context.interactionNotAllowed = true
        return context
    }
}
