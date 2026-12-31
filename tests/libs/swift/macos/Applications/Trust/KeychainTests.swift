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

private let saves: [(added: [OSStatus], updated: [OSStatus], outcome: Result<Bool, ApplicationError>)] = [
    ([errSecSuccess], [], .success(false)), ([errSecDuplicateItem], [errSecSuccess], .success(true)), ([errSecDuplicateItem, errSecSuccess], [errSecItemNotFound], .success(false)),
    ([errSecDuplicateItem], [errSecAuthFailed], .failure(.authenticationFailed)), ([errSecInteractionNotAllowed], [], .failure(.interactionNotAllowed))
]

// --- [TESTS] ---------------------------------------------------------------------------

struct KeychainTests {
    @Test func aSecretAPersonUnlocksStaysWhenAFingerIsAdded() throws {
        let survivesEnrollment = SecAccessControlCreateWithFlags(nil, kSecAttrAccessibleWhenUnlockedThisDeviceOnly, .userPresence, nil)
        #expect(try Keychain.Accessibility.whenUnlockedThisDeviceOnly.accessControl() == #require(survivesEnrollment))
    }

    @Test(arguments: settings) func asksSecurityForWhatEachKeychainHolds(keychain: Keychain, search: [String: any Sendable], protection: [String: any Sendable]) throws {
        let item: [String: any Sendable] = [
            kSecClass as String: kSecClassInternetPassword as String, kSecAttrServer as String: "example.com", kSecAttrPort as String: 443, kSecAttrProtocol as String: kSecAttrProtocolHTTPS as String,
            kSecAttrAccount as String: "alice"
        ]
        let query = keychain.query(.server("example.com", protocol: .https, port: 443), account: "alice")
        expectNoDifference(query as NSDictionary, search.merging(item) { value, _ in value } as NSDictionary)
        expectNoDifference(try keychain.protection() as NSDictionary, protection as NSDictionary)
    }

    @Test func aGuardedSecretStatesItsAccessibilityInItsAccessControlAlone() throws {
        let protection = try Keychain.dataProtection(accessibility: .whenUnlockedThisDeviceOnly, authorization: .biometryCurrentSet).protection()
        let guarded = try Keychain.Accessibility.whenUnlockedThisDeviceOnly.accessControl(.biometryCurrentSet)
        expectNoDifference(protection as NSDictionary, [kSecAttrAccessControl: guarded] as NSDictionary)
    }

    @Test(arguments: saves) func savesAnItemAnotherProgramDeletesMeanwhile(added: [OSStatus], updated: [OSStatus], outcome: Result<Bool, ApplicationError>) {
        var (adding, updating) = (added[...], updated[...])
        let saved = Result { () throws(ApplicationError) in try Keychain.stored(add: { adding.popFirst() ?? errSecParam }, update: { updating.popFirst() ?? errSecParam }) }
        #expect(saved == outcome)
        #expect(adding.isEmpty && updating.isEmpty)
    }

    @Test func aReadTellsAbsenceFromAnUnreadableValueAndARefusal() throws {
        func matched(_ status: OSStatus, _ value: CFTypeRef? = nil) throws(ApplicationError) -> Data? { try Keychain.matched((status, value)) }
        let secret = Data("secret".utf8)
        expectNoDifference(try matched(errSecSuccess, secret as CFData), secret)
        expectNoDifference(try matched(errSecItemNotFound), nil)
        #expect(throws: ApplicationError.invalidData) { try matched(errSecSuccess, "secret" as CFString) }
        #expect(throws: ApplicationError.interactionNotAllowed) { try matched(errSecInteractionNotAllowed) }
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
            let queued = Task { try await Keychain.Authentication.asking(quiet) { _ in Issue.record("A cancelled call ran") } }
            queued.cancel()
            release.resolve()
            await #expect(throws: ApplicationError.cancelled) { try await queued.value }
            let first = try await held
            let second = try await Keychain.Authentication.asking(quiet) { context in context.map(ObjectIdentifier.init) }
            #expect(first != nil)
            expectNoDifference(second, first)
            let quietly = try await Keychain.Authentication.asking(quiet, inspect)
            expectNoDifference(quietly, Call(isBlockingCall: true, refusesInteraction: true))
        }
    }
}
