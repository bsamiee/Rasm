import CoreServices.LaunchServices
import CustomDump
import Darwin
import Encoding
import Foundation
import LocalAuthentication
import Security
import System
import Testing
import Processes
@testable import Applications

// --- [OPERATIONS] ----------------------------------------------------------------------

@Suite struct KeychainAndQuarantineTests {
    @Test func keychainProtocolAndAccessibilityCasesProduceDistinctSecurityConstants() {
        let protocols = KeychainStore.InternetProtocol.allCases
        let protocolNames = Set(protocols.map { proto in proto.constant as String })
        expectNoDifference(protocols.count, 31)
        expectNoDifference(protocolNames.count, 31)

        let accessibilities = KeychainStore.Accessibility.allCases
        let accessibilityNames = Set(accessibilities.map { item in item.constant as String })
        expectNoDifference(accessibilities.count, 5)
        expectNoDifference(accessibilityNames.count, 5)
    }

    @Test func keychainItemAttributesAndOptionsBuildDataProtectionAndFileBasedQueries() throws {
        expectNoDifference(KeychainStore.dataProtection(), KeychainStore.dataProtection(accessGroup: nil, synchronizable: false))

        let generic = KeychainStore.Item.genericPassword(service: "com.example.service", account: "alice")
        expectNoDifference(generic.subject, "com.example.service/alice")
        let genericQuery = KeychainStore.fileBased.query(generic.attributes, context: nil)
        expectNoDifference(genericQuery[kSecAttrService] as? String, "com.example.service")
        expectNoDifference(genericQuery[kSecAttrAccount] as? String, "alice")

        let minimalKeys = Set(KeychainStore.fileBased.query(KeychainStore.Item.internetPassword(server: "example.com", account: "bob").attributes, context: nil).keys)
        #expect(!minimalKeys.contains(kSecAttrProtocol))
        #expect(!minimalKeys.contains(kSecAttrPort))

        let internet = KeychainStore.Item.internetPassword(server: "example.com", account: "bob", protocol: .https, port: 443)
        expectNoDifference(internet.subject, "example.com/bob")
        let internetQuery = KeychainStore.fileBased.query(internet.attributes, context: nil)
        expectNoDifference(internetQuery[kSecAttrServer] as? String, "example.com")
        expectNoDifference(internetQuery[kSecAttrProtocol] as? String, kSecAttrProtocolHTTPS as String)
        expectNoDifference(internetQuery[kSecAttrPort] as? Int, 443)

        let context = LAContext.nonInteractive
        #expect(context.interactionNotAllowed)
        let protected = KeychainStore.dataProtection(accessGroup: "TEAM.shared", synchronizable: true)
        let protectedQuery = protected.query(generic.attributes, [kSecReturnData: true], context: context)
        expectNoDifference(protectedQuery[kSecUseDataProtectionKeychain] as? Bool, true)
        expectNoDifference(protectedQuery[kSecAttrAccessGroup] as? String, "TEAM.shared")
        expectNoDifference(protectedQuery[kSecAttrSynchronizable] as? Bool, true)
        expectNoDifference(protectedQuery[kSecReturnData] as? Bool, true)
        #expect(protectedQuery[kSecUseAuthenticationContext] as? LAContext === context)

        let biometric = try protected.protection(.whenUnlockedThisDeviceOnly, accessControl: [.biometryCurrentSet], subject: generic.subject)
        let hasAccessControl = biometric[kSecAttrAccessControl] != nil
        let hasAccessible = biometric[kSecAttrAccessible] != nil
        #expect(hasAccessControl)
        #expect(!hasAccessible)

        let fileBasedKeys = Set(KeychainStore.fileBased.query(generic.attributes, context: nil).keys)
        #expect(!fileBasedKeys.contains(kSecUseDataProtectionKeychain))
        #expect(!fileBasedKeys.contains(kSecAttrAccessGroup))
        #expect(!fileBasedKeys.contains(kSecAttrSynchronizable))
        #expect(!fileBasedKeys.contains(kSecUseAuthenticationContext))
    }

    @Test func quarantineDecodesKnownAndUnknownKinds() throws {
        expectNoDifference(Quarantine.Kind.allCases.compactMap { kind in Quarantine.Kind(rawValue: kind.rawValue) }, Quarantine.Kind.allCases)
        expectNoDifference(Quarantine.Kind(rawValue: "invalid"), nil)

        let empty = Quarantine([:])
        expectNoDifference(empty, Quarantine(type: nil, agentName: nil, timeStamp: nil))

        let timestamp = Date(timeIntervalSince1970: 1_700_000_000)
        let known = Quarantine([kLSQuarantineTypeKey as String: kLSQuarantineTypeWebDownload as String, kLSQuarantineAgentNameKey as String: "Safari", kLSQuarantineTimeStampKey as String: timestamp])
        expectNoDifference(known.type, .known(.webDownload))
        expectNoDifference(known.agentName, "Safari")
        expectNoDifference(known.timeStamp, timestamp)

        let unknown = Quarantine([kLSQuarantineTypeKey as String: "LSQuarantineTypeFuture"])
        expectNoDifference(unknown.type, .unknown("LSQuarantineTypeFuture"))
    }

    @Test func processResponsibilityResolvesSelfAndThrowsErrnoOnInvalidPID() throws {
        let responsible = try ProcessResponsibility.responsible(for: getpid())
        #expect(responsible > 0)

        let thrown = #expect(throws: Errno.self) { _ = try ProcessResponsibility.responsible(for: -1) }
        #expect(thrown != nil)
    }
}
