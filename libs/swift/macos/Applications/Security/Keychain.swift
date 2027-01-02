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

        public func accessControl(_ flags: SecAccessControlCreateFlags = .userPresence) throws(SecurityError) -> SecAccessControl {
            try SecurityError.require(obtain { unsafe SecAccessControlCreateWithFlags(nil, attribute, flags, $0) }, or: SecurityError(errSecParam))
        }
    }

    public struct Scope: Hashable, Sendable {
        private let fields: [String: String]
        private let port: UInt16?

        private init(_ attributes: [CFString: String?], port: UInt16? = nil) {
            fields = Dictionary(uniqueKeysWithValues: attributes.compactMapValues(\.self).map { key, value in (key as String, value) })
            self.port = port
        }

        public static func service(_ name: String) -> Self { Self([kSecClass: kSecClassGenericPassword as String, kSecAttrService: name]) }

        public static func server(
            _ name: String, protocol transport: CFString? = nil, port: UInt16? = nil, path: String? = nil, securityDomain: String? = nil, authenticationType: CFString? = nil
        ) -> Self {
            Self(
                [
                    kSecClass: kSecClassInternetPassword as String, kSecAttrServer: name, kSecAttrProtocol: transport as String?, kSecAttrPath: path, kSecAttrSecurityDomain: securityDomain,
                    kSecAttrAuthenticationType: authenticationType as String?
                ], port: port)
        }

        fileprivate var attributes: [CFString: Any?] {
            var attributes = [CFString: Any?](uniqueKeysWithValues: fields.map { key, value in (key as CFString, value) })
            attributes.updateValue(port, forKey: kSecAttrPort)
            return attributes
        }
    }

    public enum Item: Hashable, Sendable {
        case password(Scope, account: String? = nil)
        case key
        case certificate
        case identity

        fileprivate var attributes: [CFString: Any?] {
            switch self {
            case .password(let scope, let account): scope.attributes.merging([kSecAttrAccount: account]) { _, value in value }
            case .key: [kSecClass: kSecClassKey]
            case .certificate: [kSecClass: kSecClassCertificate]
            case .identity: [kSecClass: kSecClassIdentity]
            }
        }
    }

    public actor Authentication {
        private let context: LAContext
        private let queue = DispatchSerialQueue(label: #fileID, target: blockingCalls)

        public init(_ context: sending LAContext) { self.context = context }

        public nonisolated var unownedExecutor: UnownedSerialExecutor { unsafe queue.asUnownedSerialExecutor() }

        static func asking<Value: Sendable>(_ owner: Authentication?, _ call: @Sendable (LAContext?) throws(SecurityError) -> Value) async throws(SecurityError) -> Value {
            switch owner {
            case let owner?:
                try SecurityError.checkCancellation()
                return try await owner.perform(call)
            case nil: return try await blocking { () throws(SecurityError) in try call(nil) }
            }
        }

        private func perform<Value: Sendable>(_ call: @Sendable (LAContext?) throws(SecurityError) -> Value) throws(SecurityError) -> Value {
            try SecurityError.checkCancellation()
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

    public func read(_ account: String, in scope: Scope, context: Authentication? = nil) async throws(SecurityError) -> Data? {
        try await Authentication.asking(context) { context throws(SecurityError) in
            try matching(query(.password(scope, account: account), context: context), [kSecReturnData: true, kSecMatchLimit: kSecMatchLimitOne])
        }
    }

    public func accounts(in scope: Scope, context: Authentication? = nil) async throws(SecurityError) -> [String] {
        let accounts: [String?] = try await items(.password(scope), context: context) { item throws(SecurityError) in try item.securityAttribute(kSecAttrAccount) }
        return Set(accounts.compacted()).sorted()
    }

    public func items<Value: Sendable>(
        _ item: Item, context: Authentication? = nil, includingReferences: Bool = false, matching attributes: @Sendable () -> [CFString: Any] = { [:] },
        _ read: @Sendable ([String: Any]) throws(SecurityError) -> Value
    ) async throws(SecurityError) -> [Value] {
        try await Authentication.asking(context) { context throws(SecurityError) in
            let search = attributes().merging(query(item, context: context)) { _, field in field }
            let items: [[String: Any]]? = try matching(search, [kSecReturnAttributes: true, kSecReturnRef: includingReferences, kSecMatchLimit: kSecMatchLimitAll])
            return try (items ?? []).map(read)
        }
    }

    @discardableResult public func save(_ secret: Data, for account: String, in scope: Scope, replacingExisting: Bool = true, context: Authentication? = nil) async throws(SecurityError) -> Bool {
        try await Authentication.asking(context) { context throws(SecurityError) in
            let match = query(.password(scope, account: account), context: context)
            let changes = try protection().merging([kSecValueData: secret]) { _, value in value }
            let item = match.merging(changes) { _, value in value } as CFDictionary
            return try Self.stored(add: { SecItemAdd(item, nil) }, update: replacingExisting ? { SecItemUpdate(match as CFDictionary, changes as CFDictionary) } : nil)
        }
    }

    @discardableResult public func delete(_ account: String, in scope: Scope, context: Authentication? = nil) async throws(SecurityError) -> Bool {
        try await Authentication.asking(context) { context throws(SecurityError) in
            let status = SecItemDelete(query(.password(scope, account: account), context: context) as CFDictionary)
            try SecurityError.require(status == errSecSuccess || status == errSecItemNotFound, SecurityError(status))
            return status == errSecSuccess
        }
    }

    static func stored(add: () -> OSStatus, update: (() -> OSStatus)?) throws(SecurityError) -> Bool {
        let (status, replaced): (OSStatus, Bool) =
            switch (add(), update) {
            case (errSecDuplicateItem, let update?):
                switch update() {
                case errSecItemNotFound: (add(), false)
                case let updated: (updated, true)
                }
            case (let added, _): (added, false)
            }
        try SecurityError.require(status == errSecSuccess, SecurityError(status))
        return replaced
    }

    static func matched<Value>(_ answer: (result: OSStatus, value: CFTypeRef?)) throws(SecurityError) -> Value? {
        switch answer {
        case (errSecSuccess, let value as Value): value
        case (errSecSuccess, _): throw .invalidData
        case (errSecItemNotFound, _): nil
        case (let status, _): throw SecurityError(status)
        }
    }

    private func matching<Value>(_ query: [CFString: Any], _ request: [CFString: Any]) throws(SecurityError) -> Value? {
        try Self.matched(copied { unsafe SecItemCopyMatching(query.merging(request) { _, value in value } as CFDictionary, $0) })
    }

    // --- [ATTRIBUTES]

    func query(_ item: Item, context: LAContext? = nil) -> [CFString: Any] {
        let keychain: [CFString: Any?] =
            switch self {
            case .dataProtection(let group, _, _): [kSecUseDataProtectionKeychain: true, kSecAttrAccessGroup: group]
            case .synchronized(let group, _): [kSecAttrSynchronizable: true, kSecAttrAccessGroup: group]
            case .fileBased: [:]
            }
        let fields = [item.attributes, [kSecUseAuthenticationContext: context], keychain].joined().lazy.compactMap { key, value in value.map { (key, $0) } }
        return Dictionary(uniqueKeysWithValues: fields)
    }

    func protection() throws(SecurityError) -> [CFString: Any] {
        switch self {
        case .dataProtection(_, let accessibility, []): [kSecAttrAccessible: accessibility.attribute]
        case .dataProtection(_, let accessibility, let flags): [kSecAttrAccessControl: try accessibility.accessControl(flags)]
        case .synchronized(_, let accessibility): [kSecAttrAccessible: accessibility.attribute]
        case .fileBased: [:]
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension LAContext {
    public static var nonInteractive: LAContext {
        let context = LAContext()
        context.interactionNotAllowed = true
        return context
    }
}
