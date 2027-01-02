internal import Concurrency
internal import CustomDump
internal import Foundation
internal import LocalAuthentication
internal import Security
internal import Testing

@testable internal import Applications

// --- [FIXTURES] ------------------------------------------------------------------------

private let settings: [(keychain: Keychain, search: [String: any Sendable], protection: [String: any Sendable])] = [
    (.fileBased, [:], [:]),
    (
        .synchronized(accessGroup: "TEAM.shared", accessibility: .whenUnlocked), [kSecAttrSynchronizable as String: true, kSecAttrAccessGroup as String: "TEAM.shared"],
        [kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlocked as String]
    ), (.synchronized(), [kSecAttrSynchronizable as String: true], [kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlock as String]),
    (
        .dataProtection(accessGroup: "TEAM.shared", accessibility: .whenPasscodeSetThisDeviceOnly), [kSecUseDataProtectionKeychain as String: true, kSecAttrAccessGroup as String: "TEAM.shared"],
        [kSecAttrAccessible as String: kSecAttrAccessibleWhenPasscodeSetThisDeviceOnly as String]
    )
]

private enum Change: Equatable, Sendable { case add, update }

private let saves: [(operations: [Change], replies: [OSStatus], outcome: Result<Bool, SecurityError>)] = [
    ([.add], [errSecSuccess], .success(false)), ([.add, .update], [errSecDuplicateItem, errSecSuccess], .success(true)),
    ([.add, .update, .add], [errSecDuplicateItem, errSecItemNotFound, errSecSuccess], .success(false)), ([.add, .update], [errSecDuplicateItem, errSecAuthFailed], .failure(.authenticationFailed)),
    ([.add], [errSecInteractionNotAllowed], .failure(.interactionNotAllowed))
]

// --- [TESTS] ---------------------------------------------------------------------------

struct KeychainTests {
    @Test func aSecretAPersonUnlocksStaysWhenAFingerIsAdded() throws {
        let survivesEnrollment = SecAccessControlCreateWithFlags(nil, kSecAttrAccessibleWhenUnlockedThisDeviceOnly, .userPresence, nil)
        #expect(try Keychain.Accessibility.whenUnlockedThisDeviceOnly.accessControl() == #require(survivesEnrollment))
    }

    @Test(arguments: settings) func asksSecurityForWhatEachKeychainHolds(keychain: Keychain, search: [String: any Sendable], protection: [String: any Sendable]) throws {
        let account = search.merging([kSecAttrAccount as String: "alice"]) { value, _ in value }
        let service = [kSecClass as String: kSecClassGenericPassword as String, kSecAttrService as String: "example.com"]
        expectNoDifference(keychain.query(.password(.service("example.com"), account: "alice")) as NSDictionary, account.merging(service) { value, _ in value } as NSDictionary)
        [UInt16(443), 8443].forEach { port in
            let item: [String: any Sendable] = [
                kSecClass as String: kSecClassInternetPassword as String, kSecAttrServer as String: "example.com", kSecAttrPort as String: port,
                kSecAttrProtocol as String: kSecAttrProtocolHTTPS as String
            ]
            let query = keychain.query(.password(.server("example.com", protocol: kSecAttrProtocolHTTPS, port: port), account: "alice"))
            expectNoDifference(query as NSDictionary, account.merging(item) { value, _ in value } as NSDictionary)
        }
        expectNoDifference(try keychain.protection() as NSDictionary, protection as NSDictionary)
    }

    @Test func referenceQueriesUseTheRequestedClassAndKeepAccountFieldsOnPasswords() {
        let items: [Keychain.Item] = [.key, .certificate, .identity]
        let classes = items.map { item in Keychain.fileBased.query(item)[kSecClass] as? String }
        expectNoDifference(classes, [kSecClassKey, kSecClassCertificate, kSecClassIdentity].map { $0 as String })
    }

    @Test func aGuardedSecretStatesItsAccessibilityInItsAccessControlAlone() throws {
        let protection = try Keychain.dataProtection(accessibility: .whenUnlockedThisDeviceOnly, authorization: .biometryCurrentSet).protection()
        let guarded = try Keychain.Accessibility.whenUnlockedThisDeviceOnly.accessControl(.biometryCurrentSet)
        expectNoDifference(protection as NSDictionary, [kSecAttrAccessControl: guarded] as NSDictionary)
    }

    @Test(arguments: saves) private func savesAnItemAnotherProgramDeletesMeanwhile(operations: [Change], replies: [OSStatus], outcome: Result<Bool, SecurityError>) {
        var answers = replies.makeIterator()
        var calls: [Change] = []
        func perform(_ change: Change) -> OSStatus {
            calls.append(change)
            return answers.next() ?? errSecParam
        }
        let saved = Result { () throws(SecurityError) in try Keychain.stored(add: { perform(.add) }, update: { perform(.update) }) }
        #expect(saved == outcome)
        expectNoDifference(calls, operations)
    }

    @Test func anInsertOnlySaveReportsTheExistingAccountWithoutUpdatingIt() { #expect(throws: SecurityError.duplicateItem) { try Keychain.stored(add: { errSecDuplicateItem }, update: nil) } }

    @Test func aReadTellsAbsenceFromAnUnreadableValueAndARefusal() throws {
        func matched(_ status: OSStatus, _ value: CFTypeRef? = nil) throws(SecurityError) -> Data? { try Keychain.matched((status, value)) }
        let secret = Data("secret".utf8)
        expectNoDifference(try matched(errSecSuccess, secret as CFData), secret)
        expectNoDifference(try matched(errSecItemNotFound), nil)
        #expect(throws: SecurityError.invalidData) { try matched(errSecSuccess, "secret" as CFString) }
        #expect(throws: SecurityError.interactionNotAllowed) { try matched(errSecInteractionNotAllowed) }
    }

    @Test(.timeLimit(.minutes(1))) func anOwnerKeepsItsContextAndHoldsUpNobodyElse() async throws {
        try await withBlockingCallsMarked { isCurrent in
            struct Call: Equatable, Sendable {
                let isBlockingCall: Bool
                let refusesInteraction: Bool?
            }
            let inspect = { @Sendable (context: LAContext?) in Call(isBlockingCall: isCurrent(), refusesInteraction: context?.interactionNotAllowed) }
            let (quiet, interactive) = (Keychain.Authentication(.nonInteractive), Keychain.Authentication(LAContext()))
            let (entered, release) = (Deferred<Void, Never>(), Deferred<Void, Never>())
            async let held = Keychain.Authentication.asking(quiet) { context in
                entered.resolve()
                _ = release.wait()
                return context.map(ObjectIdentifier.init)
            }
            defer { release.resolve() }
            try await entered.value()
            let interactively = try await Keychain.Authentication.asking(interactive, inspect)
            expectNoDifference(interactively, Call(isBlockingCall: true, refusesInteraction: false))
            let unstated = try await Keychain.Authentication.asking(nil, inspect)
            expectNoDifference(unstated, Call(isBlockingCall: true, refusesInteraction: nil))
            let queued = Task.immediate { try await Keychain.Authentication.asking(quiet) { _ in Issue.record("A cancelled call ran") } }
            queued.cancel()
            release.resolve()
            await #expect(throws: SecurityError.cancelled) { try await queued.value }
            let first = try await held
            let second = try await Keychain.Authentication.asking(quiet) { context in context.map(ObjectIdentifier.init) }
            #expect(first != nil)
            expectNoDifference(second, first)
            let quietly = try await Keychain.Authentication.asking(quiet, inspect)
            expectNoDifference(quietly, Call(isBlockingCall: true, refusesInteraction: true))
        }
    }
}
