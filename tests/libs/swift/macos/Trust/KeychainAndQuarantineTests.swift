import CoreServices.LaunchServices
import CustomDump
import Darwin
import Encoding
import Foundation
import LocalAuthentication
import Security
import System
import Testing

@testable import Trust

// --- [OPERATIONS] ----------------------------------------------------------------------

@Suite
struct KeychainAndQuarantineTests {
    @Test
    func keychainProtocolAndAccessibilityCasesProduceDistinctSecurityConstants() {
        let protocols = KeychainStore.InternetProtocol.allCases
        let protocolNames = Set(protocols.map { proto in proto.rawValue as String })
        expectNoDifference(protocols.count, 31)
        expectNoDifference(protocolNames.count, 31)

        let accessibilities = KeychainStore.Accessibility.allCases
        let accessibilityNames = Set(accessibilities.map { item in item.rawValue as String })
        expectNoDifference(accessibilities.count, 5)
        expectNoDifference(accessibilityNames.count, 5)
    }

    @Test
    func keychainItemAttributesAndOptionsBuildDataProtectionAndLegacyQueries() throws {
        let defaultStore = KeychainStore()
        expectNoDifference(defaultStore, KeychainStore(protection: .dataProtection, accessGroup: nil, synchronizable: false))

        let generic = KeychainStore.Item.genericPassword(service: "com.example.service", account: "alice")
        expectNoDifference(generic.subject, "com.example.service/alice")
        let genericAttributes = generic.attributes()
        expectNoDifference(genericAttributes[kSecAttrService as String] as? String, "com.example.service")
        expectNoDifference(genericAttributes[kSecAttrAccount as String] as? String, "alice")

        let internetMinimal = KeychainStore.Item.internetPassword(server: "example.com", account: "bob")
        let minimalAttributes = internetMinimal.attributes()
        let hasProtocol = minimalAttributes.keys.contains(kSecAttrProtocol as String)
        let hasPort = minimalAttributes.keys.contains(kSecAttrPort as String)
        #expect(!hasProtocol)
        #expect(!hasPort)

        let internet = KeychainStore.Item.internetPassword(server: "example.com", account: "bob", protocol: .https, port: 443)
        expectNoDifference(internet.subject, "example.com/bob")
        let internetAttributes = internet.attributes()
        expectNoDifference(internetAttributes[kSecAttrServer as String] as? String, "example.com")
        expectNoDifference(internetAttributes[kSecAttrProtocol as String] as? String, kSecAttrProtocolHTTPS as String)
        expectNoDifference(internetAttributes[kSecAttrPort as String] as? Int, 443)

        let context = KeychainStore.nonInteractiveContext()
        #expect(context.interactionNotAllowed)
        let protected = KeychainStore().with { store in
            store.accessGroup = "TEAM.shared"
            store.synchronizable = true
        }
        let protectedQuery = protected.baseQuery(for: generic, context: context, extra: [kSecReturnData as String: true])
        expectNoDifference(protectedQuery[kSecUseDataProtectionKeychain as String] as? Bool, true)
        expectNoDifference(protectedQuery[kSecAttrAccessGroup as String] as? String, "TEAM.shared")
        expectNoDifference(protectedQuery[kSecAttrSynchronizable as String] as? Bool, true)
        expectNoDifference(protectedQuery[kSecReturnData as String] as? Bool, true)
        #expect(protectedQuery[kSecUseAuthenticationContext as String] as? LAContext === context)

        let biometricAttrs = try protected.protectionAttributes(
            accessibility: .whenUnlockedThisDeviceOnly,
            accessControlFlags: [.biometryCurrentSet],
            subject: generic.subject,
        )
        let hasAccessControl = biometricAttrs[kSecAttrAccessControl as String] != nil
        let hasAccessible = biometricAttrs[kSecAttrAccessible as String] != nil
        #expect(hasAccessControl)
        #expect(!hasAccessible)

        let legacy = KeychainStore(protection: .legacyLogin)
        let legacyQuery = legacy.baseQuery(for: generic, context: nil)
        let legacyKeys = Set(legacyQuery.keys)
        #expect(!legacyKeys.contains(kSecUseDataProtectionKeychain as String))
        #expect(!legacyKeys.contains(kSecAttrAccessGroup as String))
        #expect(!legacyKeys.contains(kSecAttrSynchronizable as String))
        #expect(!legacyKeys.contains(kSecUseAuthenticationContext as String))
    }

    @Test
    func quarantineDecodesKnownAndUnknownKindsAndMatchesExtendedAttributeName() throws {
        for kind in Quarantine.Kind.allCases {
            expectNoDifference(Quarantine.Kind(rawValue: kind.rawValue), kind)
        }
        expectNoDifference(Quarantine.Kind(rawValue: "invalid"), nil)

        let empty = Quarantine([:])
        expectNoDifference(empty, Quarantine(type: nil, agentName: nil, timeStamp: nil))

        let timestamp = Date(timeIntervalSince1970: 1_700_000_000)
        let known = Quarantine([
            kLSQuarantineTypeKey as String: kLSQuarantineTypeWebDownload as String,
            kLSQuarantineAgentNameKey as String: "Safari",
            kLSQuarantineTimeStampKey as String: timestamp,
        ])
        expectNoDifference(known.type, .known(.webDownload))
        expectNoDifference(known.agentName, "Safari")
        expectNoDifference(known.timeStamp, timestamp)

        let unknown = Quarantine([
            kLSQuarantineTypeKey as String: "LSQuarantineTypeFuture"
        ])
        expectNoDifference(unknown.type, .unknown("LSQuarantineTypeFuture"))

        expectNoDifference(Quarantine.extendedAttributeName, "com.apple.quarantine")
        #expect(Quarantine.isExtendedAttribute("com.apple.quarantine"))
        #expect(!Quarantine.isExtendedAttribute("com.apple.FinderInfo"))
    }

    @Test
    func processResponsibilityResolvesSelfAndThrowsErrnoOnInvalidPID() throws {
        let responsible = try ProcessResponsibility.responsible(for: getpid())
        #expect(responsible > 0)

        let thrown = #expect(throws: Errno.self) {
            _ = try ProcessResponsibility.responsible(for: -1)
        }
        #expect(thrown != nil)
    }
}
