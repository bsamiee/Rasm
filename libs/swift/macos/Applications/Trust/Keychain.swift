internal import Algorithms
internal import Concurrency
internal import Dispatch
internal import Encoding
public import Foundation
public import LocalAuthentication
public import Security

// --- [TYPES] ---------------------------------------------------------------------------

public enum Keychain: Equatable, Sendable {
    public enum Accessibility: CaseIterable, Hashable, Sendable {
        public enum Synchronized: CaseIterable, Hashable, Sendable {
            case whenUnlocked
            case afterFirstUnlock

            var attribute: CFString { (self == .whenUnlocked ? Accessibility.whenUnlocked : .afterFirstUnlock).attribute }
        }

        case whenUnlocked
        case afterFirstUnlock
        case whenUnlockedThisDeviceOnly
        case afterFirstUnlockThisDeviceOnly
        case whenPasscodeSetThisDeviceOnly

        var attribute: CFString {
            switch self {
            case .whenUnlocked: kSecAttrAccessibleWhenUnlocked
            case .afterFirstUnlock: kSecAttrAccessibleAfterFirstUnlock
            case .whenUnlockedThisDeviceOnly: kSecAttrAccessibleWhenUnlockedThisDeviceOnly
            case .afterFirstUnlockThisDeviceOnly: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            case .whenPasscodeSetThisDeviceOnly: kSecAttrAccessibleWhenPasscodeSetThisDeviceOnly
            }
        }

        public func accessControl(_ flags: SecAccessControlCreateFlags = .userPresence) throws(ApplicationError) -> SecAccessControl {
            try ApplicationError.require(obtain { unsafe SecAccessControlCreateWithFlags(nil, attribute, flags, $0) }, or: .init(security: errSecParam))
        }
    }

    public struct InternetProtocol: RawRepresentable, Hashable, Sendable {
        public static let ftp = Self(kSecAttrProtocolFTP)
        public static let ftps = Self(kSecAttrProtocolFTPS)
        public static let http = Self(kSecAttrProtocolHTTP)
        public static let https = Self(kSecAttrProtocolHTTPS)
        public static let httpProxy = Self(kSecAttrProtocolHTTPProxy)
        public static let httpsProxy = Self(kSecAttrProtocolHTTPSProxy)
        public static let imap = Self(kSecAttrProtocolIMAP)
        public static let imaps = Self(kSecAttrProtocolIMAPS)
        public static let ldap = Self(kSecAttrProtocolLDAP)
        public static let ldaps = Self(kSecAttrProtocolLDAPS)
        public static let pop3 = Self(kSecAttrProtocolPOP3)
        public static let pop3s = Self(kSecAttrProtocolPOP3S)
        public static let smb = Self(kSecAttrProtocolSMB)
        public static let smtp = Self(kSecAttrProtocolSMTP)
        public static let socks = Self(kSecAttrProtocolSOCKS)
        public static let ssh = Self(kSecAttrProtocolSSH)

        public let rawValue: String

        public init(rawValue: String) { self.rawValue = rawValue }
        public init(_ attribute: CFString) { rawValue = attribute as String }
    }

    public enum Scope: Hashable, Sendable {
        case service(String)
        case server(String, protocol: InternetProtocol? = nil, port: Int? = nil, path: String? = nil, securityDomain: String? = nil, authenticationType: String? = nil)

        var attributes: [CFString: Any?] {
            switch self {
            case .service(let name): [kSecClass: kSecClassGenericPassword, kSecAttrService: name]
            case .server(let name, let proto, let port, let path, let domain, let authentication):
                [
                    kSecClass: kSecClassInternetPassword, kSecAttrServer: name, kSecAttrProtocol: proto?.rawValue, kSecAttrPort: port, kSecAttrPath: path, kSecAttrSecurityDomain: domain,
                    kSecAttrAuthenticationType: authentication
                ]
            }
        }
    }

    public actor Authentication {
        private let context: LAContext
        private let queue = DispatchSerialQueue(label: #fileID, target: blockingCalls)

        public init(_ context: sending LAContext) { self.context = context }

        public nonisolated var unownedExecutor: UnownedSerialExecutor { unsafe queue.asUnownedSerialExecutor() }

        static func asking<Value: Sendable>(_ owner: Authentication?, _ call: @Sendable (LAContext?) throws(ApplicationError) -> Value) async throws(ApplicationError) -> Value {
            switch owner {
            case let owner?:
                try ApplicationError.checkCancellation()
                return try await owner.perform(call)
            case nil: return try await blocking { () throws(ApplicationError) in try call(nil) }
            }
        }

        private func perform<Value: Sendable>(_ call: @Sendable (LAContext?) throws(ApplicationError) -> Value) throws(ApplicationError) -> Value {
            try ApplicationError.checkCancellation()
            return try call(context)
        }

        public func invalidate() { context.invalidate() }
    }

    case dataProtection(accessGroup: String? = nil, accessibility: Accessibility = .afterFirstUnlock, authorization: SecAccessControlCreateFlags = [])
    case synchronized(accessGroup: String? = nil, accessibility: Accessibility.Synchronized = .afterFirstUnlock)
    case fileBased
}

extension Keychain {

