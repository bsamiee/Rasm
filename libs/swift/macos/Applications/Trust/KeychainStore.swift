package import CasePaths
package import Encoding
package import Foundation
package import LocalAuthentication
package import Security

// --- [SERVICES] ------------------------------------------------------------------------

@CasePathable @dynamicMemberLookup package enum KeychainStore: Hashable, Sendable {
    // --- [TYPES]

    package enum Accessibility: CaseIterable, Hashable, Sendable {
        case whenUnlocked, afterFirstUnlock, whenUnlockedThisDeviceOnly, afterFirstUnlockThisDeviceOnly, whenPasscodeSetThisDeviceOnly

        var constant: CFString {
            switch self {
            case .whenUnlocked: kSecAttrAccessibleWhenUnlocked
            case .afterFirstUnlock: kSecAttrAccessibleAfterFirstUnlock
            case .whenUnlockedThisDeviceOnly: kSecAttrAccessibleWhenUnlockedThisDeviceOnly
            case .afterFirstUnlockThisDeviceOnly: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            case .whenPasscodeSetThisDeviceOnly: kSecAttrAccessibleWhenPasscodeSetThisDeviceOnly
            }
        }

        package func accessControl(_ flags: SecAccessControlCreateFlags = [.biometryCurrentSet], subject: String = "access control") throws(DomainError<TrustReason>) -> SecAccessControl {
            switch try obtain(subject, { unsafe SecAccessControlCreateWithFlags(nil, constant, flags, $0) }) {
            case let control?: control
            case nil: throw .init(subject: subject, status: errSecParam)
            }
        }
    }

    package enum InternetProtocol: CaseIterable, Hashable, Sendable {
        case ftp, ftpAccount, http, irc, nntp, pop3, smtp, socks, imap, ldap, appleTalk, afp, telnet, ssh, ftps, https, httpProxy, httpsProxy, ftpProxy, smb, rtsp, rtspProxy, daap, eppc, ipp, nntps,
            ldaps, telnets, imaps, ircs, pop3s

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

        var subject: String {
            switch self {
            case .genericPassword(let owner, let account), .internetPassword(let owner, let account, _, _): "\(owner)/\(account)"
            }
        }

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

    package consuming func with<E: Error>(_ edit: (inout Self) throws(E) -> Void) throws(E) -> Self {
        try edit(&self)
        return self
    }

    // --- [OPERATIONS]

    package func read(_ item: Item, context: LAContext? = nil) throws(DomainError<TrustReason>) -> Data? {
        try matching(item.attributes, [kSecReturnData: true, kSecMatchLimit: kSecMatchLimitOne], context: context, subject: item.subject)
    }

    package func accounts(forService service: String, context: LAContext? = nil) throws(DomainError<TrustReason>) -> [String] {
        let items: [[String: Any]]? = try matching(
            [kSecClass: kSecClassGenericPassword, kSecAttrService: service], [kSecReturnAttributes: true, kSecMatchLimit: kSecMatchLimitAll], context: context, subject: service)
        return (items ?? []).compactMap { item in item[kSecAttrAccount as String] as? String }.sorted()
    }

    @discardableResult package func save(
        _ data: Data, for item: Item, accessibility: Accessibility = .afterFirstUnlock, accessControl flags: SecAccessControlCreateFlags? = nil, context: LAContext? = nil
    ) throws(DomainError<TrustReason>) -> Bool {
        let match = query(item.attributes, context: context)
        let changes = try protection(accessibility, accessControl: flags, subject: item.subject).merging([kSecValueData: data]) { _, value in value }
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
        case let failure: throw .init(subject: item.subject, status: failure)
        }
    }

    @discardableResult package func delete(_ item: Item, context: LAContext? = nil) throws(DomainError<TrustReason>) -> Bool {
        switch SecItemDelete(query(item.attributes, context: context) as CFDictionary) {
        case errSecSuccess: true
        case errSecItemNotFound: false
        case let status: throw .init(subject: item.subject, status: status)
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

    func protection(_ accessibility: Accessibility, accessControl flags: SecAccessControlCreateFlags?, subject: String) throws(DomainError<TrustReason>) -> [CFString: Any] {
        switch (self, flags) {
        case (.fileBased, _): [:]
        case (.dataProtection, nil): [kSecAttrAccessible: accessibility.constant]
        case (.dataProtection, let flags?): [kSecAttrAccessControl: try accessibility.accessControl(flags, subject: subject)]
        }
    }

    private func matching<Value>(_ attributes: [CFString: Any?], _ request: [CFString: Any?], context: LAContext?, subject: String) throws(DomainError<TrustReason>) -> Value? {
        switch copied({ (result: UnsafeMutablePointer<CFTypeRef?>) in unsafe SecItemCopyMatching(query(attributes, request, context: context) as CFDictionary, result) }) {
        case (errSecSuccess, let value as Value): value
        case (errSecSuccess, _): throw .init(subject: subject, reason: .invalidData)
        case (errSecItemNotFound, _): nil
        case let (status, _): throw .init(subject: subject, status: status)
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