    // --- [ITEMS]

    public func read(_ account: String, in scope: Scope, context: Authentication? = nil) async throws(ApplicationError) -> Data? {
        try await Authentication.asking(context) { context throws(ApplicationError) in
            try matching(query(scope, account: account, context: context), [kSecReturnData: true, kSecMatchLimit: kSecMatchLimitOne])
        }
    }

    public func accounts(in scope: Scope, context: Authentication? = nil) async throws(ApplicationError) -> [String] {
        try await Authentication.asking(context) { context throws(ApplicationError) in
            let items: [[String: Any]]? = try matching(query(scope, context: context), [kSecReturnAttributes: true, kSecMatchLimit: kSecMatchLimitAll])
            let accounts = try (items ?? []).map { item throws(ApplicationError) -> String? in try item.securityAttribute(kSecAttrAccount) }
            return Set(accounts.compacted()).sorted()
        }
    }

    @discardableResult public func save(_ secret: Data, for account: String, in scope: Scope, context: Authentication? = nil) async throws(ApplicationError) -> Bool {
        try await Authentication.asking(context) { context throws(ApplicationError) in
            let match = query(scope, account: account, context: context)
            let changes = try protection().merging([kSecValueData: secret]) { _, value in value }
            let item = match.merging(changes) { _, value in value } as CFDictionary
            return try Self.stored(add: { SecItemAdd(item, nil) }, update: { SecItemUpdate(match as CFDictionary, changes as CFDictionary) })
        }
    }

    @discardableResult public func delete(_ account: String, in scope: Scope, context: Authentication? = nil) async throws(ApplicationError) -> Bool {
        try await Authentication.asking(context) { context throws(ApplicationError) in
            let status = SecItemDelete(query(scope, account: account, context: context) as CFDictionary)
            try ApplicationError.require(status == errSecSuccess || status == errSecItemNotFound, .init(security: status))
            return status == errSecSuccess
        }
    }

    static func stored(add: () -> OSStatus, update: () -> OSStatus) throws(ApplicationError) -> Bool {
        let (status, replaced): (OSStatus, Bool) =
            switch add() {
            case errSecDuplicateItem:
                switch update() {
                case errSecItemNotFound: (add(), false)
                case let updated: (updated, true)
                }
            case let added: (added, false)
            }
        try ApplicationError.require(status == errSecSuccess, .init(security: status))
        return replaced
    }

    static func matched<Value>(_ answer: (result: OSStatus, value: CFTypeRef?)) throws(ApplicationError) -> Value? {
        switch answer {
        case (errSecSuccess, let value as Value): value
        case (errSecSuccess, _): throw .invalidData
        case (errSecItemNotFound, _): nil
        case (let status, _): throw .init(security: status)
        }
    }

    private func matching<Value>(_ query: [CFString: Any], _ request: [CFString: Any]) throws(ApplicationError) -> Value? {
        try Self.matched(copied { unsafe SecItemCopyMatching(query.merging(request) { _, value in value } as CFDictionary, $0) })
    }

    // --- [ATTRIBUTES]

    func query(_ scope: Scope, account: String? = nil, context: LAContext? = nil) -> [CFString: Any] {
        let keychain: [CFString: Any?] =
            switch self {
            case .dataProtection(let group, _, _): [kSecUseDataProtectionKeychain: true, kSecAttrAccessGroup: group]
            case .synchronized(let group, _): [kSecAttrSynchronizable: true, kSecAttrAccessGroup: group]
            case .fileBased: [:]
            }
        let item: [CFString: Any?] = [kSecAttrAccount: account, kSecUseAuthenticationContext: context]
        let fields = [scope.attributes, item, keychain].joined().lazy.compactMap { key, value in value.map { (key, $0) } }
        return Dictionary(uniqueKeysWithValues: fields)
    }

    func protection() throws(ApplicationError) -> [CFString: Any] {
        switch self {
        case .dataProtection(_, let accessibility, []): [kSecAttrAccessible: accessibility.attribute]
        case .dataProtection(_, let accessibility, let flags): [kSecAttrAccessControl: try accessibility.accessControl(flags)]
        case .synchronized(_, let accessibility): [kSecAttrAccessible: accessibility.attribute]
        case .fileBased: [:]
        }
    }
}
